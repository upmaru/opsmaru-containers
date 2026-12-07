defmodule Opsmaru.Containers.Native.EndpointRequest do
  @moduledoc false

  alias Jason.OrderedObject
  alias Opsmaru.Containers.Native.Translate

  @builtin ["", "default", "bridge", "none", "host"]
  @fields ~w(Aliases IPAMConfig MacAddress NetworkID)

  def managed?(mode) when is_binary(mode),
    do: mode not in @builtin and not String.starts_with?(mode, "container:")

  def managed?(_), do: false

  def decode(body, mode) do
    with {:ok, %OrderedObject{} = document} <- Jason.decode(body, objects: :ordered_objects),
         {:ok, config} <- field(document, "networkingconfig"),
         {:ok, endpoints} <- field(config, "endpointsconfig"),
         {:ok, pairs} <- pairs(endpoints, mode),
         {:ok, requests} <- request_entries(pairs) do
      {:ok, requests}
    else
      _ -> {:error, 400, "native engine cannot honour: NetworkingConfig.EndpointsConfig"}
    end
  end

  def member_reference(body) do
    with {:ok, %OrderedObject{} = object} <- Jason.decode(body, objects: :ordered_objects),
         {:ok, reference} when is_binary(reference) and byte_size(reference) in 1..255 <-
           field(object, "container") do
      {:ok, reference, object}
    else
      _ -> {:error, 400, "Invalid Docker network membership request"}
    end
  end

  def member_settings(:connect, object, network) do
    with true <- member_fields?(object, ["container", "endpointconfig"]),
         {:ok, value} <- field(object, "endpointconfig"),
         {:ok, %{aliases: [], id: id} = request} <- request(network.name, value),
         true <- id in [nil, network.id] do
      {:ok, request}
    else
      _ ->
        {:error, 400,
         "native engine requires a supported secondary IPv4 endpoint without aliases"}
    end
  end

  def member_settings(:disconnect, object, _) do
    with true <- member_fields?(object, ["container", "force"]),
         {:ok, value} when value in [nil, false] <- field(object, "force") do
      {:ok, nil}
    else
      _ -> {:error, 400, "native engine does not support forced network disconnect"}
    end
  end

  defp member_fields?(%OrderedObject{values: fields}, allowed),
    do: Enum.all?(fields, fn {key, _} -> String.downcase(key) in allowed end)

  defp field(nil, _), do: {:ok, nil}

  defp field(%OrderedObject{values: values}, name) do
    case for({key, value} <- values, String.downcase(key) == name, do: value) do
      [] -> {:ok, nil}
      [value] -> {:ok, value}
      _ -> :error
    end
  end

  defp field(_, _), do: :error

  defp pairs(nil, mode), do: {:ok, [{mode, nil}]}
  defp pairs(%OrderedObject{values: []}, mode), do: pairs(nil, mode)

  defp pairs(%OrderedObject{values: pairs}, _) do
    names = Enum.map(pairs, &elem(&1, 0))

    if length(Enum.uniq(names)) == length(names) and
         Enum.all?(names, &(managed?(&1) and byte_size(&1) in 1..255)),
       do: {:ok, pairs},
       else: :error
  end

  defp pairs(_, _), do: :error

  defp request_entries(pairs) do
    Enum.reduce_while(pairs, {:ok, []}, fn {reference, value}, {:ok, requests} ->
      case request(reference, value) do
        {:ok, endpoint} -> {:cont, {:ok, [endpoint | requests]}}
        :error -> {:halt, :error}
      end
    end)
    |> case do
      {:ok, requests} -> {:ok, Enum.reverse(requests)}
      :error -> :error
    end
  end

  defp request(reference, value) do
    with {:ok, settings} <- settings(value, @fields),
         {:ok, ipam} <- settings(settings["IPAMConfig"], ["IPv4Address"]),
         {:ok, address} <- address(ipam["IPv4Address"]),
         {:ok, mac} <- mac(settings["MacAddress"]),
         {:ok, id} <- network_id(settings["NetworkID"]),
         {:ok, aliases} <- aliases(settings["Aliases"]) do
      {:ok, %{reference: reference, id: id, aliases: aliases, requested: address, mac: mac}}
    else
      _ -> :error
    end
  end

  defp settings(nil, _), do: {:ok, %{}}

  defp settings(%OrderedObject{values: values}, fields) do
    known = Map.new(fields, &{String.downcase(&1), &1})

    Enum.reduce_while(values, {:ok, %{}}, fn {key, value}, {:ok, settings} ->
      case Map.fetch(known, String.downcase(key)) do
        {:ok, field} when is_map_key(settings, field) -> {:halt, :error}
        {:ok, field} -> {:cont, {:ok, Map.put(settings, field, value)}}
        :error -> default_field(key, value, settings)
      end
    end)
  end

  defp settings(_, _), do: :error

  defp default_field(key, value, settings) do
    if neutral?(key, value), do: {:cont, {:ok, settings}}, else: {:halt, :error}
  end

  defp neutral?(_, %OrderedObject{values: []}), do: true
  defp neutral?(key, value), do: Translate.default?(key, value)

  defp address(value) when value in [nil, ""], do: {:ok, nil}

  defp address(value) when is_binary(value) do
    case :inet.parse_ipv4strict_address(String.to_charlist(value)) do
      {:ok, _} -> {:ok, value}
      _ -> :error
    end
  end

  defp address(_), do: :error

  defp network_id(value) when value in [nil, ""], do: {:ok, nil}

  defp network_id(value) when is_binary(value) do
    if Regex.match?(~r/\A[0-9a-f]{64}\z/, value), do: {:ok, value}, else: :error
  end

  defp network_id(_), do: :error

  def mac(value) when value in [nil, ""], do: {:ok, nil}

  def mac(value) when is_binary(value) do
    if Regex.match?(~r/\A[[:xdigit:]][02468aAcCeE](:[[:xdigit:]]{2}){5}\z/, value) and
         value != "00:00:00:00:00:00",
       do: {:ok, String.downcase(value)},
       else: :error
  end

  def mac(_), do: :error

  defp aliases(nil), do: {:ok, []}

  defp aliases(values) when is_list(values) do
    if Enum.all?(values, &valid_alias?/1), do: {:ok, values}, else: :error
  end

  defp aliases(_), do: :error

  def valid_alias?(value) when is_binary(value) and byte_size(value) in 1..255,
    do: not String.contains?(value, <<0>>)

  def valid_alias?(_), do: false
end
