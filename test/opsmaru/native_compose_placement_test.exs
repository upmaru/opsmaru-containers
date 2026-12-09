defmodule Opsmaru.Containers.Native.ComposePlacementTest do
  use ExUnit.Case, async: true

  alias Elixir.Plug.{Conn, Test}
  alias Opsmaru.Containers.Docker.Plug
  alias Opsmaru.Containers.Native.{NetworkRegistry, NetworkRequest, Volume}
  alias Opsmaru.Containers.TestSupport.{EngineFixture, ScriptedIncus}
  alias Opsmaru.Incus

  @label "com.docker.compose.project"
  @paths ["/containers/create", "/networks/create", "/volumes/create"]
  @unsupported_creates [
    {"/containers/create", %{"HostConfig" => %{"Privileged" => true}}, "HostConfig.Privileged"},
    {"/networks/create", %{"dRiVeR" => "overlay"}, "Unsupported network driver"},
    {"/volumes/create", %{"Driver" => "other"}, "Unsupported volume driver"}
  ]

  defmodule PlacementHost do
    @moduledoc false
    @behaviour Opsmaru.Containers.Host

    @impl true
    defdelegate context(request), to: EngineFixture.AllowHost

    @impl true
    defdelegate authorize(context, request), to: EngineFixture.AllowHost

    @impl true
    def select_engine(%{identity: {observer, result}}, %{route: %{"path" => path}} = request) do
      send(observer, {:selected, path, request[:compose_project]})

      case result do
        :late -> Process.sleep(:infinity)
        result -> result
      end
    end

    @impl true
    def map_bind_source(_, "/" <> _ = source), do: {:ok, "/guest" <> source}
  end

  defmodule FirstPlacementHost do
    @moduledoc false
    @behaviour Opsmaru.Containers.Host

    @impl true
    defdelegate context(request), to: PlacementHost

    @impl true
    defdelegate authorize(context, request), to: PlacementHost

    @impl true
    defdelegate map_bind_source(context, source), to: PlacementHost

    @impl true
    def place_compose(%{identity: {observer, response}}, project, deadline) do
      send(observer, {:placed, self(), project})

      case response do
        :raise ->
          raise "private placement failure"

        :late ->
          Process.sleep(max(deadline - System.monotonic_time(:millisecond), 0))
          {:ok, :native}

        response ->
          response
      end
    end

    @impl true
    def select_engine(
          %{identity: {observer, _}, compose_placements: placements},
          %{route: %{"path" => path}, compose_project: project}
        ) do
      send(observer, {:placement_selected, path, project, placements})
      Map.fetch!(placements, project)
    end

    def select_engine(_context, _request), do: :nested
  end

  defmodule BackendFixture do
    @moduledoc false

    def list_instances(_client, _deadline), do: {:ok, []}

    def get_volume(client, "default", name, _deadline) do
      %{owner: owner, volume: volume} = client.context.private_state
      send(owner, {:incus, {:get_volume, name}})
      if name == volume.incus_name, do: {:ok, volume}, else: {:error, :not_found}
    end
  end

  defmodule RegistryFixture do
    @moduledoc false

    def get_project(client, "native", _deadline) do
      send(client.context.private_state, {:incus, :get_project})

      {:ok,
       %{
         "config" => %{
           "features.networks" => "false",
           "restricted" => "true",
           "restricted.devices.nic" => "managed",
           "restricted.networks.access" => "incusbr0,ocn-aaaaaaaaaa"
         }
       }, "fixture-etag"}
    end

    def list_networks(client, _deadline) do
      send(client.context.private_state, {:incus, :list_networks})

      {:ok,
       [
         %{
           "name" => "ocn-aaaaaaaaaa",
           "type" => "bridge",
           "managed" => true,
           "config" => %{
             "user.opsmaru.containers.role" => "network",
             "user.opsmaru.containers.owner" => "native",
             "user.opsmaru.containers.name" => "owned-network",
             "user.opsmaru.containers.id" => String.duplicate("a", 64)
           }
         }
       ]}
    end
  end

  setup do
    engine = EngineFixture.start()
    base = EngineFixture.context(engine)
    native = ScriptedIncus.target([])
    {:ok, volume} = Volume.prepare("native-data", %{})

    registry_client = Incus.project(native.client, "default")
    registry_client = put_in(registry_client.context.private_state, self())
    {:ok, registry} = NetworkRegistry.new(registry_client, native.client)
    registry = %{registry | backend: RegistryFixture}

    client = native.client
    client = put_in(client.context.private_state, %{owner: self(), volume: volume})
    configured = %{native | client: client, network_registry: registry, storage_pool: "default"}
    configured = %{configured | backend: BackendFixture}

    %{engine: engine, base: base, native: native, configured: with_native(base, configured)}
  end

  test "retained native placement refuses all creates without a native target", %{base: base} do
    for path <- @paths do
      assert {503, %{"message" => message}} = request(base, path, body(path, "shop"))
      assert message =~ ~s(Compose project "shop")
    end

    refute_received {:selected, _, _}
    refute_received {:dialed, _}
    refute_received {:incus, _}
  end

  test "retained routes require the enabled registry and storage pool", %{
    base: base,
    native: native
  } do
    context = with_native(base, native)

    for path <- ["/networks/create", "/volumes/create"] do
      assert {503, _} = request(context, path, body(path, "shop"))
    end

    refute_received {:selected, _, _}
    refute_received {:dialed, _}
    refute_received {:incus, _}
  end

  test "retained native placement refuses callback denial and timeout on every create", %{
    configured: context
  } do
    for path <- @paths do
      assert {400, %{"message" => message}} = request(context, path, body(path, "shop"), :nested)
      assert message =~ "requires the native engine"
      assert_received {:selected, ^path, "shop"}

      assert {503, %{"message" => message}} = request(context, path, body(path, "shop"), :late)
      assert message =~ "native engine unavailable"
      assert_received {:selected, ^path, "shop"}
    end

    refute_received {:dialed, _}
    refute_received {:incus, _}
  end

  test "a configured project cannot fall through if a host omits the selector", %{
    configured: context
  } do
    context = %{context | compose_placements: %{"shop" => :native}}

    for path <- @paths do
      assert {503, _} =
               plug(context, path, body(path, "shop"), EngineFixture.AllowHost)
    end

    refute_received {:dialed, _}
    refute_received {:incus, _}
  end

  test "native placement rejects an explicit platform before either engine mutates", %{
    configured: context
  } do
    path = "/containers/create"

    assert {400, %{"message" => message}} =
             request(context, path <> "?pl%61tform=linux%2Famd64", body(path, "shop"))

    assert message =~ "explicit platform"
    refute_received {:selected, _, _}
    refute_received {:dialed, _}
    refute_received {:incus, _}
  end

  test "matching native placement goes through each route's native validation", %{
    configured: context
  } do
    for {path, fields, error} <- @unsupported_creates do
      document = body(path, "shop") |> Jason.decode!() |> Map.merge(fields) |> Jason.encode!()

      assert {400, %{"message" => message}} = request(context, path, document)
      assert message =~ error
      assert_received {:selected, ^path, "shop"}
    end

    refute_received {:dialed, _}
    refute_received {:incus, _}
  end

  test "first placement runs in the caller and enters each retained native create path", %{
    configured: context
  } do
    caller = self()
    placements = %{"other" => :nested}
    context = placement_context(context, {:ok, :native}, placements)

    for {path, fields, error} <- @unsupported_creates do
      document = body(path, "shop-2") |> Jason.decode!() |> Map.merge(fields) |> Jason.encode!()

      assert {400, %{"message" => message}} = plug(context, path, document, FirstPlacementHost)
      assert message =~ error
      assert_received {:placed, ^caller, "shop-2"}

      assert_received {:placement_selected, ^path, "shop-2",
                       %{"other" => :nested, "shop-2" => :native}}
    end

    assert context.compose_placements == placements
    refute_received {:placed, _, _}
    refute_received {:dialed, _}
    refute_received {:incus, _}
  end

  test "first nested choices and retained placements use the existing nested create paths", %{
    base: base,
    engine: engine
  } do
    context = placement_context(base, {:ok, :nested}, %{"existing" => :nested})

    for {path, project} <- Enum.zip(@paths, ["one", "two", "existing"]) do
      document = body(path, project)
      task = Task.async(fn -> plug(context, path, document, FirstPlacementHost) end)
      {head, ^document} = serve(engine, 201, %{"fixture" => "nested"})

      assert head =~ "POST /v1.57#{path} HTTP/1.1"
      assert {201, %{"fixture" => "nested"}} = Task.await(task)

      if project != "existing" do
        caller = task.pid
        assert_received {:placed, ^caller, ^project}
      end
    end

    refute_received {:placed, _, _}
    refute_received {:placement_selected, _, _, _}
    refute_received {:incus, _}
  end

  test "placement refusal never falls through to either engine", %{configured: base} do
    for path <- @paths do
      context = placement_context(base, {:error, 409, "project identity could not be reserved"})

      assert {409, %{"message" => "project identity could not be reserved"}} =
               plug(context, path, body(path, "blocked"), FirstPlacementHost)

      assert_received {:placed, _, "blocked"}
    end

    for response <- [
          :raise,
          :late,
          :nested,
          {:error, 201, "not an error"},
          {:error, 400, <<255>>}
        ] do
      context = placement_context(base, response)
      path = "/networks/create"

      assert {503, %{"message" => "Compose project placement unavailable"}} =
               plug(context, path, body(path, "blocked"), FirstPlacementHost)

      assert_received {:placed, _, "blocked"}
    end

    refute_received {:placement_selected, _, _, _}
    refute_received {:dialed, _}
    refute_received {:incus, _}
  end

  test "unconfigured hosts, unlabeled creates and invalid labels skip the new callback", %{
    base: base,
    engine: engine
  } do
    unconfigured = placement_context(base, :raise, nil)
    configured = placement_context(base, :raise)

    for {context, document} <- [
          {unconfigured, body("/networks/create", "new")},
          {configured, ~s({"Name":"standalone","Labels":{"app":"test"}})}
        ] do
      task = Task.async(fn -> plug(context, "/networks/create", document, FirstPlacementHost) end)
      {head, ^document} = serve(engine, 201, %{"fixture" => "nested"})

      assert head =~ "POST /v1.57/networks/create HTTP/1.1"
      assert {201, %{"fixture" => "nested"}} = Task.await(task)
      assert_received {:dialed, _}
    end

    for document <- [~s({"Labels":{"#{@label}":"shop","#{@label}":"other"}}), ~s([{}])] do
      assert {400, %{"message" => "Invalid Compose create labels"}} =
               plug(configured, "/containers/create", document, FirstPlacementHost)
    end

    refute_received {:placed, _, _}
    refute_received {:placement_selected, _, _, _}
    refute_received {:dialed, _}
    refute_received {:incus, _}
  end

  test "native network translation retains the parsed Compose label only under placement" do
    document = ~s({"Name":"shop_default","lABels":{"#{@label}":"shop"}})
    assert {:ok, %{labels: %{@label => "shop"}}} = NetworkRequest.decode(document, true)
    assert {:ok, %{labels: %{}}} = NetworkRequest.decode(document)
  end

  test "native network placement honors nested IPAM casing and refuses ambiguous settings" do
    document =
      ~s({"name":"shop_default","labels":{"#{@label}":"shop"},"ipam":{"driver":"default","config":[{"subnet":"10.120.0.0/24","gateway":"10.120.0.5","iprange":"10.120.0.64/26","auxiliaryaddresses":{"router-A":"10.120.0.7"}}]}})

    assert {:ok, %{bridge: bridge, ipam: [subnet]}} = NetworkRequest.decode(document, true)
    assert bridge["ipv4.address"] == "10.120.0.5/24"
    assert bridge["ipv4.dhcp.ranges"] == "10.120.0.64-10.120.0.127"
    assert subnet["AuxiliaryAddresses"] == %{"router-A" => "10.120.0.7"}

    for {field, replacement} <- [
          {~s("config":), ~s("Config":[],"config":)},
          {~s("subnet":), ~s("Subnet":"10.121.0.0/24","subnet":)}
        ] do
      ambiguous = String.replace(document, field, replacement)
      assert {:error, 400, _} = NetworkRequest.decode(ambiguous, true)
    end
  end

  test "nested and unlisted Compose projects keep bind rewriting and nested creates", %{
    base: base,
    engine: engine
  } do
    for project <- ["existing", "unlisted"], path <- @paths do
      document =
        case path do
          "/containers/create" ->
            ~s({"Image":"busybox","lABels":{"#{@label}":"#{project}"},"HostConfig":{"Binds":["/share/data:/data:ro"]}})

          _ ->
            body(path, project)
        end

      task = Task.async(fn -> request(base, path, document) end)
      {head, forwarded} = serve(engine, 201, %{"fixture" => "nested"})

      assert head =~ "POST /v1.57#{path} HTTP/1.1"
      assert {201, %{"fixture" => "nested"}} = Task.await(task)
      assert_received {:dialed, _}

      if path == "/containers/create" do
        assert get_in(Jason.decode!(forwarded), ["HostConfig", "Binds"]) ==
                 ["/guest/share/data:/data:ro"]
      else
        assert forwarded == document
      end
    end

    refute_received {:selected, _, _}
    refute_received {:incus, _}
  end

  test "nested network placement checks native collisions using Docker field casing", %{
    configured: context
  } do
    document = ~s({"nAME":"owned-network","lABels":{"#{@label}":"existing"}})
    assert {409, %{"message" => message}} = request(context, "/networks/create", document)
    assert message =~ "owned-network"
    assert_received {:incus, :get_project}
    assert_received {:incus, :list_networks}
    refute_received {:selected, _, _}
    refute_received {:dialed, _}
  end

  test "both placements refuse references owned by the other engine before mutation", %{
    configured: context,
    engine: engine
  } do
    for {project, volume, status, nested, owner} <- [
          {"shop", "nested-data", 200, %{"Name" => "nested-data"}, :nested},
          {"existing", "native-data", 404, %{"message" => "no volume"}, :native}
        ] do
      document =
        ~s({"Image":"busybox","Labels":{"#{@label}":"#{project}"},"HostConfig":{"Binds":["#{volume}:/data"]}})

      task = Task.async(fn -> request(context, "/containers/create", document) end)
      {head, ""} = serve(engine, status, nested)

      assert head =~ "GET /v1.57/volumes/#{volume} HTTP/1.1"
      assert {400, %{"message" => message}} = Task.await(task)
      assert message =~ ~s(volume "#{volume}" belongs to the #{owner} engine)
      assert_received {:dialed, _}
      assert_received {:incus, {:get_volume, _}}
    end

    refute_received {:dialed, _}
    refute_received {:incus, {:create_instance, _}}
  end

  test "ambiguous placement labels refuse rather than falling through", %{configured: context} do
    for document <- [
          ~s({"Labels":{"#{@label}":"shop"},"lAbElS":{} }),
          ~s({"Labels":{"#{@label}":"existing","#{@label}":"shop"}}),
          ~s({"Labels":{"#{@label}":42}})
        ] do
      assert {400, %{"message" => "Invalid Compose create labels"}} =
               request(context, "/containers/create", document)
    end

    refute_received {:selected, _, _}
    refute_received {:dialed, _}
    refute_received {:incus, _}
  end

  test "a passive host still relays opaque network bytes and original create bodies", %{
    base: context,
    engine: engine
  } do
    for path <- @paths do
      document = if path == "/networks/create", do: "not a JSON object", else: body(path, "shop")
      task = Task.async(fn -> plug(context, path, document, EngineFixture.AllowHost) end)
      {head, forwarded} = serve(engine, 201, %{"fixture" => "nested"})
      assert head =~ "POST /v1.57#{path} HTTP/1.1"
      assert forwarded == document
      assert {201, %{"fixture" => "nested"}} = Task.await(task)
    end

    refute_received {:incus, _}
  end

  test "a request without a Compose label still uses its host selector", %{configured: context} do
    assert {400, %{"message" => message}} =
             request(
               context,
               "/networks/create",
               ~s({"Name":"work","Driver":"overlay","Labels":{"app":"test"}})
             )

    assert message =~ "Unsupported network driver"
    assert_received {:selected, "/networks/create", nil}
    refute_received {:dialed, _}
  end

  defp request(context, path, document, choice \\ :native) do
    context = %{
      context
      | identity: {self(), choice},
        compose_placements: %{"shop" => :native, "existing" => :nested}
    }

    plug(context, path, document, PlacementHost)
  end

  defp placement_context(context, response, placements \\ %{}) do
    %{context | identity: {self(), response}, compose_placements: placements}
  end

  defp plug(context, path, body, host) do
    result =
      Test.conn("POST", "/v1.57" <> path, body)
      |> Conn.put_req_header("content-type", "application/json")
      |> Conn.put_req_header("content-length", Integer.to_string(byte_size(body)))
      |> Conn.put_private(:opsmaru_containers_peer, {context, self()})
      |> Plug.call(Plug.init(host: host, admission_timeout: 350))

    {result.status, Jason.decode!(result.resp_body)}
  end

  defp body(path, project) do
    name =
      if path == "/containers/create", do: ~s("Image":"busybox"), else: ~s("Name":"shop-data")

    ~s({ #{name}, "lABels": {"#{@label}":"#{project}"}})
  end

  defp with_native(context, native) do
    target = %{context.target | native: native}
    %{context | target: target, capabilities: %{context.capabilities | target: target}}
  end

  defp serve(engine, status, object) do
    socket = EngineFixture.accept(engine)
    {head, body, ""} = EngineFixture.read_request(socket)
    encoded = Jason.encode!(object)

    :ok =
      :gen_tcp.send(socket, [
        "HTTP/1.1 #{status} fixture\r\nContent-Type: application/json\r\n",
        "Content-Length: #{byte_size(encoded)}\r\n\r\n",
        encoded
      ])

    :gen_tcp.close(socket)
    {head, body}
  end
end
