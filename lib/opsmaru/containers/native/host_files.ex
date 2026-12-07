defmodule Opsmaru.Containers.Native.HostFiles do
  @moduledoc false

  alias Opsmaru.Containers.Native.DNSRecords

  @fields ~w(ExtraHosts DnsOptions)
  @destinations ~w(/etc/hostname /etc/hosts /etc/resolv.conf)
  @localhost """
  127.0.0.1	localhost
  ::1	localhost ip6-localhost ip6-loopback
  fe00::	ip6-localnet
  ff00::	ip6-mcastprefix
  ff02::1	ip6-allnodes
  ff02::2	ip6-allrouters
  """
  @limit 65_536
  @extra_limit 128

  def fields, do: @fields
  def requested?(host), do: Enum.any?(@fields, &(host[&1] not in [nil, []]))

  def prepare(host, gateway, binds) do
    with :ok <- bind_destinations(binds),
         {:ok, extra} <- extra(host["ExtraHosts"], gateway),
         {:ok, options} <- options(host["DnsOptions"]) do
      {:ok, %{extra: extra, options: options}}
    end
  end

  defp bind_destinations(binds) do
    if Enum.any?(binds, &protected?(&1["Destination"])),
      do: invalid("a bind mount overlaps generated native host files"),
      else: :ok
  end

  defp protected?(path) do
    path = Path.expand(path, "/")

    path == "/" or
      Enum.any?(@destinations, fn file ->
        path == file or String.starts_with?(file, path <> "/") or
          String.starts_with?(path, file <> "/")
      end)
  end

  def files(spec, endpoints, plan) do
    hostname = spec["hostname"]
    existing = Map.get(spec, "files", %{})

    files =
      existing
      |> hostname_file(hostname)
      |> hosts_file(hostname, endpoints, plan.extra)

    if Enum.all?(files, fn {_, content} -> byte_size(content) <= @limit end),
      do: {:ok, files},
      else: invalid("generated host files exceed the native shim limit")
  end

  defp hostname_file(files, nil), do: files
  defp hostname_file(files, hostname), do: Map.put_new(files, "hostname", hostname <> "\n")

  defp hosts_file(%{"hosts" => _} = files, _, _, []), do: files

  defp hosts_file(files, hostname, endpoints, extra) do
    local = if hostname, do: Enum.map(endpoints, &[&1["ipv4"], "\t", hostname, "\n"]), else: []
    entries = Enum.map(extra, fn {name, address} -> [address, "\t", name, "\n"] end)
    Map.put(files, "hosts", IO.iodata_to_binary([@localhost, local, entries]))
  end

  defp extra(nil, _), do: {:ok, []}

  defp extra(entries, gateway) when is_list(entries) and length(entries) <= @extra_limit do
    Enum.reduce_while(entries, {:ok, []}, fn entry, {:ok, found} ->
      case extra_entry(entry, gateway) do
        {:ok, host} -> {:cont, {:ok, [host | found]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, entries} -> {:ok, Enum.reverse(entries)}
      error -> error
    end
  end

  defp extra(_, _), do: invalid("invalid HostConfig.ExtraHosts")

  defp extra_entry(entry, gateway) when is_binary(entry) and byte_size(entry) <= 320 do
    with [hostname, address] <- String.split(entry, [":", "="], parts: 2),
         {:ok, hostname} <- DNSRecords.name(hostname) do
      case extra_address(address, gateway) do
        {:ok, address} -> {:ok, {hostname, address}}
        :error -> invalid("invalid address in HostConfig.ExtraHosts")
        error -> error
      end
    else
      _ -> invalid("invalid host in HostConfig.ExtraHosts")
    end
  end

  defp extra_entry(_, _), do: invalid("invalid HostConfig.ExtraHosts")

  defp extra_address("host-gateway", nil),
    do: invalid("HostConfig.ExtraHosts requires a configured native host gateway")

  defp extra_address("host-gateway", gateway), do: {:ok, gateway}

  defp extra_address(address, _) do
    address =
      if String.starts_with?(address, "[") and String.ends_with?(address, "]"),
        do: binary_part(address, 1, byte_size(address) - 2),
        else: address

    with {:ok, parsed} <- :inet.parse_strict_address(String.to_charlist(address)),
         charlist when is_list(charlist) <- :inet.ntoa(parsed) do
      {:ok, List.to_string(charlist)}
    else
      _ -> :error
    end
  end

  defp options(nil), do: options([])

  defp options(options) when is_list(options) and length(options) <= 32 do
    if Enum.all?(options, &option?/1) do
      values =
        if Enum.any?(options, &String.starts_with?(&1, "ndots:")),
          do: options,
          else: ["ndots:0" | options]

      {:ok, Enum.join(values, " ")}
    else
      invalid("invalid HostConfig.DnsOptions")
    end
  end

  defp options(_), do: invalid("invalid HostConfig.DnsOptions")

  defp option?(option) when is_binary(option) and byte_size(option) <= 64,
    do: Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9_-]*(?::[0-9]+)?\z/, option)

  defp option?(_), do: false

  defp invalid(message), do: {:error, 400, "native engine: " <> message}
end
