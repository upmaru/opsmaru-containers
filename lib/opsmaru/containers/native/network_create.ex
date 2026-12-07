defmodule Opsmaru.Containers.Native.NetworkCreate do
  @moduledoc false

  alias Opsmaru.Containers.Context
  alias Opsmaru.Containers.Docker.EngineRequest

  alias Opsmaru.Containers.Native.{
    Events,
    NetworkRegistry,
    NetworkRemove,
    NetworkRequest,
    Networks
  }

  @prefix "user.opsmaru.containers."
  @pending @prefix <> "network_pending."
  @allowlist "restricted.networks.access"
  @max_pending 32

  def create(context, body, maximum, deadline) do
    with {:ok, registry} <- registry(context),
         {:ok, request} <- NetworkRequest.decode(body, Context.compose_placement?(context)) do
      operation = fn -> provision(registry, context, request, maximum, deadline) end

      Events.with_activity(context, deadline, fn ->
        NetworkRegistry.serialize(registry, deadline, operation)
      end)
    end
  end

  def check_nested(context, body, fun, deadline) do
    with {:ok, registry} <- registry(context),
         {:ok, %{"Name" => name}} when is_binary(name) and name != "" <-
           NetworkRequest.fields(body, Context.compose_placement?(context)) do
      NetworkRegistry.serialize(registry, deadline, fn ->
        nested_create(registry, name, deadline, fun)
      end)
    else
      _ -> fun.()
    end
  end

  defp nested_create(registry, name, deadline, fun) do
    with :ok <- check_name(registry, name, deadline), do: fun.()
  end

  defp check_name(registry, name, deadline) do
    with {:ok, project} <- NetworkRegistry.project(registry, deadline),
         false <- Map.has_key?(project.config, reservation_key(name)),
         false <- NetworkRemove.reserved_name?(project.config, name),
         {:ok, false} <- Networks.claimed?(registry, name, deadline) do
      :ok
    else
      truthy when truthy in [true, {:ok, true}] -> conflict(name)
      error -> error
    end
  end

  def reserved?(context, reference, deadline) do
    if Networks.configured?(context) do
      with {:ok, registry} <- registry(context),
           {:ok, project} <- NetworkRegistry.project(registry, deadline) do
        {:ok, Enum.any?(project.config, &matches_reservation?(&1, reference))}
      end
    else
      {:ok, false}
    end
  end

  def reference_claims(config) do
    Enum.reduce_while(config, {:ok, []}, fn
      {@pending <> _ = key, encoded}, {:ok, claims} ->
        case reference_claim(key, encoded) do
          {:ok, claim} -> {:cont, {:ok, [claim | claims]}}
          :error -> {:halt, unavailable("stored network reservation cannot be verified")}
        end

      _, acc ->
        {:cont, acc}
    end)
  end

  defp reference_claim(key, encoded) when is_binary(encoded) do
    with {:ok, %{"name" => name}} when is_binary(name) <- Jason.decode(encoded),
         true <- reservation_key(name) == key,
         {:ok, claim} <- decode(encoded, name) do
      {:ok, Map.take(claim, [:id, :name])}
    else
      _ -> :error
    end
  end

  defp reference_claim(_, _), do: :error

  defp matches_reservation?({@pending <> _key, encoded}, reference) when is_binary(encoded) do
    case Jason.decode(encoded) do
      {:ok, %{"name" => name, "id" => id}} -> reference in [name, id]
      _ -> false
    end
  end

  defp matches_reservation?(_, _), do: false

  defp registry(%{target: %{native: %{network_registry: %NetworkRegistry{} = registry}}}),
    do: {:ok, registry}

  defp registry(_), do: unavailable("network registry is not configured")

  defp provision(registry, context, request, maximum, deadline) do
    key = reservation_key(request.name)
    digest = NetworkRequest.digest(request)

    with {:ok, project} <- NetworkRegistry.project(registry, deadline),
         {:ok, reservation, new?} <-
           reserve(registry, project.config, context, request, key, digest, maximum, deadline),
         {:ok, bridge} <- await_bridge(registry, request, reservation, key, new?, deadline),
         {:ok, ipam} <-
           NetworkRequest.resolved_ipam(request, bridge.data["config"]["ipv4.address"]),
         :ok <- await_acl(registry, request, reservation, bridge, ipam, key, deadline),
         :ok <-
           await_network_policy(registry, request, reservation, bridge.name, ipam, key, deadline),
         {:ok, _} <- grant(registry, bridge.name, reservation, key, deadline),
         {:ok, verified} <- NetworkRegistry.project(registry, deadline),
         :ok <- verify_grant(verified.config, bridge.name, key) do
      {:ok, 201, %{"Id" => reservation.id, "Warning" => ""}}
    end
  end

  defp reserve(registry, config, context, request, key, digest, maximum, deadline) do
    case Map.fetch(config, key) do
      {:ok, encoded} ->
        with {:ok, reservation} <- decode(encoded, request.name),
             true <- reservation.digest == digest do
          {:ok, reservation, false}
        else
          false -> conflict(request.name)
          _ -> unavailable("stored network reservation cannot be verified")
        end

      :error ->
        if NetworkRemove.reserved_name?(config, request.name),
          do: conflict(request.name),
          else: new_reservation(registry, context, request, key, digest, maximum, deadline)
    end
  end

  defp new_reservation(registry, context, request, key, digest, maximum, deadline) do
    with {:ok, false} <- Networks.claimed?(registry, request.name, deadline),
         :ok <- nested_available(context, request.name, maximum, deadline) do
      reservation = %{
        id: Base.encode16(:crypto.strong_rand_bytes(32), case: :lower),
        digest: digest,
        name: request.name,
        created: DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601(),
        step: "bridge"
      }

      case reserve_new(registry, key, reservation, deadline) do
        {:ok, fresh} -> {:ok, reservation, fresh}
        error -> error
      end
    else
      {:ok, true} -> conflict(request.name)
      error -> error
    end
  end

  defp reserve_new(registry, key, reservation, deadline) do
    NetworkRegistry.update_project(
      registry,
      fn config ->
        cond do
          Map.has_key?(config, key) or NetworkRemove.reserved_name?(config, reservation.name) ->
            conflict(reservation.name)

          Enum.count(Map.keys(config), &String.starts_with?(&1, @pending)) >= @max_pending ->
            unavailable("too many unconfirmed network creates for the workload project")

          true ->
            {:ok, Map.put(config, key, Jason.encode!(reservation)), true}
        end
      end,
      deadline
    )
  end

  defp nested_available(context, name, maximum, deadline) do
    encoded = URI.encode(name, &URI.char_unreserved?/1)

    case EngineRequest.json(context, "GET", "/v#{maximum}/networks/#{encoded}", nil, deadline) do
      {:ok, 404, _} -> :ok
      {:ok, 200, %{"Name" => ^name}} -> conflict(name)
      {:ok, 200, _} -> :ok
      {:ok, status, _} when status in [400, 409] -> conflict(name)
      _ -> unavailable("Docker engine is not ready")
    end
  end

  defp await_bridge(registry, request, reservation, key, new?, deadline) do
    bridge = bridge_name(reservation.id)
    outcome = maybe_create_bridge(registry, request, reservation, bridge, new?, deadline)

    case registry.backend.get_network(registry.client, bridge, deadline) do
      {:ok, data, _etag} ->
        if owned_bridge?(data, registry.project, reservation, bridge) and
             requested_bridge?(request.bridge, data["config"]),
           do: {:ok, %{name: bridge, data: data}},
           else: unavailable("the reserved Incus bridge cannot be verified")

      :missing when outcome == :rejected ->
        recover_rejection(registry, key, reservation, "bridge", nil, deadline)

      _ ->
        unavailable("waiting for the reserved Incus bridge")
    end
  end

  defp maybe_create_bridge(_, _, _, _, false, _), do: :observing

  defp maybe_create_bridge(registry, request, reservation, bridge, true, deadline) do
    config =
      request.bridge
      |> Map.merge(ownership(registry.project, reservation))
      |> Map.merge(%{
        (@prefix <> "role") => "network",
        (@prefix <> "phase") => "pending",
        (@prefix <> "name") => request.name,
        (@prefix <> "created") => reservation.created,
        (@prefix <> "internal") => to_string(request.internal),
        (@prefix <> "labels") => Jason.encode!(request.labels),
        (@prefix <> "options") => Jason.encode!(request.options)
      })

    # Always read the exact resource next. Even a malformed success envelope
    # or a lost reply cannot cause this POST to be sent a second time.
    registry.backend.create_network(
      registry.client,
      %{"name" => bridge, "type" => "bridge", "config" => config},
      deadline
    )
  end

  defp await_acl(registry, request, reservation, bridge, ipam, key, deadline) do
    name = acl_name(bridge.name)
    desired = acl(registry, reservation, name, NetworkRequest.subnet(ipam), request.internal)

    with true <- compatible_acl?(bridge.data, name),
         {:ok, admitted?} <- advance(registry, key, reservation, "acl", deadline) do
      outcome =
        if admitted?,
          do: registry.backend.create_network_acl(registry.client, desired, deadline),
          else: :observing

      observe_acl(registry, desired, reservation, key, outcome, deadline)
    else
      false -> unavailable("Incus bridge #{bridge.name} references a different ACL")
      error -> error
    end
  end

  defp observe_acl(registry, desired, reservation, key, outcome, deadline) do
    case registry.backend.get_network_acl(registry.client, desired["name"], deadline) do
      {:ok, data, _} ->
        if owned_acl?(data, desired),
          do: :ok,
          else:
            unavailable(
              "the reserved Incus ACL cannot be verified for #{bridge_name(reservation.id)}"
            )

      :missing when outcome == :rejected ->
        recover_rejection(registry, key, reservation, "acl", "bridge", deadline)

      :missing when reservation.step == "policy" ->
        unavailable(
          "Incus bridge #{bridge_name(reservation.id)} is missing its reserved ACL. Reconcile the bridge before retrying"
        )

      _ ->
        unavailable("waiting for the reserved Incus bridge ACL on #{bridge_name(reservation.id)}")
    end
  end

  defp recover_rejection(registry, key, reservation, rejected_step, previous_step, deadline) do
    with {:ok, _} <-
           NetworkRegistry.update_project(
             registry,
             &rewind(&1, key, reservation, rejected_step, previous_step),
             deadline
           ) do
      {:error, 400, "Incus refused native network configuration at #{rejected_step}"}
    end
  end

  defp rewind(config, key, reservation, step, previous) do
    with {:ok, %{step: ^step} = current} <- decode(config[key], reservation.name),
         true <- same_reservation?(current, reservation) do
      config =
        if previous,
          do: Map.put(config, key, Jason.encode!(%{current | step: previous})),
          else: Map.delete(config, key)

      {:ok, config, :recovered}
    else
      _ -> unavailable("the network reservation changed")
    end
  end

  def endpoint_pool(registry, network, workload, deadline) do
    with true <- network.bridge in NetworkRegistry.access(workload),
         false <- NetworkRemove.reserved_id?(workload, network.id),
         {:ok, %{"config" => config} = bridge, _} <-
           registry.backend.get_network(registry.client, network.bridge, deadline),
         ^network <- Networks.owned(bridge, registry.project),
         true <- restricted_references?(bridge["used_by"], registry.project),
         {:ok, pool} <- NetworkRequest.endpoint_pool(network.ipam, config),
         policy =
           Map.delete(policy(network.bridge, network.ipam, network.internal), @prefix <> "ipam"),
         true <- requested_bridge?(policy, config),
         true <- qualified_bridge?(config, network.internal),
         digest when is_binary(digest) <- config[@prefix <> "request"],
         true <- Regex.match?(~r/\A[0-9a-f]{64}\z/, digest),
         expected =
           acl(
             registry,
             %{id: network.id, digest: digest},
             acl_name(network.bridge),
             NetworkRequest.subnet(network.ipam),
             network.internal
           ),
         {:ok, current_acl, _} <-
           registry.backend.get_network_acl(registry.client, expected["name"], deadline),
         true <- owned_acl?(current_acl, expected) do
      {:ok, pool}
    else
      _ -> unavailable("the current policy for network #{network.name} cannot be verified")
    end
  end

  defp restricted_references?(references, project) when is_list(references) do
    Enum.all?(references, fn
      reference when is_binary(reference) ->
        case URI.new(reference) do
          {:ok, %URI{scheme: nil, host: nil, path: path, query: query}}
          when is_binary(path) and is_binary(query) ->
            String.starts_with?(path, ["/1.0/instances/", "/1.0/profiles/"]) and
              URI.decode_query(query)["project"] == project

          _ ->
            false
        end

      _ ->
        false
    end)
  end

  defp restricted_references?(_, _), do: false

  defp qualified_bridge?(config, internal?) do
    config["ipv4.routing"] == "true" and
      config["ipv4.nat"] == to_string(not internal?) and
      config["ipv6.address"] == "none" and
      config["ipv4.dhcp"] in [nil, "", "true"] and
      config["bridge.driver"] in [nil, "", "native"] and
      config["bridge.external_interfaces"] in [nil, ""] and
      config["ipv4.routes"] in [nil, ""]
  end

  defp policy(name, ipam, internal?) do
    %{
      (@prefix <> "phase") => "ready",
      (@prefix <> "ipam") => Jason.encode!(ipam),
      "security.acls" => acl_name(name),
      "security.acls.default.ingress.action" => "reject",
      "security.acls.default.egress.action" => if(internal?, do: "reject", else: "allow")
    }
  end

  defp await_network_policy(registry, request, reservation, name, ipam, key, deadline) do
    desired = policy(name, ipam, request.internal)

    with {:ok, data, etag} <- registry.backend.get_network(registry.client, name, deadline),
         true <- owned_bridge?(data, registry.project, reservation, name),
         true <- compatible_acl?(data, desired["security.acls"]),
         {:ok, admitted?} <- advance(registry, key, reservation, "policy", deadline) do
      outcome =
        if admitted?,
          do:
            update_verified_network(registry, reservation, name, data, etag, desired, deadline, 3),
          else: :observing

      policy_result(registry, reservation, name, desired, key, outcome, deadline)
    else
      {:error, _, _} = error -> error
      _ -> unavailable("the reserved bridge's policy cannot be verified for #{name}")
    end
  end

  defp policy_result(registry, reservation, name, desired, key, outcome, deadline) do
    case verify_policy(registry, reservation, name, desired, deadline) do
      :ok ->
        :ok

      {:pending, :owned} when outcome in [:rejected, :precondition] ->
        recover_rejection(registry, key, reservation, "policy", "acl", deadline)

      _ ->
        unavailable("waiting for verified Incus network policy on #{name}")
    end
  end

  defp verify_policy(registry, reservation, name, desired, deadline) do
    with {:ok, %{"config" => config} = observed, _etag} <-
           registry.backend.get_network(registry.client, name, deadline),
         true <- owned_bridge?(observed, registry.project, reservation, name) do
      cond do
        requested_bridge?(desired, config) -> :ok
        config[@prefix <> "phase"] == "pending" -> {:pending, :owned}
        true -> :unconfirmed
      end
    end
  end

  defp update_verified_network(registry, reservation, name, data, etag, desired, deadline, tries) do
    body =
      Map.take(data, ["description"])
      |> Map.put("config", Map.merge(data["config"], desired))

    case registry.backend.update_network(registry.client, name, body, etag, deadline) do
      :precondition when tries > 1 ->
        with {:ok, fresh, fresh_etag} <-
               registry.backend.get_network(registry.client, name, deadline),
             true <- owned_bridge?(fresh, registry.project, reservation, name),
             true <- compatible_acl?(fresh, desired["security.acls"]) do
          update_verified_network(
            registry,
            reservation,
            name,
            fresh,
            fresh_etag,
            desired,
            deadline,
            tries - 1
          )
        end

      outcome ->
        outcome
    end
  end

  defp advance(registry, key, reservation, desired, deadline) do
    NetworkRegistry.update_project(
      registry,
      fn config ->
        with {:ok, current} <- decode(config[key], reservation.name),
             true <- same_reservation?(current, reservation) do
          advance_step(config, key, current, desired)
        else
          _ -> unavailable("the network reservation changed")
        end
      end,
      deadline
    )
  end

  defp advance_step(config, key, current, desired) do
    offset = step(desired) - step(current.step)

    cond do
      offset <= 0 ->
        {:ok, config, false}

      offset == 1 ->
        {:ok, Map.put(config, key, Jason.encode!(%{current | step: desired})), true}

      true ->
        unavailable("the reserved network stage cannot be verified")
    end
  end

  defp grant(registry, name, reservation, key, deadline) do
    NetworkRegistry.update_project(
      registry,
      fn config ->
        with {:ok, current} <- decode(config[key], reservation.name),
             true <- same_reservation?(current, reservation),
             "policy" <- current.step do
          access = NetworkRegistry.access(config)

          next =
            config
            |> Map.put(@allowlist, Enum.join(Enum.uniq(access ++ [name]), ","))
            |> Map.delete(key)

          {:ok, next, :granted}
        else
          _ -> unavailable("the network reservation changed before granting access")
        end
      end,
      deadline
    )
  end

  defp verify_grant(config, bridge, key) do
    if bridge in NetworkRegistry.access(config) and not Map.has_key?(config, key),
      do: :ok,
      else: unavailable("waiting for a verified Incus network access grant")
  end

  defp requested_bridge?(expected, config) when is_map(config) do
    Enum.all?(expected, fn
      {"ipv4.address", "auto"} ->
        is_binary(config["ipv4.address"]) and config["ipv4.address"] != "auto"

      {key, value} ->
        config[key] == value
    end)
  end

  defp requested_bridge?(_, _), do: false

  defp owned_bridge?(
         %{"managed" => true, "type" => "bridge", "name" => name, "config" => config},
         owner,
         reservation,
         name
       ) do
    ownership(owner, reservation)
    |> Map.put(@prefix <> "role", "network")
    |> requested_bridge?(config)
  end

  defp owned_bridge?(_, _, _, _), do: false

  defp ownership(owner, reservation) do
    %{
      (@prefix <> "owner") => owner,
      (@prefix <> "id") => reservation.id,
      (@prefix <> "request") => reservation.digest
    }
  end

  defp compatible_acl?(%{"config" => config}, name),
    do: config["security.acls"] in [nil, "", name]

  defp acl(registry, reservation, name, subnet, internal?) do
    egress =
      if internal?,
        do: [%{"action" => "allow", "destination" => subnet, "state" => "enabled"}],
        else: []

    %{
      "name" => name,
      "config" => ownership(registry.project, reservation),
      "ingress" => [%{"action" => "allow", "source" => subnet, "state" => "enabled"}],
      "egress" => egress
    }
  end

  defp owned_acl?(
         %{"name" => name, "config" => config, "ingress" => ingress, "egress" => egress},
         %{"name" => name} = expected
       ) do
    requested_bridge?(expected["config"], config) and
      rules_match?(ingress, expected["ingress"]) and
      rules_match?(egress, expected["egress"])
  end

  defp owned_acl?(_, _), do: false

  defp rules_match?(observed, []) when observed in [nil, []], do: true

  defp rules_match?([rule], [expected]) do
    requested_bridge?(expected, rule) and
      Enum.all?(
        ~w(source destination protocol source_port destination_port icmp_type icmp_code),
        fn key ->
          Map.has_key?(expected, key) or Map.get(rule, key) in [nil, ""]
        end
      )
  end

  defp rules_match?(_, _), do: false

  defp decode(encoded, name) when is_binary(encoded) do
    case Jason.decode(encoded) do
      {:ok, %{"id" => id, "digest" => digest, "name" => ^name, "step" => step, "created" => time}}
      when is_binary(id) and byte_size(id) == 64 and is_binary(digest) and byte_size(digest) == 64 and
             step in ["bridge", "acl", "policy"] and is_binary(time) ->
        if Regex.match?(~r/\A[0-9a-f]{64}\z/, id),
          do: {:ok, %{id: id, digest: digest, name: name, step: step, created: time}},
          else: :error

      _ ->
        :error
    end
  end

  defp decode(_, _), do: :error

  defp same_reservation?(a, b), do: Map.delete(a, :step) == Map.delete(b, :step)
  defp step("bridge"), do: 0
  defp step("acl"), do: 1
  defp step("policy"), do: 2
  defp bridge_name(id), do: "ocn-" <> binary_part(id, 0, 10)
  defp acl_name(bridge), do: bridge <> "-acl"

  defp reservation_key(name),
    do: @pending <> Base.encode16(:crypto.hash(:sha256, name), case: :lower)

  defp conflict(name), do: {:error, 409, "network with name #{name} already exists"}
  defp unavailable(message), do: {:error, 503, "native engine: #{message}"}
end
