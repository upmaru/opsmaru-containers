defmodule Opsmaru.Containers.Native.Ports do
  @moduledoc false

  alias Opsmaru.Containers.{Host, Telemetry}
  alias Opsmaru.Containers.Native.{Container, NetworkRegistry, PortRequest, Target}
  alias Opsmaru.Incus.{Error, Operation}

  @key "user.opsmaru.containers.ports"
  @allocation_attempts 3
  @callback_timeout 200

  def authorize(_native, nil, _deadline), do: :ok

  def authorize(native, _request, deadline) do
    with %NetworkRegistry{} = registry <- Target.proxy_authority(native),
         true <- NetworkRegistry.valid?(registry, native.client),
         {:ok, %{"restricted.devices.proxy" => "allow"}} <-
           NetworkRegistry.workload(registry, deadline) do
      :ok
    else
      _ -> unavailable("Incus workload host proxies are not enabled")
    end
  end

  def config([]), do: %{}
  def config(entries), do: %{@key => Jason.encode!(entries)}

  def devices(entries) do
    for {entry, index} <- Enum.with_index(entries),
        is_integer(entry["assigned"]),
        into: %{},
        do: {device_name(entry, index), device(entry)}
  end

  def read(%{"config" => %{@key => encoded}} = instance) when is_binary(encoded) do
    with {:ok, [_ | _] = plan} <- Jason.decode(encoded),
         true <- Enum.all?(plan, &valid_entry?/1),
         expected = devices(plan),
         true <- matching_devices?(instance, expected),
         true <- available_slots?(instance, plan, expected) do
      {:ok, plan}
    else
      _ -> :invalid
    end
  end

  def read(%{"config" => %{@key => _}}), do: :invalid
  def read(_), do: nil

  defp valid_entry?(%{
         "address" => address,
         "container_port" => port,
         "protocol" => protocol,
         "first" => first,
         "last" => last,
         "assigned" => assigned
       }) do
    match?({:ok, ^address}, PortRequest.host_ip(address)) and
      valid_port?(port) and protocol in ["tcp", "udp"] and
      valid_assignment?(first, last, assigned)
  end

  defp valid_entry?(_), do: false

  defp valid_assignment?(nil, nil, nil), do: true
  defp valid_assignment?(nil, nil, assigned), do: valid_port?(assigned)

  defp valid_assignment?(first, last, assigned) do
    valid_port?(first) and valid_port?(last) and first <= last and
      ((assigned == nil and first < last) or
         (valid_port?(assigned) and assigned >= first and assigned <= last))
  end

  defp valid_port?(port), do: is_integer(port) and port in 1..65_535

  defp matching_devices?(instance, devices) do
    local = instance["devices"] || %{}
    expanded = instance["expanded_devices"] || local

    is_map(local) and is_map(expanded) and
      Enum.all?(devices, fn {key, value} -> local[key] == value and expanded[key] == value end)
  end

  defp available_slots?(instance, plan, expected) do
    local = instance["devices"] || %{}
    expanded = instance["expanded_devices"] || local

    plan
    |> Enum.with_index(&device_name/2)
    |> Enum.all?(fn name ->
      Map.has_key?(expected, name) or
        (not Map.has_key?(local, name) and not Map.has_key?(expanded, name))
    end)
  end

  def claim(_native, %{ports: nil}, _deadline), do: {:ok, []}

  def claim(_native, %{ports: :invalid}, _deadline),
    do: unavailable("port bindings are unverified")

  def claim(native, container, deadline) do
    with :ok <- authorize(native, :active, deadline),
         true <- function_exported?(native.backend, :get_instance, 3),
         true <- function_exported?(native.backend, :patch_instance_devices, 5) do
      with_lock(native, deadline, fn ->
        claim_locked(native, container, deadline, @allocation_attempts)
      end)
    else
      false -> unavailable("Incus port reservations are unavailable")
      error -> error
    end
  end

  defp claim_locked(native, container, deadline, attempts) do
    with {:ok, plan, etag, "Stopped"} <- observed(native, container, deadline),
         {:ok, rows} <- native.backend.list_instances(native.client, deadline),
         {:ok, reserved} <- allocate(plan, rows, native.ports, deadline) do
      if plan == reserved do
        {:ok, reserved}
      else
        patch(native, container, plan, reserved, etag, deadline, attempts)
      end
    else
      {:ok, _, _, status} when status in ["Running", "Starting", "Stopping"] ->
        {:ok, 304}

      {:ok, _, _, "Frozen"} ->
        {:error, 409, "cannot start a paused container, try unpause instead"}

      {:error, _, _} = error ->
        error

      _ ->
        unavailable("port bindings could not be reserved")
    end
  end

  defp observed(native, container, deadline) do
    with {:ok, instance, etag} when is_binary(etag) and etag != "" <-
           native.backend.get_instance(native.client, container.instance, deadline),
         {:ok, %{id: id, ports: {:ok, plan}, status: status}} when id == container.id <-
           Container.from_instance(instance) do
      {:ok, plan, etag, status}
    else
      {:error, :not_found} -> {:error, 404, "No such container: #{container.id}"}
      _ -> unavailable("port bindings are unverified")
    end
  end

  defp patch(native, container, plan, reserved, etag, deadline, attempts) do
    additions = Map.drop(devices(reserved), Map.keys(devices(plan)))
    body = %{"devices" => additions, "config" => config(reserved)}

    outcome =
      native.backend.patch_instance_devices(
        native.client,
        container.instance,
        body,
        etag,
        deadline
      )

    case outcome do
      {:error, :precondition} when attempts > 1 ->
        claim_locked(native, container, deadline, attempts - 1)

      status when status in [:ok, {:error, :uncertain}] ->
        confirm_claim(native, container, reserved, deadline)

      _ ->
        unavailable("Incus port reservation is unconfirmed")
    end
  end

  defp confirm_claim(native, container, reserved, deadline) do
    case observed(native, container, deadline) do
      {:ok, ^reserved, _, "Stopped"} -> {:ok, reserved}
      _ -> unavailable("Incus port reservation is unconfirmed")
    end
  end

  defp allocate(plan, rows, range, deadline) do
    occupied = for row <- rows, entry <- proxy_choices(row), do: entry

    Enum.reduce_while(plan, {:ok, [], occupied}, fn entry, {:ok, allocated, occupied} ->
      case assign(entry, occupied, range, deadline) do
        {:ok, selected, occupied} -> {:cont, {:ok, [selected | allocated], occupied}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, allocated, _occupied} -> {:ok, Enum.reverse(allocated)}
      error -> error
    end
  end

  # Keep a verified assignment until removal. A stopped instance has no live
  # listener, but retaining its declaration keeps an in-flight start safe.
  defp assign(%{"assigned" => port} = entry, occupied, _, _) when is_integer(port),
    do: {:ok, entry, occupied}

  defp assign(entry, occupied, range, deadline) do
    first = entry["first"] || range.first
    last = entry["last"] || range.last
    key = {entry["protocol"], entry["address"]}

    if now() >= deadline do
      unavailable("port allocation deadline expired")
    else
      choose(entry, occupied, first..last, key)
    end
  end

  defp choose(entry, occupied, range, {protocol, address}) do
    selected =
      Enum.find(range, fn port ->
        not Enum.any?(occupied, fn
          {^protocol, sockets, ports} -> conflict?(address, sockets) and in_ranges?(port, ports)
          _ -> false
        end)
      end)

    case selected do
      nil ->
        {:error, 500, "native engine: no available #{protocol} ports on #{address}"}

      port ->
        {:ok, Map.put(entry, "assigned", port), [{protocol, address, [{port, port}]} | occupied]}
    end
  end

  defp conflict?(left, right), do: left in ["0.0.0.0", right] or right == "0.0.0.0"

  defp in_ranges?(port, ranges),
    do: Enum.any?(ranges, fn {lo, hi} -> port >= lo and port <= hi end)

  defp proxy_choices(row) do
    devices = Map.merge(row["devices"] || %{}, row["expanded_devices"] || %{})

    for {_, %{"type" => "proxy", "listen" => listener} = device} <- devices,
        device["bind"] in [nil, "", "host"],
        {:ok, binding} <- [occupied_listener(listener)],
        do: binding
  end

  defp occupied_listener(listener) when is_binary(listener) do
    with [protocol, address, ports] <-
           Regex.run(~r/\A(tcp|udp):(\[[^\]]+\]|[^:]*):([0-9,-]+)\z/, listener,
             capture: :all_but_first
           ),
         {:ok, parsed} <- listener_ranges(String.split(ports, ",")) do
      # IPv6 listeners can overlap IPv4 on the appliance. Reserve their
      # numeric ports conservatively without allocating any IPv6 binding.
      address = if String.starts_with?(address, "["), do: "0.0.0.0", else: address

      case PortRequest.host_ip(address) do
        {:ok, address} -> {:ok, {protocol, address, parsed}}
        _ -> :error
      end
    else
      _ -> :error
    end
  end

  defp occupied_listener(_), do: :error

  defp listener_ranges(ports) do
    Enum.reduce_while(ports, {:ok, []}, fn value, {:ok, ranges} ->
      case PortRequest.bounds(value) do
        {:ok, {first, last}} when is_integer(first) -> {:cont, {:ok, [{first, last} | ranges]}}
        _ -> {:halt, :error}
      end
    end)
  end

  def active(%{ports: {:ok, entries}}, status) when status in ["Running", "Frozen"],
    do: Enum.filter(entries, &is_integer(&1["assigned"]))

  def active(_, _), do: []

  @doc false
  def publications(native, deadline) do
    with :ok <- authorize(native, :inventory, deadline),
         {:ok, rows} when is_list(rows) <- native.backend.list_instances(native.client, deadline) do
      published_rows(rows)
    else
      {:error, _, _} -> {:error, :native_ports_unavailable}
      {:error, reason} -> {:error, reason}
      _ -> {:error, :unverified_publications}
    end
  end

  defp published_rows(rows) do
    rows
    |> Enum.reduce_while({:ok, []}, fn row, {:ok, found} ->
      case published_instance(row) do
        :ignore -> {:cont, {:ok, found}}
        {:ok, entry} -> {:cont, {:ok, [entry | found]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, found} -> {:ok, Enum.sort_by(found, & &1.container_id)}
      error -> error
    end
  end

  defp published_instance(row) do
    case Container.from_instance(row) do
      {:ok, %{status: status, ports: :invalid}} when status in ["Running", "Frozen"] ->
        {:error, :unverified_publications}

      {:ok, %{status: status} = container} ->
        case active(container, status) do
          [] -> :ignore
          entries -> published_instance(row, container, entries)
        end

      :ignore ->
        :ignore
    end
  end

  defp published_instance(
         %{
           "config" => %{"volatile.uuid" => uuid, "volatile.uuid.generation" => generation},
           "expanded_devices" => expanded
         },
         container,
         entries
       )
       when is_binary(uuid) and byte_size(uuid) > 0 and is_binary(generation) and
              byte_size(generation) > 0 and is_map(expanded) do
    {:ok,
     %{
       container_id: container.id,
       instance: container.instance,
       instance_uuid: uuid,
       instance_generation: generation,
       ports: list_ports(entries)
     }}
  end

  defp published_instance(_, _, _), do: {:error, :unverified_publications}

  def inspect_ports(entries) do
    Enum.group_by(entries, &port_key/1, fn entry ->
      %{"HostIp" => entry["address"], "HostPort" => Integer.to_string(entry["assigned"])}
    end)
  end

  def list_ports(entries), do: Enum.map(entries, &reported/1)

  defp reported(entry) do
    %{
      "IP" => entry["address"],
      "PrivatePort" => entry["container_port"],
      "PublicPort" => entry["assigned"],
      "Type" => entry["protocol"]
    }
  end

  def allocated_error(%Error{kind: :operation_failed} = error, entries) do
    with %{"status_code" => 400, "err" => message} when is_binary(message) <-
           Operation.data(error),
         [address, protocol, address] <-
           Regex.run(
             ~r/Failed to listen on ([0-9.:]+): listen (tcp|udp) ([0-9.:]+): bind: address already in use\z/,
             message,
             capture: :all_but_first
           ),
         true <-
           Enum.any?(entries, &(&1["protocol"] == protocol and listen_address(&1) == address)) do
      {:error, 500, "Bind for #{address} failed: port is already allocated"}
    else
      _ -> nil
    end
  end

  def allocated_error(_, _), do: nil

  def plan(%{ports: {:ok, plan}}), do: plan
  def plan(_), do: []

  def notify_stopped(host, context, container, deadline),
    do: notify_current(host, context, container, :only_stopped, deadline)

  def notify_current(host, context, %{ports: {:ok, _}} = container, plan, deadline)
      when is_atom(host) and not is_nil(host) do
    if function_exported?(host, :ports_changed, 3) do
      native = context.target.native
      began = now()

      case native.backend.instance_state(
             native.client,
             container.instance,
             min(deadline, began + @callback_timeout)
           ) do
        {:ok, %{"status" => status}}
        when status in ["Running", "Frozen"] and plan == :only_stopped ->
          :ok

        {:ok, %{"status" => status}} when status in ["Running", "Frozen"] ->
          notify(
            host,
            context,
            container,
            Enum.filter(plan, &is_integer(&1["assigned"])),
            deadline
          )

        {:ok, %{"status" => "Stopped"}} ->
          notify(host, context, container, [], deadline)

        {:error, :not_found} ->
          notify(host, context, container, [], deadline)

        _ ->
          notification_failed(began, :unconfirmed)
      end
    end
  end

  def notify_current(_, _, _, _, _), do: :ok

  def notify(host, context, %{ports: {:ok, _}} = container, entries, deadline)
      when is_atom(host) and not is_nil(host) do
    if function_exported?(host, :ports_changed, 3) do
      began = now()
      args = [context, container.id, list_ports(entries)]

      result =
        Host.call(host, :ports_changed, args, min(deadline, began + @callback_timeout))

      case result do
        {:ok, {:error, _}} ->
          notification_failed(began, :refused)

        {:ok, _} ->
          :ok

        failure when failure in [:error, :callback_failed] ->
          notification_failed(began, :unconfirmed)
      end
    end
  end

  def notify(_, _, _, _, _), do: :ok

  defp notification_failed(began, reason) do
    Telemetry.execute(
      [:opsmaru_containers, :native, :ports_changed],
      %{duration: now() - began},
      %{reason: reason}
    )
  end

  defp device_name(entry, index),
    do: "port-#{entry["protocol"]}-#{entry["container_port"]}-#{index}"

  defp device(entry) do
    protocol = entry["protocol"]

    %{
      "type" => "proxy",
      "bind" => "host",
      "nat" => "false",
      "listen" => "#{protocol}:#{listen_address(entry)}",
      "connect" => "#{protocol}:127.0.0.1:#{entry["container_port"]}"
    }
  end

  defp listen_address(entry), do: "#{entry["address"]}:#{entry["assigned"]}"
  defp port_key(entry), do: "#{entry["container_port"]}/#{entry["protocol"]}"

  defp with_lock(native, deadline, fun) do
    connection = native.client.connection
    key = {{__MODULE__, connection.transport, connection.address, connection.project}, self()}
    lock(key, [node() | Node.list()], deadline, fun)
  end

  defp lock(key, nodes, deadline, fun) do
    cond do
      now() >= deadline ->
        unavailable("Incus port allocation is busy")

      :global.set_lock(key, nodes, 0) ->
        try do
          fun.()
        after
          :global.del_lock(key, nodes)
        end

      true ->
        Process.sleep(min(max(deadline - now(), 0), 20))
        lock(key, nodes, deadline, fun)
    end
  end

  defp now, do: System.monotonic_time(:millisecond)
  defp unavailable(message), do: {:error, 503, "native engine: " <> message}
end
