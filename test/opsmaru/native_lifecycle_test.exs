defmodule Opsmaru.Containers.Native.LifecycleTest do
  use ExUnit.Case, async: true

  @moduletag :tmp_dir

  alias Elixir.Plug.{Conn, Test}
  alias Opsmaru.Containers.Docker.Plug
  alias Opsmaru.Containers.Native.{Container, Images, Lifecycle, LogRecord, RunRecord, Target}
  alias Opsmaru.Containers.TestSupport.{EngineFixture, ScriptedIncus}

  @web "aaaa1111" <> String.duplicate("1", 56)
  @old "bbbb2222" <> String.duplicate("2", 56)
  @record "/.opsmaru/state/run.json"
  @health "/.opsmaru/state/health.json"
  @health_config %{"Test" => ["CMD", "/health"], "Retries" => 2}
  @probe_start "2026-11-30T12:00:00.123456789Z"
  @probe_end "2026-11-30T12:00:01.987654321Z"
  @probe %{"start" => @probe_start, "end" => @probe_end, "exit_code" => -1, "output" => "timeout"}
  @image_id "sha256:" <> String.duplicate("b", 64)
  @init "/.opsmaru/init"

  defmodule NativeHost do
    @moduledoc false
    @behaviour Opsmaru.Containers.Host

    @impl true
    def context(%{host_peer: {context, _}}), do: {:ok, context}

    @impl true
    def authorize(_, _), do: :allow

    @impl true
    def select_engine(_, _), do: :native

    @impl true
    def map_bind_source(_, "/denied" <> _), do: :deny
    def map_bind_source(_, source), do: {:ok, "/host" <> source}
  end

  defmodule StopStateBackend do
    @moduledoc false
    alias Opsmaru.Containers.TestSupport.ScriptedIncus

    defdelegate list_instances(client, deadline), to: ScriptedIncus

    def instance_state(client, instance, deadline) do
      if deadline - System.monotonic_time(:millisecond) > 1_000 do
        ScriptedIncus.instance_state(client, instance, deadline)
      else
        {:error, :deadline}
      end
    end
  end

  defmodule CreateCleanupBackend do
    @moduledoc false
    alias Opsmaru.Containers.TestSupport.ScriptedIncus

    defdelegate list_instances(client, deadline), to: ScriptedIncus
    defdelegate list_images(client, deadline), to: ScriptedIncus
    defdelegate head_file(client, instance, path, deadline), to: ScriptedIncus
    defdelegate instance_state(client, instance, deadline), to: ScriptedIncus

    def create_instance(%{context: %{identity: :unrelated_create}} = client, body, deadline) do
      id_key = "user.opsmaru.containers.id"
      <<prefix::binary-size(12), tail::binary>> = body["config"][id_key]
      different_tail = if String.starts_with?(tail, "0"), do: "1", else: "0"
      other_id = prefix <> different_tail <> binary_part(tail, 1, 51)

      :ok =
        ScriptedIncus.create_instance(client, put_in(body["config"][id_key], other_id), deadline)

      {:error, :uncertain}
    end

    def create_instance(%{context: %{identity: :lost_create_reply}} = client, body, deadline) do
      :ok = ScriptedIncus.create_instance(client, body, deadline)
      {:error, :uncertain}
    end

    defdelegate create_instance(client, body, deadline), to: ScriptedIncus

    def push_file(_client, _instance, _path, _content, _mode, deadline) do
      Process.sleep(max(deadline - System.monotonic_time(:millisecond), 0))
      {:error, :deadline}
    end

    def delete_instance(client, instance, deadline) do
      if System.monotonic_time(:millisecond) < deadline do
        result = ScriptedIncus.delete_instance(client, instance, deadline)
        if client.context.identity == :lost_delete_reply, do: {:error, :uncertain}, else: result
      else
        {:error, :deadline}
      end
    end
  end

  setup %{tmp_dir: tmp_dir} do
    engine = EngineFixture.start()
    shim_path = Path.join(tmp_dir, "init-arm64")
    shim_bytes = "shim-binary-" <> :crypto.strong_rand_bytes(16)
    File.write!(shim_path, shim_bytes)
    digest = :crypto.hash(:sha256, shim_bytes) |> Base.encode16(case: :lower)

    native =
      ScriptedIncus.target(
        instances: [instance(@web, "web", "Running"), instance(@old, "old", "Stopped")],
        images: [
          %{"fingerprint" => "fp-nginx", "properties" => Images.handoff_properties(@image_id)}
        ],
        files: %{
          {Container.instance_name(@web), @record} => record(1, nil, nil),
          {Container.instance_name(@old), @record} => record(2, ago(60), 3)
        },
        exec: fn _, _ -> {:ok, %{status: 0, stdout: "", stderr: ""}} end
      )

    # Requests through the Plug need a target with the library's shim
    # digests, whose binary the tests do not have. Creates called directly
    # use a scratch shim, over the same scripted Incus.
    context = with_native(EngineFixture.context(engine), native)
    scratch = %{native | init: %{"aarch64" => %{path: shim_path, sha256: digest}}}

    %{
      engine: engine,
      context: context,
      create_context: with_native(context, scratch),
      native: native,
      shim: shim_bytes,
      shim_path: shim_path
    }
  end

  describe "create" do
    test "creates the instance, pushes the shim and spec, and answers dockerd's 201", %{
      engine: engine,
      create_context: context,
      shim: shim
    } do
      # The host's default rotation applies to a body without log options.
      log = %{max_size: 1_048_576, max_files: 2}
      context = with_native(context, %{context.target.native | log: log})

      body =
        ~s({"Image":"nginx","Cmd":["printf","%s|","$HOME","a b"],"HostConfig":{"Memory":268435456,"NanoCpus":500000000,"Binds":["/data:/data:ro"]}})

      task = create(context, "name=api", body)

      {head, _} = serve(engine, 404, ~s({"message":"No such container: api"}))
      assert head =~ "GET /v1.57/containers/api/json HTTP/1.1"
      {head, _} = serve(engine, 200, Jason.encode!(image()))
      assert head =~ "GET /v1.57/images/nginx/json HTTP/1.1"

      assert {:ok, 201, %{"Id" => id, "Warnings" => []}} = Task.await(task)
      instance = Container.instance_name(id)

      assert_received {:incus, {:create_instance, create}}
      assert create["name"] == instance
      assert create["source"] == %{"type" => "image", "fingerprint" => "fp-nginx"}
      assert create["start"] == false
      assert create["config"]["oci.entrypoint"] == @init
      assert create["config"]["limits.memory"] == "268435456B"
      assert create["config"]["limits.cpu.allowance"] == "50ms/100ms"
      assert create["config"]["user.opsmaru.containers.name"] == "api"
      assert create["config"]["user.opsmaru.containers.image_ref"] == "nginx"
      assert create["devices"]["bind0"]["source"] == "/host/data"

      assert_received {:incus, {:head_file, ^instance, "/.opsmaru"}}
      assert_received {:incus, {:push_file, ^instance, "/.opsmaru", 0o700, :directory}}
      assert_received {:incus, {:push_file, ^instance, @init, 0o755, ^shim}}
      assert_received {:incus, {:push_file, ^instance, "/.opsmaru/spec.json", 0o600, spec}}

      spec = Jason.decode!(spec)
      assert spec["argv"] == ["/docker-entrypoint.sh", "printf", "%s|", "$HOME", "a b"]
      assert spec["hostname"] == binary_part(id, 0, 12)
      assert spec["user"] == "nginx"
      assert spec["log"] == %{"driver" => "local", "max_size" => 1_048_576, "max_files" => 2}

      assert {:ok, container} =
               context.target.native
               |> instances()
               |> Enum.find(&(&1["name"] == instance))
               |> Container.from_instance()

      assert container.config["Config"]["Hostname"] == binary_part(id, 0, 12)
      assert container.config["Path"] == "/docker-entrypoint.sh"
    end

    test "a refused field is answered before any image transfer or instance", %{
      create_context: context
    } do
      body = ~s({"Image":"nginx","HostConfig":{"PortBindings":{"80/tcp":[{"HostPort":"8080"}]}}})

      assert {:error, 400, "native engine cannot honour: HostConfig.PortBindings"} =
               Task.await(create(context, "", body))

      refute_received {:dialed, _}
      refute_received {:incus, _}
    end

    test "a denied bind source, a bad name and a taken name are refused before the image", %{
      create_context: context
    } do
      body = ~s({"Image":"nginx","HostConfig":{"Binds":["/denied/x:/x"]}})

      assert {:error, 400, "invalid mount config: bind source path /denied/x is not allowed"} =
               Task.await(create(context, "", body))

      assert {:error, 400,
              "Invalid container name (-x), only [a-zA-Z0-9][a-zA-Z0-9_.-] are allowed"} =
               Task.await(create(context, "name=-x", ~s({"Image":"nginx"})))

      assert {:error, 409, "Conflict. The container name \"/web\" is already in use" <> _} =
               Task.await(create(context, "name=web", ~s({"Image":"nginx"})))

      refute_received {:dialed, _}
      refute_received {:incus, {:create_instance, _}}
    end

    test "an image holding /.opsmaru is refused and its instance deleted", %{
      engine: engine,
      create_context: context,
      native: native
    } do
      ScriptedIncus.update(native, &%{&1 | image_files: ["/.opsmaru"]})
      task = create(context, "", ~s({"Image":"nginx"}))
      serve(engine, 200, Jason.encode!(image()))

      assert {:error, 400, "native engine: the image already contains /.opsmaru" <> _} =
               Task.await(task)

      assert_received {:incus, {:create_instance, %{"name" => instance}}}
      assert_received {:incus, {:delete_instance, ^instance}}
      refute_received {:incus, {:push_file, _, _, _, _}}
      refute Enum.any?(instances(native), &(&1["name"] == instance))
    end

    test "a shim push that uses up the request deadline still removes the instance", %{
      engine: engine,
      create_context: context,
      native: native
    } do
      context = cleanup_backend(context)

      task =
        create(context, "", ~s({"Image":"nginx"}), System.monotonic_time(:millisecond) + 2_000)

      serve(engine, 200, Jason.encode!(image()))

      assert {:error, 500, "native engine: the init shim could not be pushed"} = Task.await(task)
      assert_received {:incus, {:create_instance, %{"name" => instance}}}
      assert_received {:incus, {:delete_instance, ^instance}}
      refute Enum.any?(instances(native), &(&1["name"] == instance))
    end

    test "create cleanup confirms a lost delete reply by reading the instance", %{
      engine: engine,
      create_context: context,
      native: native
    } do
      ScriptedIncus.update(native, &%{&1 | image_files: ["/.opsmaru"]})
      task = create(cleanup_backend(context, :lost_delete_reply), "", ~s({"Image":"nginx"}))
      serve(engine, 200, Jason.encode!(image()))

      assert {:error, 400, message} = Task.await(task)
      refute message =~ "cleanup could not be confirmed"
      assert_received {:incus, {:create_instance, %{"name" => instance}}}
      assert_received {:incus, {:delete_instance, ^instance}}
      assert_received {:incus, {:instance_state, ^instance}}
      refute_received {:incus, {:delete_instance, ^instance}}
    end

    test "create cleanup reports an instance that could not be removed", %{
      engine: engine,
      create_context: context,
      native: native
    } do
      ScriptedIncus.update(native, &%{&1 | image_files: ["/.opsmaru"], delete_refusals: 1})
      task = create(context, "", ~s({"Image":"nginx"}))
      serve(engine, 200, Jason.encode!(image()))

      assert {:error, 400, message} = Task.await(task)
      assert_received {:incus, {:create_instance, %{"name" => instance}}}
      assert message =~ "Incus cleanup could not be confirmed for instance #{instance}"
      assert_received {:incus, {:delete_instance, ^instance}}
      assert_received {:incus, {:instance_state, ^instance}}
      refute_received {:incus, {:delete_instance, ^instance}}
      assert Enum.any?(instances(native), &(&1["name"] == instance))
    end

    test "an uncertain create removes the instance when its full Docker ID matches", %{
      engine: engine,
      create_context: context,
      native: native
    } do
      task = create(cleanup_backend(context, :lost_create_reply), "", ~s({"Image":"nginx"}))
      serve(engine, 200, Jason.encode!(image()))

      assert {:error, 500, message} = Task.await(task)
      refute message =~ "cleanup could not be confirmed"
      assert_received {:incus, {:create_instance, %{"name" => instance}}}
      assert_received {:incus, {:delete_instance, ^instance}}
      refute Enum.any?(instances(native), &(&1["name"] == instance))
    end

    test "an uncertain create does not delete another container with the same Incus name", %{
      engine: engine,
      create_context: context,
      native: native
    } do
      task = create(cleanup_backend(context, :unrelated_create), "", ~s({"Image":"nginx"}))
      serve(engine, 200, Jason.encode!(image()))

      assert {:error, 500, message} = Task.await(task)
      assert_received {:incus, {:create_instance, %{"name" => instance}}}
      assert message =~ "Incus cleanup could not be confirmed for instance #{instance}"
      refute_received {:incus, {:delete_instance, ^instance}}
      assert Enum.any?(instances(native), &(&1["name"] == instance))
    end

    test "a shim file changed since the target was built is never pushed", %{
      engine: engine,
      create_context: context,
      shim_path: shim_path
    } do
      File.write!(shim_path, "tampered")
      task = create(context, "", ~s({"Image":"nginx"}))
      serve(engine, 200, Jason.encode!(image()))

      assert {:error, 500, "native engine: the init shim at " <> _} = Task.await(task)
      assert_received {:incus, {:delete_instance, _}}
      refute_received {:incus, {:push_file, _, _, _, _}}
    end

    test "an image architecture without a shim is refused before any instance", %{
      engine: engine,
      create_context: context
    } do
      task = create(context, "", ~s({"Image":"nginx"}))
      serve(engine, 200, Jason.encode!(%{image() | "Architecture" => "amd64"}))

      assert {:error, 400,
              "native engine: no init shim is configured for image architecture \"amd64\""} =
               Task.await(task)

      refute_received {:incus, {:create_instance, _}}
    end

    test "the Plug hands a create the host routes to native to the native engine", %{
      engine: engine,
      context: context,
      native: native
    } do
      task =
        Task.async(fn ->
          "POST"
          |> Test.conn("/v1.57/containers/create", ~s({"Image":"nginx"}))
          |> Conn.put_req_header("content-type", "application/json")
          |> Conn.put_private(:opsmaru_containers_peer, {context, self()})
          |> Plug.call(Plug.init(host: NativeHost))
        end)

      serve(engine, 200, Jason.encode!(image()))
      conn = Task.await(task)

      # The scripted target names the library's shim path, which this host
      # does not have, so the create gets as far as the shim push.
      assert conn.status == 500

      assert Jason.decode!(conn.resp_body)["message"] ==
               "native engine: the init shim at /opt/shim/init-arm64 is unreadable (enoent)"

      assert_received {:incus, {:create_instance, %{"name" => instance}}}
      assert_received {:incus, {:delete_instance, ^instance}}
      assert length(instances(native)) == 2
    end
  end

  describe "healthcheck create" do
    test "rejects malformed health input on the normal create route before image work",
         %{context: context} do
      result = health_create_conn(context, "/v1.44/containers/create", %{"StartInterval" => 1})
      assert result.status == 400
      assert Jason.decode!(result.resp_body)["message"] =~ "StartInterval must be at least 1 ms"
      refute_received {:incus, {:create_instance, _}}
    end

    test "a legacy shim leaves image health checks inactive",
         %{engine: engine, create_context: context, native: native} do
      task = create(context, "", ~s({"Image":"nginx"}))
      serve(engine, 200, Jason.encode!(health_image()))
      assert {:ok, 201, %{"Id" => id}} = Task.await(task)
      instance = Container.instance_name(id)

      assert_received {:incus, {:push_file, ^instance, "/.opsmaru/spec.json", 0o600, bytes}}
      assert %{"version" => 1} = Jason.decode!(bytes)
      refute Map.has_key?(Jason.decode!(bytes), "healthcheck")
      {:ok, row, _} = ScriptedIncus.get_instance(native.client, instance, deadline())
      {:ok, container} = Container.from_instance(row)
      refute Map.has_key?(container.config["Config"], "Healthcheck")
    end

    unless System.get_env("OPSMARU_TEST_HEALTH_SHIM") do
      @tag skip: "requires the exact Linux arm64 shim artifact in OPSMARU_TEST_HEALTH_SHIM"
    end

    test "the verified shim receives inherited health and inspect exposes its Docker shape",
         %{context: context, engine: engine, native: native} do
      path = System.fetch_env!("OPSMARU_TEST_HEALTH_SHIM")
      {:ok, verified} = Target.new(native.client, %{"aarch64" => path})
      context = with_native(context, %{verified | backend: ScriptedIncus})

      for {health, expected, version} <- [
            {%{"StartInterval" => 1, "Retries" => 2}, %{"Retries" => 2}, 2},
            {%{"Test" => ["NONE"]}, %{"Test" => ["NONE"]}, 1}
          ] do
        task =
          Task.async(fn -> health_create_conn(context, "/v1.43/containers/create", health) end)

        {head, ""} = serve(engine, 200, Jason.encode!(health_image()))
        assert head =~ "GET /v1.57/images/nginx/json HTTP/1.1"
        response = Task.await(task)
        assert response.status == 201
        id = Jason.decode!(response.resp_body)["Id"]
        instance = Container.instance_name(id)

        assert_received {:incus, {:push_file, ^instance, "/.opsmaru/spec.json", 0o600, bytes}}
        spec = Jason.decode!(bytes)
        assert spec["version"] == version

        if version == 2 do
          assert spec["healthcheck"] == %{
                   "test" => ["CMD-SHELL", "/check"],
                   "interval" => 2_000_000,
                   "start_interval" => 3_000_000,
                   "retries" => 2
                 }
        else
          refute Map.has_key?(spec, "healthcheck")
        end

        assert {200, body} = call(context, "GET", "/containers/#{id}/json")
        config = Map.merge(health_image()["Config"]["Healthcheck"], expected)
        assert body["Config"]["Healthcheck"] == config
        refute Map.has_key?(body["State"], "Health")
      end
    end
  end

  describe "restart policy create" do
    unless System.get_env("OPSMARU_TEST_HEALTH_SHIM") do
      @tag skip: "requires the exact Linux arm64 shim artifact in OPSMARU_TEST_HEALTH_SHIM"
    end

    test "the verified native route persists always and combines restart and inherited health",
         %{context: context, engine: engine, native: native} do
      path = System.fetch_env!("OPSMARU_TEST_HEALTH_SHIM")
      {:ok, verified} = Target.new(native.client, %{"aarch64" => path})
      context = with_native(context, %{verified | backend: ScriptedIncus})
      policy = %{"Name" => "always", "MaximumRetryCount" => 0}
      body = %{"Image" => "nginx", "HostConfig" => %{"RestartPolicy" => policy}}

      task = Task.async(fn -> native_create_conn(context, "/v1.57/containers/create", body) end)
      {head, ""} = serve(engine, 200, Jason.encode!(health_image()))
      assert head =~ "GET /v1.57/images/nginx/json HTTP/1.1"

      response = Task.await(task)
      assert response.status == 201
      id = Jason.decode!(response.resp_body)["Id"]
      instance = Container.instance_name(id)

      assert_received {:incus, {:push_file, ^instance, "/.opsmaru/spec.json", 0o600, bytes}}

      assert %{
               "version" => 2,
               "restart" => %{"name" => "always", "maximum_retry_count" => 0},
               "healthcheck" => %{"test" => ["CMD-SHELL", "/check"]}
             } = Jason.decode!(bytes)

      assert {:ok, %{"config" => %{"boot.autostart" => "false"}}, _} =
               ScriptedIncus.get_instance(native.client, instance, deadline())

      assert {200, body} = call(context, "GET", "/containers/#{id}/json")
      assert body["HostConfig"]["RestartPolicy"] == policy
      assert body["RestartCount"] == 0
    end
  end

  describe "stop state after appliance reboot" do
    test "the previous power marker does not hide an exited container or its next start", %{
      context: context,
      engine: engine,
      native: native
    } do
      old = Container.instance_name(@old)

      ScriptedIncus.update(native, fn state ->
        state
        |> ScriptedIncus.put_instance(old, fn row ->
          row
          |> put_in(["config", "boot.autostart"], "false")
          |> put_in(["config", "volatile.last_state.power"], "RUNNING")
        end)
        |> ScriptedIncus.put_file(old, @record, record(2, nil, nil, pid: 31))
      end)

      assert {200, [%{"Id" => @web}]} =
               list_with_nested(context, engine, "/v1.57/containers/json")

      assert {200, entries} = list_with_nested(context, engine, "/v1.57/containers/json?all=1")
      assert %{"State" => "exited"} = Enum.find(entries, &(&1["Id"] == @old))

      assert {200, %{"State" => %{"Status" => "exited", "Running" => false, "Pid" => 0}}} =
               call(context, "GET", "/containers/old/json")

      play_start(native, old, record(3, nil, nil, pid: 43))
      assert {204, ""} = call(context, "POST", "/containers/old/start")
      assert_received {:incus, {:update_state, ^old, "start", false}}
      refute_received {:incus, {:update_state, ^old, "start", false}}

      assert {200, %{"Id" => @old, "State" => %{"Status" => "running", "Pid" => 43}}} =
               call(context, "GET", "/containers/old/json")
    end

    test "live evidence of a stop transition suppresses another start", %{
      context: context,
      native: native
    } do
      old = Container.instance_name(@old)

      ScriptedIncus.update(native, fn state ->
        ScriptedIncus.put_instance(state, old, fn row ->
          row
          |> put_in(["config", "volatile.last_state.power"], "RUNNING")
          |> Map.put("state", %{"status" => "Stopping"})
        end)
      end)

      context = with_native(context, %{native | backend: StopStateBackend})

      assert {304, ""} = call(context, "POST", "/containers/old/start")
      assert_received {:incus, {:instance_state, ^old}}
      refute_received {:incus, {:update_state, ^old, "start", _}}
    end
  end

  describe "start" do
    test "a start waits for the shim's new run and answers 204", %{
      context: context,
      native: native
    } do
      play_start(native, Container.instance_name(@old), record(3, nil, nil, pid: 7))
      assert {204, ""} = call(context, "POST", "/containers/old/start")
      assert_received {:incus, {:update_state, "oc-bbbb22222222", "start", false}}
    end

    test "a failed execve is answered as dockerd answers it and leaves exit 127", %{
      context: context,
      native: native
    } do
      error = ~s(exec: "nope": executable file not found in $PATH)

      play_start(
        native,
        Container.instance_name(@old),
        record(3, ago(0), 127, error: error),
        "Stopped"
      )

      assert {400, %{"message" => message}} = call(context, "POST", "/containers/old/start")
      assert message == "native engine: failed to start container process: " <> error

      assert {200, %{"State" => state}} = call(context, "GET", "/containers/old/json")
      assert %{"Status" => "exited", "ExitCode" => 127, "Error" => ^error} = state
    end

    test "a start whose instance stops before the shim records it is an error, not a hang", %{
      context: context,
      native: native
    } do
      ScriptedIncus.update(native, fn state ->
        %{
          state
          | on_state: fn instance, "start", state ->
              ScriptedIncus.put_status(state, instance, "Stopped")
            end
        }
      end)

      assert {500, %{"message" => message}} = call(context, "POST", "/containers/old/start")

      assert message ==
               "native engine: container #{@old} stopped before its init shim recorded a start"
    end

    test "a running container answers 304 and a paused one 409", %{
      context: context,
      native: native
    } do
      assert {304, ""} = call(context, "POST", "/containers/web/start")

      ScriptedIncus.update(native, &ScriptedIncus.put_status(&1, "oc-aaaa11111111", "Frozen"))

      assert {409, %{"message" => "cannot start a paused container, try unpause instead"}} =
               call(context, "POST", "/containers/web/start")
    end
  end

  describe "stop, kill and restart" do
    test "stop runs init stop with the timeout and signal, then waits for the instance", %{
      context: context,
      native: native
    } do
      play_exit(native, "oc-aaaa11111111", 143)

      assert {204, ""} = call(context, "POST", "/containers/web/stop?t=5&signal=SIGINT")

      assert_received {:incus,
                       {:exec, "oc-aaaa11111111",
                        [@init, "stop", "--timeout", "5", "--signal", "SIGINT"]}}

      refute_received {:incus, {:update_state, _, "stop", true}}
      assert {304, ""} = call(context, "POST", "/containers/web/stop")
    end

    test "stop uses the container's StopTimeout, and unfreezes a paused container first", %{
      context: context,
      native: native
    } do
      ScriptedIncus.update(native, &ScriptedIncus.put_status(&1, "oc-aaaa11111111", "Frozen"))
      play_exit(native, "oc-aaaa11111111", 143)

      assert {204, ""} = call(context, "POST", "/containers/web/stop")
      assert_received {:incus, {:update_state, "oc-aaaa11111111", "unfreeze", false}}
      assert_received {:incus, {:exec, "oc-aaaa11111111", [@init, "stop", "--timeout", "42"]}}
    end

    test "a failed init stop is backed by an Incus forced stop", %{
      context: context,
      native: native
    } do
      ScriptedIncus.update(native, fn state ->
        %{
          state
          | exec: fn _, _ ->
              {:ok, %{status: 1, stdout: "", stderr: "container is not running"}}
            end
        }
      end)

      assert {204, ""} = call(context, "POST", "/containers/web/stop?t=1")
      assert_received {:incus, {:update_state, "oc-aaaa11111111", "stop", true}}
    end

    test "kill delivers any signal through the shim", %{context: context} do
      assert {204, ""} = call(context, "POST", "/containers/web/kill?signal=HUP")
      assert_received {:incus, {:exec, "oc-aaaa11111111", [@init, "kill", "SIGHUP"]}}
      refute_received {:incus, {:update_state, _, _, _}}
    end

    test "kill follows dockerd's errors", %{context: context, native: native} do
      assert {400, %{"message" => "Invalid signal: SIGNOPE"}} =
               call(context, "POST", "/containers/web/kill?signal=SIGNOPE")

      assert {409, %{"message" => "container #{@old} is not running"}} ==
               call(context, "POST", "/containers/old/kill")

      ScriptedIncus.update(native, &ScriptedIncus.put_status(&1, "oc-aaaa11111111", "Frozen"))

      assert {409, %{"message" => message}} =
               call(context, "POST", "/containers/web/kill?signal=HUP")

      assert message ==
               "Container #{@web} is paused. Unpause the container before stopping or killing"

      assert {204, ""} = call(context, "POST", "/containers/web/kill")
      assert_received {:incus, {:update_state, "oc-aaaa11111111", "stop", true}}
    end

    test "SIGKILL falls back to a forced stop when the shim cannot be reached", %{
      context: context,
      native: native
    } do
      ScriptedIncus.update(native, &%{&1 | exec: fn _, _ -> {:error, :closed} end})

      assert {204, ""} = call(context, "POST", "/containers/web/kill?signal=9")
      assert_received {:incus, {:update_state, "oc-aaaa11111111", "stop", true}}
    end

    test "restart stops then starts", %{context: context, native: native} do
      play_exit(native, "oc-aaaa11111111", 143)
      play_start(native, "oc-aaaa11111111", record(2, nil, nil, pid: 9))

      assert {204, ""} = call(context, "POST", "/containers/web/restart?t=3")
      assert_received {:incus, {:exec, "oc-aaaa11111111", [@init, "stop", "--timeout", "3"]}}
      assert_received {:incus, {:update_state, "oc-aaaa11111111", "start", false}}
    end
  end

  describe "pause, rename, remove and inspect" do
    test "pause and unpause freeze and unfreeze with dockerd's errors", %{context: context} do
      assert {204, ""} = call(context, "POST", "/containers/web/pause")
      assert_received {:incus, {:update_state, "oc-aaaa11111111", "freeze", false}}

      # dockerd 29.10.0 daemon/pause.go and container.GetRunningTask: 409.
      assert {409, %{"message" => "container #{@web} is already paused"}} ==
               call(context, "POST", "/containers/web/pause")

      assert {204, ""} = call(context, "POST", "/containers/web/unpause")

      # daemon/unpause.go returns a plain error, which dockerd answers as 500.
      assert {500, %{"message" => "Container #{@web} is not paused"}} ==
               call(context, "POST", "/containers/web/unpause")

      assert {409, %{"message" => "container #{@old} is not running"}} ==
               call(context, "POST", "/containers/old/pause")
    end

    test "native errors carry dockerd's exact content type and the API version", %{
      context: context
    } do
      assert {204, ""} = call(context, "POST", "/containers/web/pause")

      # The Docker CLI decodes an error body only for exactly
      # `application/json`; a charset parameter makes it print the raw JSON.
      for {method, path, status} <- [
            {"POST", "/containers/web/pause", 409},
            {"GET", "/containers/web/top", 501}
          ] do
        conn = conn(context, method, path)
        assert conn.status == status
        assert Conn.get_resp_header(conn, "content-type") == ["application/json"]
      end

      conn = conn(context, "POST", "/containers/web/pause")
      assert Conn.get_resp_header(conn, "api-version") == ["1.57"]
    end

    test "rename rewrites the name key after checking both engines", %{
      engine: engine,
      context: context,
      native: native
    } do
      assert {400, %{"message" => "Renaming a container with the same name as its current name"}} =
               call(context, "POST", "/containers/web/rename?name=web")

      assert {409, %{"message" => "Error when allocating new name: Conflict." <> _}} =
               call(context, "POST", "/containers/web/rename?name=old")

      task = Task.async(fn -> call(context, "POST", "/containers/web/rename?name=front") end)
      {head, _} = serve(engine, 404, ~s({"message":"No such container: front"}))
      assert head =~ "GET /v1.57/containers/front/json HTTP/1.1"
      assert {204, ""} = Task.await(task)

      assert_received {:incus,
                       {:patch_config, "oc-aaaa11111111",
                        %{"user.opsmaru.containers.name" => "front"}}}

      assert Enum.find(instances(native), &(&1["name"] == "oc-aaaa11111111"))["name"] ==
               "oc-aaaa11111111"
    end

    test "removing a running container needs force", %{context: context, native: native} do
      assert {409, %{"message" => message}} = call(context, "DELETE", "/containers/web")

      assert message ==
               ~s(cannot remove container "/web": container is running: ) <>
                 "stop the container before removing or force remove"

      refute_received {:incus, {:delete_instance, _}}

      assert {204, ""} = call(context, "DELETE", "/containers/web?force=1")
      assert_received {:incus, {:update_state, "oc-aaaa11111111", "stop", true}}
      assert_received {:incus, {:delete_instance, "oc-aaaa11111111"}}

      assert {204, ""} = call(context, "DELETE", "/containers/old")
      assert instances(native) == []
    end

    test "a delete Incus refuses as running just after the stop is retried", %{
      context: context,
      native: native
    } do
      ScriptedIncus.update(native, &%{&1 | delete_refusals: 2})
      assert {204, ""} = call(context, "DELETE", "/containers/old")
      assert instances(native) |> Enum.map(& &1["name"]) == ["oc-aaaa11111111"]

      deletes = for {:incus, {:delete_instance, "oc-bbbb22222222"}} <- messages(), do: :delete
      assert length(deletes) == 3
    end

    test "a run record read that fails while the instance changes state is retried", %{
      context: context,
      native: native
    } do
      ScriptedIncus.update(native, &%{&1 | read_failures: 2})

      assert {200, %{"State" => %{"ExitCode" => 3}}} =
               call(context, "GET", "/containers/old/json")

      # Every attempt fails: the answer names Incus, not a missing record.
      ScriptedIncus.update(native, &%{&1 | read_failures: 10})

      assert {503, %{"message" => "native engine: Incus is not available"}} =
               call(context, "GET", "/containers/old/json")
    end

    test "inspect reports the exit record, and 137 when none was written", %{
      context: context,
      native: native
    } do
      assert {200, body} = call(context, "GET", "/containers/old/json")
      assert body["Id"] == @old
      assert body["Name"] == "/old"
      assert body["Path"] == "/docker-entrypoint.sh"
      assert body["Image"] == @image_id

      assert %{"Status" => "exited", "ExitCode" => 3, "Running" => false, "Error" => ""} =
               body["State"]

      assert body["Config"]["Labels"] == %{"tier" => "back"}

      ScriptedIncus.update(native, fn state ->
        state
        |> ScriptedIncus.put_status("oc-aaaa11111111", "Stopped")
        |> ScriptedIncus.put_instance(
          "oc-aaaa11111111",
          &Map.put(&1, "state", %{"status" => "Stopped"})
        )
      end)

      assert {200, %{"State" => state}} = call(context, "GET", "/containers/web/json")

      assert %{
               "Status" => "exited",
               "ExitCode" => 137,
               "Error" => "native: exit status not recorded"
             } = state
    end

    test "inspect of a running container reports its pid and address", %{
      context: context,
      native: native
    } do
      network = %{
        "eth0" => %{
          "hwaddr" => "00:16:3e:00:00:01",
          "addresses" => [
            %{"family" => "inet6", "address" => "fe80::1", "netmask" => "64", "scope" => "link"},
            %{
              "family" => "inet",
              "address" => "10.20.0.5",
              "netmask" => "24",
              "scope" => "global"
            }
          ]
        }
      }

      ScriptedIncus.update(native, fn state ->
        ScriptedIncus.put_instance(
          state,
          "oc-aaaa11111111",
          &Map.put(&1, "state", %{"network" => network})
        )
      end)

      assert {200, body} = call(context, "GET", "/containers/web/json")
      assert %{"Status" => "running", "Running" => true, "Pid" => 12} = body["State"]

      assert %{
               "IPAddress" => "10.20.0.5",
               "IPPrefixLen" => 24,
               "MacAddress" => "00:16:3e:00:00:01"
             } =
               body["NetworkSettings"]["Networks"]["bridge"]
    end

    test "a tampered run record gives an error naming the native engine", %{
      context: context,
      native: native
    } do
      ScriptedIncus.update(
        native,
        &ScriptedIncus.put_file(&1, "oc-bbbb22222222", @record, "{not json")
      )

      assert {500, %{"message" => message}} = call(context, "GET", "/containers/old/json")
      assert message == "native engine: the run record of container #{@old} is malformed"

      assert {200, _} = call(context, "GET", "/containers/web/json")
    end
  end

  describe "shim file parsers" do
    test "run records are bounded and strictly parsed" do
      assert %RunRecord{run: 3, exit_code: 3} = RunRecord.parse(record(3, ago(1), 3))

      for bad <- [
            ~s({"version":3,"run":1,"started_at":"2026-01-01T00:00:00Z"}),
            ~s({"version":1,"run":0,"started_at":"2026-01-01T00:00:00Z"}),
            ~s({"version":1,"run":1,"started_at":"yesterday"}),
            ~s({"version":1,"run":1,"started_at":"2026-01-01T00:00:00Z","exit_code":300}),
            ~s({"version":1,"run":1,"started_at":"2026-01-01T00:00:00Z","error":") <>
              String.duplicate("x", 5_000) <> ~s("}),
            "[]",
            ""
          ] do
        assert RunRecord.parse(bad) == :malformed, bad
      end

      assert RunRecord.limit() == 65_536
    end

    test "log records round-trip and malformed records are refused" do
      records = [
        %LogRecord{stream: :stdout, run: 1, time: 1_000, data: "hello\n"},
        %LogRecord{stream: :stderr, run: 1, time: 2_000, data: "warn", partial: true}
      ]

      file = LogRecord.magic() <> Enum.map_join(records, &LogRecord.encode/1)
      assert {:ok, ^records, ""} = LogRecord.decode_file(file)

      # A record still being written is left for the next read.
      truncated = binary_part(file, 0, byte_size(file) - 2)
      assert {:ok, [first], rest} = LogRecord.decode_file(truncated)
      assert first == hd(records)
      assert byte_size(rest) == LogRecord.header_size() + 4 - 2

      assert {:ok, [], "OC"} = LogRecord.decode_file("OC")
      assert {:error, :malformed} = LogRecord.decode_file("XXXX")
      assert {:error, :malformed} = LogRecord.decode_file("NOPE" <> "x")

      header = fn stream, flags, length -> <<stream, flags, 1::32, 0::64, length::32>> end
      assert {:error, :malformed} = LogRecord.decode(header.(3, 0, 1) <> "x")
      assert {:error, :malformed} = LogRecord.decode(header.(1, 2, 1) <> "x")
      assert {:error, :malformed} = LogRecord.decode(header.(1, 0, 0))
      assert {:error, :malformed} = LogRecord.decode(header.(1, 0, 16_385))
    end
  end

  describe "health projection" do
    test "an active configured workload reports starting before its first health record",
         %{context: context, engine: engine, native: native} do
      web = install_health_fixture(native, 3, {:error, :not_found})

      assert {200, %{"Config" => %{"Healthcheck" => @health_config}, "State" => active}} =
               call(context, "GET", "/containers/web/json")

      assert active["Health"] == %{"Status" => "starting", "FailingStreak" => 0, "Log" => []}
      assert_received {:incus, {:read_file, ^web, @health}}

      assert {200,
              [%{"Health" => %{"Status" => "starting", "FailingStreak" => 0}, "Status" => status}]} =
               list_with_nested(context, engine, "/v1.52/containers/json")

      assert status =~ "(health: starting)"

      ScriptedIncus.update(native, &ScriptedIncus.put_status(&1, web, "Stopped"))
      assert {200, %{"State" => stopped}} = call(context, "GET", "/containers/web/json")
      refute Map.has_key?(stopped, "Health")
    end

    test "an exited child without a health sample keeps the initial health object",
         %{context: context, native: native} do
      web = install_health_fixture(native, 3, {:error, :not_found})
      ScriptedIncus.update(native, &ScriptedIncus.put_status(&1, web, "Stopped"))

      finished = record(3, ago(1), 17)

      for {run, expected} <- [
            {finished, %{"Status" => "starting", "FailingStreak" => 0, "Log" => []}},
            {record(3, ago(1), 127, pid: nil, error: "failed exec"), nil},
            {{:error, :not_found}, nil}
          ] do
        data =
          if is_binary(run),
            do: run |> Jason.decode!() |> Map.put("version", 2) |> Jason.encode!(),
            else: run

        ScriptedIncus.update(native, &ScriptedIncus.put_file(&1, web, @record, data))

        assert {200, %{"State" => state}} = call(context, "GET", "/containers/web/json")
        assert state["Health"] == expected
      end
    end

    test "inspect shows only the current run's recorded health and the stored configuration",
         %{context: context, native: native} do
      web = install_health_fixture(native, 3, health(3, "unhealthy", 2, [@probe]))

      assert {200, body} = call(context, "GET", "/containers/web/json")
      assert body["Config"]["Healthcheck"] == @health_config

      assert body["State"]["Health"] == %{
               "Status" => "unhealthy",
               "FailingStreak" => 2,
               "Log" => [
                 %{
                   "Start" => @probe_start,
                   "End" => @probe_end,
                   "ExitCode" => -1,
                   "Output" => "timeout"
                 }
               ]
             }

      assert_received {:incus, {:read_file, ^web, @health}}

      put_health(native, web, health(2, "healthy"))
      assert {200, %{"State" => state}} = call(context, "GET", "/containers/web/json")
      assert %{"Status" => "starting", "Log" => []} = state["Health"]
      assert_received {:incus, {:read_file, ^web, @health}}

      change_runtime(native, web, %{"pid" => 72, "started_at" => ago(1)})

      put_health(native, web, health(3, "healthy"))
      assert {200, %{"State" => state}} = call(context, "GET", "/containers/web/json")
      assert %{"Status" => "starting", "Log" => []} = state["Health"]
      refute_received {:incus, {:read_file, ^web, @health}}
    end

    test "unconfigured and disabled checks never read a legacy container's health file",
         %{context: context, native: native} do
      web = Container.instance_name(@web)
      put_health(native, web, health(1, "healthy"))
      assert {200, %{"State" => state}} = call(context, "GET", "/containers/web/json")
      refute Map.has_key?(state, "Health")
      refute_received {:incus, {:read_file, ^web, @health}}

      install_health_fixture(native, 3, health(3, "healthy"), %{"Test" => ["NONE"]})
      assert {200, body} = call(context, "GET", "/containers/web/json")
      assert body["Config"]["Healthcheck"] == %{"Test" => ["NONE"]}
      refute Map.has_key?(body["State"], "Health")
      refute_received {:incus, {:read_file, ^web, @health}}
    end

    test "inspect bounds health bytes, event count and probe contents",
         %{context: context, native: native} do
      web = install_health_fixture(native, 3, health(3, "starting"))

      for data <- [
            health(3, "unhealthy", 5, List.duplicate(@probe, 6)),
            health(3, "healthy", 0, [%{@probe | "end" => "invalid time"}]),
            String.duplicate(" ", 128 * 1024 + 1)
          ] do
        put_health(native, web, data)
        assert {500, %{"message" => error}} = call(context, "GET", "/containers/web/json")
        assert error =~ "health record of container"
      end

      put_health(native, web, {:error, :unavailable})

      assert {503, %{"message" => "native engine: Incus health records are not available"}} =
               call(context, "GET", "/containers/web/json")
    end

    test "listing uses the request version for health summaries and preserves status wording",
         %{context: context, engine: engine, native: native} do
      web = install_health_fixture(native, 3, health(3, "starting"))

      assert {200, [%{"Id" => @web, "Status" => status} = entry]} =
               list_with_nested(context, engine, "/v1.51/containers/json")

      assert status =~ "(health: starting)"
      refute Map.has_key?(entry, "Health")

      put_health(native, web, health(3, "healthy"))
      assert {200, entries} = list_with_nested(context, engine, "/v1.52/containers/json?all=1")
      healthy = Enum.find(entries, &(&1["Id"] == @web))
      assert healthy["Status"] =~ "(healthy)"
      assert healthy["Health"] == %{"Status" => "healthy", "FailingStreak" => 0}

      inactive = Enum.find(entries, &(&1["Id"] == @old))
      assert inactive["Health"] == %{"Status" => "none", "FailingStreak" => 0}
      refute_received {:incus, {:read_file, "oc-bbbb22222222", @health}}

      ScriptedIncus.update(native, &ScriptedIncus.put_status(&1, web, "Frozen"))

      assert {200, [%{"Status" => paused, "Health" => %{"Status" => "healthy"}}]} =
               list_with_nested(context, engine, "/v1.52/containers/json")

      assert paused =~ "(Paused)"
    end

    test "health filters work for old APIs and fail when a matching candidate is unconfirmed",
         %{context: context, engine: engine, native: native} do
      web = install_health_fixture(native, 3, health(3, "healthy"))

      filter = fn values ->
        URI.encode_query(%{"filters" => Jason.encode!(%{"health" => values})})
      end

      path = "/v1.51/containers/json?"

      assert {200, [%{"Id" => @web} = entry]} =
               list_with_nested(context, engine, path <> filter.(["healthy", "starting"]))

      refute Map.has_key?(entry, "Health")
      assert {200, []} = list_with_nested(context, engine, path <> filter.(["unhealthy"]))
      assert {200, []} = list_with_nested(context, engine, path <> filter.(["none"]))

      assert {200, [%{"Id" => @old}]} =
               list_with_nested(context, engine, path <> "all=1&" <> filter.(["none"]))

      put_health(native, web, health(2, "healthy"))

      assert {503, %{"message" => message}} =
               list_with_nested(context, engine, path <> filter.(["healthy"]))

      assert message =~ "health filter"
    end

    test "listing cannot publish a matching old run from a restarted runtime",
         %{context: context, engine: engine, native: native} do
      web = install_health_fixture(native, 3, health(3, "healthy"))
      path = "/v1.52/containers/json"
      change_runtime(native, web, %{"pid" => 71, "started_at" => "2026-11-30T19:00:00+07:00"})

      assert {200, [%{"Health" => %{"Status" => "healthy"}}]} =
               list_with_nested(context, engine, path)

      assert_received {:incus, {:read_file, ^web, @health}}
      change_runtime(native, web, %{"pid" => 72, "started_at" => ago(1)})

      assert {200, [%{"Status" => status} = entry]} = list_with_nested(context, engine, path)
      assert status =~ "(health: starting)"
      assert entry["Health"] == %{"Status" => "starting", "FailingStreak" => 0}
      refute_received {:incus, {:read_file, ^web, @health}}

      change_runtime(native, web, %{"pid" => 72})
      assert {200, [entry]} = list_with_nested(context, engine, path)
      assert entry["Health"] == %{"Status" => "starting", "FailingStreak" => 0}
      refute_received {:incus, {:read_file, ^web, @health}}

      filter = URI.encode_query(%{"filters" => Jason.encode!(%{"health" => ["healthy"]})})

      assert {503,
              %{
                "message" =>
                  "native engine: the health filter cannot be applied to unconfirmed state"
              }} =
               list_with_nested(context, engine, path <> "?" <> filter)
    end

    test "listing discards health when the runtime restarts during the health read",
         %{context: context, engine: engine, native: native} do
      web = install_health_fixture(native, 3, health(3, "healthy"))

      ScriptedIncus.update(native, fn state ->
        %{
          state
          | after_state: fn current ->
              ScriptedIncus.put_instance(
                current,
                web,
                &Map.put(&1, "state", %{"pid" => 73, "started_at" => ago(1)})
              )
            end
        }
      end)

      assert {200, [entry]} = list_with_nested(context, engine, "/v1.52/containers/json")
      assert_received {:incus, {:read_file, ^web, @health}}
      assert entry["Health"] == %{"Status" => "starting", "FailingStreak" => 0}
    end
  end

  # -- Helpers -------------------------------------------------------------------

  # Plays the shim's start: the instance runs and writes a new run record.
  defp play_start(native, instance, record, status_after \\ "Running") do
    ScriptedIncus.update(native, fn state ->
      on_state = state.on_state

      %{
        state
        | on_state: fn
            ^instance, "start", state ->
              state
              |> ScriptedIncus.put_file(instance, @record, record)
              |> ScriptedIncus.put_status(instance, status_after)

            name, action, state ->
              on_state.(name, action, state)
          end
      }
    end)
  end

  # Plays init stop: the process exits with `code` and the instance stops.
  defp play_exit(native, instance, code) do
    ScriptedIncus.update(native, fn state ->
      %{
        state
        | exec: fn
            ^instance, [@init, "stop" | _] ->
              ScriptedIncus.update(native, fn state ->
                state
                |> ScriptedIncus.put_file(instance, @record, record(1, ago(0), code))
                |> ScriptedIncus.put_status(instance, "Stopped")
              end)

              {:ok, %{status: 0, stdout: "", stderr: ""}}

            _, _ ->
              {:ok, %{status: 0, stdout: "", stderr: ""}}
          end
      }
    end)
  end

  defp with_native(context, native) do
    target = %{context.target | native: native}
    %{context | target: target, capabilities: %{context.capabilities | target: target}}
  end

  defp cleanup_backend(context, identity \\ :host) do
    native = context.target.native
    native = put_in(native.client.context.identity, identity)
    with_native(context, %{native | backend: CreateCleanupBackend})
  end

  defp create(context, query, body, deadline \\ deadline()) do
    Task.async(fn ->
      Lifecycle.create(context, NativeHost, URI.decode_query(query), body, "1.57", deadline)
    end)
  end

  defp call(context, method, path) do
    conn = conn(context, method, path)

    {conn.status, if(conn.resp_body == "", do: "", else: Jason.decode!(conn.resp_body))}
  end

  defp conn(context, method, path) do
    method
    |> Test.conn(path, "")
    |> Conn.put_private(:opsmaru_containers_peer, {context, self()})
    |> Plug.call(Plug.init(host: EngineFixture.AllowHost, stream_timeout: 5_000))
  end

  defp instances(native) do
    {:ok, instances} = ScriptedIncus.list_instances(native.client, deadline())
    instances
  end

  defp serve(engine, status, body) do
    socket = EngineFixture.accept(engine)
    {head, request_body, _} = EngineFixture.read_request(socket)

    :ok =
      :gen_tcp.send(
        socket,
        "HTTP/1.1 #{status} X\r\nContent-Type: application/json\r\n" <>
          "Content-Length: #{byte_size(body)}\r\n\r\n" <> body
      )

    :gen_tcp.close(socket)
    {head, request_body}
  end

  defp health_create_conn(context, path, health),
    do: native_create_conn(context, path, %{"Image" => "nginx", "Healthcheck" => health})

  defp native_create_conn(context, path, body) do
    "POST"
    |> Test.conn(path, Jason.encode!(body))
    |> Conn.put_req_header("content-type", "application/json")
    |> Conn.put_private(:opsmaru_containers_peer, {context, self()})
    |> Plug.call(Plug.init(host: NativeHost))
  end

  defp health_image do
    put_in(image()["Config"]["Healthcheck"], %{
      "Test" => ["CMD-SHELL", "/check"],
      "Interval" => 2_000_000,
      "StartInterval" => 3_000_000
    })
  end

  defp image do
    %{
      "Id" => @image_id,
      "Architecture" => "arm64",
      "Config" => %{
        "Entrypoint" => ["/docker-entrypoint.sh"],
        "Cmd" => ["nginx", "-g", "daemon off;"],
        "Env" => ["PATH=/usr/bin:/bin"],
        "User" => "nginx"
      }
    }
  end

  defp instance(id, name, status) do
    keys =
      Container.keys(%{
        id: id,
        name: name,
        created: DateTime.from_unix!(100),
        image_id: @image_id,
        image_ref: "nginx:1.29",
        labels: %{"tier" => if(name == "web", do: "front", else: "back")},
        config: %{
          "Path" => "/docker-entrypoint.sh",
          "Args" => ["nginx", "-g", "daemon off;"],
          "Config" => %{"StopTimeout" => 42, "Image" => "nginx:1.29"},
          "HostConfig" => %{"NetworkMode" => "bridge"}
        },
        init: "digest",
        autoremove: false
      })

    %{"name" => Container.instance_name(id), "status" => status, "config" => keys}
  end

  defp record(run, finished, code, extra \\ []) do
    Jason.encode!(%{
      "version" => 1,
      "run" => run,
      "pid" => Keyword.get(extra, :pid, 12),
      "started_at" => ago(120),
      "finished_at" => finished,
      "exit_code" => code,
      "signal" => nil,
      "oom_killed" => false,
      "error" => Keyword.get(extra, :error)
    })
  end

  defp install_health_fixture(native, run, data, health_config \\ @health_config) do
    web = Container.instance_name(@web)

    run_record =
      record(run, nil, nil) |> Jason.decode!() |> Map.put("version", 2) |> Jason.encode!()

    key = "user.opsmaru.containers.config"

    ScriptedIncus.update(native, fn state ->
      state
      |> ScriptedIncus.put_instance(web, fn row ->
        config = Jason.decode!(row["config"][key])
        config = put_in(config["Config"]["Healthcheck"], health_config)

        row
        |> put_in(["config", key], Jason.encode!(config))
        |> Map.put("state", %{"pid" => 71, "started_at" => ago(180)})
      end)
      |> ScriptedIncus.put_file(web, @record, run_record)
      |> ScriptedIncus.put_file(web, @health, data)
    end)

    web
  end

  defp change_runtime(native, name, state) do
    ScriptedIncus.update(
      native,
      &ScriptedIncus.put_instance(&1, name, fn row ->
        Map.put(row, "state", state)
      end)
    )
  end

  defp health(run, status, streak \\ 0, log \\ []) do
    Jason.encode!(%{
      "version" => 2,
      "run" => run,
      "status" => status,
      "failing_streak" => streak,
      "log" => log
    })
  end

  defp put_health(native, instance, data),
    do: ScriptedIncus.update(native, &ScriptedIncus.put_file(&1, instance, @health, data))

  defp list_with_nested(context, engine, path) do
    task = Task.async(fn -> call(context, "GET", path) end)
    {head, ""} = serve(engine, 200, "[]")
    assert head =~ "GET #{path} HTTP/1.1"
    Task.await(task)
  end

  defp ago(seconds), do: DateTime.utc_now() |> DateTime.add(-seconds) |> DateTime.to_iso8601()
  defp deadline, do: System.monotonic_time(:millisecond) + 4_000

  defp messages do
    receive do
      message -> [message | messages()]
    after
      0 -> []
    end
  end
end
