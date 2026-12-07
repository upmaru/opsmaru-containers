defmodule Opsmaru.Containers.Native.VolumeMountsTest do
  use ExUnit.Case, async: true

  alias Elixir.Plug.{Conn, Test}
  alias Opsmaru.Containers.Docker.Plug

  alias Opsmaru.Containers.Native.{
    Container,
    HealthRequest,
    Lifecycle,
    MountRequest,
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
  end

  defmodule Backend do
    defdelegate list_instances(client, deadline), to: ScriptedIncus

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

        if result == :ok,
          do: {:ok, update_in(state.volumes, &Map.delete(&1, volume.incus_name))},
          else: {result, state}
      end)
    end

    def delete_instance(client, instance, _) do
      report(client, {:instance_delete, instance})
      :ok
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

  setup do
    engine = EngineFixture.start()
    context = EngineFixture.context(engine)
    target = ScriptedIncus.target([])
    {:ok, shared} = Volume.prepare("shared_data", %{"owned" => "keep"})
    observer = self()

    agent =
      start_supervised!(
        {Agent,
         fn -> %{observer: observer, fail: nil, volumes: %{shared.incus_name => shared}} end}
      )

    client = %{target.client | context: %{target.client.context | private_state: agent}}
    native = %{target | client: client, storage_pool: @pool, backend: Backend}
    target = %{context.target | native: native}
    context = %{context | target: target, capabilities: %{context.capabilities | target: target}}

    %{engine: engine, context: context, native: native, agent: agent, shared: shared}
  end

  test "unqualified production retains V1 and refuses new mounts on the normal Docker route",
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
               Translate.prepare(create_body(%{"Mounts" => [bad]}), nil, false, nil, true)
    end

    input = create_body(%{"Binds" => ["/host:/base:ro", "data:/base/subdir"]})
    assert {:ok, prepared} = Translate.prepare(input, &{:ok, &1}, false, nil, true)

    assert {:error, 400, "native engine cannot honour: overlapping mount target /base/subdir"} =
             Translate.finish(prepared, image(%{}))

    assert {:error, 400, _} = MountRequest.prepare(%{}, %{"Tmpfs" => %{"/tmp" => "noexec"}})
  end

  test "stages a V2 mount alongside a health check and a published port", fixture do
    bindings = %{"80/tcp" => [%{"HostIp" => "127.0.0.1", "HostPort" => "8280"}]}

    input =
      create_body(%{"Binds" => ["shared_data:/shared"], "PortBindings" => bindings})
      |> Map.put("Healthcheck", %{"Test" => ["CMD", "/check"], "StartInterval" => 1})

    source = put_in(image(%{})["Config"]["Healthcheck"], %{"StartInterval" => 3_000_000})
    health_shim = fixture.native.init["aarch64"]

    assert {:ok, prepared} = Translate.prepare(input, nil, true, "1.43", true)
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
             "no_copy" => true,
             "read_only" => false
           }

    assert shared["source"] == "/.opsmaru/mnt/2"
    assert shared["target"] == "/shared"
    assert shared["read_only"]
    assert shared["copy_owner"] == copy_owner("/shared")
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

    container = %Container{
      id: String.duplicate("b", 64),
      name: "web",
      instance: "web",
      config: realized.docker
    }

    assert :ok = Lifecycle.delete(fixture.native, container, deadline())
    assert count_volumes(fixture) == 4
    assert :ok = Lifecycle.delete(fixture.native, %{container | autoremove: true}, deadline())
    assert count_volumes(fixture) == 2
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

  test "the staged rollback closure cannot remove a reusable named volume", fixture do
    binds = ["aa_new:/one", "shared_data:/two"]

    task =
      stage(fixture, translate(create_body(%{"Binds" => binds}), %{}), fn _, rollback ->
        rollback.()
      end)

    Enum.each(1..2, fn _ -> serve(fixture.engine, 404) end)
    assert :ok = Task.await(task)
    assert_received {:volume_delete, @pool, %Volume{name: "aa_new"}}
    refute_received {:volume_delete, _, _}
    assert {:ok, _} = stored(fixture, "shared_data")
  end

  test "an unconfirmed instance create retains staged volumes", fixture do
    binds = ["aa_new:/one", "shared_data:/two"]
    failure = {:error, 500, "native engine: the instance create outcome is unknown"}

    task =
      stage(fixture, translate(create_body(%{"Binds" => binds}), %{}), fn _, _ ->
        failure
      end)

    Enum.each(1..2, fn _ -> serve(fixture.engine, 404) end)
    assert ^failure = Task.await(task)
    assert_received {:volume_create, @pool, %Volume{name: "aa_new"}}
    refute_received {:volume_delete, _, _}
    assert {:ok, _} = stored(fixture, "aa_new")
    assert {:ok, _} = stored(fixture, "shared_data")
  end

  defp image(volumes), do: %{"Id" => @id, "Config" => %{"Volumes" => volumes}}

  defp create_body(host), do: %{"Image" => "image", "Cmd" => ["/bin/true"], "HostConfig" => host}

  defp translate(input, image_volumes) do
    assert {:ok, prepared} = Translate.prepare(input, &{:ok, "/mapped" <> &1}, false, nil, true)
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
