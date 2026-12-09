defmodule Opsmaru.Containers.Native.PortRequest do
  @moduledoc false

  @fields ~w(HostConfig.PortBindings HostConfig.PublishAllPorts)
  @protocols ~w(tcp udp)
  @standalone_addresses ["", "0.0.0.0", "127.0.0.1"]

  def fields, do: @fields

  def fields(:standalone), do: ["HostConfig.PortBindings"]
  def fields(true), do: fields()
  def fields(false), do: []

  def requested?(host) do
    host["PortBindings"] not in [nil, %{}, []] or host["PublishAllPorts"] not in [nil, false]
  end

  def prepare(host, top, :standalone) do
    with bindings when is_map(bindings) or bindings in [nil, []] <- host["PortBindings"],
         {:ok, request} <- prepare(host, top, true),
         true <- standalone?(request) do
      {:ok, request}
    else
      _ -> {:error, 400, "native engine cannot honour: standalone IPv4 TCP port publications"}
    end
  end

  def prepare(host, top, enabled?) do
    if enabled? and requested?(host), do: parse(host, top), else: {:ok, nil}
  end

  defp standalone?(nil), do: true

  defp standalone?(%{bindings: bindings, publish_all: false}) do
    Enum.all?(bindings, fn {key, entries} ->
      match?({:ok, {_, "tcp"}}, container_port(key)) and
        Enum.all?(entries, &(&1["HostIp"] in @standalone_addresses))
    end)
  end

  defp standalone?(_), do: false

  defp parse(host, top) do
    with true <- host["PublishAllPorts"] in [nil, true, false],
         true <- host["NetworkMode"] != "none" and top["NetworkDisabled"] != true,
         {:ok, bindings} <- bindings(host["PortBindings"] || %{}) do
      {:ok, %{bindings: bindings, publish_all: host["PublishAllPorts"] == true}}
    else
      _ -> {:error, 400, "native engine cannot honour: IPv4 TCP or UDP port publications"}
    end
  end

  defp bindings(bindings) when is_map(bindings) do
    bindings
    |> Enum.sort()
    |> Enum.reduce_while({:ok, %{}}, fn {key, bindings}, {:ok, parsed} ->
      with {:ok, _} <- container_port(key),
           {:ok, bindings} <- parse_bindings(bindings) do
        {:cont, {:ok, Map.put(parsed, key, bindings)}}
      else
        _ -> {:halt, :error}
      end
    end)
  end

  defp bindings(_), do: :error

  defp parse_bindings(nil), do: {:ok, []}

  defp parse_bindings(bindings) when is_list(bindings) do
    Enum.reduce_while(bindings, {:ok, []}, fn binding, {:ok, parsed} ->
      case bind(binding) do
        {:ok, binding} -> {:cont, {:ok, [binding | parsed]}}
        :error -> {:halt, :error}
      end
    end)
    |> case do
      {:ok, parsed} -> {:ok, Enum.reverse(parsed)}
      error -> error
    end
  end

  defp parse_bindings(_), do: :error

  defp bind(binding) when is_map(binding) do
    keys = Map.keys(binding)

    with true <- Enum.all?(keys, &(&1 in ["HostIp", "HostPort"])),
         host = Map.get(binding, "HostIp"),
         true <- is_nil(host) or is_binary(host),
         {:ok, _} <- host_ip(host || ""),
         port = Map.get(binding, "HostPort"),
         true <- is_nil(port) or is_binary(port),
         {:ok, _} <- bounds(port || "") do
      {:ok, %{"HostIp" => host || "", "HostPort" => port || ""}}
    else
      _ -> :error
    end
  end

  defp bind(_), do: :error

  def plan(nil, _, _), do: {:ok, []}

  def plan(%{bindings: bindings, publish_all: false}, _, _), do: expand(bindings)

  def plan(%{bindings: bindings, publish_all: true}, body, image) do
    with {:ok, exposed} <- exposed_ports(body, image),
         true <- Enum.all?(Map.keys(exposed), &match?({:ok, _}, container_port(&1))) do
      for_all = Map.new(exposed, fn {key, _} -> {key, []} end)
      expand(Map.merge(for_all, bindings), publish_all?: true)
    else
      _ -> {:error, 400, "native engine cannot publish all of the image's exposed ports"}
    end
  end

  def exposed_ports(body, image) when body in [nil, %{}] and image in [nil, %{}],
    do: {:ok, %{}}

  def exposed_ports(body, image) when is_map(body) and is_map(image),
    do: {:ok, Map.merge(image, body)}

  def exposed_ports(nil, image) when is_map(image), do: {:ok, image}
  def exposed_ports(body, nil) when is_map(body), do: {:ok, body}
  def exposed_ports(_, _), do: :error

  defp expand(bindings, opts \\ []) do
    publish_all? = Keyword.get(opts, :publish_all?, false)

    plans =
      for {key, bindings} <- Enum.sort(bindings),
          {:ok, {port, protocol}} = container_port(key),
          entry <- default_binding(bindings, publish_all?) do
        {:ok, address} = host_ip(entry["HostIp"])
        {:ok, {first, last}} = bounds(entry["HostPort"])

        %{
          "address" => address,
          "container_port" => port,
          "protocol" => protocol,
          "first" => first,
          "last" => last,
          "assigned" => if(first == last, do: first)
        }
      end

    {:ok, plans}
  end

  defp default_binding([], true), do: [%{"HostIp" => "", "HostPort" => ""}]
  defp default_binding(bindings, _), do: bindings

  def config(nil), do: %{}

  def config(%{bindings: bindings, publish_all: publish_all}) do
    %{"PortBindings" => bindings, "PublishAllPorts" => publish_all}
  end

  defp container_port(key) when is_binary(key) do
    case String.split(key, "/", parts: 2) do
      [value, protocol] when protocol in @protocols ->
        case number(value) do
          {:ok, port} -> {:ok, {port, protocol}}
          :error -> :error
        end

      _ ->
        :error
    end
  end

  defp container_port(_), do: :error

  def host_ip(""), do: {:ok, "0.0.0.0"}

  def host_ip(value) when is_binary(value) do
    case :inet.parse_ipv4strict_address(String.to_charlist(value)) do
      {:ok, address} -> {:ok, address |> :inet.ntoa() |> List.to_string()}
      _ -> :error
    end
  end

  def host_ip(_), do: :error

  def bounds(value) when value in ["", "0"], do: {:ok, {nil, nil}}

  def bounds(value) when is_binary(value) do
    case String.split(value, "-", parts: 2) do
      [first, last] ->
        with {:ok, first} <- number(first),
             {:ok, last} when first <= last <- number(last),
             do: {:ok, {first, last}},
             else: (_ -> :error)

      [port] ->
        with {:ok, port} <- number(port), do: {:ok, {port, port}}
    end
  end

  def bounds(_), do: :error

  defp number(value) do
    with true <- Regex.match?(~r/\A[0-9]+\z/, value),
         {port, ""} when port in 1..65_535 <- Integer.parse(value) do
      {:ok, port}
    else
      _ -> :error
    end
  end
end
