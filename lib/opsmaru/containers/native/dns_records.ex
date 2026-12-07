defmodule Opsmaru.Containers.Native.DNSRecords do
  @moduledoc false

  alias Opsmaru.Containers.Native.{Container, EndpointRecords, NetworkRequest}

  # Keep these bounds aligned with the shim's internal/dns/records.go.
  @file_limit 256 * 1024
  @name_limit 512
  @tcp_limit 65_535
  @dns_header 12
  @record_header 12
  @question_suffix 4
  @label ~r/\A[a-z0-9_-]{1,63}\z/

  def file_limit, do: @file_limit

  def name(value) when is_binary(value) and byte_size(value) <= 254 do
    name = value |> String.downcase(:ascii) |> String.replace_suffix(".", "")

    if byte_size(name) in 1..253 and Enum.all?(String.split(name, "."), &Regex.match?(@label, &1)),
      do: {:ok, name},
      else: :error
  end

  def name(_), do: :error

  def encode(recipient, rows) do
    scope = MapSet.new(recipient, &network/1)

    with {:ok, names} <- Enum.reduce_while(rows, {:ok, %{}}, &add_peer(&1, &2, scope)),
         records = Map.new(names, fn {name, addresses} -> {name, Enum.sort(addresses)} end),
         true <- responses_fit?(records),
         {:ok, data} <- Jason.encode(%{"version" => 1, "records" => records}),
         true <- byte_size(data) <= @file_limit do
      {:ok, data}
    else
      _ -> {:error, 503, "native engine: DNS records exceed the verified shim format"}
    end
  end

  defp network(endpoint),
    do: Map.take(endpoint, ~w(network_id network_name gateway prefix))

  defp add_peer(row, {:ok, names}, scope) do
    with {:ok, container} <- Container.from_instance(row),
         false <- container.dns == "staging",
         false <- EndpointRecords.pending?(row),
         {:ok, endpoints, _} <- EndpointRecords.read(row) do
      memberships = Enum.filter(endpoints, &MapSet.member?(scope, network(&1)))
      identity = [container.name, binary_part(container.id, 0, 12)]

      Enum.reduce_while(memberships, {:ok, names}, &add_endpoint(&1, &2, identity))
      |> continue()
    else
      _ -> {:cont, {:ok, names}}
    end
  end

  defp add_endpoint(endpoint, {:ok, names}, identity) do
    case NetworkRequest.address(endpoint["ipv4"]) do
      {:ok, address} ->
        spellings = identity ++ endpoint["aliases"]
        address = NetworkRequest.format(address)

        Enum.reduce_while(spellings, {:ok, names}, &add_name(&1, &2, address))
        |> continue()

      _ ->
        {:halt, :error}
    end
  end

  defp add_name(spelling, {:ok, names}, address) do
    with {:ok, name} <- name(spelling),
         true <- map_size(names) < @name_limit or Map.has_key?(names, name) do
      names = Map.update(names, name, MapSet.new([address]), &MapSet.put(&1, address))
      {:cont, {:ok, names}}
    else
      _ -> {:halt, :error}
    end
  end

  defp continue({:ok, _} = result), do: {:cont, result}
  defp continue(:error), do: {:halt, :error}

  defp responses_fit?(records) do
    Enum.all?(records, &address_response_fits?/1) and ptr_responses_fit?(records)
  end

  defp address_response_fits?({name, addresses}) do
    question_size(byte_size(name)) + length(addresses) * (@record_header + 4) <= @tcp_limit
  end

  defp ptr_responses_fit?(records) do
    records
    |> Enum.reduce(%{}, fn {name, addresses}, sizes ->
      Enum.reduce(addresses, sizes, &add_ptr_size(&1, &2, name))
    end)
    |> Enum.all?(fn {_, size} -> size <= @tcp_limit end)
  end

  defp add_ptr_size(address, sizes, name) do
    # Reversing the octets leaves the address's textual length unchanged.
    base = question_size(byte_size(address) + byte_size(".in-addr.arpa"))
    answer = @record_header + byte_size(name) + 2
    Map.update(sizes, address, base + answer, &(&1 + answer))
  end

  defp question_size(text_length), do: @dns_header + text_length + 2 + @question_suffix
end
