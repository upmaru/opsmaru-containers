defmodule Opsmaru.Containers.Native.NetworkCreateTest do
  use ExUnit.Case, async: true

  alias Elixir.Plug.{Conn, Test}
  alias Opsmaru.Containers.Docker.Plug
  alias Opsmaru.Containers.Native.{NetworkRegistry, NetworkRequest, Target}
  alias Opsmaru.Containers.TestSupport.EngineFixture
  alias Opsmaru.Incus

  @access "restricted.networks.access"
  @prefix "user.opsmaru.containers."
  @project %{
    "description" => "workload",
    "config" => %{
      "features.networks" => "false",
      "restricted" => "true",
      "restricted.devices.nic" => "managed",
      @access => "incusbr0,host-approved",
      "user.keep" => "preserve"
    }
  }

  defmodule Host do
    @behaviour Opsmaru.Containers.Host
    @impl true
    def context(%{host_peer: context}), do: {:ok, context}
    @impl true
    def authorize(_, _), do: :allow
    @impl true
    def select_engine(_, %{route: %{"path" => "/networks/create"}, body: %{}}), do: :native
    def select_engine(_, _), do: :nested
  end

  defmodule Backend do
    def get_project(client, "native", _), do: read(client, &{:ok, &1.project, etag(&1)})

    def update_project(client, "native", project, etag, _) do
      modify(client, fn state ->
        cond do
          etag != etag(state) ->
            {:precondition, state}

          state.race? ->
            changed = put_in(state.project["config"]["user.external"], "kept after race")
            {:precondition, %{changed | race?: false, revision: state.revision + 1}}

          true ->
            {:ok, %{state | revision: state.revision + 1, project: project}}
        end
      end)
    end

    def list_networks(client, _), do: read(client, &{:ok, Map.values(&1.networks)})
    def get_network(client, name, _), do: read(client, &find(&1.networks, name))
    def get_network_acl(client, name, _), do: read(client, &find(&1.acls, name))

    def create_network(client, %{"name" => name} = network, _) do
      modify(client, fn state ->
        mode = state.bridge_mode
        address = network["config"]["ipv4.address"]
        address = if address == "auto", do: "10.81.0.1/24", else: address

        network =
          network
          |> Map.put("managed", true)
          |> Map.put("used_by", [])
          |> put_in(["config", "ipv4.address"], address)

        state = %{state | posts: state.posts ++ [{:bridge, name}]}

        case mode do
          :lost -> {:uncertain, %{state | hidden_bridge: network}}
          :reject -> {:rejected, state}
          _ -> {:ok, put_in(state.networks[name], network)}
        end
      end)
    end

    def create_network_acl(client, %{"name" => name} = acl, _) do
      acl = Map.put(acl, "used_by", [])

      modify(client, fn state ->
        state = %{state | posts: state.posts ++ [{:acl, name}]}

        case state.acl_mode do
          :lost -> {:uncertain, %{state | hidden_acl: acl}}
          :reject -> {:rejected, state}
          _ -> {:ok, put_in(state.acls[name], acl)}
        end
      end)
    end

    def update_network(client, name, body, "resource-etag", _) do
      modify(client, fn state ->
        state = %{state | posts: state.posts ++ [{:policy, name}]}

        case state.policy_mode do
          :reject ->
            {:rejected, state}

          :lost ->
            {:uncertain, %{state | hidden_policy: body}}

          :acl_race ->
            changed = put_in(state.networks[name]["config"]["security.acls"], "foreign-acl")
            {:precondition, %{changed | policy_mode: :normal}}

          :normal ->
            {:ok, update_in(state.networks[name], &Map.merge(&1, body))}
        end
      end)
    end

    def delete_network(client, name, _) do
      modify(client, fn state ->
        state = %{state | posts: state.posts ++ [{:delete_bridge, name}]}

        if state.delete_mode == :lost do
          {:uncertain, state}
        else
          {:ok, %{state | networks: Map.delete(state.networks, name)}}
        end
      end)
    end

    def delete_network_acl(client, name, _) do
      modify(client, fn state ->
        state = %{state | posts: state.posts ++ [{:delete_acl, name}]}

        if state.acl_delete_mode == :reject,
          do: {:rejected, state},
          else: {:ok, %{state | acls: Map.delete(state.acls, name)}}
      end)
    end

    defp find(resources, name) do
      case Map.fetch(resources, name) do
        {:ok, data} -> {:ok, data, "resource-etag"}
        :error -> :missing
      end
    end

    defp etag(state), do: "project-#{state.revision}"
    defp read(client, fun), do: Agent.get(client.context.private_state, fun)
    defp modify(client, fun), do: Agent.get_and_update(client.context.private_state, fun)
  end

  setup do
    engine = EngineFixture.start()
    base = EngineFixture.context(engine)

    agent =
      start_supervised!(
        {Agent,
         fn ->
           %{
             project: @project,
             revision: 1,
             networks: %{},
             acls: %{},
             posts: [],
             race?: false,
             bridge_mode: :normal,
             acl_mode: :normal,
             policy_mode: :normal,
             hidden_policy: nil,
             delete_mode: :normal,
             acl_delete_mode: :normal,
             hidden_bridge: nil,
             hidden_acl: nil
           }
         end}
      )

    workload = Incus.project(base.target.client, "native")
    registry = Incus.project(workload, "default")
    registry = put_in(registry.context.private_state, agent)
    {:ok, registry} = NetworkRegistry.new(registry, workload)

    target = %Target{
      client: workload,
      init: %{"aarch64" => %{path: "/unused", sha256: Target.digests()["aarch64"]}},
      network_registry: %{registry | backend: Backend}
    }

    %{engine: engine, base: base, context: with_target(base, target), agent: agent}
  end

  test "refused native selection never sends a Docker mutation to nested", %{
    base: base,
    context: context,
    agent: agent
  } do
    assert {503, %{"message" => "native engine: network registry is not configured"}} =
             await(create(base, %{"Name" => "not_configured"}))

    assert {400, %{"message" => message}} =
             await(create(context, %{"Name" => "invalid_driver", "Driver" => "macvlan"}))

    assert message =~ "macvlan"

    assert {503, %{"message" => message}} =
             await(create(context, %{"Name" => "dual_stack", "EnableIPv6" => true}))

    assert message =~ "IPv6"

    for malformed <- [false, true, 23, "invalid", %{}] do
      body = %{"Name" => "invalid_ipam", "IPAM" => %{"Config" => malformed}}

      assert {400, %{"message" => "Invalid network IPAM configuration"}} =
               await(create(context, body))
    end

    refute_received {:dialed, _}
    assert snapshot(agent).project == @project
  end

  test "no policy callback preserves the verified nested request", %{base: base, engine: engine} do
    request =
      create(base, %{"Name" => "nested_only", "Driver" => "bridge"}, EngineFixture.AllowHost)

    {head, body} = respond(engine, 201, %{"Id" => "nested"})
    assert head =~ "POST /networks/create "
    assert Jason.decode!(body) == %{"Name" => "nested_only", "Driver" => "bridge"}
    assert {201, %{"Id" => "nested"}} = await(request)
  end

  test "network names are unique across native and nested creates", %{
    context: context,
    engine: engine,
    agent: agent
  } do
    request = create(context, %{"Name" => "exists_in_nested"})
    respond(engine, 200, %{"Name" => "exists_in_nested", "Id" => "nested"})

    assert {409, %{"message" => "network with name exists_in_nested already exists"}} =
             await(request)

    assert snapshot(agent).posts == []

    _ = created(context, engine, %{"Name" => "exists_in_native"})

    assert {409, %{"message" => "network with name exists_in_native already exists"}} =
             await(create(context, %{"Name" => "exists_in_native"}, EngineFixture.AllowHost))

    assert_received {:dialed, _}
    assert_received {:dialed, _}
    refute_received {:dialed, _}
  end

  test "internal IPv4 creation verifies ACL then grants access without replacing project settings",
       %{
         context: context,
         agent: agent,
         engine: engine
       } do
    Agent.update(agent, &%{&1 | race?: true})

    request =
      create(context, %{
        "Name" => "shop_internal",
        "Internal" => true,
        "IPAM" => %{"Config" => [%{"Subnet" => "10.120.0.0/24", "IPRange" => "10.120.0.128/25"}]}
      })

    {head, ""} = respond(engine, 404, %{"message" => "not found"})
    assert head =~ "GET /v1.57/networks/shop_internal "
    assert {201, %{"Id" => id, "Warning" => ""}} = await(request)

    state = snapshot(agent)
    bridge = "ocn-" <> binary_part(id, 0, 10)
    acl = bridge <> "-acl"

    assert state.posts == [{:bridge, bridge}, {:acl, acl}, {:policy, bridge}]
    assert state.project["description"] == @project["description"]
    assert state.project["config"][@access] == "incusbr0,host-approved,#{bridge}"
    assert state.project["config"]["user.external"] == "kept after race"
    assert state.project["config"]["user.keep"] == "preserve"
    assert state.project["config"]["restricted"] == "true"
    refute Enum.any?(Map.keys(state.project["config"]), &String.starts_with?(&1, @prefix))
    config = state.networks[bridge]["config"]
    assert config["ipv4.routing"] == "true"
    assert config["ipv4.nat"] == "false"
    assert config["ipv4.dhcp.ranges"] == "10.120.0.128-10.120.0.254"
    assert config["security.acls"] == acl
    assert config["security.acls.default.ingress.action"] == "reject"
    assert config["security.acls.default.egress.action"] == "reject"

    assert state.acls[acl]["ingress"] == [
             %{"action" => "allow", "source" => "10.120.0.0/24", "state" => "enabled"}
           ]

    assert state.acls[acl]["egress"] == [
             %{"action" => "allow", "destination" => "10.120.0.0/24", "state" => "enabled"}
           ]
  end

  test "ordinary IPv4 creation installs and verifies its owned ingress ACL before access", %{
    context: context,
    agent: agent,
    engine: engine
  } do
    id = created(context, engine, %{"Name" => "shop_default"})
    bridge = "ocn-" <> binary_part(id, 0, 10)
    acl = bridge <> "-acl"
    state = snapshot(agent)
    config = state.networks[bridge]["config"]

    assert state.posts == [{:bridge, bridge}, {:acl, acl}, {:policy, bridge}]
    assert state.project["config"][@access] == "incusbr0,host-approved,#{bridge}"
    assert config["ipv4.routing"] == "true"
    assert config["ipv4.nat"] == "true"
    assert config["security.acls"] == acl
    assert config["security.acls.default.ingress.action"] == "reject"
    assert config["security.acls.default.egress.action"] == "allow"
    assert state.acls[acl]["config"][@prefix <> "id"] == id
    assert state.acls[acl]["config"][@prefix <> "owner"] == "native"

    assert state.acls[acl]["ingress"] == [
             %{"action" => "allow", "source" => "10.81.0.0/24", "state" => "enabled"}
           ]

    assert state.acls[acl]["egress"] == []
  end

  test "older ACL-less ordinary networks remain visible and can be removed", %{
    context: context,
    agent: agent
  } do
    id = String.duplicate("a", 64)
    bridge = "ocn-aaaaaaaaaa"
    name = "older_ready"
    {network, _reservation} = legacy_ordinary(id, bridge, name, "ready")

    Agent.update(agent, fn state ->
      state
      |> put_in([:networks, bridge], network)
      |> update_in([:project, "config", @access], &(&1 <> "," <> bridge))
    end)

    assert {200, %{"Id" => ^id, "Name" => ^name}} =
             await(request(context, "GET", "/networks/" <> id))

    assert {409, _} = await(create(context, %{"Name" => name}))
    assert snapshot(agent).posts == []

    assert {204, nil} = await(request(context, "DELETE", "/networks/" <> id))
    assert snapshot(agent).posts == [{:delete_bridge, bridge}]
    assert snapshot(agent).project == @project
  end

  test "an older ordinary bridge reservation can acquire the new verified ACL", %{
    context: context,
    agent: agent
  } do
    id = String.duplicate("b", 64)
    bridge = "ocn-bbbbbbbbbb"
    name = "older_bridge"
    seed_legacy_pending(agent, id, bridge, name, "bridge")

    assert {201, %{"Id" => ^id}} = await(create(context, %{"Name" => name}))
    assert snapshot(agent).posts == [{:acl, bridge <> "-acl"}, {:policy, bridge}]
    assert snapshot(agent).project["config"][@access] == "incusbr0,host-approved,#{bridge}"
  end

  test "an older ordinary policy reservation stays ungranted without a verified ACL", %{
    context: context,
    agent: agent
  } do
    id = String.duplicate("b", 64)
    bridge = "ocn-bbbbbbbbbb"
    name = "older_policy"
    seed_legacy_pending(agent, id, bridge, name, "policy")
    baseline = snapshot(agent)

    assert {503, %{"message" => message}} = await(create(context, %{"Name" => name}))
    assert message =~ "Incus bridge #{bridge} is missing its reserved ACL"
    assert message =~ "Reconcile the bridge"
    assert snapshot(agent) == baseline
  end

  test "uncertain bridge create stays hidden and retry reconciles the original identity", %{
    context: context,
    engine: engine,
    agent: agent
  } do
    Agent.update(agent, &%{&1 | bridge_mode: :lost})
    body = %{"Name" => "shop_retry"}
    request = create(context, body)
    respond(engine, 404, %{"message" => "not found"})

    assert {503, %{"message" => message}} = await(request)
    assert message =~ "reserved Incus bridge"
    initial = snapshot(agent)
    assert initial.project["config"][@access] == @project["config"][@access]
    assert [{:bridge, bridge}] = initial.posts
    assert id = initial.hidden_bridge["config"][@prefix <> "id"]

    assert {409, _} = await(create(context, Map.put(body, "Internal", true)))
    assert {503, _} = await(create(context, body))
    assert snapshot(agent).posts == initial.posts

    Agent.update(agent, &put_in(&1.networks[bridge], &1.hidden_bridge))

    assert {201, %{"Id" => ^id}} = await(create(context, body))

    assert snapshot(agent).posts == [
             {:bridge, bridge},
             {:acl, bridge <> "-acl"},
             {:policy, bridge}
           ]

    assert snapshot(agent).project["config"][@access] == "incusbr0,host-approved,#{bridge}"
  end

  test "uncertain ACL create cannot expose the bridge or replay the ACL POST", %{
    context: context,
    engine: engine,
    agent: agent
  } do
    Agent.update(agent, &%{&1 | acl_mode: :lost})
    body = %{"Name" => "ordinary_acl_retry"}
    request = create(context, body)
    respond(engine, 404, %{"message" => "not found"})
    assert {503, _} = await(request)

    state = snapshot(agent)
    assert [{:bridge, bridge}, {:acl, acl}] = state.posts
    assert state.project["config"][@access] == @project["config"][@access]
    assert state.networks[bridge]["config"][@prefix <> "phase"] == "pending"

    assert {503, _} = await(create(context, body))
    assert snapshot(agent).posts == state.posts

    unexpected_egress = [
      %{"action" => "reject", "destination" => "10.81.0.0/24", "state" => "enabled"}
    ]

    Agent.update(
      agent,
      &put_in(&1.acls[acl], Map.put(&1.hidden_acl, "egress", unexpected_egress))
    )

    assert {503, _} = await(create(context, body))
    assert snapshot(agent).posts == state.posts
    assert snapshot(agent).project["config"][@access] == @project["config"][@access]

    Agent.update(agent, &put_in(&1.acls[acl], Map.put(&1.hidden_acl, "egress", nil)))
    assert {201, _} = await(create(context, body))
    assert snapshot(agent).posts == state.posts ++ [{:policy, bridge}]
  end

  test "ordinary policy rejection retries only the attachment, and uncertain success is observed",
       %{context: context, engine: engine, agent: agent} do
    body = %{"Name" => "ordinary_policy_retry"}
    Agent.update(agent, &%{&1 | policy_mode: :reject})
    first = create(context, body)
    respond(engine, 404, %{"message" => "not found"})

    assert {400, %{"message" => "Incus refused native network configuration at policy"}} =
             await(first)

    initial = snapshot(agent)
    assert [{:bridge, bridge}, {:acl, _acl}, {:policy, bridge}] = initial.posts
    assert initial.project["config"][@access] == @project["config"][@access]

    Agent.update(agent, &%{&1 | policy_mode: :lost})
    assert {503, _} = await(create(context, body))
    uncertain = snapshot(agent)
    assert uncertain.posts == initial.posts ++ [{:policy, bridge}]
    assert uncertain.project["config"][@access] == @project["config"][@access]

    assert {503, _} = await(create(context, body))
    assert snapshot(agent).posts == uncertain.posts

    Agent.update(agent, fn state ->
      update_in(state.networks[bridge], &Map.merge(&1, state.hidden_policy))
    end)

    assert {201, _} = await(create(context, body))
    assert snapshot(agent).posts == uncertain.posts
    assert snapshot(agent).project["config"][@access] == "incusbr0,host-approved,#{bridge}"
  end

  test "a concurrent foreign ACL association is left intact after a policy ETag conflict",
       %{context: context, engine: engine, agent: agent} do
    body = %{"Name" => "ordinary_policy_race"}
    Agent.update(agent, &%{&1 | policy_mode: :acl_race})
    request = create(context, body)
    respond(engine, 404, %{"message" => "not found"})

    assert {503, _} = await(request)
    state = snapshot(agent)
    assert [{:bridge, bridge}, {:acl, _acl}, {:policy, bridge}] = state.posts
    assert state.networks[bridge]["config"]["security.acls"] == "foreign-acl"
    assert state.project["config"][@access] == @project["config"][@access]

    assert {503, _} = await(create(context, body))
    assert snapshot(agent) == state
  end

  test "definitive bridge and ACL rejection can be deliberately retried", %{
    context: context,
    engine: engine,
    agent: agent
  } do
    Agent.update(agent, &%{&1 | bridge_mode: :reject})
    body = %{"Name" => "retry_rejected", "Internal" => true}
    first = create(context, body)
    respond(engine, 404, %{"message" => "not found"})

    assert {400, %{"message" => "Incus refused native network configuration at bridge"}} =
             await(first)

    assert snapshot(agent).project == @project

    Agent.update(agent, &%{&1 | bridge_mode: :normal, acl_mode: :reject})
    second = create(context, body)
    respond(engine, 404, %{"message" => "not found"})

    assert {400, %{"message" => "Incus refused native network configuration at acl"}} =
             await(second)

    assert [{:bridge, refused}, {:bridge, bridge}, {:acl, acl}] = snapshot(agent).posts
    assert refused != bridge
    assert snapshot(agent).project["config"][@access] == @project["config"][@access]

    Agent.update(agent, &%{&1 | acl_mode: :normal})
    assert {201, %{"Id" => id}} = await(create(context, body))
    assert bridge == "ocn-" <> binary_part(id, 0, 10)

    assert snapshot(agent).posts == [
             {:bridge, refused},
             {:bridge, bridge},
             {:acl, acl},
             {:acl, acl},
             {:policy, bridge}
           ]
  end

  test "a definitive ACL delete refusal leaves only owned cleanup to retry", %{
    context: context,
    engine: engine,
    agent: agent
  } do
    id = created(context, engine, %{"Name" => "retry_acl_delete", "Internal" => true})
    bridge = "ocn-" <> binary_part(id, 0, 10)
    acl = bridge <> "-acl"
    Agent.update(agent, &%{&1 | acl_delete_mode: :reject})

    assert {503, _} = await(request(context, "DELETE", "/networks/" <> id))
    pending = snapshot(agent)
    refute Map.has_key?(pending.networks, bridge)
    assert Map.has_key?(pending.acls, acl)
    assert pending.project["config"][@access] == @project["config"][@access]

    Agent.update(agent, &%{&1 | acl_delete_mode: :normal})
    assert {204, nil} = await(request(context, "DELETE", "/networks/retry_acl_delete"))
    assert snapshot(agent).posts == pending.posts ++ [{:delete_acl, acl}]
    assert snapshot(agent).project == @project
  end

  test "native connect and disconnect are refused before a nested mutation", %{
    context: context,
    engine: engine
  } do
    id = created(context, engine, %{"Name" => "requires_live_endpoint"})
    assert_received {:dialed, _}

    for action <- ["connect", "disconnect"] do
      response = await(request(context, "POST", "/networks/#{id}/#{action}"))

      assert {501, %{"message" => "native engine: live native network endpoints are unavailable"}} =
               response
    end

    refute_received {:dialed, _}
  end

  test "delete refuses active endpoints and removes only its scoped bridge, access and ACL", %{
    context: context,
    agent: agent,
    engine: engine
  } do
    id = created(context, engine, %{"Name" => "remove_live", "Internal" => true})
    bridge = "ocn-" <> binary_part(id, 0, 10)
    acl = bridge <> "-acl"
    Agent.update(agent, &put_in(&1.networks[bridge]["used_by"], ["/1.0/instances/live"]))

    assert {403, %{"message" => message}} = await(request(context, "DELETE", "/networks/" <> id))
    assert message =~ "active endpoints"
    current = snapshot(agent)
    assert current.project["config"][@access] == "incusbr0,host-approved,#{bridge}"
    assert Map.has_key?(current.acls, acl)

    Agent.update(agent, &put_in(&1.networks[bridge]["used_by"], []))
    assert {204, nil} = await(request(context, "DELETE", "/networks/remove_live"))

    removed = snapshot(agent)
    assert removed.posts == current.posts ++ [{:delete_bridge, bridge}, {:delete_acl, acl}]
    assert removed.project == @project
    refute Map.has_key?(removed.networks, bridge)
    refute Map.has_key?(removed.acls, acl)
  end

  test "uncertain bridge deletion is observed and never relayed or replayed", %{
    context: context,
    agent: agent,
    engine: engine
  } do
    id = created(context, engine, %{"Name" => "uncertain_remove"})
    bridge = "ocn-" <> binary_part(id, 0, 10)
    Agent.update(agent, &%{&1 | delete_mode: :lost})
    assert {503, _} = await(request(context, "DELETE", "/networks/" <> id))
    pending = snapshot(agent)
    assert List.last(pending.posts) == {:delete_bridge, bridge}
    assert pending.project["config"][@access] == "incusbr0,host-approved,#{bridge}"

    assert {503, _} = await(request(context, "DELETE", "/networks/uncertain_remove"))
    assert snapshot(agent).posts == pending.posts

    Agent.update(agent, &%{&1 | networks: Map.delete(&1.networks, bridge)})
    assert {204, nil} = await(request(context, "DELETE", "/networks/" <> id))
    assert snapshot(agent).posts == pending.posts ++ [{:delete_acl, bridge <> "-acl"}]
    assert snapshot(agent).project == @project
  end

  test "prune merges nested results and removes only matching unused native networks", %{
    context: context,
    agent: agent,
    engine: engine
  } do
    id = created(context, engine, %{"Name" => "eligible", "Labels" => %{"test" => "selected"}})

    busy =
      created(context, engine, %{"Name" => "busy", "Labels" => %{"test" => "selected"}})

    kept =
      created(context, engine, %{"Name" => "unselected", "Labels" => %{"test" => "kept"}})

    names = Enum.map([id, busy, kept], &("ocn-" <> binary_part(&1, 0, 10)))
    [removed_bridge, busy_bridge, kept_bridge] = names

    Agent.update(agent, &put_in(&1.networks[busy_bridge]["used_by"], ["/1.0/instances/live"]))

    filters = URI.encode_www_form(~s({"label":["test=selected"]}))
    prune = request(context, "POST", "/networks/prune?filters=" <> filters)
    {head, ""} = respond(engine, 200, %{"NetworksDeleted" => ["nested"]})
    assert head =~ "POST /networks/prune?"
    assert {200, %{"NetworksDeleted" => ["nested", "eligible"]}} = await(prune)

    state = snapshot(agent)
    refute Map.has_key?(state.networks, removed_bridge)
    assert Map.has_key?(state.networks, busy_bridge)
    assert Map.has_key?(state.networks, kept_bridge)

    assert state.project["config"][@access] ==
             "incusbr0,host-approved,#{busy_bridge},#{kept_bridge}"
  end

  defp seed_legacy_pending(agent, id, bridge, name, step) do
    {network, reservation} = legacy_ordinary(id, bridge, name, "pending")

    key =
      @prefix <> "network_pending." <> Base.encode16(:crypto.hash(:sha256, name), case: :lower)

    Agent.update(agent, fn state ->
      state
      |> put_in([:networks, bridge], network)
      |> put_in([:project, "config", key], Jason.encode!(Map.put(reservation, "step", step)))
    end)
  end

  defp legacy_ordinary(id, bridge, name, phase) do
    created = "2026-12-01T00:00:00Z"
    {:ok, request} = NetworkRequest.decode(Jason.encode!(%{"Name" => name}))
    digest = NetworkRequest.digest(request)
    address = "10.81.0.1/24"
    {:ok, ipam} = NetworkRequest.resolved_ipam(request, address)

    config =
      Map.merge(request.bridge, %{
        "ipv4.address" => address,
        (@prefix <> "id") => id,
        (@prefix <> "name") => name,
        (@prefix <> "owner") => "native",
        (@prefix <> "role") => "network",
        (@prefix <> "phase") => phase,
        (@prefix <> "internal") => "false",
        (@prefix <> "created") => created,
        (@prefix <> "request") => digest,
        (@prefix <> "ipam") => Jason.encode!(ipam)
      })

    network = %{
      "name" => bridge,
      "type" => "bridge",
      "managed" => true,
      "used_by" => [],
      "config" => config
    }

    reservation = %{"id" => id, "name" => name, "digest" => digest, "created" => created}
    {network, reservation}
  end

  defp created(context, engine, body) do
    request = create(context, body)
    respond(engine, 404, %{"message" => "not found"})
    assert {201, %{"Id" => id}} = await(request)
    id
  end

  defp request(context, method, path) do
    Task.async(fn ->
      conn =
        method
        |> Test.conn(path)
        |> Conn.put_private(:opsmaru_containers_peer, context)
        |> Plug.call(Plug.init(host: Host))

      result = if conn.resp_body == "", do: nil, else: Jason.decode!(conn.resp_body)
      {conn.status, result}
    end)
  end

  defp with_target(base, native) do
    target = %{base.target | native: native}
    %{base | target: target, capabilities: %{base.capabilities | target: target}}
  end

  defp create(context, body, host \\ Host) do
    Task.async(fn ->
      encoded = Jason.encode!(body)

      conn =
        "POST"
        |> Test.conn("/networks/create", encoded)
        |> Conn.put_req_header("content-length", Integer.to_string(byte_size(encoded)))
        |> Conn.put_private(:opsmaru_containers_peer, context)
        |> prepare_host(context, host)
        |> Plug.call(Plug.init(host: host))

      {conn.status, Jason.decode!(conn.resp_body)}
    end)
  end

  defp prepare_host(conn, context, EngineFixture.AllowHost),
    do: Conn.put_private(conn, :opsmaru_containers_peer, {context, self()})

  defp prepare_host(conn, _, _), do: conn

  defp await(task), do: Task.await(task, 5_000)
  defp snapshot(agent), do: Agent.get(agent, & &1)

  defp respond(engine, status, response) do
    socket = EngineFixture.accept(engine)
    {head, request_body, _} = EngineFixture.read_request(socket)
    response = Jason.encode!(response)

    :ok =
      :gen_tcp.send(
        socket,
        "HTTP/1.1 #{status} X\r\nContent-Type: application/json\r\n" <>
          "Content-Length: #{byte_size(response)}\r\n\r\n" <> response
      )

    :gen_tcp.close(socket)
    {head, request_body}
  end
end
