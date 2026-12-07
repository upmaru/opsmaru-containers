defmodule Opsmaru.Containers.Native.NetworkRemove do
  @moduledoc false

  alias Opsmaru.Containers.Native.{Listing, NetworkRegistry, Networks}

  @prefix "user.opsmaru.containers."
  @pending @prefix <> "network_removal."
  @access "restricted.networks.access"
  @max_pending 32

  def candidates(context, deadline) do
    if Networks.configured?(context) do
      registry = context.target.native.network_registry

      with {:ok, project} <- NetworkRegistry.project(registry, deadline),
           {:ok, visible} <- Networks.list(context, deadline) do
        pending = pending(project.config)
        ids = MapSet.new(pending, & &1.id)
        {:ok, pending ++ Enum.reject(visible, &MapSet.member?(ids, &1.id))}
      end
    else
      {:ok, []}
    end
  end

  def reference_claims(config) do
    Enum.reduce_while(config, {:ok, []}, fn
      {@pending <> id, encoded}, {:ok, claims} ->
        case decode(encoded, id) do
          {:ok, claim} -> {:cont, {:ok, [Map.take(claim, [:id, :name]) | claims]}}
          :error -> {:halt, unavailable("stored network cleanup cannot be verified")}
        end

      _, acc ->
        {:cont, acc}
    end)
  end

  def reserved_name?(config, name), do: Enum.any?(pending(config), &(&1.name == name))
  def reserved_id?(config, id), do: Map.has_key?(config, key(id))

  def prune_candidates(networks, query) do
    with {:ok, filters} <- Listing.prune_query(query),
         {:ok, until} <- Listing.until(filters["until"], DateTime.utc_now()) do
      {:ok, Enum.filter(networks, &prune?(&1, filters, until))}
    end
  end

  def prune(context, candidates, deadline) do
    for network <- candidates,
        remove(context, network, deadline) == {:ok, 204},
        do: network.name
  end

  def remove(context, network, deadline) do
    registry = context.target.native.network_registry

    NetworkRegistry.serialize(registry, deadline, fn ->
      NetworkRegistry.serialize_endpoints(registry, [network.bridge], deadline, fn ->
        remove_locked(registry, network, deadline)
      end)
    end)
  end

  defp remove_locked(registry, network, deadline) do
    with {:ok, intent, submit?} <- reserve(registry, network, deadline),
         :ok <- remove_bridge(registry, intent, submit?, deadline),
         {:ok, intent, submit_acl?} <- remove_access(registry, intent, deadline),
         :ok <- remove_acl(registry, intent, submit_acl?, deadline),
         {:ok, _} <- finish(registry, intent, deadline) do
      {:ok, 204}
    end
  end

  defp reserve(registry, network, deadline) do
    with {:ok, project} <- NetworkRegistry.project(registry, deadline) do
      case Map.fetch(project.config, key(network.id)) do
        {:ok, encoded} ->
          resumed(encoded, network)

        :error ->
          reserve_new(registry, network, project.config, deadline)
      end
    end
  end

  defp resumed(encoded, network) do
    case decode(encoded, network.id) do
      {:ok, %{name: name} = intent} when name == network.name -> {:ok, intent, false}
      _ -> unavailable("the stored network cleanup identity cannot be verified")
    end
  end

  defp reserve_new(registry, network, config, deadline) do
    with {:ok, bridge, _etag} <- observe_bridge(registry, network, deadline),
         :ok <- unused(bridge, network.name),
         :ok <- keep_restricted(config, network.bridge),
         {:ok, acl} <- owned_acl_name(bridge, network.bridge),
         :ok <- verify_acl_owner(registry, acl, network.id, deadline) do
      intent = Map.merge(Map.take(network, [:id, :name, :bridge]), %{acl: acl, step: "bridge"})

      with {:ok, {intent, submit?}} <-
             NetworkRegistry.update_project(registry, &store_reservation(&1, intent), deadline) do
        {:ok, intent, submit?}
      end
    else
      :missing -> unavailable("the owned Incus bridge disappeared before cleanup")
      error -> error
    end
  end

  defp store_reservation(config, intent) do
    id = key(intent.id)

    with :ok <- keep_restricted(config, intent.bridge),
         false <- Map.has_key?(config, id),
         true <- Enum.count(Map.keys(config), &String.starts_with?(&1, @pending)) < @max_pending do
      {:ok, Map.put(config, id, Jason.encode!(intent)), {intent, true}}
    else
      {:error, _, _} = error -> error
      _ -> unavailable("the network cleanup could not be reserved")
    end
  end

  defp remove_bridge(registry, intent, submit?, deadline) do
    case observe_bridge(registry, intent, deadline) do
      :missing -> :ok
      {:ok, data, _} -> remove_observed_bridge(registry, intent, data, submit?, deadline)
      error -> error
    end
  end

  defp remove_observed_bridge(registry, intent, bridge, true, deadline) do
    case unused(bridge, intent.name) do
      :ok ->
        result = registry.backend.delete_network(registry.client, intent.bridge, deadline)
        observe_bridge_removal(registry, intent, result, deadline)

      error ->
        with {:ok, _} <- finish(registry, intent, deadline), do: error
    end
  end

  defp remove_observed_bridge(_, _intent, _data, false, _),
    do: unavailable("waiting for the reserved Incus bridge deletion")

  defp observe_bridge_removal(registry, intent, result, deadline) do
    case observe_bridge(registry, intent, deadline) do
      :missing ->
        :ok

      {:ok, data, _} when result == :rejected ->
        with {:ok, _} <- finish(registry, intent, deadline),
             :ok <- unused(data, intent.name),
             do: unavailable("Incus refused the network deletion")

      _ ->
        unavailable("waiting for the reserved Incus bridge deletion")
    end
  end

  defp observe_bridge(registry, network, deadline) do
    case registry.backend.get_network(registry.client, network.bridge, deadline) do
      {:ok, %{"name" => name, "type" => "bridge", "managed" => true, "config" => config} = data,
       etag}
      when name == network.bridge ->
        if owned?(config, registry, network.id) and config[@prefix <> "role"] == "network" and
             config[@prefix <> "name"] == network.name,
           do: {:ok, data, etag},
           else: unavailable("the Incus bridge no longer matches its owner")

      :missing ->
        :missing

      _ ->
        unavailable("the Incus bridge cannot be observed for cleanup")
    end
  end

  defp unused(%{"used_by" => []}, _), do: :ok

  defp unused(%{"used_by" => [_ | _]}, name),
    do: {:error, 403, "error while removing network: network #{name} has active endpoints"}

  defp unused(_, _), do: unavailable("the Incus resource references cannot be verified")

  defp owned_acl_name(%{"config" => config}, bridge) do
    case config["security.acls"] do
      value when value in [nil, ""] ->
        if config[@prefix <> "internal"] == "true",
          do: unavailable("the owned internal network ACL cannot be verified"),
          else: {:ok, nil}

      value ->
        if value == bridge <> "-acl",
          do: {:ok, value},
          else: unavailable("the bridge references an unrelated or unverifiable ACL")
    end
  end

  defp verify_acl_owner(_, nil, _, _), do: :ok

  defp verify_acl_owner(registry, name, id, deadline) do
    case registry.backend.get_network_acl(registry.client, name, deadline) do
      {:ok, %{"name" => ^name, "config" => config}, _} ->
        if owned?(config, registry, id),
          do: :ok,
          else: unavailable("the Incus ACL no longer matches its owner")

      _ ->
        unavailable("the owned Incus ACL cannot be verified for cleanup")
    end
  end

  defp remove_access(registry, intent, deadline) do
    with {:ok, {advanced, submit?}} <-
           NetworkRegistry.update_project(
             registry,
             &revoke(&1, intent),
             deadline
           ) do
      {:ok, advanced, submit?}
    end
  end

  defp revoke(config, intent) do
    id = key(intent.id)

    with :ok <- keep_restricted(config, intent.bridge),
         {:ok, stored} <- decode(config[id], intent.id),
         true <- same?(intent, stored) do
      current = NetworkRegistry.access(config)
      next = %{stored | step: "acl"}

      config =
        config
        |> Map.put(@access, current |> Enum.reject(&(&1 == intent.bridge)) |> Enum.join(","))
        |> Map.put(id, Jason.encode!(next))

      {:ok, config, {next, stored.step == "bridge"}}
    else
      {:error, _, _} = error -> error
      _ -> unavailable("the network cleanup reservation changed")
    end
  end

  defp keep_restricted(config, bridge) do
    if Enum.reject(NetworkRegistry.access(config), &(&1 == bridge)) == [],
      do: unavailable("Incus network access would become unrestricted"),
      else: :ok
  end

  defp remove_acl(_, %{acl: nil}, _, _), do: :ok

  defp remove_acl(registry, intent, submit?, deadline) do
    case registry.backend.get_network_acl(registry.client, intent.acl, deadline) do
      :missing -> :ok
      {:ok, acl, _} -> remove_observed_acl(registry, intent, acl, submit?, deadline)
      _ -> unavailable("the Incus ACL cannot be observed for cleanup")
    end
  end

  defp remove_observed_acl(
         registry,
         intent,
         %{"name" => name, "config" => config} = acl,
         true,
         deadline
       )
       when name == intent.acl do
    cond do
      not owned?(config, registry, intent.id) ->
        unavailable("the Incus ACL ownership cannot be verified")

      acl["used_by"] == [] ->
        outcome = registry.backend.delete_network_acl(registry.client, name, deadline)
        observe_acl_removal(registry, intent, outcome, deadline)

      true ->
        rearm_acl(registry, intent, deadline)
    end
  end

  defp remove_observed_acl(_, _, _, _, _),
    do: unavailable("waiting for the owned Incus ACL deletion")

  defp observe_acl_removal(registry, intent, outcome, deadline) do
    case registry.backend.get_network_acl(registry.client, intent.acl, deadline) do
      :missing ->
        :ok

      {:ok, %{"name" => name, "config" => config}, _}
      when outcome == :rejected and name == intent.acl ->
        if owned?(config, registry, intent.id),
          do: rearm_acl(registry, intent, deadline),
          else: unavailable("the Incus ACL ownership cannot be verified")

      _ ->
        unavailable("waiting for the owned Incus ACL deletion")
    end
  end

  defp rearm_acl(registry, intent, deadline) do
    with {:ok, _} <- NetworkRegistry.update_project(registry, &rewind_acl(&1, intent), deadline) do
      unavailable("Incus refused the owned ACL deletion or the ACL is still referenced")
    end
  end

  defp rewind_acl(config, intent) do
    id = key(intent.id)

    with {:ok, %{step: "acl"} = stored} <- decode(config[id], intent.id),
         true <- same?(intent, stored) do
      {:ok, Map.put(config, id, Jason.encode!(%{stored | step: "bridge"})), :rearmed}
    else
      _ -> unavailable("the network cleanup reservation changed")
    end
  end

  defp owned?(config, registry, id) when is_map(config),
    do: config[@prefix <> "owner"] == registry.project and config[@prefix <> "id"] == id

  defp owned?(_, _, _), do: false

  defp finish(registry, intent, deadline) do
    NetworkRegistry.update_project(
      registry,
      fn config ->
        id = key(intent.id)

        with {:ok, stored} <- decode(config[id], intent.id),
             true <- same?(intent, stored) do
          {:ok, Map.delete(config, id), :done}
        else
          _ -> unavailable("the network cleanup reservation changed")
        end
      end,
      deadline
    )
  end

  defp pending(config) do
    for {@pending <> id, encoded} <- config,
        {:ok, intent} <- [decode(encoded, id)],
        do: intent
  end

  defp decode(encoded, id) when is_binary(encoded) and is_binary(id) do
    case Jason.decode(encoded) do
      {:ok, %{"id" => ^id, "name" => name, "bridge" => bridge, "acl" => acl, "step" => step}}
      when is_binary(name) and byte_size(name) in 1..255 and step in ["bridge", "acl"] ->
        intent = %{id: id, name: name, bridge: bridge, acl: acl, step: step}
        if valid_intent?(intent), do: {:ok, intent}, else: :error

      _ ->
        :error
    end
  end

  defp decode(_, _), do: :error

  defp valid_intent?(%{id: id, bridge: bridge, acl: acl}),
    do:
      Regex.match?(~r/\A[0-9a-f]{64}\z/, id) and bridge == "ocn-" <> binary_part(id, 0, 10) and
        (is_nil(acl) or acl == bridge <> "-acl")

  defp same?(a, b), do: Map.drop(a, [:step]) == Map.drop(b, [:step])

  defp prune?(%{step: _}, filters, _), do: map_size(filters) == 0

  defp prune?(network, filters, until) do
    case DateTime.from_iso8601(network.created) do
      {:ok, created, _} ->
        Networks.labels_match?(network.labels, filters["label"] || []) and
          not Enum.any?(filters["label!"] || [], &Networks.labels_match?(network.labels, [&1])) and
          (is_nil(until) or DateTime.compare(created, until) == :lt)

      _ ->
        false
    end
  end

  defp key(id), do: @pending <> id
  defp unavailable(message), do: {:error, 503, "native engine: #{message}"}
end
