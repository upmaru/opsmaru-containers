defmodule Opsmaru.Containers.Docker.CreateReferences do
  @moduledoc false

  alias Jason.OrderedObject
  alias Opsmaru.Containers.Docker.{BindPolicy, EngineRequest}
  alias Opsmaru.Containers.Native.{Networks, Volume, Volumes}

  @builtin_modes [nil, "", "default", "bridge", "host", "none"]

  def resolve(bytes, admission, deadline) do
    with {:ok, decoded} <- Jason.decode(bytes, objects: :ordered_objects),
         {:ok, body} <- BindPolicy.object(decoded),
         {:ok, host} <- BindPolicy.optional_object(BindPolicy.field(body, "hostconfig")),
         {:ok, networking} <-
           BindPolicy.optional_object(BindPolicy.field(body, "networkingconfig")),
         {:ok, networks} <- network_forms(host, networking),
         {:ok, volumes} <- volume_forms(host),
         {:ok, network_refs} <- network_refs(networks, admission, deadline),
         {:ok, volume_refs} <- traverse(volumes, &volume_ref(&1, admission, deadline)) do
      {:ok, network_refs ++ volume_refs}
    else
      {:error, _, _} = error -> error
      _ -> invalid("container configuration")
    end
  end

  defp network_forms(host, networking) do
    with {:ok, mode} <- network_mode(BindPolicy.field(host, "networkmode")),
         {:ok, endpoints} <- endpoint_forms(BindPolicy.field(networking, "endpointsconfig")) do
      forms = if mode, do: [{mode, nil} | endpoints], else: endpoints
      {:ok, Enum.uniq(forms)}
    end
  end

  defp network_mode(mode) when mode in @builtin_modes, do: {:ok, nil}
  defp network_mode("container:" <> _), do: {:ok, nil}
  defp network_mode(mode), do: required_name(mode, "HostConfig.NetworkMode")

  defp endpoint_forms(nil), do: {:ok, []}

  defp endpoint_forms(%OrderedObject{values: fields}) do
    keys = Enum.map(fields, &elem(&1, 0))

    if length(keys) == length(Enum.uniq(keys)) do
      with {:ok, forms} <- traverse(fields, &endpoint_form/1),
           do: {:ok, Enum.reject(forms, &is_nil/1)}
    else
      invalid("NetworkingConfig.EndpointsConfig")
    end
  end

  defp endpoint_forms(_), do: invalid("NetworkingConfig.EndpointsConfig")

  defp endpoint_form({name, config}) do
    with {:ok, name} <- required_name(name, "NetworkingConfig.EndpointsConfig"),
         {:ok, config} <- BindPolicy.object(config) do
      if name in @builtin_modes,
        do: {:ok, nil},
        else: endpoint_id(name, BindPolicy.field(config, "networkid"))
    end
  end

  defp endpoint_id(name, id) when id in [nil, ""], do: {:ok, {name, nil}}

  defp endpoint_id(name, id) do
    with {:ok, id} <- required_name(id, "NetworkingConfig.EndpointsConfig.NetworkID"),
         do: {:ok, {name, id}}
  end

  defp volume_forms(host) do
    with {:ok, binds} <- optional_list(BindPolicy.field(host, "binds"), "HostConfig.Binds"),
         {:ok, mounts} <- optional_list(BindPolicy.field(host, "mounts"), "HostConfig.Mounts"),
         {:ok, binds} <- traverse(binds, &bind_form/1),
         {:ok, mounts} <- traverse(mounts, &mount_form/1) do
      {:ok, (binds ++ mounts) |> Enum.reject(&is_nil/1) |> Enum.uniq()}
    end
  end

  defp bind_form(bind) when is_binary(bind) do
    case String.split(bind, ":", parts: 4) do
      [_] -> {:ok, nil}
      [source, _] -> bind_source(source)
      [source, _, _] -> bind_source(source)
      _ -> invalid("HostConfig.Binds")
    end
  end

  defp bind_form(_), do: invalid("HostConfig.Binds")

  defp bind_source("/" <> _), do: {:ok, nil}
  defp bind_source(source), do: volume_name(source, "HostConfig.Binds")

  defp mount_form(mount) do
    with {:ok, mount} <- BindPolicy.object(mount) do
      case {BindPolicy.field(mount, "type"), BindPolicy.field(mount, "source")} do
        {"volume", source} when source in [nil, ""] -> {:ok, nil}
        {"volume", source} -> volume_name(source, "HostConfig.Mounts.Source")
        _ -> {:ok, nil}
      end
    end
  end

  defp volume_name(name, field),
    do: if(Volume.name?(name), do: {:ok, name}, else: invalid(field))

  defp optional_list(nil, _), do: {:ok, []}
  defp optional_list(items, _) when is_list(items), do: {:ok, items}
  defp optional_list(_, field), do: invalid(field)

  defp required_name(name, field) when is_binary(name) and name != "" do
    if String.trim(name) != "" and not Regex.match?(~r/[[:cntrl:]]/, name),
      do: {:ok, name},
      else: invalid(field)
  end

  defp required_name(_, field), do: invalid(field)

  defp network_refs([], _admission, _deadline), do: {:ok, []}

  defp network_refs(forms, admission, deadline) do
    names =
      forms
      |> Enum.flat_map(fn {name, id} -> if id, do: [name, id], else: [name] end)
      |> Enum.uniq()

    with {:ok, inventory} <- Networks.reference_inventory(admission.context, deadline),
         {:ok, resolved} <- traverse(names, &network_ref(&1, inventory, admission, deadline)),
         lookup = Map.new(resolved, &{&1.reference, &1}),
         {:ok, references} <- traverse(forms, &endpoint_ref(&1, lookup)) do
      {:ok, Enum.uniq(references)}
    end
  end

  defp network_ref(reference, inventory, admission, deadline) do
    with {:ok, nested} <- nested(:network, reference, admission, deadline) do
      choose_network(reference, inventory, nested)
    end
  end

  defp choose_network(reference, inventory, nested) do
    native = Enum.map(inventory.ready, &owned(:network, reference, :native, &1.name, &1.id))
    candidates = if nested, do: [nested | native], else: native
    by_rank = Enum.group_by(candidates ++ inventory.pending, &network_rank(&1, reference))
    rank = Enum.max(Map.keys(by_rank), fn -> 0 end)

    if rank == 0,
      do: {:ok, missing(:network, reference)},
      else: unique_network(Map.fetch!(by_rank, rank), reference)
  end

  defp unique_network(candidates, reference) do
    if Enum.any?(candidates, &(not is_map_key(&1, :engine))),
      do:
        {:error, 503,
         "native engine: network #{inspect(reference, printable_limit: 256)} is being changed"},
      else: confirmed_network(candidates, reference)
  end

  defp confirmed_network([reference], _), do: {:ok, reference}
  defp confirmed_network(_, reference), do: ambiguous(:network, reference)

  defp network_rank(%{id: ref}, ref), do: 3
  defp network_rank(%{name: ref}, ref), do: 2
  defp network_rank(%{id: id}, ref), do: if(String.starts_with?(id, ref), do: 1, else: 0)

  defp endpoint_ref({name, nil}, lookup), do: {:ok, Map.fetch!(lookup, name)}

  defp endpoint_ref({name, id}, lookup) do
    by_name = Map.fetch!(lookup, name)
    by_id = Map.fetch!(lookup, id)

    cond do
      by_name.engine == :missing ->
        {:ok, %{by_id | reference: name}}

      by_id.engine == by_name.engine and by_id.id == by_name.id ->
        {:ok, by_name}

      true ->
        {:error, 400,
         "network #{inspect(name, printable_limit: 256)} (#{by_name.engine}) disagrees with " <>
           "explicit NetworkID #{inspect(id, printable_limit: 256)} (#{by_id.engine})"}
    end
  end

  defp volume_ref(reference, admission, deadline) do
    with {:ok, native} <- Volumes.lookup(admission.context, reference, deadline),
         {:ok, nested} <- nested(:volume, reference, admission, deadline) do
      case {native, nested} do
        {nil, nil} -> {:ok, missing(:volume, reference)}
        {nil, nested} -> {:ok, nested}
        {native, nil} -> {:ok, owned(:volume, reference, :native, native.name, nil)}
        {_, _} -> ambiguous(:volume, reference)
      end
    end
  end

  defp nested(kind, reference, admission, deadline) do
    case nested_request(kind, reference, admission, deadline) do
      {:ok, 404, _} ->
        {:ok, nil}

      {:ok, 200, body} ->
        nested_result(kind, reference, body)

      {:ok, status, _} when kind == :network and status in [400, 409] ->
        ambiguous(kind, reference)

      _ ->
        unavailable(kind, reference)
    end
  end

  defp nested_request(:network, reference, admission, deadline),
    do: Networks.nested_inspect(admission.context, reference, admission.maximum, deadline)

  defp nested_request(:volume, reference, admission, deadline) do
    encoded = URI.encode(reference, &URI.char_unreserved?/1)
    path = "/v#{admission.maximum}/volumes/#{encoded}"
    EngineRequest.json(admission.context, "GET", path, nil, deadline)
  end

  defp nested_result(:volume, reference, %{"Name" => reference}),
    do: {:ok, owned(:volume, reference, :nested, reference, nil)}

  defp nested_result(:network, reference, %{"Id" => id, "Name" => name})
       when is_binary(id) and byte_size(id) > 0 and is_binary(name) and byte_size(name) > 0 do
    result = owned(:network, reference, :nested, name, id)

    if network_rank(result, reference) > 0,
      do: {:ok, result},
      else: unavailable(:network, reference)
  end

  defp nested_result(kind, reference, _), do: unavailable(kind, reference)

  defp missing(kind, reference), do: owned(kind, reference, :missing, nil, nil)

  defp owned(kind, reference, engine, name, id),
    do: %{kind: kind, reference: reference, engine: engine, name: name, id: id}

  defp traverse(values, fun) do
    values
    |> Enum.reduce_while({:ok, []}, fn value, {:ok, acc} ->
      case fun.(value) do
        {:ok, result} -> {:cont, {:ok, [result | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, results} -> {:ok, Enum.reverse(results)}
      error -> error
    end
  end

  defp invalid(field), do: {:error, 400, "Invalid Docker #{field}"}

  defp ambiguous(kind, reference),
    do: {:error, 400, "ambiguous #{kind} reference #{inspect(reference, printable_limit: 256)}"}

  defp unavailable(kind, reference),
    do:
      {:error, 503,
       "Docker engine could not verify #{kind} #{inspect(reference, printable_limit: 256)}"}
end
