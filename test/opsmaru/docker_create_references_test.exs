defmodule Opsmaru.Containers.Docker.CreateReferencesTest do
  use ExUnit.Case, async: true

  alias Elixir.Plug.{Conn, Test}
  alias Opsmaru.Containers.Docker.Plug
  alias Opsmaru.Containers.{Host, Native}
  alias Opsmaru.Containers.Native.{NetworkRegistry, Volume}
  alias Opsmaru.Containers.TestSupport.{EngineFixture, ScriptedIncus}
  alias Opsmaru.Incus

  @native_id String.duplicate("a", 64)
  @nested_id String.duplicate("b", 64)
  @pending_id String.duplicate("c", 64)
  @project "native"

  defmodule SelectingHost do
    @behaviour Host

    @impl true
    defdelegate context(request), to: EngineFixture.AllowHost

    @impl true
    defdelegate authorize(context, request), to: EngineFixture.AllowHost

    @impl true
    def map_bind_source(_, source), do: {:ok, source}

    @impl true
    def select_engine(_, request) do
      {_, observer} = request.host_peer
      send(observer, {:selected, Map.get(request, :references, [])})

      case get_in(request.body, ["Labels", "engine"]) do
        "native" -> :native
        "late" -> Process.sleep(2_000)
        _ -> :nested
      end
    end
  end

  defmodule Fixture do
    defdelegate list_instances(client, deadline), to: ScriptedIncus

    def get_project(client, project, _) do
      state = client.context.private_state
      send(state.observer, {:network_project, project})
      {:ok, %{"config" => state.config}, "fixture-etag"}
    end

    def list_networks(client, _) do
      state = client.context.private_state
      send(state.observer, :network_inventory)
      state.networks
    end

    def get_volume(client, pool, key, _) do
      state = client.context.private_state
      send(state.observer, {:native_volume, client.connection.project, pool, key})
      Map.get(state.volumes, key, {:error, :not_found})
    end

    def create_instance(client, body, _) do
      send(client.context.private_state.observer, {:unexpected_native_create, body})
      flunk("mixed or uncertain references must be refused before mutation")
    end
  end

  setup do
    engine = EngineFixture.start()
    context = EngineFixture.context(engine)
    init = ScriptedIncus.target([])
    {:ok, native_volume} = Volume.prepare("shop_data", %{})

    state = %{
      observer: self(),
      config: %{
        "features.networks" => "false",
        "restricted" => "true",
        "restricted.devices.nic" => "managed",
        "restricted.networks.access" => "incusbr0,ocn-aaaaaaaaaa"
      },
      networks: {:ok, [bridge(@native_id, "shop_default")]},
      volumes: %{native_volume.incus_name => {:ok, native_volume}}
    }

    %{engine: engine, context: context, init: init, state: state}
  end

  test "a passive host forwards its original bytes without reference ownership reads", fixture do
    body =
      ~s( { "Image":"alpine", "HostConfig": {"NetworkMode":"shop_default","Binds":["shop_data:/data"]} } )

    task = create(fixture, body, host: EngineFixture.AllowHost)

    assert {"POST /containers/create HTTP/1.1" <> _, ^body} =
             nested(fixture, 201, %{"Id" => "nested"})

    assert {201, %{"Id" => "nested"}} = await(task)
    refute_received {:selected, _}
    refute_received {:network_project, _}
    refute_received :network_inventory
    refute_received {:native_volume, _, _, _}
  end

  test "implicit networks and bind, tmpfs or anonymous mounts provide no affinity", fixture do
    for mode <- [nil, "default", "bridge", "none", "host", "container:nested"] do
      endpoints = if mode == "bridge", do: %{"bridge" => %{"NetworkID" => @native_id}}, else: %{}

      body = %{
        "Image" => "alpine",
        "HostConfig" => %{
          "NetworkMode" => mode,
          "Binds" => ["/cache"],
          "Mounts" => [
            %{"Type" => "bind", "Source" => "/opt/shared", "Target" => "/mnt"},
            %{"Type" => "tmpfs", "Source" => "", "Target" => "/scratch"},
            %{"Type" => "volume", "Target" => "/data"}
          ]
        },
        "NetworkingConfig" => %{"EndpointsConfig" => endpoints}
      }

      task = create(fixture, body)
      assert {"POST /containers/create HTTP/1.1" <> _, _} = nested(fixture, 201, %{})
      assert {201, %{}} = await(task)
      assert_received {:selected, []}
      refute_received {:network_project, _}
      refute_received {:native_volume, _, _, _}
    end
  end

  test "consumers get an exact nested ID and a missing named volume leaves creation to Docker",
       fixture do
    body = """
    {
      "Image": "alpine",
      "hostCONFIG": {"NetworkMode":"foo bar","binds":["brand_new:/data","brand_new:/other:ro"]},
      "NetworkingConfig":{"EndpointsConfig":{"alias":{"networkID":"#{@nested_id}"}}}
    }
    """

    task = create(fixture, body)

    assert {"GET /v1.57/networks/foo%20bar " <> _, ""} =
             nested(fixture, 200, %{"Id" => @nested_id, "Name" => "foo bar"})

    assert {"GET /v1.57/networks/alias " <> _, ""} = nested(fixture, 404, %{})

    assert {"GET /v1.57/networks/" <> _, ""} =
             nested(fixture, 200, %{"Id" => @nested_id, "Name" => "foo bar"})

    assert {"GET /v1.57/volumes/brand_new " <> _, ""} = nested(fixture, 404, %{})
    assert {"POST /containers/create HTTP/1.1" <> _, ^body} = nested(fixture, 201, %{})
    assert {201, %{}} = await(task)

    assert_received {:selected,
                     [
                       %{
                         kind: :network,
                         reference: "foo bar",
                         name: "foo bar",
                         id: @nested_id,
                         engine: :nested
                       },
                       %{
                         kind: :network,
                         reference: "alias",
                         name: "foo bar",
                         id: @nested_id,
                         engine: :nested
                       },
                       %{
                         kind: :volume,
                         reference: "brand_new",
                         engine: :missing,
                         name: nil,
                         id: nil
                       }
                     ]}

    assert_received {:native_volume, @project, "pool", key}
    assert key == Volume.key("brand_new")
    assert_received {:native_volume, @project, "pool", ^key}
    refute_received {:native_volume, _, _, _}
  end

  test "both a nested choice and a late choice refuse a native network before mutation",
       fixture do
    for choice <- ["nested", "late"] do
      task =
        create(fixture, container(%{"NetworkMode" => "shop_default"}, choice), admission: 250)

      nested(fixture, 404, %{})

      assert {400, %{"message" => ~s(network "shop_default" belongs to the native engine) <> _}} =
               await(task)

      assert_received {:selected, [%{kind: :network, id: @native_id, engine: :native}]}
      no_mutation(fixture)
    end
  end

  test "a requested native engine refuses an owned nested volume before image or instance work",
       fixture do
    task =
      create(
        fixture,
        container(%{"Mounts" => [%{"Type" => "volume", "Source" => "engine_data"}]}, "native")
      )

    assert {"GET /v1.57/volumes/engine_data " <> _, ""} =
             nested(fixture, 200, %{"Name" => "engine_data"})

    assert {400, %{"message" => ~s(volume "engine_data" belongs to the nested engine) <> _}} =
             await(task)

    assert_received {:selected, [%{kind: :volume, engine: :nested, reference: "engine_data"}]}
    no_mutation(fixture)
  end

  test "mixed native network and nested volume refs fail independently of selection", fixture do
    task =
      create(
        fixture,
        container(%{"NetworkMode" => "shop_default", "Binds" => ["engine_data:/data"]})
      )

    nested(fixture, 404, %{})
    nested(fixture, 200, %{"Name" => "engine_data"})

    assert {400, %{"message" => message}} = await(task)
    assert message =~ ~s(network "shop_default" belongs to the native engine)
    assert message =~ ~s(volume "engine_data" belongs to the nested engine)
    refute_received {:selected, _}
    no_mutation(fixture)
  end

  test "an endpoint's explicit ID cannot override a conflicting known network name", fixture do
    body =
      Map.put(container(%{}), "NetworkingConfig", %{
        "EndpointsConfig" => %{"shop_default" => %{"NetworkID" => @nested_id}}
      })

    task = create(fixture, body)
    nested(fixture, 404, %{})
    nested(fixture, 200, %{"Name" => "nested_net", "Id" => @nested_id})
    assert {400, %{"message" => message}} = await(task)
    assert message =~ ~s|network "shop_default" (native) disagrees|
    assert message =~ "(nested)"
    refute_received {:selected, _}
    no_mutation(fixture)
  end

  test "network lookup prefers a full ID and refuses a cross-engine prefix ambiguity", fixture do
    shared_prefix = "aaaaa"
    nested_id = shared_prefix <> String.duplicate("b", 59)
    task = create(fixture, container(%{"NetworkMode" => shared_prefix}))
    nested(fixture, 200, %{"Name" => "nested_net", "Id" => nested_id})
    assert {400, %{"message" => "ambiguous network reference" <> _}} = await(task)
    no_mutation(fixture)

    task = create(fixture, container(%{"NetworkMode" => nested_id}))
    nested(fixture, 200, %{"Name" => "nested_net", "Id" => nested_id})
    assert {"POST /containers/create HTTP/1.1" <> _, _} = nested(fixture, 201, %{})
    assert {201, %{}} = await(task)
    assert_received {:selected, [%{id: ^nested_id, engine: :nested}]}
  end

  test "pending native creates and removals are not mistaken for missing networks", fixture do
    pending = %{
      "id" => @pending_id,
      "name" => "pending_net",
      "created" => "2026-12-07T00:00:00Z",
      "digest" => @nested_id,
      "step" => "bridge"
    }

    hash = :sha256 |> :crypto.hash("pending_net") |> Base.encode16(case: :lower)
    creates = %{("user.opsmaru.containers.network_pending." <> hash) => Jason.encode!(pending)}

    removal = %{
      "id" => @pending_id,
      "name" => "pending_net",
      "bridge" => "ocn-cccccccccc",
      "acl" => nil,
      "step" => "acl"
    }

    removes = %{
      ("user.opsmaru.containers.network_removal." <> @pending_id) => Jason.encode!(removal)
    }

    for {claims, term} <- [{creates, "pending_net"}, {removes, @pending_id}] do
      changed = update_in(fixture.state.config, &Map.merge(&1, claims))
      task = create(changed, container(%{"NetworkMode" => term}))
      nested(changed, 404, %{})
      assert {503, %{"message" => message}} = await(task)
      assert message =~ "is being changed"
      refute_received {:selected, _}
      no_mutation(changed)
    end
  end

  test "unable to observe either engine refuses before sending a create", fixture do
    task = create(fixture, container(%{"Binds" => ["engine_data:/data"]}))
    nested(fixture, 503, %{"message" => "unavailable"})

    assert {503, %{"message" => ~s(Docker engine could not verify volume "engine_data")}} =
             await(task)

    no_mutation(fixture)

    unavailable = put_in(fixture.state.networks, {:error, :timeout})
    task = create(unavailable, container(%{"NetworkMode" => "shop_default"}))
    assert {503, %{"message" => "native engine: Incus networks are not available"}} = await(task)
    no_mutation(unavailable)

    unavailable = put_in(fixture.state.volumes[Volume.key("shop_data")], {:error, :deadline})
    task = create(unavailable, container(%{"Binds" => ["shop_data:/data"]}))
    assert {503, %{"message" => "native engine: Incus storage is not available"}} = await(task)
    refute_received {:selected, _}
    no_mutation(unavailable)
  end

  test "ambiguous case-insensitive control fields are refused before resource lookup", fixture do
    original =
      ~s({"Image":"alpine","HostConfig":{"NetworkMode":"nested","networkmode":"shop_default"}})

    task = create(fixture, original)
    assert {400, %{"message" => "Invalid Docker JSON request"}} = await(task)
    refute_received {:network_project, _}
    refute_received {:selected, _}
    no_mutation(fixture)
  end

  test "the nested container POST holds the implicit volume's lock until Docker replies",
       fixture do
    name = "brand_new"
    key = Volume.key(name)
    container = create(fixture, container(%{"Binds" => [name <> ":/data"]}))

    assert {"GET /v1.57/volumes/brand_new " <> _, ""} = nested(fixture, 404, %{})
    socket = EngineFixture.accept(fixture.engine)
    {head, _, _} = EngineFixture.read_request(socket)
    assert head =~ "POST /containers/create HTTP/1.1"
    assert_received {:native_volume, @project, "pool", ^key}
    assert_received {:native_volume, @project, "pool", ^key}
    assert_received {:selected, [%{kind: :volume, engine: :missing}]}

    explicit =
      create(fixture, %{"Name" => name, "Labels" => %{"engine" => "native"}},
        path: "/volumes/create"
      )

    assert_receive {:selected, []}, 500
    assert {:error, :timeout} = :gen_tcp.accept(fixture.engine.listener, 50)
    refute_received {:native_volume, _, _, _}

    nested_reply(socket, 201, %{"Id" => "nested"})
    assert {201, %{"Id" => "nested"}} = await(container)
    assert {"GET /v1.57/volumes/brand_new " <> _, ""} = nested(fixture, 200, %{"Name" => name})

    assert {409, %{"message" => "volume brand_new: belongs to the nested engine"}} =
             await(explicit)

    assert_received {:native_volume, @project, "pool", ^key}
    no_mutation(fixture)
  end

  test "Native.affinity is pure and missing references are neutral" do
    missing = %{kind: :volume, reference: "new", engine: :missing, name: nil, id: nil}

    native = %{
      kind: :network,
      reference: "native",
      name: "native",
      id: @native_id,
      engine: :native
    }

    nested = %{native | reference: "nested", name: "nested", id: @nested_id, engine: :nested}

    assert {:ok, nil} = Native.affinity([missing])
    assert {:ok, :native} = Native.affinity([missing, native])
    assert {:ok, :nested} = Native.affinity([nested, missing])
    assert {:error, 400, _} = Native.affinity([native, nested])
  end

  defp container(host_config, choice \\ "nested"),
    do: %{"Image" => "alpine", "Labels" => %{"engine" => choice}, "HostConfig" => host_config}

  defp create(fixture, body, opts \\ []) do
    init = fixture.init
    state = fixture.state
    client = %{init.client | context: %{init.client.context | private_state: state}}
    registry_client = Incus.project(client, "default")
    {:ok, registry} = NetworkRegistry.new(registry_client, client)

    native = %{
      init
      | client: client,
        storage_pool: "pool",
        backend: Fixture,
        network_registry: %{registry | backend: Fixture}
    }

    target = %{fixture.context.target | native: native}

    context = %{
      fixture.context
      | target: target,
        capabilities: %{fixture.context.capabilities | target: target}
    }

    observer = self()
    host = Keyword.get(opts, :host, SelectingHost)
    path = Keyword.get(opts, :path, "/containers/create")
    admission = Keyword.get(opts, :admission, 1_000)
    bytes = if is_binary(body), do: body, else: Jason.encode!(body)

    Task.async(fn ->
      reply =
        "POST"
        |> Test.conn(path, bytes)
        |> Conn.put_private(:opsmaru_containers_peer, {context, observer})
        |> Conn.put_req_header("content-length", Integer.to_string(byte_size(bytes)))
        |> Plug.call(Plug.init(host: host, admission_timeout: admission, stream_timeout: 2_000))

      {reply.status, Jason.decode!(reply.resp_body)}
    end)
  end

  defp bridge(id, name) do
    %{
      "name" => "ocn-" <> binary_part(id, 0, 10),
      "managed" => true,
      "type" => "bridge",
      "config" => %{
        "user.opsmaru.containers.role" => "network",
        "user.opsmaru.containers.owner" => @project,
        "user.opsmaru.containers.phase" => "ready",
        "user.opsmaru.containers.id" => id,
        "user.opsmaru.containers.name" => name,
        "user.opsmaru.containers.created" => "2026-12-07T00:00:00Z",
        "user.opsmaru.containers.ipam" => Jason.encode!(%{"Driver" => "default", "Config" => []})
      }
    }
  end

  defp nested(fixture, status, body) do
    socket = EngineFixture.accept(fixture.engine)
    {head, request_body, _} = EngineFixture.read_request(socket)
    nested_reply(socket, status, body)
    {head, request_body}
  end

  defp nested_reply(socket, status, body) do
    data = Jason.encode!(body)

    :ok =
      :gen_tcp.send(
        socket,
        "HTTP/1.1 #{status} Fixture\r\nContent-Type: application/json\r\n" <>
          "Content-Length: #{byte_size(data)}\r\n\r\n" <> data
      )

    :gen_tcp.close(socket)
  end

  defp await(task), do: Task.await(task, 4_000)

  defp no_mutation(fixture) do
    assert {:error, :timeout} = :gen_tcp.accept(fixture.engine.listener, 20)
    refute_received {:unexpected_native_create, _}
  end
end
