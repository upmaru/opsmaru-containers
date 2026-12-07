defmodule Opsmaru.Containers.Native.VolumeMountsTest do
  # The qualified route fixtures temporarily compile Target against a
  # fixture README and restore its original module after each test.
  use ExUnit.Case, async: false

  alias Elixir.Plug.{Conn, Test}
  alias Opsmaru.Containers.Docker.Plug
  alias Opsmaru.Containers.Native

  alias Opsmaru.Containers.Native.{
    Container,
    HealthRequest,
    Images,
    Lifecycle,
    MountRequest,
    Ports,
    Target,
    Translate,
    Volume,
    VolumeMounts
  }

  alias Opsmaru.Containers.TestSupport.{EngineFixture, ScriptedIncus}

  @id "sha256:" <> String.duplicate("a", 64)
  @api "1.57"
  @pool "pool"

  defmodule SelectNative do
    @behaviour Opsmaru.Containers.Host

    @impl true
    defdelegate context(request), to: EngineFixture.AllowHost

    @impl true
    defdelegate authorize(context, request), to: EngineFixture.AllowHost

    @impl true
    def select_engine(_, _), do: :native

    @impl true
    def ports_changed(context, id, ports) do
      observer = Agent.get(context.target.native.client.context.private_state, & &1.observer)
      send(observer, {:ports_changed, id, ports})
      :ok
    end
  end

  defmodule Backend do
    defdelegate list_instances(client, deadline), to: ScriptedIncus
    defdelegate list_images(client, deadline), to: ScriptedIncus
    defdelegate get_instance(client, instance, deadline), to: ScriptedIncus
    defdelegate instance_state(client, instance, deadline), to: ScriptedIncus
    defdelegate read_file(client, instance, path, limit, deadline), to: ScriptedIncus

    def subscribe(client, _) do
      report(client, :subscribe)
      {:error, :unavailable}
    end

    def list_volumes(client, _, _), do: {:ok, Agent.get(agent(client), &Map.values(&1.volumes))}

    def get_volume(client, pool, key, _) do
      report(client, {:volume_read, pool, key})

      Agent.get(agent(client), &Map.fetch(&1.volumes, key))
      |> case do
        {:ok, volume} -> {:ok, volume}
        :error -> {:error, :not_found}
      end
    end

    def volume_backed?(client, _, key, _),
      do: Agent.get(agent(client), &Map.has_key?(&1.volumes, key))

    def create_volume(client, pool, volume, _) do
      report(client, {:volume_create, pool, volume})

      Agent.get_and_update(agent(client), fn state ->
        if state.fail == volume.name,
          do: {{:error, :uncertain}, state},
          else: {:ok, put_in(state.volumes[volume.incus_name], volume)}
      end)
    end

    def delete_volume(client, pool, volume, _) do
      report(client, {:volume_delete, pool, volume})

      Agent.get_and_update(agent(client), fn state ->
        result = delete_result(Map.get(state.volumes, volume.incus_name), volume)

        case {result, state.delete_volume} do
          {:ok, :uncertain} -> {{:error, :uncertain}, state}
          {:ok, _} -> {:ok, update_in(state.volumes, &Map.delete(&1, volume.incus_name))}
          {error, _} -> {error, state}
        end
      end)
    end

    def change_volume_cleanup(client, pool, volume, owner, _) do
      report(client, {:volume_mark, pool, volume.name, owner})
      project = client.connection.project

      Agent.get_and_update(agent(client), fn state ->
        current = Map.get(state.volumes, volume.incus_name)

        cond do
          state.fail_mark == {volume.name, owner != nil} ->
            {{:error, :rejected}, state}

          Volume.cleanup_change?(volume, current, owner, project) ->
            {:ok, put_in(state.volumes[volume.incus_name].cleanup_owner, owner)}

          true ->
            {{:error, :invalid_volume_identity}, state}
        end
      end)
    end

    def create_instance(client, body, deadline) do
      report(client, {:instance_create, body["name"]})

      case Agent.get(agent(client), & &1.create_instance) do
        :record_then_lose ->
          :ok = ScriptedIncus.create_instance(client, body, deadline)
          attach_volumes(client, body)
          {:error, :uncertain}

        reason ->
          {:error, reason}
      end
    end

    def delete_instance(client, instance, deadline) do
      report(client, {:instance_delete, instance})

      case Agent.get(agent(client), & &1.delete_instance) do
        :uncertain ->
          {:error, :uncertain}

        :ok ->
          :ok = ScriptedIncus.delete_instance(client, instance, deadline)
          ref = instance_ref(client, instance)
          update_references(client, fn _, refs -> List.delete(refs, ref) end)
      end
    end

    defp attach_volumes(client, body) do
      sources = Enum.map(body["devices"], fn {_, device} -> device["source"] end)
      ref = instance_ref(client, body["name"])

      update_references(client, fn key, refs ->
        if key in sources, do: [ref | refs], else: refs
      end)
    end

    defp instance_ref(client, instance),
      do: "/1.0/instances/" <> instance <> "?project=" <> client.connection.project

    defp update_references(client, change) do
      Agent.update(agent(client), fn state ->
        volumes =
          Map.new(state.volumes, fn {key, volume} ->
            {key, %{volume | used_by: change.(key, volume.used_by)}}
          end)

        %{state | volumes: volumes}
      end)
    end

    defp delete_result(nil, _), do: {:error, :not_found}
    defp delete_result(%Volume{used_by: [_ | _]}, _), do: {:error, :in_use}

    defp delete_result(actual, wanted),
      do:
        if(Volume.same_identity?(actual, wanted),
          do: :ok,
          else: {:error, :invalid_volume_identity}
        )

    defp agent(client), do: client.context.private_state

    defp report(client, event) do
      observer = Agent.get(agent(client), & &1.observer)
      send(observer, event)
    end
  end

  setup tags do
    if Map.has_key?(tags, :qualified_mount),
      do: configure_mount_qualification!(tags.tmp_dir, tags.qualified_mount)

    engine = EngineFixture.start()
    context = EngineFixture.context(engine)

    target =
      ScriptedIncus.target(
        images: [
          %{"fingerprint" => "fixture", "properties" => Images.handoff_properties(@id)}
        ]
      )

    {:ok, shared} = Volume.prepare("shared_data", %{"owned" => "keep"})
    shared = %{shared | layout: nil}
    observer = self()

    agent =
      start_supervised!(
        {Agent,
         fn ->
           %{
             observer: observer,
             fail: nil,
             fail_mark: nil,
             create_instance: :rejected,
             delete_instance: :ok,
             delete_volume: :ok,
             volumes: %{shared.incus_name => shared}
           }
         end}
      )

    client = %{target.client | context: %{target.client.context | private_state: agent}}
    native = %{target | client: client, storage_pool: @pool, backend: Backend}
    target = %{context.target | native: native}
    context = %{context | target: target, capabilities: %{context.capabilities | target: target}}

    %{engine: engine, context: context, native: native, agent: agent, shared: shared}
  end

  @tag qualified_mount: false, tmp_dir: true
  test "an unqualified shim retains V1 and refuses new mounts on the normal Docker route",
       fixture do
    refute Target.mounts_supported?(fixture.native)
    refute Target.mounts_supported?(fixture.native.init["aarch64"])

    input = create_body(%{"Tmpfs" => %{"/tmp" => "size=64m"}})

    response =
      "POST"
      |> Test.conn("/containers/create", Jason.encode!(input))
      |> Conn.put_private(:opsmaru_containers_peer, {fixture.context, self()})
      |> Plug.call(Plug.init(host: SelectNative))

    assert response.status == 400
    assert Jason.decode!(response.resp_body)["message"] =~ "HostConfig.Tmpfs"
    assert {:error, :timeout} = :gen_tcp.accept(fixture.engine.listener, 20)
    refute_received {:volume_create, _, _}

    assert {:ok, prepared} = Translate.prepare(create_body(%{}), nil)
    assert {:ok, legacy} = Translate.finish(prepared, image(%{"/image-data" => %{}}))
    assert legacy.mount_plan == nil
    assert legacy.spec["version"] == 1
    refute Map.has_key?(legacy.spec, "mounts")
    assert legacy.docker["Config"]["Volumes"] == %{"/image-data" => %{}}
  end

  test "mount planning refuses reserved targets, overlapping paths, and unsupported options" do
    for bad <- [
          %{"Type" => "volume", "Source" => "data", "Target" => "/dev/shm"},
          %{"Type" => "volume", "Source" => "data", "Target" => "/etc/hosts"},
          %{"Type" => "volume", "Source" => "data", "Target" => "/else/../proc/mount"},
          %{
            "Type" => "volume",
            "Source" => "data",
            "Target" => "/app",
            "VolumeOptions" => %{"Subpath" => "child"}
          },
          %{
            "Type" => "volume",
            "Source" => "data",
            "Target" => "/app",
            "VolumeOptions" => %{"DriverConfig" => %{"Name" => "other"}}
          },
          %{"Type" => "tmpfs", "Target" => "/cache", "ReadOnly" => true}
        ] do
      assert {:error, 400, _} =
               Translate.prepare(create_body(%{"Mounts" => [bad]}), nil, false, nil, mounts: true)
    end

    input = create_body(%{"Binds" => ["/host:/base:ro", "data:/base/subdir"]})
    assert {:ok, prepared} = Translate.prepare(input, &{:ok, &1}, false, nil, mounts: true)

    assert {:error, 400, "native engine cannot honour: overlapping mount target /base/subdir"} =
             Translate.finish(prepared, image(%{}))

    assert {:error, 400, _} = MountRequest.prepare(%{}, %{"Tmpfs" => %{"/tmp" => "noexec"}})
  end

  test "mount and attach admission opt in independently" do
    input = create_body(%{"Binds" => ["shared_data:/shared"]}) |> Map.put("Tty", true)

    assert {:error, 400, "native engine cannot honour: Tty"} =
             Translate.prepare(input, nil, false, nil, mounts: true)

    assert {:error, 400, _} =
             Translate.prepare(input, nil, false, nil, attach: true)

    assert {:ok, prepared} =
             Translate.prepare(input, nil, false, nil, mounts: true, attach: true)

    assert prepared.top["Tty"]
    assert prepared.mount_plan

    assert {:error, 400, "native engine cannot honour: Tty"} =
             Translate.finish(prepared, image(%{}), Target.default_log(), "unqualified")
  end

  test "stages a V2 mount alongside a health check and a published port", fixture do
    bindings = %{"80/tcp" => [%{"HostIp" => "127.0.0.1", "HostPort" => "8280"}]}

    input =
      create_body(%{"Binds" => ["shared_data:/shared"], "PortBindings" => bindings})
      |> Map.put("Healthcheck", %{"Test" => ["CMD", "/check"], "StartInterval" => 1})

    source = put_in(image(%{})["Config"]["Healthcheck"], %{"StartInterval" => 3_000_000})
    health_shim = fixture.native.init["aarch64"]

    assert {:ok, prepared} = Translate.prepare(input, nil, true, "1.43", mounts: true)
    assert {:ok, translated} = Translate.finish(prepared, source)
    assert {:ok, healthy} = HealthRequest.apply(translated, prepared.health, source, health_shim)

    task = stage(fixture, healthy, fn realized, _ -> realized end)
    assert serve(fixture.engine, 404) =~ "GET /v1.57/volumes/shared_data "
    realized = Task.await(task)

    assert %{
             "version" => 2,
             "healthcheck" => %{"test" => ["CMD", "/check"], "start_interval" => 3_000_000},
             "mounts" => [%{"target" => "/shared"}]
           } = realized.spec

    assert %{"type" => "disk", "source" => incus_name} = realized.devices["volume0"]
    assert incus_name == fixture.shared.incus_name

    assert %{"type" => "proxy", "listen" => "tcp:127.0.0.1:8280"} =
             realized.devices["port-tcp-80-0"]

    assert realized.docker["HostConfig"]["PortBindings"] == bindings
    assert realized.docker["Config"]["Healthcheck"]["StartInterval"] == 3_000_000
    refute_received {:volume_create, _, _}
  end

  test "isolated V2 planning retains read-only binds and stages exact owned Docker volumes",
       fixture do
    input =
      create_body(%{
        "Binds" => ["/host:/bind:ro", "fresh_data:/fresh:nocopy", "/anon"],
        "Mounts" => [
          %{
            "Type" => "volume",
            "Source" => "shared_data",
            "Target" => "/shared",
            "ReadOnly" => true
          }
        ],
        "Tmpfs" => %{"/cache" => "size=128k,mode=0700"},
        "ShmSize" => 8_388_608
      })

    planned =
      translate(input, %{"/image" => %{}, "/image/covered" => %{}, "/bind/covered" => %{}})

    task = stage(fixture, planned, fn realized, _ -> realized end)
    Enum.each(1..4, fn _ -> serve(fixture.engine, 404) end)
    realized = Task.await(task)

    assert realized.spec["version"] == 2

    assert realized.devices["bind0"] == %{
             "type" => "disk",
             "source" => "/mapped/host",
             "path" => "/bind",
             "readonly" => "true"
           }

    assert realized.docker["HostConfig"]["Binds"] ==
             ["/mapped/host:/bind:ro", "fresh_data:/fresh:nocopy", "/anon"]

    [fresh, anonymous, shared, tmpfs, shm, image] = realized.spec["mounts"]

    assert fresh == %{
             "type" => "volume",
             "source" => "/.opsmaru/mnt/0",
             "target" => "/fresh",
             "layout" => "split",
             "no_copy" => true,
             "read_only" => false
           }

    assert shared["source"] == "/.opsmaru/mnt/2"
    assert shared["target"] == "/shared"
    assert shared["read_only"]
    assert shared["copy_owner"] == copy_owner("/shared")
    refute Map.has_key?(shared, "layout")
    assert anonymous["layout"] == "split"
    assert image["layout"] == "split"
    assert anonymous["copy_owner"] == copy_owner("/anon")
    assert tmpfs == %{"type" => "tmpfs", "target" => "/cache", "size" => 131_072, "mode" => 0o700}

    assert shm == %{
             "type" => "tmpfs",
             "target" => "/dev/shm",
             "size" => 8_388_608,
             "mode" => 0o1777
           }

    assert image["copy_owner"] == copy_owner("/image")

    assert realized.devices["volume2"] == %{
             "type" => "disk",
             "pool" => @pool,
             "source" => fixture.shared.incus_name,
             "path" => "/.opsmaru/mnt/2",
             "readonly" => "false"
           }

    assert [bind, _, _, shared_mount, _] = realized.docker["Mounts"]
    assert bind["RW"] == false

    assert %{
             "Type" => "volume",
             "Name" => "shared_data",
             "Destination" => "/shared",
             "RW" => false
           } = shared_mount

    assert length(realized.docker["NativeAnonymousVolumes"]["volumes"]) == 2

    assert {:ok, volume} = stored(fixture, "shared_data")
    assert volume.labels == %{"owned" => "keep"}

    assert count_volumes(fixture) == 4
    assert {:ok, _} = stored(fixture, "fresh_data")
    assert {:ok, _} = stored(fixture, "shared_data")
  end

  test "preflight detects an opposite-engine volume before allocating any staged volume",
       fixture do
    planned = translate(create_body(%{"Binds" => ["aa_new:/one", "zz_other:/two"]}), %{})
    task = stage(fixture, planned, fn _, _ -> flunk("should not create an instance") end)
    assert serve(fixture.engine, 404) =~ "/volumes/aa_new "
    assert serve(fixture.engine, 200, %{"Name" => "zz_other"}) =~ "/volumes/zz_other "
    assert {:error, 400, "volume zz_other belongs to the nested engine"} = Task.await(task)
    refute_received {:volume_create, _, _}
    assert count_volumes(fixture) == 1
  end

  test "failed volume staging removes only the exact fresh volume and keeps reusable named storage",
       fixture do
    Agent.update(fixture.agent, &%{&1 | fail: "zz_unknown"})
    binds = ["aa_new:/one", "shared_data:/two", "zz_unknown:/three"]
    planned = translate(create_body(%{"Binds" => binds}), %{})
    task = stage(fixture, planned, fn _, _ -> flunk("should not create an instance") end)
    Enum.each(1..3, fn _ -> serve(fixture.engine, 404) end)

    assert {:error, 503, "native engine: volume creation is unconfirmed"} = Task.await(task)
    assert_received {:volume_create, @pool, %Volume{name: "aa_new"} = fresh}
    assert_received {:volume_create, @pool, %Volume{name: "zz_unknown"}}
    assert_received {:volume_delete, @pool, ^fresh}
    refute_received {:volume_delete, _, _}
    assert {:ok, _} = stored(fixture, "shared_data")
    assert count_volumes(fixture) == 1
  end

  @tag qualified_mount: true, tmp_dir: true
  test "native create rejection rolls back fresh storage and keeps the reusable volume",
       fixture do
    assert {:error, 500, "native engine: Incus refused the instance"} = create_rejected(fixture)
    assert_received {:instance_create, _}
    refute_received {:instance_create, _}
    refute_received {:instance_delete, _}
    assert_received {:volume_delete, @pool, %Volume{name: "aa_new"}}
    refute_received {:volume_delete, _, _}
    assert :error = stored(fixture, "aa_new")
    assert {:ok, _} = stored(fixture, "shared_data")
  end

  @tag qualified_mount: true, tmp_dir: true
  test "an uncertain create rolls back only after its exact instance is removed", fixture do
    Agent.update(fixture.agent, &%{&1 | create_instance: :record_then_lose})

    assert {:error, 500, message} = create_rejected(fixture)
    assert message =~ "create outcome is unknown"
    refute message =~ "cleanup could not be confirmed"
    assert_received {:instance_create, instance}
    assert_received {:instance_delete, ^instance}
    refute_received {:instance_create, _}
    refute_received {:instance_delete, _}
    assert_received {:volume_delete, @pool, %Volume{name: "aa_new"}}
    refute_received {:volume_delete, _, _}

    assert {:error, :not_found} =
             Backend.get_instance(fixture.native.client, instance, deadline())

    assert :error = stored(fixture, "aa_new")
    assert {:ok, _} = stored(fixture, "shared_data")
  end

  @tag qualified_mount: true, tmp_dir: true
  test "an uncertain create and uncertain removal preserve the instance and volumes", fixture do
    Agent.update(fixture.agent, fn state ->
      %{state | create_instance: :record_then_lose, delete_instance: :uncertain}
    end)

    assert {:error, 500, message} = create_rejected(fixture)
    assert message =~ "cleanup could not be confirmed"
    assert_received {:instance_create, instance}
    assert_received {:instance_delete, ^instance}
    refute_received {:instance_create, _}
    refute_received {:instance_delete, _}
    refute_received {:volume_delete, _, _}
    assert {:ok, %Volume{used_by: [_]}} = stored(fixture, "aa_new")
    assert {:ok, %Volume{used_by: [_]}} = stored(fixture, "shared_data")
  end

  @tag qualified_mount: true, tmp_dir: true
  test "a mounted create waits for its configured event source before staging", fixture do
    target = %{fixture.context.target | native: %{fixture.native | events?: true}}

    context = %{
      fixture.context
      | target: target,
        capabilities: %{fixture.context.capabilities | target: target}
    }

    body = create_body(%{"Binds" => ["aa_new:/one"]})

    task =
      Task.async(fn ->
        Lifecycle.create(context, SelectNative, %{}, Jason.encode!(body), @api, deadline())
      end)

    assert serve(fixture.engine, 200, Map.put(image(%{}), "Architecture", "arm64")) =~
             "GET /v1.57/images/image/json "

    assert {:error, 503, "native engine: Incus events are not available"} = Task.await(task)
    assert_received :subscribe
    refute_received {:volume_create, _, _}
    refute_received {:instance_create, _}
    assert :error = stored(fixture, "aa_new")
  end

  test "container removal leaves a recoverable exact intent after an uncertain volume delete",
       fixture do
    {id, [exclusive, shared]} = removed_fixture(fixture, [:exclusive, :shared])
    Agent.update(fixture.agent, &%{&1 | delete_volume: :uncertain})

    response = docker_remove(fixture, id, "true")
    assert response.status == 503
    assert Jason.decode!(response.resp_body)["message"] =~ "cleanup could not be confirmed"
    assert_received {:volume_mark, @pool, name, ^id}
    assert name == exclusive.name
    refute_received {:volume_mark, _, _, _}
    assert_received {:ports_changed, ^id, []}
    assert_received {:volume_delete, @pool, %Volume{name: ^name, cleanup_owner: ^id}}
    refute_received {:volume_delete, _, _}
    assert {:ok, %Volume{cleanup_owner: ^id, used_by: []}} = stored(fixture, exclusive.name)
    assert {:ok, %Volume{cleanup_owner: nil, used_by: [_]}} = stored(fixture, shared.name)

    Agent.update(fixture.agent, &%{&1 | delete_volume: :ok})
    assert {:ok, []} = Native.reap(fixture.context.target, timeout: 2_000)
    assert_received {:volume_delete, @pool, %Volume{name: ^name, cleanup_owner: ^id}}
    refute_received {:volume_delete, _, _}
    assert :error = stored(fixture, exclusive.name)
    assert {:ok, _} = stored(fixture, shared.name)
    assert {:ok, _} = stored(fixture, "shared_data")
  end

  test "partial cleanup stays linked to its live owner and a later retain cancels only that intent",
       fixture do
    {id, [first, second]} = removed_fixture(fixture, [:exclusive, :exclusive])
    Agent.update(fixture.agent, &%{&1 | fail_mark: {second.name, true}})
    assert docker_remove(fixture, id, "true").status == 503
    assert {:ok, %Volume{cleanup_owner: ^id}} = stored(fixture, first.name)
    assert {:ok, %Volume{cleanup_owner: nil}} = stored(fixture, second.name)
    refute_received {:instance_delete, _}
    assert {:ok, []} = Native.reap(fixture.context.target, timeout: 2_000)
    refute_received {:volume_delete, _, _}

    Agent.update(fixture.agent, &%{&1 | fail_mark: {first.name, false}})
    assert docker_remove(fixture, id, "false").status == 503
    refute_received {:instance_delete, _}
    assert {:ok, %Volume{cleanup_owner: ^id}} = stored(fixture, first.name)

    Agent.update(fixture.agent, &%{&1 | fail_mark: nil})
    assert docker_remove(fixture, id, "false").status == 204
    assert {:ok, []} = Native.reap(fixture.context.target, timeout: 2_000)
    refute_received {:volume_delete, _, _}
    assert {:ok, %Volume{cleanup_owner: nil, used_by: []}} = stored(fixture, first.name)
    assert {:ok, %Volume{cleanup_owner: nil, used_by: []}} = stored(fixture, second.name)
  end

  defp image(volumes), do: %{"Id" => @id, "Config" => %{"Volumes" => volumes}}

  defp create_body(host), do: %{"Image" => "image", "Cmd" => ["/bin/true"], "HostConfig" => host}

  defp create_rejected(fixture) do
    body = create_body(%{"Binds" => ["aa_new:/one", "shared_data:/two"]})

    task =
      Task.async(fn ->
        Lifecycle.create(
          fixture.context,
          SelectNative,
          %{},
          Jason.encode!(body),
          @api,
          deadline()
        )
      end)

    assert serve(fixture.engine, 200, Map.put(image(%{}), "Architecture", "arm64")) =~
             "GET /v1.57/images/image/json "

    Enum.each(~w(aa_new shared_data), fn name ->
      assert serve(fixture.engine, 404) =~ "GET /v1.57/volumes/#{name} "
    end)

    Task.await(task)
  end

  defp removed_fixture(fixture, references) do
    id = String.duplicate("b", 64)
    instance = Container.instance_name(id)
    project = fixture.native.client.connection.project
    owner = Volume.owner_ref(id, project)

    volumes =
      Enum.map(references, fn type ->
        {:ok, volume} = Volume.prepare(nil, %{})

        refs =
          if type == :shared,
            do: [owner, "/1.0/instances/other?project=#{project}"],
            else: [owner]

        %{volume | used_by: refs}
      end)

    Agent.update(fixture.agent, fn state ->
      Enum.reduce(volumes, state, &put_in(&2.volumes[&1.incus_name], &1))
    end)

    records = Enum.map(volumes, &%{"name" => &1.name, "created" => &1.created})
    docker = %{"NativeAnonymousVolumes" => %{"pool" => @pool, "volumes" => records}}

    config =
      Container.keys(%{
        id: id,
        name: "fixture",
        created: DateTime.utc_now(),
        image_id: @id,
        image_ref: "fixture",
        labels: %{},
        config: docker,
        init: Target.digests()["aarch64"],
        autoremove: false
      })

    listener = %{
      "address" => "127.0.0.1",
      "container_port" => 80,
      "protocol" => "tcp",
      "first" => 8280,
      "last" => 8280,
      "assigned" => 8280
    }

    row = %{
      "name" => instance,
      "status" => "Stopped",
      "config" => Map.merge(config, Ports.config([listener])),
      "devices" => Ports.devices([listener])
    }

    ScriptedIncus.update(fixture.native, &%{&1 | instances: [row]})
    {id, volumes}
  end

  defp docker_remove(fixture, id, volumes) do
    "DELETE"
    |> Test.conn("/containers/#{id}?v=#{volumes}")
    |> Conn.put_private(:opsmaru_containers_peer, {fixture.context, self()})
    |> Plug.call(Plug.init(host: SelectNative))
  end

  defp configure_mount_qualification!(tmp_dir, qualified?) do
    file = Path.expand("../../lib/opsmaru/containers/native/target.ex", __DIR__)
    readme = Path.expand("../../priv/native_init/README.md", __DIR__)
    fixture_readme = Path.join(tmp_dir, "README.md")

    metadata = String.replace(File.read!(readme), ~r/^Native mounts V2: .*\n/m, "")
    marker = if qualified?, do: "\nNative mounts V2: `#{Target.digests()["aarch64"]}`\n", else: ""
    File.write!(fixture_readme, metadata <> marker)

    {Target, original, original_file} = :code.get_object_code(Target)

    on_exit(fn ->
      :code.purge(Target)
      {:module, Target} = :code.load_binary(Target, original_file, original)
      :code.soft_purge(Target)
    end)

    source =
      Regex.replace(~r/^  @readme .+$/m, File.read!(file), "  @readme #{inspect(fixture_readme)}")

    %{ignore_module_conflict: previous} = Code.compiler_options()
    Code.compiler_options(ignore_module_conflict: true)

    try do
      [{Target, _}] = Code.compile_string(source, file)
    after
      Code.compiler_options(ignore_module_conflict: previous)
    end
  end

  defp translate(input, image_volumes) do
    assert {:ok, prepared} =
             Translate.prepare(input, &{:ok, "/mapped" <> &1}, false, nil, mounts: true)

    assert {:ok, translated} = Translate.finish(prepared, image(image_volumes))
    translated
  end

  defp stage(fixture, planned, callback),
    do:
      Task.async(fn ->
        VolumeMounts.with_mounts(fixture.context, planned, @id, @api, deadline(), callback)
      end)

  defp serve(engine, status, body \\ %{}) do
    socket = EngineFixture.accept(engine)
    {head, "", _} = EngineFixture.read_request(socket)
    bytes = Jason.encode!(body)

    :ok =
      :gen_tcp.send(
        socket,
        "HTTP/1.1 #{status} Fixture\r\nContent-Type: application/json\r\n" <>
          "Content-Length: #{byte_size(bytes)}\r\n\r\n" <> bytes
      )

    :ok = :gen_tcp.close(socket)
    head
  end

  defp deadline, do: System.monotonic_time(:millisecond) + 2_000

  defp stored(fixture, name),
    do: Agent.get(fixture.agent, &Map.fetch(&1.volumes, Volume.key(name)))

  defp count_volumes(fixture), do: Agent.get(fixture.agent, &map_size(&1.volumes))

  defp copy_owner(target),
    do: "sha256:" <> Base.encode16(:crypto.hash(:sha256, [@id, <<0>>, target]), case: :lower)
end
