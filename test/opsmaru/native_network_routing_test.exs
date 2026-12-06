defmodule Opsmaru.Containers.Native.NetworkRoutingTest do
  use ExUnit.Case, async: true

  alias Elixir.Plug.{Conn, Test}
  alias Opsmaru.Containers.Docker.Plug
  alias Opsmaru.Containers.Native.{NetworkRegistry, Target}
  alias Opsmaru.Containers.TestSupport.EngineFixture
  alias Opsmaru.Incus

  @owned String.duplicate("a", 64)
  @foreign String.duplicate("b", 64)
  @unallowed String.duplicate("c", 64)
  @malformed String.duplicate("d", 64)
  @label "com.docker.compose.project"
  @config %{
    "features.networks" => "false",
    "restricted" => "true",
    "restricted.devices.nic" => "managed",
    "restricted.networks.access" => "incusbr0,ocn-aaaaaaaaaa,ocn-bbbbbbbbbb"
  }

  defmodule RegistryFixture do
    def get_project(client, project, _deadline) do
      %{observer: observer, config: config} = client.context.private_state
      send(observer, {:incus_project, client.connection.project, project})
      {:ok, %{"config" => config, "description" => "workload"}, "fixture-etag"}
    end

    def list_networks(client, _deadline) do
      %{observer: observer, networks: networks} = client.context.private_state
      send(observer, {:incus_networks, client.connection.project})
      {:ok, networks}
    end
  end

  setup do
    engine = EngineFixture.start()
    nested_context = EngineFixture.context(engine)
    workload = Incus.project(nested_context.target.client, "native")
    registry_client = Incus.project(workload, "default")
    {:ok, registry} = NetworkRegistry.new(registry_client, workload)

    native = %Target{
      client: workload,
      init: %{"aarch64" => %{path: "/unused", sha256: Target.digests()["aarch64"]}}
    }

    state = %{
      observer: self(),
      config: @config,
      networks: [
        bridge(@owned, "native", "shop_default"),
        bridge(@foreign, "other", "other_network"),
        bridge(@unallowed, "native", "unallowed"),
        %{bridge(@malformed, "native", "malformed") | "name" => "incusbr0"},
        %{"name" => "incusbr0", "managed" => true, "type" => "bridge", "config" => %{}}
      ]
    }

    registry = %{
      registry
      | client: %{registry_client | context: %{registry_client.context | private_state: state}},
        backend: RegistryFixture
    }

    %{
      engine: engine,
      base: nested_context,
      native: native,
      context: context(nested_context, %{native | network_registry: registry})
    }
  end

  test "network requests without registry opt-in preserve nested behavior", %{
    base: base,
    engine: engine,
    native: native
  } do
    request = request(context(base, native), "/networks/")
    head = serve(engine, 200, [%{"Id" => "nested", "Name" => "bridge"}])

    assert head =~ "GET /networks/ HTTP/1.1"
    assert {200, [%{"Id" => "nested"}]} = await(request)
    refute_received {:incus_project, _, _}
    refute_received {:incus_networks, _}
  end

  test "network list merges only owned bridges explicitly allowed to this project", %{
    context: context,
    engine: engine
  } do
    filters = %{"label" => ["#{@label}=shop"], "type" => %{"custom" => true}}

    request =
      request(context, "/networks?filters=" <> URI.encode_www_form(Jason.encode!(filters)))

    assert serve(engine, 200, [%{"Id" => "nested", "Name" => "nested_network"}]) =~
             "GET /networks?filters="

    assert {200, [%{"Id" => "nested"}, network]} = await(request)

    assert %{
             "Id" => @owned,
             "Name" => "shop_default",
             "Driver" => "bridge",
             "Scope" => "local",
             "EnableIPv4" => true,
             "EnableIPv6" => false,
             "Internal" => true,
             "Labels" => %{@label => "shop"},
             "IPAM" => %{"Config" => [%{"Subnet" => "10.81.0.0/24"}]}
           } = network

    assert_received {:incus_project, "default", "native"}
    assert_received {:incus_networks, "default"}
  end

  test "a malformed nested list fails as an upstream error", %{context: context, engine: engine} do
    request = request(context, "/networks")
    serve(engine, 200, %{"invalid" => true})
    assert {502, %{"message" => "Invalid Docker network listing"}} = await(request)
  end

  test "an exact nested network ID beats an equal native network name", %{
    context: context,
    engine: engine
  } do
    registry = context.target.native.network_registry
    state = registry.client.context.private_state
    state = %{state | networks: [bridge(@owned, "native", @foreign)]}
    registry = put_in(registry.client.context.private_state, state)
    native = %{context.target.native | network_registry: registry}
    context = context(context, native)

    request = request(context, "/networks/" <> @foreign)
    serve(engine, 200, %{"Id" => @foreign, "Name" => "nested"})
    serve(engine, 200, %{"Id" => @foreign, "Name" => "nested"})
    assert {200, %{"Id" => @foreign}} = await(request)

    request = request(context, "/networks/" <> @foreign)
    serve(engine, 404, %{"message" => "network not found"})
    assert {200, %{"Id" => @owned}} = await(request)
  end

  test "the trailing-slash list route retains nested and native entries", %{
    context: context,
    engine: engine
  } do
    request = request(context, "/networks/")
    assert serve(engine, 200, [%{"Id" => "nested"}]) =~ "GET /networks/ HTTP/1.1"
    assert {200, [%{"Id" => "nested"}, %{"Id" => @owned}]} = await(request)
  end

  test "inspect serves an owned ID and name directly and leaves other engines to nested", %{
    context: context,
    engine: engine
  } do
    for reference <- [@owned, "shop_default"] do
      assert {200, %{"Id" => @owned}} = await(request(context, "/networks/" <> reference))
    end

    refute_received {:dialed, _}

    for reference <- [@foreign, @unallowed, "incusbr0"] do
      request = request(context, "/networks/" <> reference)
      assert serve(engine, 404, %{"message" => "network not found"}) =~ reference
      assert {404, %{"message" => "network not found"}} = await(request)
    end
  end

  test "network ID prefixes prefer a nested exact match and refuse shared prefixes", %{
    context: context,
    engine: engine
  } do
    request = request(context, "/networks/aaaa")
    assert serve(engine, 404, %{"message" => "network not found"}) =~ "/v1.57/networks/aaaa"
    assert {200, %{"Id" => @owned}} = await(request)

    request = request(context, "/networks/aaaa")
    serve(engine, 200, %{"Id" => "aaaa" <> String.duplicate("f", 60), "Name" => "rival"})
    assert {400, %{"message" => "multiple IDs found with provided prefix: aaaa"}} = await(request)

    request = request(context, "/networks/aaaa")
    serve(engine, 200, %{"Id" => @foreign, "Name" => "aaaa"})
    assert serve(engine, 200, %{"Id" => @foreign, "Name" => "aaaa"}) =~ "GET /networks/aaaa "
    assert {200, %{"Id" => @foreign}} = await(request)
  end

  test "rejects a registry client bound to a different backend or owner", %{native: native} do
    default = Incus.project(native.client, "default")

    assert {:ok, %NetworkRegistry{project: "native"}} =
             NetworkRegistry.new(default, native.client)

    for invalid <- [
          Incus.project(default, "a-different-project"),
          put_in(default.connection.address, "/different-incus.sock"),
          put_in(default.connection.owner, :other),
          put_in(default.context.identity, nil)
        ] do
      assert {:error, :invalid_native_network_registry} =
               NetworkRegistry.new(invalid, native.client)
    end
  end

  test "an Incus project without restrictive network policy fails closed", %{context: context} do
    for config <- [
          Map.delete(@config, "restricted.networks.access"),
          Map.put(@config, "restricted.networks.access", ""),
          Map.put(@config, "restricted.networks.access", " , , "),
          Map.put(@config, "restricted.devices.nic", "allow")
        ] do
      changed =
        put_in(context.target.native.network_registry.client.context.private_state.config, config)

      changed = %{changed | capabilities: %{changed.capabilities | target: changed.target}}

      assert {503, %{"message" => "native engine: Incus workload network access is not ready"}} =
               await(request(changed, "/networks"))
    end

    refute_received {:incus_networks, _}
    refute_received {:dialed, _}
  end

  defp context(base, native) do
    target = %{base.target | native: native}
    %{base | target: target, capabilities: %{base.capabilities | target: target}}
  end

  defp request(context, path) do
    Task.async(fn ->
      conn =
        "GET"
        |> Test.conn(path, "")
        |> Conn.put_private(:opsmaru_containers_peer, {context, self()})
        |> Plug.call(Plug.init(host: EngineFixture.AllowHost))

      {conn.status, Jason.decode!(conn.resp_body)}
    end)
  end

  defp await(task), do: Task.await(task, 5_000)

  defp serve(engine, status, body) do
    socket = EngineFixture.accept(engine)
    {head, _, _} = EngineFixture.read_request(socket)
    body = Jason.encode!(body)

    :ok =
      :gen_tcp.send(
        socket,
        "HTTP/1.1 #{status} X\r\nContent-Type: application/json\r\n" <>
          "Content-Length: #{byte_size(body)}\r\n\r\n" <> body
      )

    :gen_tcp.close(socket)
    head
  end

  defp bridge(id, owner, name) do
    %{
      "name" => "ocn-" <> binary_part(id, 0, 10),
      "type" => "bridge",
      "managed" => true,
      "config" =>
        %{
          "role" => "network",
          "phase" => "ready",
          "owner" => owner,
          "id" => id,
          "name" => name,
          "created" => "2026-12-06T00:00:00Z",
          "internal" => "true",
          "labels" => Jason.encode!(%{@label => "shop"}),
          "ipam" => ~s({"Driver":"default","Config":[{"Subnet":"10.81.0.0/24"}]})
        }
        |> Map.new(fn {key, value} -> {"user.opsmaru.containers." <> key, value} end)
        |> Map.put("ipv4.address", "10.81.0.1/24")
        |> Map.put("ipv6.address", "none")
    }
  end
end
