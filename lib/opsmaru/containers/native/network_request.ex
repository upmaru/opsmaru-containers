defmodule Opsmaru.Containers.Native.NetworkRequest do
  @moduledoc false

  import Bitwise

  alias Opsmaru.Containers.Docker.BindPolicy

  @mtu "com.docker.network.driver.mtu"
  @fields ~w(Name Driver Scope EnableIPv4 EnableIPv6 Internal Attachable Ingress ConfigOnly ConfigFrom Options Labels IPAM)
  @canonical Map.new(@fields, &{String.downcase(&1), &1})
  @ipam_fields Map.new(~w(Driver Options Config), &{String.downcase(&1), &1})
  @subnet_fields Map.new(
                   ~w(Subnet Gateway IPRange AuxiliaryAddresses),
                   &{String.downcase(&1), &1}
                 )

  def decode(body, placement? \\ false) do
    with {:ok, %{} = object} <- fields(body, placement?, :native),
         {:ok, name} <- name(object["Name"]),
         :ok <- flags(object),
         {:ok, options} <- strings(object["Options"], "Options"),
         {:ok, labels} <- strings(object["Labels"], "Labels"),
         {:ok, mtu} <- mtu(options),
         {:ok, ipam, address, range} <- ipam(object["IPAM"]) do
      {:ok,
       %{
         name: name,
         labels: labels,
         options: options,
         internal: object["Internal"] == true,
         ipam: ipam,
         bridge: bridge(address, range, mtu, object["Internal"] == true)
       }}
    else
      {:error, _, _} = error -> error
      _ -> invalid("Invalid Docker JSON request")
    end
  end

  @doc false
  def fields(body, placement?), do: fields(body, placement?, :collision)

  defp fields(body, false, _), do: Jason.decode(body)

  defp fields(body, true, purpose) do
    with {:ok, object} <- BindPolicy.decode_object(body),
         {:ok, %{} = values} <- Jason.decode(body) do
      case BindPolicy.compose_project(object) do
        {:ok, _project} ->
          placed_fields(canonicalize(values, @canonical), object, purpose)

        :unplaced ->
          {:ok, values}

        :invalid ->
          invalid("Invalid Compose create labels")
      end
    end
  end

  defp placed_fields(%{"IPAM" => %{} = ipam} = values, object, :native) do
    with {:ok, ordered_ipam} <- BindPolicy.object(BindPolicy.field(object, "ipam")),
         :ok <- validate_subnet_keys(BindPolicy.field(ordered_ipam, "config")) do
      ipam = canonicalize(ipam, @ipam_fields)

      ipam =
        case ipam do
          %{"Config" => subnets} when is_list(subnets) ->
            %{ipam | "Config" => Enum.map(subnets, &canonicalize(&1, @subnet_fields))}

          _ ->
            ipam
        end

      {:ok, %{values | "IPAM" => ipam}}
    end
  end

  defp placed_fields(values, _, _), do: {:ok, values}

  defp validate_subnet_keys(subnets) when is_list(subnets) do
    if Enum.all?(subnets, &match?({:ok, _}, BindPolicy.object(&1))),
      do: :ok,
      else: invalid("Invalid network IPAM configuration")
  end

  defp validate_subnet_keys(_), do: :ok

  defp canonicalize(values, fields) do
    Map.new(values, fn {key, value} ->
      {Map.get(fields, String.downcase(key), key), value}
    end)
  end

  def digest(request) do
    request
    |> :erlang.term_to_binary([:deterministic])
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  def resolved_ipam(request, address) do
    with {:ok, gateway, prefix, low, _high} <- cidr(address),
         [config] <- request.ipam do
      {:ok,
       %{
         "Driver" => "default",
         "Config" => [
           Map.merge(config, %{
             "Subnet" => "#{format(low)}/#{prefix}",
             "Gateway" => format(gateway)
           })
         ],
         "Options" => %{}
       }}
    else
      _ -> invalid("Incus did not report the managed bridge's IPv4 subnet")
    end
  end

  def subnet(%{"Config" => [%{"Subnet" => subnet}]}), do: subnet

  def endpoint_subnet?(address, gateway, prefix)
      when is_binary(gateway) and is_integer(prefix) and prefix in 1..30 do
    with {:ok, gateway, _, low, high} <- cidr("#{gateway}/#{prefix}"),
         {:ok, ip} <- address(address) do
      ip > low and ip < high and gateway > low and gateway < high and ip != gateway
    else
      _ -> false
    end
  end

  def endpoint_subnet?(_, _, _), do: false

  def overlaps?(%{"ipv4" => ip, "prefix" => prefix}, pool) do
    case cidr("#{ip}/#{prefix}") do
      {:ok, _, _, low, high} -> low <= pool.high and pool.low <= high
      _ -> true
    end
  end

  def endpoint_pool(%{"Config" => [ipam]}, config) when is_map(ipam) do
    with {:ok, gateway, prefix, low, high} <- cidr(config["ipv4.address"]),
         true <- gateway > low and gateway < high,
         true <- "#{format(low)}/#{prefix}" == ipam["Subnet"],
         true <- format(gateway) == ipam["Gateway"],
         {:ok, range} <- range(ipam["IPRange"], low, high),
         true <- (range || "") == (config["ipv4.dhcp.ranges"] || ""),
         {:ok, aux} <- aux(ipam["AuxiliaryAddresses"], low, high) do
      {:ok, first, last} = allocation_bounds(range, low, high)

      {:ok,
       %{
         gateway: gateway,
         prefix: prefix,
         low: low,
         high: high,
         first: first,
         last: last,
         auxiliary: Map.values(aux || %{})
       }}
    else
      _ -> :error
    end
  end

  def endpoint_pool(_, _), do: :error

  defp allocation_bounds(nil, low, high), do: {:ok, low + 1, high - 1}

  defp allocation_bounds(range, _, _) do
    [first, last] = String.split(range, "-", parts: 2)
    {:ok, first} = address(first)
    {:ok, last} = address(last)
    {:ok, first, last}
  end

  defp name(name) when is_binary(name) and byte_size(name) in 1..255 do
    if Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9_.-]*\z/, name),
      do: {:ok, name},
      else: invalid("Invalid network name #{inspect(name)}")
  end

  defp name(_), do: invalid("Network name is required")

  defp flags(object) do
    cond do
      object["Driver"] not in [nil, "", "bridge"] ->
        invalid("Unsupported network driver #{inspect(object["Driver"])}")

      object["Scope"] not in [nil, "", "local"] ->
        invalid("Unsupported network scope #{inspect(object["Scope"])}")

      object["EnableIPv6"] == true or object["EnableIPv4"] == false ->
        unqualified_ipv6()

      field =
          Enum.find(
            ~w(Attachable Ingress ConfigFrom ConfigOnly),
            &(object[&1] not in [nil, false])
          ) ->
        invalid("Unsupported network option #{field}")

      field =
          Enum.find(~w(EnableIPv4 EnableIPv6 Internal), &(object[&1] not in [nil, true, false])) ->
        invalid("Invalid network option #{field}")

      true ->
        :ok
    end
  end

  defp strings(nil, _), do: {:ok, %{}}

  defp strings(%{} = map, field) do
    if Enum.all?(map, fn {_key, value} -> is_binary(value) end),
      do: {:ok, map},
      else: invalid("Invalid network #{field}")
  end

  defp strings(_, field), do: invalid("Invalid network #{field}")

  defp mtu(options) do
    unknown =
      Enum.find(
        Map.keys(options),
        &(&1 != @mtu and String.starts_with?(&1, "com.docker.network."))
      )

    cond do
      unknown ->
        invalid("Unsupported network option #{unknown}")

      value = options[@mtu] ->
        case Integer.parse(value) do
          {mtu, ""} when mtu == 0 or mtu in 68..65_535 -> {:ok, value}
          _ -> invalid("Invalid network option #{@mtu}")
        end

      true ->
        {:ok, nil}
    end
  end

  defp ipam(nil), do: ipam(%{})

  defp ipam(%{} = ipam) do
    cond do
      ipam["Driver"] not in [nil, "", "default"] ->
        invalid("Unsupported IPAM driver #{inspect(ipam["Driver"])}")

      ipam["Options"] not in [nil, %{}] ->
        invalid("Unsupported IPAM options")

      ipam["Config"] in [nil, []] ->
        {:ok, [%{}], "auto", nil}

      true ->
        subnets(ipam["Config"])
    end
  end

  defp ipam(_), do: invalid("Invalid network IPAM")

  defp subnets(config) when is_list(config) do
    cond do
      Enum.any?(config, &ipv6_config?/1) -> unqualified_ipv6()
      match?([%{}], config) -> single_subnet(hd(config))
      true -> invalid("A native bridge requires one IPv4 subnet")
    end
  end

  defp subnets(_), do: invalid("Invalid network IPAM configuration")

  defp ipv6_config?(%{} = config) do
    Enum.any?(["Subnet", "Gateway", "IPRange"], fn key ->
      is_binary(config[key]) and String.contains?(config[key], ":")
    end)
  end

  defp ipv6_config?(_), do: false

  defp single_subnet(config) do
    with {:ok, _, prefix, low, high} <- cidr(config["Subnet"]),
         {:ok, gateway} <- gateway(config["Gateway"], low, high),
         {:ok, range} <- range(config["IPRange"], low, high),
         {:ok, aux} <- aux(config["AuxiliaryAddresses"], low, high) do
      candidate =
        %{"Subnet" => "#{format(low)}/#{prefix}", "Gateway" => format(gateway)}
        |> put("IPRange", config["IPRange"])
        |> put("AuxiliaryAddresses", aux)

      {:ok, [candidate], "#{format(gateway)}/#{prefix}", range}
    end
  end

  defp gateway(nil, low, high) when high - low > 1, do: {:ok, low + 1}
  defp gateway("", low, high), do: gateway(nil, low, high)

  defp gateway(value, low, high) do
    case address(value) do
      {:ok, ip} when ip > low and ip < high -> {:ok, ip}
      _ -> invalid("Invalid IPv4 gateway")
    end
  end

  defp range(value, _, _) when value in [nil, ""], do: {:ok, nil}

  defp range(value, low, high) do
    case cidr(value) do
      {:ok, _, _, first, last}
      when first >= low and last <= high and last > low and first < high ->
        {:ok, "#{format(max(first, low + 1))}-#{format(min(last, high - 1))}"}

      _ ->
        invalid("IPv4 IPRange must be inside the IPv4 subnet")
    end
  end

  defp aux(nil, _, _), do: {:ok, nil}

  defp aux(%{} = values, low, high) do
    if Enum.all?(values, fn {_, value} ->
         match?({:ok, ip} when ip > low and ip < high, address(value))
       end),
       do: {:ok, values},
       else: invalid("IPv4 auxiliary addresses must be inside the subnet")
  end

  defp aux(_, _, _), do: invalid("Invalid IPv4 auxiliary addresses")

  defp cidr(value) when is_binary(value) do
    with [text, bits] <- String.split(value, "/"),
         {:ok, ip} <- address(text),
         {prefix, ""} when prefix in 1..32 <- Integer.parse(bits) do
      host_mask = (1 <<< (32 - prefix)) - 1
      low = ip &&& bnot(host_mask)
      {:ok, ip, prefix, low, low + host_mask}
    else
      _ -> invalid("Invalid IPv4 subnet")
    end
  end

  defp cidr(_), do: invalid("Invalid IPv4 subnet")

  def address(value) when is_binary(value) do
    case :inet.parse_ipv4strict_address(String.to_charlist(value)) do
      {:ok, {a, b, c, d}} -> {:ok, :binary.decode_unsigned(<<a, b, c, d>>)}
      _ -> :error
    end
  end

  def address(_), do: :error

  def format(integer) do
    <<a, b, c, d>> = <<integer::32>>
    :inet.ntoa({a, b, c, d}) |> List.to_string()
  end

  defp bridge(address, range, mtu, internal) do
    %{
      "ipv4.address" => address,
      "ipv4.nat" => if(internal, do: "false", else: "true"),
      "ipv4.routing" => "true",
      "ipv6.address" => "none"
    }
    |> put("ipv4.dhcp.ranges", range)
    |> put("bridge.mtu", mtu)
  end

  defp put(map, _, nil), do: map
  defp put(map, _, ""), do: map
  defp put(map, key, value), do: Map.put(map, key, value)

  defp unqualified_ipv6,
    do: {:error, 503, "native engine: IPv6 network support is not qualified"}

  defp invalid(message), do: {:error, 400, message}
end
