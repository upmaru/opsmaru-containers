defmodule Opsmaru.Containers.Native.EndpointRecords do
  @moduledoc false

  alias Opsmaru.Containers.Native.{EndpointRequest, NetworkRequest}

  @key "user.opsmaru.containers.endpoints"
  @pending @key <> ".pending"
  @id ~r/\A[0-9a-f]{64}\z/
  @name ~r/\A[A-Za-z0-9][A-Za-z0-9_.-]*\z/

  def config(records), do: %{@key => Jason.encode!(records)}
  def pending_config(nil), do: %{@pending => ""}
  def pending_config(marker), do: %{@pending => Jason.encode!(marker)}

  def pending?(%{"config" => config}), do: config[@pending] not in [nil, ""]

  def observes_pending?(%{"config" => config}, nil), do: config[@pending] in [nil, ""]

  def observes_pending?(%{"config" => config}, marker),
    do: config[@pending] == pending_config(marker)[@pending]

  # Instances without complete, matching declarations retain their legacy
  # projection. A record alone is insufficient evidence of a NIC claim.
  def networks(instance) do
    case read(instance) do
      {:ok, _records, networks} -> networks
      :error -> nil
    end
  end

  def read(%{"config" => %{@key => encoded} = config, "devices" => devices} = instance)
      when is_binary(encoded) and is_map(devices) do
    expanded = instance["expanded_devices"] || devices

    with true <- is_map(expanded),
         {:ok, [%{"interface" => "eth0"} | _] = records} <- Jason.decode(encoded),
         true <- ordered_interfaces?(records),
         {:ok, networks, _network_ids, _endpoint_ids} <-
           project(records, devices, expanded, config) do
      {:ok, records, networks}
    else
      _ -> :error
    end
  end

  def read(_), do: :error

  def index("eth" <> number = interface) when byte_size(interface) <= 15 do
    case Integer.parse(number) do
      {index, ""} when index >= 0 ->
        if Integer.to_string(index) == number, do: index, else: nil

      _ ->
        nil
    end
  end

  def index(_), do: nil

  defp ordered_interfaces?(records) do
    if Enum.all?(records, &is_map/1) do
      indexes = Enum.map(records, &index(&1["interface"]))
      Enum.all?(indexes, &is_integer/1) and indexes == Enum.sort(Enum.uniq(indexes))
    else
      false
    end
  end

  defp project(records, devices, expanded, config) do
    Enum.reduce_while(records, {:ok, %{}, MapSet.new(), MapSet.new()}, fn record, acc ->
      interface = record["interface"]
      project_endpoint(record, interface, devices[interface], expanded[interface], config, acc)
    end)
  end

  defp project_endpoint(record, interface, device, expanded, config, acc) do
    {:ok, networks, network_ids, endpoint_ids} = acc

    with {:ok, name, network_id, id, response} <-
           verify(record, interface, device, expanded, config),
         false <- Map.has_key?(networks, name),
         false <- MapSet.member?(network_ids, network_id),
         false <- MapSet.member?(endpoint_ids, id) do
      {:cont,
       {:ok, Map.put(networks, name, response), MapSet.put(network_ids, network_id),
        MapSet.put(endpoint_ids, id)}}
    else
      _ -> {:halt, :error}
    end
  end

  defp verify(
         %{
           "id" => id,
           "network_id" => network_id,
           "network_name" => name,
           "interface" => interface,
           "ipv4" => address,
           "prefix" => prefix,
           "gateway" => gateway,
           "aliases" => aliases,
           "requested_mac" => requested_mac
         },
         interface,
         device,
         expanded,
         config
       ) do
    with true <- valid_identity?(id, network_id, name),
         true <- NetworkRequest.endpoint_subnet?(address, gateway, prefix),
         true <- is_list(aliases) and Enum.all?(aliases, &EndpointRequest.valid_alias?/1),
         bridge = "ocn-" <> binary_part(network_id, 0, 10),
         true <- matching_nic?(device, bridge, interface, address),
         true <- matching_nic?(expanded, bridge, interface, address),
         {:ok, requested} <- EndpointRequest.mac(requested_mac),
         {:ok, local_mac} <- EndpointRequest.mac(device["hwaddr"]),
         {:ok, expanded_mac} <- EndpointRequest.mac(expanded["hwaddr"]),
         true <- local_mac == expanded_mac and requested in [nil, local_mac] do
      mac = expanded_mac || runtime_mac(config["volatile.#{interface}.hwaddr"])

      {:ok, name, network_id, id,
       %{
         "IPAddress" => address,
         "IPPrefixLen" => prefix,
         "Gateway" => gateway,
         "MacAddress" => mac || "",
         "NetworkID" => network_id,
         "EndpointID" => id,
         "Aliases" => if(aliases == [], do: nil, else: aliases),
         "DNSNames" => nil
       }}
    else
      _ -> :error
    end
  end

  defp verify(_, _, _, _, _), do: :error

  defp valid_identity?(id, network_id, name) do
    is_binary(id) and Regex.match?(@id, id) and is_binary(network_id) and
      Regex.match?(@id, network_id) and is_binary(name) and byte_size(name) in 1..255 and
      Regex.match?(@name, name)
  end

  defp matching_nic?(
         %{
           "type" => "nic",
           "network" => bridge,
           "name" => interface,
           "ipv4.address" => address,
           "security.ipv4_filtering" => "true"
         } = device,
         bridge,
         interface,
         address
       ) do
    case interface do
      "eth0" -> device["ipv4.gateway"] in [nil, ""]
      _ -> device["ipv4.gateway"] == "none"
    end
  end

  defp matching_nic?(_, _, _, _), do: false

  defp runtime_mac(value) do
    case EndpointRequest.mac(value) do
      {:ok, mac} -> mac
      _ -> nil
    end
  end
end
