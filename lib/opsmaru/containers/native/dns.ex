defmodule Opsmaru.Containers.Native.DNS do
  @moduledoc false
  require Logger

  alias Opsmaru.Containers.Native.{
    Container,
    DNSRecords,
    EndpointRecords,
    HostFiles,
    NetworkCreate,
    NetworkRegistry,
    NetworkRequest,
    Networks,
    Shim,
    Target
  }

  @state "/.opsmaru/state"
  @records @state <> "/dns.json"
  @spec_path "/.opsmaru/spec.json"
  @spec_limit 1_048_576
  @nameserver "nameserver 127.0.0.11\n"

  def plan(shim, name, prepared, endpoints, gateway) do
    cond do
      endpoints != [] and Target.generated_files?(shim) ->
        inputs(name, prepared.host, endpoints, gateway, prepared.mounts)

      HostFiles.requested?(prepared.host) ->
        invalid("the image architecture and network require a qualified generated-files shim")

      true ->
        {:ok, nil}
    end
  end

  def inputs(name, host, endpoints, gateway \\ nil, binds \\ []) do
    aliases = Enum.flat_map(endpoints, & &1.aliases)
    internal = Enum.all?(endpoints, & &1.network.internal)

    with :ok <- valid_names(Enum.reject([name | aliases], &is_nil/1), "DNS name or alias"),
         {:ok, upstreams} <- custom_upstreams(host["Dns"] || [], internal),
         {:ok, files} <- HostFiles.prepare(host, gateway, binds),
         {:ok, resolver} <- resolver_file(host["DnsSearch"] || [], files.options) do
      {:ok, %{upstreams: upstreams, resolver: resolver, files: files}}
    end
  end

  defp valid_names(names, field) do
    if Enum.all?(names, &match?({:ok, _}, DNSRecords.name(&1))),
      do: :ok,
      else: invalid("invalid #{field} for the native resolver")
  end

  defp custom_upstreams([], _), do: {:ok, []}

  defp custom_upstreams(_, true),
    do: invalid("custom DNS upstreams are unavailable on internal-only native networks")

  defp custom_upstreams(addresses, false) when length(addresses) <= 3 do
    if Enum.all?(addresses, &forwarder?/1),
      do: {:ok, Enum.uniq(addresses)},
      else: invalid("native DNS upstreams must be usable IPv4 addresses")
  end

  defp custom_upstreams(_, false), do: invalid("native DNS accepts at most three upstreams")

  defp forwarder?(address) do
    case NetworkRequest.address(address) do
      {:ok, value} -> value > 0 and value < 3_758_096_384 and address != "127.0.0.11"
      _ -> false
    end
  end

  defp resolver_file(search, options) do
    with :ok <- valid_names(Enum.reject(search, &(&1 == ".")), "DNS search suffix"),
         suffix = if(search == [], do: "", else: "search " <> Enum.join(search, " ") <> "\n"),
         file = @nameserver <> "options " <> options <> "\n" <> suffix,
         true <- byte_size(file) <= 65_536 do
      {:ok, file}
    else
      false -> invalid("native DNS search settings are too large")
      error -> error
    end
  end

  def config(nil), do: %{}
  def config(_plan), do: %{Container.dns_key() => "staging"}

  def install(native, instance, _id, shim, spec, nil, deadline),
    do: Shim.push(native, instance, shim, spec, deadline)

  def install(native, instance, id, shim, spec, plan, deadline) do
    lock(native, id, deadline, fn ->
      with {:ok, owned} <- recipient(native, instance, id, "staging", deadline),
           true <-
             owned.container.status == "Stopped" and not Container.stop_hint?(owned.container),
           true <- owned.container.init == shim.sha256,
           {:ok, records, networks} <- verified_endpoints(native, owned.row, deadline),
           {:ok, bytes} <- record_bytes(native, owned, records, deadline),
           {:ok, spec} <- configure_spec(spec, plan, records, networks),
           :ok <- Shim.push(native, instance, shim, spec, deadline),
           :ok <- create_state(native, instance, deadline),
           :ok <- replace(native, instance, bytes, deadline),
           :ok <- finish_install(native, owned, deadline) do
        :ok
      else
        false -> unavailable("the initial DNS recipient state could not be verified")
        error -> error
      end
    end)
  end

  defp configure_spec(spec, plan, endpoints, networks) do
    ordinary = Enum.find(networks, fn {network, _} -> not network.internal end)

    with {:ok, upstreams} <- select_upstreams(plan.upstreams, ordinary),
         {:ok, files} <- HostFiles.files(spec, endpoints, plan.files) do
      {:ok,
       spec
       |> Map.put("version", 2)
       |> Map.put("dns", %{"upstreams" => upstreams})
       |> Map.put("files", Map.put(files, "resolv_conf", plan.resolver))}
    end
  end

  defp select_upstreams([], nil), do: {:ok, []}
  defp select_upstreams([], {_, gateway}), do: {:ok, [gateway]}
  defp select_upstreams([_ | _] = custom, {_, _}), do: {:ok, custom}

  defp select_upstreams(_, nil),
    do: unavailable("the network policy no longer permits custom DNS upstreams")

  defp create_state(native, instance, deadline) do
    case native.backend.push_file(native.client, instance, @state, :directory, 0o700, deadline) do
      :ok -> :ok
      _ -> unavailable("the DNS state directory could not be prepared")
    end
  end

  defp finish_install(native, owned, deadline) do
    key = Container.dns_key()

    native.backend.update_config(
      native.client,
      owned.container.instance,
      fn config ->
        if config == owned.row["config"] do
          {:ok, %{key => "ready"}, :ready}
        else
          {:refuse, :changed}
        end
      end,
      deadline
    )
    |> installed(native, owned, deadline)
  end

  defp installed({:ok, :ready}, _, _, _), do: :ok

  defp installed({:error, :uncertain}, native, owned, deadline) do
    instance = owned.container.instance

    case recipient(native, instance, owned.container.id, "ready", deadline) do
      {:ok, ready} ->
        if Map.delete(ready.row["config"], Container.dns_key()) ==
             Map.delete(owned.row["config"], Container.dns_key()),
           do: :ok,
           else: unavailable("DNS installation could not be confirmed")

      _ ->
        unavailable("DNS installation could not be confirmed")
    end
  end

  defp installed(_, _, _, _), do: unavailable("DNS installation could not be confirmed")

  def start(_native, %{dns: nil}, _deadline, start) do
    with {:started, outcome} <- start.(), do: {:started, outcome, :ok}
  end

  def start(native, %{dns: "ready"} = container, deadline, start) do
    lock(native, container.id, deadline, fn ->
      start_locked(native, container, deadline, start)
    end)
  end

  def start(_, _, _, _), do: unavailable("the container's DNS installation is unconfirmed")

  defp start_locked(native, container, deadline, start) do
    with {:ok, initial} <- sync(native, container, "Stopped", deadline),
         {:ok, _} <- ready_recipient(native, container, "Stopped", deadline),
         {:started, outcome} <- start.() do
      # A peer may have committed a change while its refresher waited for
      # this start. Check the current owned instance and peer inventory
      # before releasing the lock, even if that refresher ran out of time.
      refreshed = refresh_running(native, container, deadline, initial)

      dns =
        if refreshed == :ok,
          do: :ok,
          else: unavailable("the container started and its DNS refresh could not be confirmed")

      {:started, outcome, dns}
    end
  end

  def unpause(_native, %{dns: nil}, _deadline, resume), do: resume.()

  def unpause(native, %{dns: "ready"} = container, deadline, resume) do
    lock(native, container.id, deadline, fn ->
      with {:ok, _} <- sync(native, container, "Frozen", deadline),
           {:ok, _} <- ready_recipient(native, container, "Frozen", deadline) do
        resume.()
      end
    end)
  end

  def unpause(_, _, _, _), do: unavailable("the container's DNS installation is unconfirmed")

  def rename(native, container, name) do
    if Target.generated_files?(native) and networks(container) != [],
      do: valid_names([name], "DNS name"),
      else: :ok
  end

  def networks(container) do
    for {_, endpoint} <- container.networks || %{}, do: endpoint["NetworkID"]
  end

  def refresh(_native, [], _deadline), do: :ok

  def refresh(native, affected, deadline) do
    if Target.generated_files?(native), do: refresh_peers(native, affected, deadline)
    :ok
  end

  def refresh_peers(native, affected, deadline) do
    case native.backend.list_instances(native.client, deadline) do
      {:ok, rows} ->
        rows
        |> Container.from_instances()
        |> Enum.filter(&affected_peer?(&1, affected))
        |> Enum.each(&refresh_peer(native, &1, deadline))

      _ ->
        Logger.warning("native engine: DNS recipients could not be listed")
    end
  end

  # A stopped or paused recipient may become active while a peer change
  # is being published. Queue on its lock and decide from its fresh state.
  defp affected_peer?(%{status: status, dns: "ready"} = container, affected)
       when status in ["Running", "Starting", "Stopped", "Frozen"],
       do: not MapSet.disjoint?(MapSet.new(networks(container)), MapSet.new(affected))

  defp affected_peer?(_, _), do: false

  defp refresh_peer(native, container, deadline) do
    result =
      lock(native, container.id, deadline, fn -> refresh_running(native, container, deadline) end)

    if result != :ok do
      Logger.warning("native engine: DNS update could not be confirmed for #{container.id}")
    end
  end

  defp refresh_running(native, container, deadline, previous \\ nil) do
    case recipient(native, container.instance, container.id, "ready", deadline) do
      {:ok, %{container: %{status: "Running"}} = owned} ->
        with {:ok, _} <- sync_recipient(native, owned, deadline, previous), do: :ok

      {:ok, %{container: %{status: status}}}
      when is_nil(previous) or status in ["Stopped", "Stopping", "Frozen"] ->
        :ok

      {:ok, _} ->
        unavailable("the current start's DNS recipient state could not be confirmed")

      error ->
        error
    end
  end

  defp sync(native, container, status, deadline) do
    with {:ok, owned} <- ready_recipient(native, container, status, deadline) do
      sync_recipient(native, owned, deadline)
    end
  end

  defp ready_recipient(native, container, status, deadline) do
    case recipient(native, container.instance, container.id, "ready", deadline) do
      {:ok, %{container: %{status: ^status}} = owned} -> {:ok, owned}
      {:ok, _} -> unavailable("the state of the DNS recipient could not be confirmed")
      error -> error
    end
  end

  defp sync_recipient(native, owned, deadline, previous \\ nil) do
    instance = owned.container.instance

    with :ok <- verify_spec(native, instance, deadline),
         {:ok, records, _} <- verified_endpoints(native, owned.row, deadline),
         {:ok, bytes} <- record_bytes(native, owned, records, deadline) do
      attempts = if owned.container.status == "Running", do: 2, else: 1

      result =
        if bytes == previous, do: :ok, else: replace(native, instance, bytes, deadline, attempts)

      with :ok <- result, do: {:ok, bytes}
    end
  end

  defp verify_spec(native, instance, deadline) do
    with {:ok, data} <-
           native.backend.read_file(native.client, instance, @spec_path, @spec_limit, deadline),
         {:ok,
          %{
            "version" => 2,
            "dns" => %{"upstreams" => upstreams},
            "files" => %{"resolv_conf" => content}
          }} <-
           Jason.decode(data),
         true <-
           is_list(upstreams) and is_binary(content) and String.starts_with?(content, @nameserver) do
      :ok
    else
      _ -> unavailable("the installed native DNS spec could not be verified")
    end
  end

  defp verified_endpoints(native, row, deadline) do
    registry = native.network_registry
    context = %{target: %{native: native}}

    with {:ok, endpoints, _} <- EndpointRecords.read(row),
         false <- EndpointRecords.pending?(row),
         {:ok, project} <- NetworkRegistry.workload(registry, deadline),
         {:ok, networks} <- Networks.list(context, deadline),
         {:ok, matched} <- match_networks(endpoints, networks, registry, project, deadline) do
      {:ok, endpoints, matched}
    else
      _ -> unavailable("the DNS recipient's native network memberships could not be verified")
    end
  end

  defp match_networks(endpoints, networks, registry, project, deadline) do
    lookup = Map.new(networks, &{&1.id, &1})

    Enum.reduce_while(endpoints, {:ok, []}, fn endpoint, {:ok, found} ->
      case verify_network(endpoint, lookup, registry, project, deadline) do
        {:ok, verified} -> {:cont, {:ok, [verified | found]}}
        :error -> {:halt, :error}
      end
    end)
    |> reverse()
  end

  defp reverse({:ok, networks}), do: {:ok, Enum.reverse(networks)}
  defp reverse(:error), do: :error

  defp verify_network(endpoint, lookup, registry, project, deadline) do
    with %{name: name} = network <- lookup[endpoint["network_id"]],
         true <- name == endpoint["network_name"],
         {:ok, pool} <- NetworkCreate.endpoint_pool(registry, network, project, deadline),
         true <- endpoint["prefix"] == pool.prefix,
         gateway = NetworkRequest.format(pool.gateway),
         true <- endpoint["gateway"] == gateway do
      {:ok, {network, gateway}}
    else
      _ -> :error
    end
  end

  defp recipient(native, instance, id, phase, deadline) do
    with {:ok, row, _} <- native.backend.get_instance(native.client, instance, deadline),
         {:ok, %Container{id: ^id, dns: ^phase} = container} <- Container.from_instance(row),
         true <- row["config"]["oci.entrypoint"] == Shim.init_path() do
      {:ok, %{row: row, container: container}}
    else
      _ -> unavailable("the owned DNS recipient could not be verified")
    end
  end

  defp record_bytes(native, owned, records, deadline) do
    case native.backend.list_instances(native.client, deadline) do
      {:ok, rows} ->
        # Use the recipient verified by its exact Incus name and full Docker ID.
        peers = Enum.reject(rows, &(&1["name"] == owned.container.instance))
        self = put_in(owned.row, ["config", Container.dns_key()], "ready")
        DNSRecords.encode(records, [self | peers])

      _ ->
        unavailable("native DNS endpoints could not be listed")
    end
  end

  defp replace(native, instance, bytes, deadline, attempts \\ 1) do
    case native.backend.replace_dns_records(native.client, instance, bytes, deadline) do
      :ok ->
        :ok

      {:error, :uncertain} ->
        verify_write(native, instance, bytes, deadline)

      {:error, reason}
      when attempts > 1 and reason in [:dns_rename_refused, :dns_temp_write_failed] ->
        replace(native, instance, bytes, deadline, attempts - 1)

      _ ->
        unavailable("the DNS record replacement was refused")
    end
  end

  defp verify_write(native, instance, bytes, deadline) do
    case native.backend.read_file(
           native.client,
           instance,
           @records,
           DNSRecords.file_limit(),
           deadline
         ) do
      {:ok, ^bytes} -> :ok
      _ -> unavailable("the DNS record write outcome is unknown")
    end
  end

  defp lock(native, id, deadline, action) do
    with %NetworkRegistry{} = registry <- native.network_registry,
         true <- NetworkRegistry.valid?(registry, native.client),
         true <- function_exported?(native.backend, :get_instance, 3),
         true <- function_exported?(native.backend, :replace_dns_records, 4) do
      NetworkRegistry.serialize_dns(registry, id, deadline, action)
    else
      _ -> unavailable("native DNS is unavailable for this target")
    end
  end

  defp invalid(message), do: {:error, 400, "native engine: " <> message}
  defp unavailable(message), do: {:error, 503, "native engine: " <> message}
end
