defmodule Opsmaru.Containers.Native.Networks do
  @moduledoc false

  alias Opsmaru.Containers.Docker.{EngineRequest, Query}
  alias Opsmaru.Containers.Native.{NetworkCreate, NetworkRegistry, NetworkRemove}

  @key "user.opsmaru.containers."
  @filters ~w(driver id label name scope type)

  def configured?(%{target: %{native: %{network_registry: %NetworkRegistry{}}}}), do: true
  def configured?(_), do: false

  def list(%{target: %{native: %{network_registry: %NetworkRegistry{} = registry}}}, deadline) do
    with {:ok, project, networks} <- snapshot(registry, deadline) do
      {:ok, visible(networks, registry.project, NetworkRegistry.access(project))}
    end
  end

  def list(_, _), do: {:ok, []}

  def reference_inventory(
        %{target: %{native: %{network_registry: %NetworkRegistry{} = registry}}},
        deadline
      ) do
    with {:ok, project, networks} <- snapshot(registry, deadline),
         {:ok, creates} <- NetworkCreate.reference_claims(project),
         {:ok, removals} <- NetworkRemove.reference_claims(project) do
      ready = visible(networks, registry.project, NetworkRegistry.access(project))
      visible_ids = MapSet.new(ready, & &1.id)
      unready = unready_bridges(networks, registry.project, visible_ids)
      {:ok, %{ready: ready, pending: creates ++ removals ++ unready}}
    end
  end

  def reference_inventory(_, _), do: {:ok, %{ready: [], pending: []}}

  defp snapshot(registry, deadline) do
    with {:ok, project} <- NetworkRegistry.workload(registry, deadline),
         {:ok, networks} <- registry.backend.list_networks(registry.client, deadline) do
      {:ok, project, networks}
    else
      {:error, status, message} -> {:error, status, message}
      _ -> {:error, 503, "native engine: Incus networks are not available"}
    end
  end

  defp visible(networks, owner, access) do
    for network <- networks,
        parsed = owned(network, owner),
        parsed.bridge in access,
        do: parsed
  end

  defp unready_bridges(networks, owner, visible_ids) do
    for %{"config" => %{(@key <> "name") => name, (@key <> "id") => id}} = network <- networks,
        is_binary(name),
        not MapSet.member?(visible_ids, id),
        claim?(network, owner, name),
        do: %{id: id, name: name}
  end

  def claimed?(%NetworkRegistry{} = registry, name, deadline) do
    case registry.backend.list_networks(registry.client, deadline) do
      {:ok, bridges} -> {:ok, Enum.any?(bridges, &claim?(&1, registry.project, name))}
      _ -> {:error, 503, "native engine: Incus networks are not available"}
    end
  end

  defp claim?(
         %{
           "managed" => true,
           "type" => "bridge",
           "name" => bridge,
           "config" => %{
             "user.opsmaru.containers.role" => "network",
             "user.opsmaru.containers.owner" => owner,
             "user.opsmaru.containers.name" => name,
             "user.opsmaru.containers.id" => id
           }
         },
         owner,
         name
       ),
       do: valid_id?(id, bridge)

  defp claim?(_, _, _), do: false

  defp valid_id?(id, bridge),
    do:
      is_binary(id) and Regex.match?(~r/\A[0-9a-f]{64}\z/, id) and
        bridge == "ocn-" <> binary_part(id, 0, 10)

  @doc false
  def owned(
        %{"managed" => true, "type" => "bridge", "name" => bridge, "config" => config},
        owner
      ) do
    with %{
           "user.opsmaru.containers.role" => "network",
           "user.opsmaru.containers.phase" => "ready",
           "user.opsmaru.containers.owner" => ^owner,
           "user.opsmaru.containers.id" => id,
           "user.opsmaru.containers.name" => name,
           "user.opsmaru.containers.created" => created
         } <- config,
         true <- valid_id?(id, bridge),
         true <- is_binary(name) and byte_size(name) in 1..255,
         true <- is_binary(created),
         {:ok, labels} <- object(Map.get(config, @key <> "labels", "{}")),
         {:ok, options} <- object(Map.get(config, @key <> "options", "{}")),
         {:ok, %{"Driver" => "default", "Config" => configured} = ipam} when is_list(configured) <-
           object(Map.get(config, @key <> "ipam", "{}")),
         {:ok, _, _} <- DateTime.from_iso8601(created) do
      %{
        id: id,
        name: name,
        bridge: bridge,
        created: created,
        labels: labels,
        options: options,
        ipam: ipam,
        internal: config[@key <> "internal"] == "true",
        ipv4: enabled?(config["ipv4.address"]),
        ipv6: enabled?(config["ipv6.address"])
      }
    else
      _ -> nil
    end
  end

  def owned(_, _), do: nil

  defp object(value) when is_binary(value) do
    case Jason.decode(value) do
      {:ok, %{} = object} -> {:ok, object}
      _ -> :error
    end
  end

  defp object(_), do: :error

  defp enabled?(address), do: is_binary(address) and address not in ["", "none"]

  def response(network) do
    %{
      "Id" => network.id,
      "Name" => network.name,
      "Created" => network.created,
      "Scope" => "local",
      "Driver" => "bridge",
      "EnableIPv4" => network.ipv4,
      "EnableIPv6" => network.ipv6,
      "IPAM" => network.ipam,
      "Internal" => network.internal,
      "Attachable" => false,
      "Ingress" => false,
      "ConfigOnly" => false,
      "ConfigFrom" => %{"Network" => ""},
      "Options" => network.options,
      "Labels" => network.labels
    }
  end

  def entries(networks, query) do
    with {:ok, filters} <- filters(Query.decode(query)["filters"]) do
      {:ok, for(network <- networks, matches?(network, filters), do: response(network))}
    end
  end

  defp filters(nil), do: {:ok, %{}}

  defp filters(raw) do
    with {:ok, %{} = fields} <- Jason.decode(raw),
         :ok <- supported(Map.keys(fields)) do
      Enum.reduce_while(fields, {:ok, %{}}, &decode_filter/2)
    else
      {:error, _, _} = error -> error
      _ -> {:error, 400, "Invalid filters"}
    end
  end

  defp decode_filter({key, values}, {:ok, filters}) do
    case filter_values(values) do
      {:ok, values} -> {:cont, {:ok, Map.put(filters, key, values)}}
      :error -> {:halt, {:error, 400, "Invalid filter #{key}"}}
    end
  end

  defp supported(keys) do
    case keys -- @filters do
      [] -> :ok
      [key | _] -> {:error, 400, "Invalid filter #{key}"}
    end
  end

  defp filter_values(values) when is_list(values) do
    if Enum.all?(values, &is_binary/1), do: {:ok, values}, else: :error
  end

  defp filter_values(%{} = values) do
    if Enum.all?(values, fn {_, enabled} -> is_boolean(enabled) end),
      do: {:ok, for({value, true} <- values, do: value)},
      else: :error
  end

  defp filter_values(_), do: :error

  defp matches?(network, filters) do
    Enum.all?(filters, fn
      {_, []} -> true
      {"label", labels} -> labels_match?(network.labels, labels)
      {key, values} -> Enum.any?(values, &matches?(network, key, &1))
    end)
  end

  defp matches?(_, "driver", value), do: value == "bridge"
  defp matches?(_, "scope", value), do: value == "local"
  defp matches?(_, "type", value), do: value == "custom"
  defp matches?(network, "id", value), do: String.starts_with?(network.id, value)

  defp matches?(network, "name", value) do
    network.name == value or
      case Regex.compile(value) do
        {:ok, pattern} -> Regex.match?(pattern, network.name)
        {:error, _} -> false
      end
  end

  def labels_match?(labels, filters), do: Enum.all?(filters, &label?(labels, &1))

  defp label?(labels, query) do
    case String.split(query, "=", parts: 2) do
      [key] -> Map.has_key?(labels, key)
      [key, value] -> Map.get(labels, key) == value
    end
  end

  def resolve(networks, context, reference, maximum, deadline) do
    cond do
      network = Enum.find(networks, &(&1.id == reference)) ->
        {:network, network}

      network = Enum.find(networks, &(&1.name == reference)) ->
        if Regex.match?(~r/\A[0-9a-f]{64}\z/, reference),
          do: exact_network_name(network, context, reference, maximum, deadline),
          else: {:network, network}

      reference == "" ->
        :nested

      matches = Enum.filter(networks, &String.starts_with?(&1.id, reference)) ->
        resolve_prefix(matches, context, reference, maximum, deadline)
    end
  end

  defp exact_network_name(network, context, reference, maximum, deadline) do
    case nested_inspect(context, reference, maximum, deadline) do
      {:ok, 200, %{"Id" => ^reference}} -> :nested
      {:ok, 200, %{"Id" => _}} -> {:network, network}
      {:ok, 404, _} -> {:network, network}
      _ -> {:error, 503, "Docker engine is not ready"}
    end
  end

  defp resolve_prefix([], _, _, _, _), do: :nested

  defp resolve_prefix(matches, context, reference, maximum, deadline) do
    case nested_inspect(context, reference, maximum, deadline) do
      {:ok, 404, _} ->
        case matches do
          [network] -> {:network, network}
          _ -> ambiguous(reference)
        end

      {:ok, 200, %{"Id" => id, "Name" => name}} when id == reference or name == reference ->
        :nested

      {:ok, status, _} when status in [200, 400, 409] ->
        ambiguous(reference)

      _ ->
        {:error, 503, "Docker engine is not ready"}
    end
  end

  @doc false
  def nested_inspect(context, reference, maximum, deadline) do
    encoded = URI.encode(reference, &URI.char_unreserved?/1)
    EngineRequest.json(context, "GET", "/v#{maximum}/networks/#{encoded}", nil, deadline)
  end

  defp ambiguous(reference),
    do: {:error, 400, "multiple IDs found with provided prefix: #{reference}"}
end
