defmodule Opsmaru.Containers.Native.RestartPolicyTest do
  use ExUnit.Case, async: true

  alias Elixir.Plug.{Conn, Test}
  alias Opsmaru.Containers.Docker.Plug
  alias Opsmaru.Containers.Native.{Container, RestartPolicy, Target, Translate}
  alias Opsmaru.Containers.TestSupport.{EngineFixture, ScriptedIncus}

  @id String.duplicate("b", 64)
  @instance "oc-bbbbbbbbbbbb"
  @time "2026-12-07T10:00:00Z"
  @run "/.opsmaru/state/run.json"
  @history "/.opsmaru/state/exits.log"

  defmodule LostAutostart do
    defdelegate list_instances(client, deadline), to: ScriptedIncus
    defdelegate read_file(client, instance, path, limit, deadline), to: ScriptedIncus
    defdelegate instance_state(client, instance, deadline), to: ScriptedIncus
    defdelegate get_instance(client, instance, deadline), to: ScriptedIncus
    defdelegate push_file(client, instance, path, content, mode, deadline), to: ScriptedIncus
    defdelegate update_state(client, instance, action, force, deadline), to: ScriptedIncus

    def update_config(client, instance, fun, deadline) do
      observer = Agent.get(client.server, & &1.observer)
      send(observer, {:autostart_update, instance})

      if client.context.private_state == :landed do
        {:ok, :enabled} = ScriptedIncus.update_config(client, instance, fun, deadline)
      end

      {:error, :uncertain}
    end
  end

  setup do
    config =
      Container.keys(%{
        id: @id,
        name: "early-exit",
        created: ~U[2026-12-07 10:00:00Z],
        image_id: "sha256:" <> String.duplicate("a", 64),
        image_ref: "fixture",
        labels: %{},
        config: %{"HostConfig" => %{"RestartPolicy" => policy("always", 0)}},
        init: Target.digests()["aarch64"],
        autoremove: false
      })

    row = %{
      "name" => @instance,
      "status" => "Stopped",
      "config" => Map.merge(config, %{"boot.autostart" => "false", "user.fixture" => "keep"}),
      "devices" => %{}
    }

    native =
      ScriptedIncus.target(
        instances: [row],
        on_state: fn instance, "start", state ->
          state
          |> ScriptedIncus.put_file(instance, @run, run_record(12))
          |> ScriptedIncus.put_status(instance, "Stopped")
        end
      )

    context = with_native(EngineFixture.context(EngineFixture.start()), native)
    %{context: context, native: native}
  end

  test "verified restart policy matrix leaves V2 components intact" do
    for {name, count, autostart} <- [
          {"no", 0, "false"},
          {"always", 0, "false"},
          {"unless-stopped", 0, nil},
          {"on-failure", 2, "false"}
        ] do
      assert {:ok, prepared} =
               Translate.prepare(request(name, count), nil, false, nil, restart: true)

      assert {:ok, translated} = Translate.finish(prepared, %{})

      translated =
        %{
          translated
          | spec: Map.merge(translated.spec, %{"version" => 2, "mounts" => [], "dns" => %{}})
        }

      assert {:ok, projected} = RestartPolicy.apply(translated, prepared.restart, verified_shim())
      assert projected.config["boot.autostart"] == autostart
      assert projected.docker["HostConfig"]["RestartPolicy"] == policy(name, count)
      assert projected.spec["mounts"] == []
      assert projected.spec["dns"] == %{}

      if name == "no" do
        assert projected.spec == translated.spec
      else
        assert projected.spec["restart"] == %{"name" => name, "maximum_retry_count" => count}
      end
    end
  end

  test "unsupported or invalid policy is refused before storage work and the default keeps V1" do
    assert {:error, ["HostConfig.RestartPolicy"]} = Translate.eligibility(request("always", 0))

    for {name, retries} <- [
          {"unknown", 0},
          {"always", 2},
          {"on-failure", -1},
          {"on-failure", 4_294_967_296},
          {"on-failure", 1.5}
        ] do
      assert {:error, 400, "native engine: invalid restart policy: " <> _} =
               Translate.prepare(request(name, retries), nil, false, nil, restart: true)
    end

    autoremove = put_in(request("always", 0)["HostConfig"]["AutoRemove"], true)

    assert {:error, 400, "can't create 'AutoRemove' container with restart policy"} =
             Translate.prepare(autoremove, nil, false, nil, restart: true)

    assert {:ok, prepared} =
             Translate.prepare(request("always", 0), nil, false, nil, restart: true)

    assert {:ok, translated} = Translate.finish(prepared, %{})

    assert {:error, 400, "native engine cannot honour: HostConfig.RestartPolicy"} =
             RestartPolicy.apply(translated, prepared.restart, %{
               sha256: String.duplicate("0", 64)
             })

    assert {:ok, legacy} = Translate.prepare(request("no", 0), nil)
    assert {:ok, before} = Translate.finish(legacy, %{})
    assert {:ok, ^before} = RestartPolicy.apply(before, legacy.restart, verified_shim())
    assert before.spec["version"] == 1
    refute Map.has_key?(before.spec, "restart")
  end

  test "always arms host restore after a child that started and immediately exited", fixture do
    assert fixture_state(fixture)["boot.autostart"] == "false"
    assert {204, ""} = call(fixture.context, "POST", "/start")
    assert_received {:incus, {:patch_config, @instance, %{"boot.autostart" => "true"}}}
    refute_received {:incus, {:patch_config, @instance, _}}
    assert fixture_state(fixture)["boot.autostart"] == "true"
    assert fixture_state(fixture)["user.fixture"] == "keep"
    assert {200, body} = call(fixture.context, "GET", "/json")
    assert Jason.decode!(body)["State"]["ExitCode"] == 12
  end

  test "a V2 exec failure leaves autostart off", %{context: context, native: native} do
    ScriptedIncus.update(native, fn state ->
      %{
        state
        | on_state: fn instance, "start", state ->
            state
            |> ScriptedIncus.put_file(
              instance,
              @run,
              run_record(127, %{"pid" => nil, "error" => "missing command"})
            )
            |> ScriptedIncus.put_status(instance, "Stopped")
          end
      }
    end)

    assert {400, error} = call(context, "POST", "/start")
    assert Jason.decode!(error)["message"] =~ "failed to start container process"
    refute_received {:incus, {:patch_config, @instance, _}}
    assert fixture_state(%{native: native})["boot.autostart"] == "false"
  end

  test "a failed retry cannot hide a child that launched in the current start", fixture do
    start_with_failed_retry(fixture.native, exit_line(2) <> exit_line(3))

    assert {204, ""} = call(fixture.context, "POST", "/start")
    assert fixture_state(fixture)["boot.autostart"] == "true"
    assert_received {:incus, {:patch_config, @instance, %{"boot.autostart" => "true"}}}
  end

  test "retained exits from earlier starts cannot enable autostart", fixture do
    start_with_failed_retry(fixture.native, exit_line(2))

    assert {400, body} = call(fixture.context, "POST", "/start")
    assert Jason.decode!(body)["message"] =~ "missing command"
    assert fixture_state(fixture)["boot.autostart"] == "false"
    refute_received {:incus, {:patch_config, @instance, _}}
  end

  test "a lost autostart write is confirmed by identity and never repeated", fixture do
    context = lost_autostart(fixture, :landed)
    assert {204, ""} = call(context, "POST", "/start")
    assert_received {:autostart_update, @instance}
    assert_received {:incus, {:get_instance, @instance}}
    refute_received {:autostart_update, @instance}
    assert fixture_state(fixture)["boot.autostart"] == "true"
  end

  test "an unconfirmed autostart write reports the existing start and is never repeated",
       fixture do
    context = lost_autostart(fixture, :unconfirmed)
    assert {500, body} = call(context, "POST", "/start")
    assert Jason.decode!(body)["message"] =~ "started but autostart is unconfirmed"
    assert_received {:autostart_update, @instance}
    assert_received {:incus, {:get_instance, @instance}}
    refute_received {:autostart_update, @instance}
    assert fixture_state(fixture)["boot.autostart"] == "false"
  end

  test "inspect reports the last exit and zero PID while the shim backs off", fixture do
    ScriptedIncus.update(fixture.native, fn state ->
      state
      |> ScriptedIncus.put_status(@instance, "Running")
      |> ScriptedIncus.put_file(
        @instance,
        @run,
        run_record(7, %{"restarting" => true, "restart_count" => 2})
      )
    end)

    assert {200, body} = call(fixture.context, "GET", "/json")

    assert %{
             "RestartCount" => 2,
             "State" => %{
               "Restarting" => true,
               "Running" => true,
               "Status" => "restarting",
               "Pid" => 0,
               "ExitCode" => 7
             }
           } = Jason.decode!(body)
  end

  defp request(name, retries),
    do: %{
      "Image" => "fixture",
      "Cmd" => ["/bin/true"],
      "HostConfig" => %{"RestartPolicy" => policy(name, retries)}
    }

  defp policy(name, retries), do: %{"Name" => name, "MaximumRetryCount" => retries}

  defp start_with_failed_retry(native, history) do
    ScriptedIncus.update(native, fn state ->
      state = ScriptedIncus.put_file(state, @instance, @run, run_record(0, %{"run" => 2}))

      %{
        state
        | on_state: fn instance, "start", state ->
            failure = %{
              "run" => 4,
              "pid" => nil,
              "error" => "missing command",
              "restart_count" => 1
            }

            state
            |> ScriptedIncus.put_file(instance, @run, run_record(127, failure))
            |> ScriptedIncus.put_file(instance, @history, history)
            |> ScriptedIncus.put_status(instance, "Stopped")
          end
      }
    end)
  end

  defp exit_line(run) do
    %{
      "version" => 2,
      "run" => run,
      "started_at" => @time,
      "finished_at" => @time,
      "exit_code" => 0,
      "signal" => nil,
      "oom_killed" => false
    }
    |> Jason.encode!()
    |> Kernel.<>("\n")
  end

  defp run_record(code, extra \\ %{}) do
    %{
      "version" => 2,
      "run" => 1,
      "pid" => 42,
      "started_at" => @time,
      "finished_at" => @time,
      "exit_code" => code
    }
    |> Map.merge(extra)
    |> Jason.encode!()
  end

  defp with_native(context, native) do
    target = %{context.target | native: native}
    %{context | target: target, capabilities: %{context.capabilities | target: target}}
  end

  defp lost_autostart(fixture, result) do
    client = fixture.native.client
    client = %{client | context: %{client.context | private_state: result}}
    with_native(fixture.context, %{fixture.native | backend: LostAutostart, client: client})
  end

  defp fixture_state(%{native: native}) do
    {:ok, %{"config" => config}, _} =
      ScriptedIncus.get_instance(
        native.client,
        @instance,
        System.monotonic_time(:millisecond) + 1_000
      )

    config
  end

  defp call(context, method, path) do
    response =
      method
      |> Test.conn("/containers/#{@id}#{path}", "")
      |> Conn.put_private(:opsmaru_containers_peer, {context, self()})
      |> Plug.call(Plug.init(host: EngineFixture.AllowHost))

    {response.status, response.resp_body}
  end

  defp verified_shim, do: %{sha256: Target.digests()["aarch64"]}
end
