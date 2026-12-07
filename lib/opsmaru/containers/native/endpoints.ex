defmodule Opsmaru.Containers.Native.Endpoints do
  @moduledoc false

  alias Opsmaru.Containers.Native.{
    EndpointRecords,
    EndpointRequest,
    NetworkCreate,
    NetworkRegistry,
    NetworkRequest,
    Networks
  }

  alias Opsmaru.Incus.{Error, Operation}

  @claim_attempts 3

  def prepare(%{managed?: false}, _context, _body, _api_version, _deadline), do: {:ok, []}

  def prepare(
        %{managed?: true, host: %{"NetworkMode" => mode}},
        context,
        body,
        api_version,
        deadline
      ) do
    native = context.target.native

    with {:ok, requests} <- EndpointRequest.decode(body, mode),
         {:ok, networks} <- Networks.list(context, deadline),
         {:ok, primary} <- resolve(networks, context, mode, api_version, deadline),
         {:ok, endpoints} <-
           map_ok(requests, &resolve_endpoint(&1, networks, context, api_version, deadline)),
         {:ok, ordered} <- order(endpoints, primary),
         {:ok, _} <- pools(native.network_registry, ordered, deadline),
         :ok <- check_profile(native.network_registry, native, length(ordered), deadline) do
      {:ok, ordered}
    end
  end

  defp resolve_endpoint(request, networks, context, api_version, deadline) do
    with {:ok, network} <- resolve(networks, context, request.reference, api_version, deadline),
         true <- request.id in [nil, network.id] do
      {:ok, Map.put(request, :network, network)}
    else
      false -> invalid("NetworkID does not match network #{request.reference}")
      error -> error
    end
  end

  defp resolve(networks, context, reference, api_version, deadline) do
    case Networks.resolve(networks, context, reference, api_version, deadline) do
      {:network, network} -> {:ok, network}
      :nested -> other_engine(context, reference, api_version, deadline)
      error -> error
    end
  end

  defp other_engine(context, reference, api_version, deadline) do
    case NetworkCreate.reserved?(context, reference, deadline) do
      {:ok, false} ->
        case Networks.nested_inspect(context, reference, api_version, deadline) do
          {:ok, 200, _} -> invalid("network #{reference} belongs to the nested engine")
          {:ok, 404, _} -> {:error, 404, "network #{reference} not found"}
          _ -> unavailable("the owning engine for network #{reference} cannot be verified")
        end

      {:ok, true} ->
        unavailable("network #{reference} is awaiting registry verification")

      error ->
        error
    end
  end

  defp order(endpoints, primary) do
    networks = Enum.map(endpoints, & &1.network.id)

    with true <- length(Enum.uniq(networks)) == length(networks),
         {[first], rest} <- Enum.split_with(endpoints, &(&1.network.id == primary.id)) do
      {:ok, [first | rest]}
    else
      _ -> invalid("endpoints must contain the primary network and each network only once")
    end
  end

  def secondary(native, network, request, records, interface, deadline, refused) do
    registry = native.network_registry

    with {:ok, project} <- NetworkRegistry.workload(registry, deadline),
         {:ok, endpoint} <- pool(Map.put(request, :network, network), registry, project, deadline),
         false <- Enum.any?(records, &NetworkRequest.overlaps?(&1, endpoint.pool)),
         {:ok, instances} <- native.backend.list_instances(native.client, deadline),
         {:ok, claimed} <- allocate(endpoint, native, instances, refused, deadline) do
      {:ok, record(claimed, interface), device(claimed, interface, 1)}
    else
      true -> invalid("native endpoint IPv4 subnets must not overlap")
      {:error, _, _} = error -> error
      _ -> unavailable("Incus address reservations could not be verified")
    end
  end

  def secondary_device(record, network) do
    endpoint = %{network: network, address: record["ipv4"], mac: record["requested_mac"]}
    device(endpoint, record["interface"], 1)
  end

  def verify_network(native, network, deadline) do
    registry = native.network_registry

    with {:ok, project} <- NetworkRegistry.workload(registry, deadline),
         {:ok, _} <- NetworkCreate.endpoint_pool(registry, network, project, deadline),
         do: :ok
  end

  def claim([], _native, _instance, _deadline, create), do: create.(%{}, %{})

  def claim(endpoints, native, instance, deadline, create) do
    registry = native.network_registry
    bridges = Enum.map(endpoints, & &1.network.bridge)

    state = %{native: native, instance: instance, deadline: deadline, create: create}

    NetworkRegistry.serialize_endpoints(registry, bridges, deadline, fn ->
      with :ok <- check_profile(registry, native, length(endpoints), deadline) do
        allocate_and_create(endpoints, state, %{}, @claim_attempts)
      end
    end)
  end

  defp allocate_and_create(endpoints, state, refused, tries) do
    %{native: native, deadline: deadline} = state
    registry = native.network_registry

    with {:ok, endpoints} <- pools(registry, endpoints, deadline),
         {:ok, instances} <- native.backend.list_instances(native.client, deadline),
         {:ok, claimed} <-
           map_ok(endpoints, &allocate(&1, native, instances, refused, deadline)),
         :ok <- pending(deadline) do
      {devices, metadata} = parts(claimed)

      state.create.(devices, metadata)
      |> after_claim(claimed, state, refused, tries)
    else
      {:error, _, _} = error -> error
      _ -> unavailable("Incus address reservations could not be verified")
    end
  end

  defp after_claim(
         {:error, %Error{kind: :operation_failed} = error} = result,
         claimed,
         state,
         refused,
         tries
       ) do
    # Only image-backed create's terminal NIC address conflict is retryable.
    # A lost response is handled by Lifecycle's existing reconciliation.
    with %{"status_code" => 400, "err" => message} when is_binary(message) <-
           Operation.data(error),
         [value] <-
           Regex.run(
             ~r/IP address "([0-9.]+)" already defined on another NIC\z/,
             message,
             capture: :all_but_first
           ) do
      endpoint = Enum.find(claimed, &(&1.address == value))
      retry_claim(endpoint, claimed, state, refused, tries, result)
    else
      _ -> result
    end
  end

  defp after_claim(result, _, _, _, _), do: result

  defp retry_claim(nil, _, _, _, _, result), do: result

  defp retry_claim(endpoint, claimed, state, refused, tries, _) do
    %{native: native, instance: instance, deadline: deadline} = state

    case native.backend.instance_state(native.client, instance, deadline) do
      {:error, :not_found} -> retry_duplicate(endpoint, claimed, state, refused, tries)
      _ -> {:error, :uncertain}
    end
  end

  defp retry_duplicate(
         %{requested: nil, network: network, address: address},
         claimed,
         state,
         refused,
         tries
       )
       when tries > 1 do
    retry = Map.update(refused, network.id, [address], &[address | &1])
    allocate_and_create(claimed, state, retry, tries - 1)
  end

  defp retry_duplicate(%{address: address}, _, _, _, _), do: occupied(address)

  defp check_profile(registry, native, count, deadline) do
    with {:ok, %{"devices" => devices}, _etag} when is_map(devices) <-
           registry.backend.get_profile(native.client, "default", deadline),
         interfaces = MapSet.new(0..(count - 1), &"eth#{&1}"),
         true <- Enum.all?(devices, &compatible_profile_device?(&1, interfaces)) do
      :ok
    else
      _ -> unavailable("the workload profile has unqualified inherited network devices")
    end
  end

  defp compatible_profile_device?({key, %{"type" => type}}, interfaces) do
    case MapSet.member?(interfaces, key) do
      true -> type in ["nic", "none"]
      false -> type != "nic"
    end
  end

  defp compatible_profile_device?(_, _), do: false

  defp pools(registry, endpoints, deadline) do
    with {:ok, project} <- NetworkRegistry.workload(registry, deadline),
         {:ok, verified} <- map_ok(endpoints, &pool(&1, registry, project, deadline)),
         true <- disjoint?(verified) do
      {:ok, verified}
    else
      false -> invalid("native endpoint IPv4 subnets must not overlap")
      error -> error
    end
  end

  defp pool(endpoint, registry, project, deadline) do
    with {:ok, pool} <- NetworkCreate.endpoint_pool(registry, endpoint.network, project, deadline),
         :ok <- validate_requested(endpoint.requested, pool) do
      {:ok, Map.put(endpoint, :pool, pool)}
    end
  end

  defp validate_requested(nil, _pool), do: :ok

  defp validate_requested(requested, pool) do
    case choose(requested, pool, reserved(pool, [])) do
      {:ok, _} -> :ok
      error -> error
    end
  end

  defp disjoint?(endpoints) do
    endpoints
    |> Enum.map(& &1.pool)
    |> Enum.sort_by(& &1.low)
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.all?(fn [first, second] -> first.high < second.low end)
  end

  defp allocate(endpoint, native, instances, refused, deadline) do
    network = endpoint.network

    with {:ok, leases} <-
           native.network_registry.backend.list_leases(native.client, network.bridge, deadline) do
      configured = static_claims(instances, network.bridge)
      leases = Enum.map(leases, & &1["address"])
      unavailable = Map.get(refused, network.id, []) ++ leases ++ configured
      occupied = reserved(endpoint.pool, unavailable)

      with {:ok, address} <- choose(endpoint.requested, endpoint.pool, occupied) do
        {:ok, Map.put(endpoint, :address, NetworkRequest.format(address))}
      end
    end
  end

  defp static_claims(instances, bridge) do
    for instance <- instances,
        devices = Map.merge(instance["devices"] || %{}, instance["expanded_devices"] || %{}),
        {_, %{"type" => "nic"} = device} <- devices,
        (device["network"] || device["parent"]) == bridge,
        value = device["ipv4.address"],
        is_binary(value),
        do: value |> String.split("/", parts: 2) |> hd()
  end

  defp reserved(pool, addresses) do
    addresses
    |> Kernel.++(pool.auxiliary)
    |> Enum.flat_map(fn value ->
      case NetworkRequest.address(value) do
        {:ok, address} -> [address]
        :error -> []
      end
    end)
    |> MapSet.new()
    |> MapSet.put(pool.gateway)
  end

  defp choose(nil, pool, occupied) do
    candidate =
      occupied
      |> Enum.filter(&(&1 >= pool.first and &1 <= pool.last))
      |> Enum.sort()
      |> Enum.reduce_while(pool.first, fn
        used, next when used == next -> {:cont, next + 1}
        _, next -> {:halt, next}
      end)

    if candidate <= pool.last,
      do: {:ok, candidate},
      else: {:error, 409, "no available IPv4 addresses"}
  end

  defp choose(requested, pool, occupied) do
    case NetworkRequest.address(requested) do
      {:ok, candidate} when candidate > pool.low and candidate < pool.high ->
        if MapSet.member?(occupied, candidate), do: occupied(requested), else: {:ok, candidate}

      _ ->
        invalid("requested IPv4 address #{requested} is outside the network's usable subnet")
    end
  end

  defp parts(endpoints) do
    {records, devices} =
      endpoints
      |> Enum.with_index()
      |> Enum.map_reduce(%{}, fn {endpoint, index}, devices ->
        interface = "eth#{index}"

        {record(endpoint, interface),
         Map.put(devices, interface, device(endpoint, interface, index))}
      end)

    {devices, EndpointRecords.config(records)}
  end

  defp device(endpoint, interface, index) do
    device = %{
      "type" => "nic",
      "network" => endpoint.network.bridge,
      "name" => interface,
      "ipv4.address" => endpoint.address,
      "security.ipv4_filtering" => "true"
    }

    device = if endpoint.mac, do: Map.put(device, "hwaddr", endpoint.mac), else: device
    if index == 0, do: device, else: Map.put(device, "ipv4.gateway", "none")
  end

  defp record(endpoint, interface) do
    %{
      "id" => Base.encode16(:crypto.strong_rand_bytes(32), case: :lower),
      "network_id" => endpoint.network.id,
      "network_name" => endpoint.network.name,
      "interface" => interface,
      "ipv4" => endpoint.address,
      "prefix" => endpoint.pool.prefix,
      "gateway" => NetworkRequest.format(endpoint.pool.gateway),
      "aliases" => endpoint.aliases,
      "requested_mac" => endpoint.mac
    }
  end

  defp map_ok(entries, fun) do
    Enum.reduce_while(entries, {:ok, []}, fn entry, {:ok, values} ->
      case fun.(entry) do
        {:ok, value} -> {:cont, {:ok, [value | values]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, values} -> {:ok, Enum.reverse(values)}
      error -> error
    end
  end

  defp pending(deadline) do
    if System.monotonic_time(:millisecond) < deadline,
      do: :ok,
      else: unavailable("the address allocation deadline expired")
  end

  defp occupied(ip), do: {:error, 409, "IPv4 address #{ip} is already in use"}
  defp invalid(message), do: {:error, 400, "native engine: " <> message}
  defp unavailable(message), do: {:error, 503, "native engine: " <> message}
end
