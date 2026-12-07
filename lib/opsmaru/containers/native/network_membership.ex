defmodule Opsmaru.Containers.Native.NetworkMembership do
  @moduledoc false

  alias Opsmaru.Containers.Docker.EngineRequest

  alias Opsmaru.Containers.Native.{
    Container,
    DNS,
    EndpointRecords,
    EndpointRequest,
    Endpoints,
    NetworkRegistry,
    Resolver,
    Shim,
    Target
  }

  alias Opsmaru.Incus.{Error, Model, Operation}

  @spec_path "/.opsmaru/spec.json"
  @spec_limit 65_536
  @attempts 3
  @observe_retries 3
  @observe_delay 25

  def route(context, action, network, body, api_version, deadline) do
    case EndpointRequest.member_reference(body) do
      {:ok, reference, object} ->
        resolution = Resolver.resolve(context, reference, api_version, deadline)
        classify(resolution, context, action, network, object, reference, api_version, deadline)

      error ->
        error
    end
  end

  defp classify(:nested, _, _, :nested, _, _, _, _), do: :nested

  defp classify({:native, _}, _, _, :nested, _, reference, _, _) do
    invalid("container #{reference} belongs to the native engine and the network does not")
  end

  defp classify(:nested, context, _, network, _, reference, api_version, deadline) do
    target = "/v#{api_version}/containers/#{URI.encode(reference, &URI.char_unreserved?/1)}/json"

    case EngineRequest.json(context, "GET", target, nil, deadline) do
      {:ok, 200, _} ->
        invalid(
          "container #{reference} belongs to the nested engine, network #{network.name} is native"
        )

      {:ok, 404, _} ->
        {:error, 404, "No such container: #{reference}"}

      _ ->
        unavailable("the owning engine for container #{reference} cannot be verified")
    end
  end

  defp classify({:native, container}, context, action, network, object, _, _, deadline) do
    with {:ok, request} <- EndpointRequest.member_settings(action, object, network) do
      native = context.target.native
      request = %{action: action, network: network, requested: request, container: container}
      result = apply_membership(native, request, deadline)
      if result == {:ok, 200}, do: DNS.refresh(native, [network.id], deadline)
      result
    end
  end

  defp classify(error, _, _, _, _, _, _, _), do: error

  defp apply_membership(native, request, deadline) do
    registry = native.network_registry

    with %NetworkRegistry{} <- registry,
         true <- NetworkRegistry.valid?(registry, native.client),
         true <- function_exported?(native.backend, :get_instance, 3),
         true <- function_exported?(native.backend, :change_endpoint, 6) do
      NetworkRegistry.serialize_membership(
        registry,
        request.container.id,
        request.network.bridge,
        deadline,
        fn -> begin_change(native, request, deadline, %{}, @attempts) end
      )
    else
      _ -> unavailable("native network membership is not available")
    end
  end

  defp begin_change(native, request, deadline, refused, tries) do
    with {:ok, snapshot} <- snapshot(native, request.container, deadline),
         false <- EndpointRecords.pending?(snapshot.raw),
         true <- known_shim?(native, snapshot),
         :ok <- verify_spec(native, snapshot, deadline),
         {:ok, state} <- read_state(native, snapshot, deadline) do
      request = Map.put(request, :state, state)
      change(native, request, snapshot, deadline, refused, tries)
    else
      true -> unavailable("a previous native endpoint mutation remains unconfirmed")
      false -> unavailable("the installed native init shim cannot be verified")
      error -> error
    end
  end

  defp snapshot(native, container, deadline) do
    with {:ok, raw, etag} when is_binary(etag) and etag != "" <-
           native.backend.get_instance(native.client, container.instance, deadline),
         {:ok, %{id: id} = observed} when id == container.id <- Container.from_instance(raw),
         {:ok, records, _networks} <- EndpointRecords.read(raw) do
      {:ok, %{raw: raw, etag: etag, records: records, container: observed}}
    else
      {:error, :not_found} -> {:error, 404, "No such container: #{container.id}"}
      _ -> unavailable("the container's managed IPv4 endpoints cannot be verified")
    end
  end

  defp known_shim?(native, snapshot) do
    digest = snapshot.container.init

    digest in Map.values(Target.digests()) and
      Enum.any?(native.init, fn {_, shim} -> shim.sha256 == digest end) and
      snapshot.raw["config"]["oci.entrypoint"] == Shim.init_path() and
      recorded_devices?(snapshot)
  end

  defp recorded_devices?(%{raw: raw, records: records}) do
    devices = raw["expanded_devices"] || raw["devices"]
    observed = for {key, %{"type" => "nic"}} <- devices, into: MapSet.new(), do: key
    observed == MapSet.new(records, & &1["interface"])
  end

  defp verify_spec(native, snapshot, deadline) do
    with {:ok, data} <-
           native.backend.read_file(
             native.client,
             snapshot.container.instance,
             @spec_path,
             @spec_limit,
             deadline
           ),
         {:ok, %{"version" => 1} = spec} <- Jason.decode(data),
         false <- Map.has_key?(spec, "dns") do
      :ok
    else
      _ ->
        unavailable(
          "native network membership requires a verified version 1 shim spec without managed DNS"
        )
    end
  end

  defp read_state(native, snapshot, deadline) do
    case native.backend.instance_state(native.client, snapshot.container.instance, deadline) do
      {:ok, %{"status" => "Stopped"}} when snapshot.container.status == "Stopped" ->
        {:ok, :stopped}

      {:ok, %{"status" => "Running", "pid" => pid} = state}
      when snapshot.container.status == "Running" and is_integer(pid) and pid > 0 ->
        primary_state(state, hd(snapshot.records))

      {:ok, %{"status" => "Frozen"}} ->
        {:error, 409, "cannot change the networks of a paused container"}

      _ ->
        unavailable("the container state is unconfirmed")
    end
  end

  defp primary_state(%{"pid" => pid} = state, record) do
    if active_address?(state, record) do
      {:ok, {:running, pid, primary_link(state)}}
    else
      unavailable("the active primary IPv4 endpoint cannot be verified")
    end
  end

  defp change(native, %{action: :connect} = request, snapshot, deadline, refused, tries) do
    case Enum.find(snapshot.records, &(&1["network_id"] == request.network.id)) do
      nil -> connect(native, request, snapshot, deadline, refused, tries)
      _ -> {:error, 409, "container is already connected to network #{request.network.name}"}
    end
  end

  defp change(native, %{action: :disconnect} = request, snapshot, deadline, _, _) do
    case Enum.find(snapshot.records, &(&1["network_id"] == request.network.id)) do
      %{"interface" => "eth0"} -> invalid("native engine cannot disconnect the primary network")
      %{"aliases" => []} = record -> disconnect(native, request, snapshot, record, deadline)
      nil -> {:error, 404, "container is not connected to network #{request.network.name}"}
      _ -> invalid("native engine cannot disconnect an endpoint with aliases")
    end
  end

  defp connect(native, request, snapshot, deadline, refused, tries) do
    with {:ok, interface} <- next_interface(snapshot),
         {:ok, record, device} <-
           Endpoints.secondary(
             native,
             request.network,
             request.requested,
             snapshot.records,
             interface,
             deadline,
             refused
           ),
         plan = connect_plan(request, snapshot.records, record, device),
         result <- mutate(native, snapshot, :patch, plan.body, deadline) do
      connect_result(result, native, request, snapshot, plan, deadline, refused, tries)
    end
  end

  defp connect_plan(request, records, record, device) do
    final = records ++ [record]
    marker = if request.state != :stopped, do: marker("connect", record)
    initial = if marker == nil, do: final, else: records
    config = EndpointRecords.config(initial) |> Map.merge(EndpointRecords.pending_config(marker))
    devices = %{record["interface"] => device}

    %{
      record: record,
      device: device,
      expected: initial,
      final: final,
      marker: marker,
      body: %{"devices" => devices, "config" => config}
    }
  end

  defp connect_result({:error, :precondition}, native, request, _, _, deadline, refused, tries)
       when tries > 1,
       do: begin_change(native, request, deadline, refused, tries - 1)

  defp connect_result(
         {:error, %Error{} = error},
         native,
         request,
         old,
         plan,
         deadline,
         refused,
         tries
       ) do
    if duplicate_address?(error, plan.record["ipv4"]) do
      retry_refused_address(native, request, old, plan, deadline, refused, tries)
    else
      unavailable("Incus refused the native endpoint")
    end
  end

  defp connect_result(outcome, native, request, old, plan, deadline, _, _)
       when outcome in [:ok, {:error, :uncertain}] do
    with {:ok, attached} <- confirm_attach(native, old.container, plan, deadline),
         :ok <- activate(native, request, attached, plan.record, deadline) do
      publish(native, request, attached, plan.marker, plan.final, deadline)
    end
  end

  defp connect_result(_, _, _, _, _, _, _, _),
    do: unavailable("native endpoint attachment could not be confirmed")

  defp duplicate_address?(%Error{kind: :native, http_status: 409, message: message}, ip)
       when is_binary(message),
       do: String.ends_with?(message, ~s(IP address "#{ip}" already defined on another NIC))

  defp duplicate_address?(%Error{kind: :operation_failed} = error, ip) do
    case Operation.data(error) do
      %{"status_code" => 400, "err" => message} when is_binary(message) ->
        String.ends_with?(message, ~s(IP address "#{ip}" already defined on another NIC))

      _ ->
        false
    end
  end

  defp duplicate_address?(_, _), do: false

  defp retry_refused_address(native, request, old, plan, deadline, refused, tries) do
    with {:ok, fresh} <- snapshot(native, old.container, deadline),
         true <- fresh.records == old.records and not EndpointRecords.pending?(fresh.raw),
         true <- absent_device?(fresh.raw, plan.record["interface"]) do
      if request.requested.requested == nil and tries > 1 do
        address = plan.record["ipv4"]
        refused = Map.update(refused, request.network.id, [address], &[address | &1])
        begin_change(native, request, deadline, refused, tries - 1)
      else
        {:error, 409, "IPv4 address #{plan.record["ipv4"]} is already in use"}
      end
    else
      _ -> unavailable("the refused native endpoint could not be reconciled")
    end
  end

  defp next_interface(snapshot) do
    devices = snapshot.raw["expanded_devices"] || snapshot.raw["devices"]

    positions =
      devices |> Map.keys() |> Enum.map(&EndpointRecords.index/1) |> Enum.filter(&is_integer/1)

    interface = "eth#{Enum.max(positions, fn -> 0 end) + 1}"

    if EndpointRecords.index(interface),
      do: {:ok, interface},
      else: unavailable("no secondary interface can be assigned")
  end

  defp confirm_attach(native, container, plan, deadline) do
    with {:ok, observed} <- snapshot(native, container, deadline),
         true <- observed.records == plan.expected,
         true <- EndpointRecords.observes_pending?(observed.raw, plan.marker),
         true <- matches_device?(observed.raw, plan.record["interface"], plan.device) do
      {:ok, observed}
    else
      _ -> unavailable("native endpoint attachment could not be confirmed")
    end
  end

  defp matches_device?(data, interface, desired) do
    devices = data["devices"]
    expanded = data["expanded_devices"] || devices
    devices[interface] == desired and expanded[interface] == desired
  end

  defp activate(native, %{state: :stopped} = request, attached, _, deadline),
    do: confirm_state(native, request, attached, fn _ -> true end, deadline, @observe_retries)

  defp activate(native, request, attached, record, deadline) do
    interface = record["interface"]
    wait_unconfigured = fn state -> unconfigured?(state, interface) end

    with :ok <-
           confirm_state(native, request, attached, wait_unconfigured, deadline, @observe_retries),
         command = [
           Shim.init_path(),
           "network-activate",
           interface,
           "#{record["ipv4"]}/#{record["prefix"]}"
         ],
         {:ok, %{status: 0}} <-
           native.backend.exec(native.client, attached.container.instance, command, deadline) do
      confirm_state(
        native,
        request,
        attached,
        &active_address?(&1, record),
        deadline,
        @observe_retries
      )
    else
      {:error, _, _} = error -> error
      _ -> unavailable("the running shim did not confirm secondary IPv4 activation")
    end
  end

  defp disconnect(native, request, snapshot, record, deadline) do
    interface = record["interface"]

    with :ok <- Endpoints.verify_network(native, request.network, deadline),
         expected = Endpoints.secondary_device(record, request.network),
         true <- matches_device?(snapshot.raw, interface, expected),
         :ok <-
           confirm_state(
             native,
             request,
             snapshot,
             &active_address?(&1, record),
             deadline,
             @observe_retries
           ),
         remaining = Enum.reject(snapshot.records, &(&1["id"] == record["id"])),
         marker = if(request.state != :stopped, do: marker("disconnect", record)),
         {:ok, body} <- without_endpoint(snapshot.raw, interface, remaining, marker),
         result when result in [:ok, {:error, :uncertain}] <-
           mutate(native, snapshot, :put, body, deadline),
         {:ok, observed} <- snapshot(native, snapshot.container, deadline),
         true <-
           observed.records == remaining and
             EndpointRecords.observes_pending?(observed.raw, marker),
         true <- absent_device?(observed.raw, interface),
         :ok <-
           confirm_state(
             native,
             request,
             observed,
             &is_nil(nic_state(&1, interface)),
             deadline,
             @observe_retries
           ) do
      publish(native, request, observed, marker, remaining, deadline)
    else
      {:error, _, _} = error -> error
      _ -> unavailable("native endpoint removal could not be confirmed")
    end
  end

  defp without_endpoint(data, interface, records, marker) do
    with {:ok, model} <- Model.decode("Instance", data),
         {:ok, %Model{data: writable}} <- Model.writable(model) do
      config =
        EndpointRecords.config(records) |> Map.merge(EndpointRecords.pending_config(marker))

      {:ok,
       writable
       |> Map.update!("devices", &Map.delete(&1, interface))
       |> Map.update!("config", &Map.merge(&1, config))}
    end
  end

  defp absent_device?(data, interface) do
    devices = data["devices"]
    expanded = data["expanded_devices"] || devices
    not Map.has_key?(devices, interface) and not Map.has_key?(expanded, interface)
  end

  defp publish(_, _, _, nil, _, _), do: {:ok, 200}

  defp publish(native, request, observed, marker, records, deadline) do
    config = EndpointRecords.config(records) |> Map.merge(EndpointRecords.pending_config(nil))

    with {:ok, fresh} <- snapshot(native, observed.container, deadline),
         true <- fresh.records == observed.records,
         true <- EndpointRecords.observes_pending?(fresh.raw, marker),
         true <- same_device?(fresh.raw, observed.raw, marker),
         :ok <-
           confirm_state(
             native,
             request,
             fresh,
             published_check(marker),
             deadline,
             @observe_retries
           ),
         result when result in [:ok, {:error, :uncertain}] <-
           mutate(native, fresh, :patch, %{"config" => config}, deadline),
         {:ok, final} <- snapshot(native, observed.container, deadline),
         true <- final.records == records and not EndpointRecords.pending?(final.raw) do
      {:ok, 200}
    else
      _ -> unavailable("native endpoint record publication could not be confirmed")
    end
  end

  defp same_device?(fresh, observed, %{
         "action" => "connect",
         "endpoint" => %{"interface" => interface}
       }),
       do: matches_device?(fresh, interface, observed["devices"][interface])

  defp same_device?(fresh, _, %{
         "action" => "disconnect",
         "endpoint" => %{"interface" => interface}
       }),
       do: absent_device?(fresh, interface)

  defp published_check(%{"action" => "connect", "endpoint" => record}),
    do: &active_address?(&1, record)

  defp published_check(%{"action" => "disconnect", "endpoint" => %{"interface" => interface}}),
    do: &is_nil(nic_state(&1, interface))

  defp confirm_state(native, request, observed, check, deadline, attempts) do
    result = native.backend.instance_state(native.client, observed.container.instance, deadline)

    cond do
      consistent?(request.state, result, check) ->
        :ok

      attempts > 1 and System.monotonic_time(:millisecond) + @observe_delay < deadline ->
        Process.sleep(@observe_delay)
        confirm_state(native, request, observed, check, deadline, attempts - 1)

      true ->
        unavailable("the live secondary IPv4 state could not be confirmed")
    end
  end

  defp consistent?(:stopped, {:ok, %{"status" => "Stopped"}}, _), do: true

  defp consistent?(
         {:running, pid, primary_link},
         {:ok, %{"status" => "Running", "pid" => pid} = state},
         check
       ),
       do: primary_link(state) == primary_link and check.(state)

  defp consistent?(_, _, _), do: false

  defp unconfigured?(state, interface) do
    case nic_state(state, interface) do
      %{"state" => "down", "addresses" => addresses} when is_list(addresses) ->
        not Enum.any?(addresses, &ipv4?/1)

      _ ->
        false
    end
  end

  defp active_address?(state, record) do
    case nic_state(state, record["interface"]) do
      %{"state" => "up", "addresses" => addresses} when is_list(addresses) ->
        Enum.any?(addresses, fn address ->
          ipv4?(address) and address["address"] == record["ipv4"] and
            address["netmask"] == Integer.to_string(record["prefix"])
        end)

      _ ->
        false
    end
  end

  defp ipv4?(%{"family" => "inet"}), do: true
  defp ipv4?(_), do: false

  # Incus reports interface identity and addresses without the guest routing
  # table. The qualified shim request takes only a secondary interface and CIDR,
  # and the managed secondary device is written without a gateway.
  defp primary_link(state) do
    case nic_state(state, "eth0") do
      %{} = interface -> Map.take(interface, ~w(addresses host_name hwaddr mtu state type))
      _ -> nil
    end
  end

  defp nic_state(state, interface), do: get_in(state, ["network", interface])

  defp mutate(native, snapshot, method, body, deadline) do
    native.backend.change_endpoint(
      native.client,
      snapshot.container.instance,
      method,
      body,
      snapshot.etag,
      deadline
    )
  end

  defp marker(action, record), do: %{"action" => action, "endpoint" => record}

  defp invalid(message), do: {:error, 400, message}
  defp unavailable(message), do: {:error, 503, "native engine: " <> message}
end
