defmodule Opsmaru.Containers.Native.Volumes do
  @moduledoc false

  alias Opsmaru.Containers.Docker.{EngineRequest, Version}
  alias Opsmaru.Containers.Native.{Events, Networks, Volume}

  @list_filters ~w(name driver label dangling)
  @prune_filters ~w(all label label!)
  @true_values ~w(1 t T true TRUE True)
  @false_values ~w(0 f F false FALSE False)

  def configured?(%{target: %{native: %{storage_pool: pool}}}) when is_binary(pool), do: true
  def configured?(_), do: false

  def create(context, fields, maximum, deadline) do
    with :ok <- local_driver(fields),
         {:ok, volume} <- prepare(fields) do
      operation = fn ->
        context
        |> provision(volume, maximum, deadline, :create)
        |> create_response(context)
      end

      Events.with_activity(context, deadline, fn ->
        serialize(context, volume.name, deadline, operation)
      end)
    end
  end

  defp create_response({:ok, observed, _}, context), do: {:ok, 201, describe(context, observed)}
  defp create_response(error, _), do: error

  def check_nested(context, name, fun, deadline) when is_binary(name) and name != "" do
    if configured?(context) and Volume.name?(name) do
      serialize(context, name, deadline, fn ->
        check_native_name(context, name, fun, deadline, 409)
      end)
    else
      fun.()
    end
  end

  def check_nested(_, _, fun, _), do: fun.()

  # Dockerd can create named volumes as part of container create. Take those
  # same volume locks in stable order and keep them through the buffered POST.
  def check_nested_container(context, names, fun, deadline) do
    check_nested_names(context, names |> Enum.uniq() |> Enum.sort(), fun, deadline)
  end

  defp check_nested_names(_, [], fun, _), do: fun.()

  defp check_nested_names(context, [name | names], fun, deadline) do
    serialize(context, name, deadline, fn ->
      dispatch = fn -> check_nested_names(context, names, fun, deadline) end
      check_native_name(context, name, dispatch, deadline, 400)
    end)
  end

  def with_names(context, names, deadline, fun) do
    lock_names(context, names |> Enum.uniq() |> Enum.sort(), deadline, fun)
  end

  defp lock_names(_, [], _, fun), do: fun.()

  defp lock_names(context, [name | names], deadline, fun) do
    serialize(context, name, deadline, fn -> lock_names(context, names, deadline, fun) end)
  end

  # The caller holds these same name locks while resolving volumes and
  # submitting the instance that will reference them.
  def prepare_mount(context, volume, maximum, deadline),
    do: observe_existing(context, volume, maximum, deadline, :mount)

  def create_mount(context, volume, deadline), do: submit(context, volume, deadline)

  def list(%{target: %{native: target}}, deadline) do
    case target.backend.list_volumes(target.client, target.storage_pool, deadline) do
      {:ok, volumes} -> {:ok, volumes}
      {:error, _} -> unavailable()
    end
  end

  def lookup(context, name, deadline) do
    if configured?(context) and Volume.name?(name),
      do: fetch(context, name, deadline),
      else: {:ok, nil}
  end

  def inspect_volume(context, volume), do: {:ok, 200, describe(context, volume)}

  def remove(context, volume, deadline, force? \\ false) do
    serialize(context, volume.name, deadline, fn ->
      case delete_owned(context, volume, deadline) do
        :ok -> {:ok, 204}
        {:error, :in_use} -> {:error, 409, "remove #{volume.name}: volume is in use"}
        {:error, :not_found} when force? -> {:ok, 204}
        {:error, :not_found} -> {:error, 404, "get #{volume.name}: no such volume"}
        {:error, :invalid_volume_identity} -> conflict(volume.name, "its Incus identity changed")
        {:error, _} -> unavailable()
      end
    end)
  end

  def entries(context, volumes, query) do
    with {:ok, filters} <- filters(query, @list_filters) do
      {:ok, for(volume <- volumes, matches?(volume, filters), do: describe(context, volume))}
    end
  end

  def merge(%{"Volumes" => nested} = response, native) when is_list(nested) or is_nil(nested) do
    with {:ok, nested_names} <- validate_entries(nested || []) do
      case Enum.find(native, &MapSet.member?(nested_names, &1["Name"])) do
        nil -> {:ok, Map.put(response, "Volumes", (nested || []) ++ native)}
        volume -> conflict(volume["Name"], "exists in both engines")
      end
    end
  end

  def merge(_, _), do: {:error, 502, "Invalid Docker volume listing"}

  def prune_candidates(volumes, query, version) do
    with {:ok, filters} <- filters(query, @prune_filters),
         {:ok, version} <- Version.parse(version) do
      all? = filters["all"] == [true] or version < {1, 42}
      label_filters = Map.delete(filters, "all")

      {:ok,
       for(
         volume <- volumes,
         volume.used_by == [],
         volume.anonymous or all?,
         matches?(volume, label_filters),
         do: volume
       )}
    end
  end

  def prune(context, volumes, %{"VolumesDeleted" => nested} = response, deadline)
      when is_list(nested) or is_nil(nested) do
    if Enum.all?(nested || [], &is_binary/1) do
      removed =
        for volume <- volumes,
            match?({:ok, 204}, remove(context, volume, deadline)),
            do: volume.name

      {:ok, Map.put(response, "VolumesDeleted", Enum.uniq((nested || []) ++ removed))}
    else
      {:error, 502, "Invalid Docker volume prune response"}
    end
  end

  def prune(_, _, _, _), do: {:error, 502, "Invalid Docker volume prune response"}

  def force?(query), do: URI.decode_query(query)["force"] in @true_values

  defp check_native_name(context, name, fun, deadline, status) do
    case lookup(context, name, deadline) do
      {:ok, nil} ->
        fun.()

      {:ok, _} when status == 409 ->
        conflict(name, "belongs to the native engine")

      {:ok, _} ->
        {:error, status,
         "volume #{inspect(name, printable_limit: 256)} belongs to the native engine"}

      error ->
        error
    end
  end

  defp prepare(fields) do
    case Volume.prepare(fields["name"], labels(fields["labels"])) do
      {:ok, volume} -> {:ok, volume}
      {:error, _} -> {:error, 400, "Invalid Docker volume name or labels"}
    end
  end

  defp labels(nil), do: %{}
  defp labels(labels), do: labels

  defp local_driver(fields) do
    cond do
      fields["driver"] not in [nil, "", "local"] ->
        {:error, 400,
         "Unsupported volume driver #{inspect(fields["driver"], printable_limit: 256)}"}

      fields["clustervolumespec"] != nil ->
        {:error, 400, "ClusterVolumeSpec is unsupported for native volumes"}

      true ->
        :ok
    end
  end

  defp provision(context, volume, maximum, deadline, action) do
    case observe_existing(context, volume, maximum, deadline, action) do
      {:ok, nil} -> submit(context, volume, deadline)
      result -> result
    end
  end

  defp observe_existing(context, volume, maximum, deadline, action) do
    with {:ok, existing} <- lookup(context, volume.name, deadline),
         :ok <- nested_available(context, volume.name, maximum, deadline, action) do
      case existing do
        nil ->
          {:ok, nil}

        _ when action == :mount and volume.anonymous ->
          conflict(volume.name, "its generated name is already in use")

        existing ->
          backed(context, existing, deadline, :reused)
      end
    end
  end

  defp submit(%{target: %{native: target}} = context, volume, deadline) do
    case target.backend.create_volume(target.client, target.storage_pool, volume, deadline) do
      :ok -> {:ok, volume, :created}
      {:error, :conflict} -> observe_create(context, volume, deadline, :conflict)
      {:error, :uncertain} -> observe_create(context, volume, deadline, :uncertain)
      {:error, _} -> unavailable()
    end
  end

  defp observe_create(context, volume, deadline, outcome) do
    case fetch(context, volume.name, deadline) do
      {:ok, %Volume{} = observed} ->
        conclude_create(context, volume, observed, deadline, outcome)

      {:ok, nil} when outcome == :conflict ->
        conflict(volume.name, "its Incus key is already in use")

      {:error, 409, _} = error ->
        error

      _ ->
        unconfirmed()
    end
  end

  defp conclude_create(context, %{anonymous: false}, observed, deadline, :conflict),
    do: backed(context, observed, deadline, :reused)

  defp conclude_create(_, %{name: name}, _, _, :conflict),
    do: conflict(name, "its generated name is already in use")

  defp conclude_create(context, requested, observed, deadline, :uncertain) do
    if Volume.same_identity?(requested, observed),
      do: backed(context, observed, deadline, :created),
      else: unconfirmed()
  end

  defp backed(_, %Volume{cleanup_owner: owner, name: name}, _, _) when is_binary(owner),
    do: conflict(name, "its anonymous cleanup is pending")

  defp backed(%{target: %{native: target}}, volume, deadline, result) do
    if target.backend.volume_backed?(
         target.client,
         target.storage_pool,
         volume.incus_name,
         deadline
       ),
       do: {:ok, volume, result},
       else: unconfirmed()
  end

  defp fetch(%{target: %{native: target}}, name, deadline) do
    connection = target.client
    key = Volume.key(name)

    case target.backend.get_volume(connection, target.storage_pool, key, deadline) do
      {:ok, %Volume{name: ^name, incus_name: ^key} = volume} -> {:ok, volume}
      {:error, :not_found} -> {:ok, nil}
      {:ok, _} -> conflict(name, "its Incus key belongs to a different volume")
      {:error, :unowned_volume} -> conflict(name, "its Incus key belongs to an unowned volume")
      {:error, _} -> unavailable()
    end
  end

  def delete_owned(%{target: %{native: target}}, volume, deadline),
    do: target.backend.delete_volume(target.client, target.storage_pool, volume, deadline)

  defp describe(%{target: %{native: target}}, volume),
    do: Volume.response(volume, target.storage_pool, target.client.connection.project)

  defp nested_available(context, name, maximum, deadline, action) do
    target = "/v#{maximum}/volumes/" <> URI.encode(name, &URI.char_unreserved?/1)

    case EngineRequest.json(context, "GET", target, nil, deadline) do
      {:ok, 200, %{"Name" => ^name}} when action == :mount ->
        {:error, 400, "volume #{name} belongs to the nested engine"}

      {:ok, 200, %{"Name" => ^name}} ->
        conflict(name, "belongs to the nested engine")

      {:ok, 404, _} ->
        :ok

      _ ->
        {:error, 503, "Docker engine is not ready to verify volume ownership"}
    end
  end

  # Serialize opposite-engine creates for the same name across concurrent
  # requests on this appliance. Incus's unique key also protects native POSTs.
  defp serialize(%{target: %{native: target}}, name, deadline, fun) do
    %{transport: transport, address: address, project: project} = target.client.connection
    lock = {{__MODULE__, transport, address, project, name}, self()}
    nodes = [node() | Node.list()]
    acquire(lock, nodes, deadline, fun)
  end

  defp acquire(lock, nodes, deadline, fun) do
    remaining = deadline - System.monotonic_time(:millisecond)

    cond do
      remaining <= 0 ->
        {:error, 503, "native engine: volume ownership check is busy"}

      :global.set_lock(lock, nodes, 0) ->
        try do
          fun.()
        after
          :global.del_lock(lock, nodes)
        end

      true ->
        Process.sleep(min(remaining, 20))
        acquire(lock, nodes, deadline, fun)
    end
  end

  defp validate_entries(entries) do
    Enum.reduce_while(entries, {:ok, MapSet.new()}, fn
      %{"Name" => name}, {:ok, names} when is_binary(name) ->
        {:cont, {:ok, MapSet.put(names, name)}}

      _, _ ->
        {:halt, {:error, 502, "Invalid Docker volume listing"}}
    end)
  end

  defp filters(query, allowed) do
    case URI.decode_query(query)["filters"] do
      raw when raw in [nil, ""] -> {:ok, %{}}
      raw -> parse_filters(raw, allowed)
    end
  end

  defp parse_filters(raw, allowed) do
    case Jason.decode(raw) do
      {:ok, %{} = fields} -> Enum.reduce_while(fields, {:ok, %{}}, &add_filter(&1, &2, allowed))
      _ -> {:error, 400, "Invalid volume filters"}
    end
  end

  defp add_filter({key, items}, {:ok, acc}, allowed) do
    with true <- key in allowed,
         {:ok, values} <- filter_values(items),
         {:ok, values} <- validate_filter(key, values) do
      {:cont, {:ok, Map.put(acc, key, values)}}
    else
      _ -> {:halt, {:error, 400, "Invalid volume filter #{inspect(key, printable_limit: 256)}"}}
    end
  end

  defp filter_values(items) when is_list(items) do
    if Enum.all?(items, &is_binary/1), do: {:ok, Enum.uniq(items)}, else: :error
  end

  defp filter_values(%{} = items) do
    if Enum.all?(items, fn {_, enabled} -> is_boolean(enabled) end),
      do: {:ok, for({value, true} <- items, do: value)},
      else: :error
  end

  defp filter_values(_), do: :error

  defp validate_filter(key, values) when key in ["all", "dangling"] do
    case values do
      [] -> {:ok, []}
      [value] when value in @true_values -> {:ok, [true]}
      [value] when value in @false_values -> {:ok, [false]}
      _ -> :error
    end
  end

  defp validate_filter(_, values), do: {:ok, values}

  defp matches?(volume, filters) do
    Enum.all?(filters, fn
      {_, []} -> true
      {"dangling", [desired]} -> volume.used_by == [] == desired
      {"driver", values} -> "local" in values
      {"label", values} -> Networks.labels_match?(volume.labels, values)
      # Docker 29.10.0's volume service negates MatchKVList, which matches all pairs.
      {"label!", values} -> not Networks.labels_match?(volume.labels, values)
      {"name", values} -> Enum.any?(values, &pattern?(volume.name, &1))
    end)
  end

  defp pattern?(actual, filter) do
    actual == filter or
      case Regex.compile(filter) do
        {:ok, pattern} -> Regex.match?(pattern, actual)
        {:error, _} -> false
      end
  end

  defp conflict(name, reason), do: {:error, 409, "volume #{name}: #{reason}"}
  defp unavailable, do: {:error, 503, "native engine: Incus storage is not available"}
  defp unconfirmed, do: {:error, 503, "native engine: volume creation is unconfirmed"}
end
