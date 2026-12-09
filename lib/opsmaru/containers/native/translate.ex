defmodule Opsmaru.Containers.Native.Translate do
  @moduledoc false
  # Create translation from `priv/docker/native-create.json` (design decision
  # 12). Field names match case-insensitively, as Go's JSON decoding does in
  # dockerd. A refused field, an unknown field, or a translated field with a
  # value native cannot honour is refused when it is not at its default.
  # Everything is decided before any Incus mutation.

  @table Path.expand("../../../../priv/docker/native-create.json", __DIR__)
  @external_resource @table

  @fields @table |> File.read!() |> Jason.decode!() |> Map.fetch!("fields")
  @classes Map.new(@fields, &{&1["field"], &1["class"]})
  @groups @fields
          |> Enum.map(& &1["field"])
          |> Enum.group_by(
            fn field ->
              case String.split(field, ".", parts: 2) do
                [_] -> :top
                [group, _] -> group
              end
            end,
            fn field -> field |> String.split(".") |> List.last() end
          )

  alias Opsmaru.Containers.Native.{
    EndpointRequest,
    HealthRequest,
    HostFiles,
    MountRequest,
    PortRequest,
    Ports,
    RestartPolicy,
    Signal,
    Target
  }

  @init "/.opsmaru/init"
  @reserved "/.opsmaru"
  @networks ["", "default", "bridge"]
  @attach_fields ~w(AttachStdin OpenStdin StdinOnce Tty)

  @doc "The table class of a field, such as `\"HostConfig.Memory\"`."
  def class(field), do: Map.get(@classes, field)

  @doc """
  The fields of a decoded create body that native cannot honour, without
  the image or host: `:ok` or `{:error, fields}`.
  """
  def eligibility(body, publication_mode \\ false)

  def eligibility(body, publication_mode) when is_map(body) do
    case normalise(body) do
      {:ok, normalised} ->
        case refusals(normalised, false, PortRequest.fields(publication_mode), false, []) do
          [] -> eligible_ports(normalised, publication_mode)
          fields -> {:error, fields}
        end

      :error ->
        {:error, ["(ambiguous field names)"]}
    end
  end

  def eligibility(_, _), do: {:error, ["(body)"]}

  defp eligible_ports(%{host: host, top: top}, mode) do
    case PortRequest.prepare(host, top, mode) do
      {:ok, _} -> :ok
      {:error, _, _} -> {:error, ["HostConfig.PortBindings"]}
    end
  end

  @doc """
  Checks a create body before anything is fetched or created: refusals,
  then bind sources through `map_source` (one absolute source to
  `{:ok, mapped}` or `:deny`, or `nil` when the host maps none). Returns
  `{:ok, prepared}` for `finish/2`, or a Docker-shaped 400. The native
  lifecycle allows named networks only with an explicit registry and checks
  the endpoints separately before image handoff.
  """
  def prepare(
        body,
        map_source,
        allow_managed? \\ false,
        health_version \\ nil,
        options \\ []
      ) do
    allow_restart? = Keyword.get(options, :restart, false)

    publication_mode =
      if not allow_managed? and Keyword.get(options, :standalone_ports, false),
        do: :standalone,
        else: allow_managed?

    with {:ok, normalised} <- normalise_or_400(body),
         managed? = allow_managed? and EndpointRequest.managed?(normalised.host["NetworkMode"]),
         allowed_fields = PortRequest.fields(publication_mode),
         allowed_fields = allowed_host_files(allowed_fields, managed?, options),
         {:ok, translated, mount_plan} <-
           mount_plan(normalised, Keyword.get(options, :mounts, false)),
         attach_fields = if(Keyword.get(options, :attach, false), do: @attach_fields, else: []),
         checked = without_restart(translated, allow_restart?),
         :ok <-
           refused(
             refusals(checked, managed?, allowed_fields, health_version != nil, attach_fields)
           ),
         {:ok, restart} <- RestartPolicy.prepare(normalised.host, allow_restart?),
         {:ok, health} <- HealthRequest.prepare(normalised.top, health_version),
         {:ok, ports} <- PortRequest.prepare(normalised.host, normalised.top, publication_mode),
         :ok <- image_given(normalised.top["Image"]),
         {:ok, devices, mounts} <- binds(translated.host, map_source) do
      mapped = mapped_host(translated.host, Enum.map(mounts, & &1["Source"]))

      host =
        if mount_plan, do: MountRequest.restore_host(normalised.host, mapped), else: mapped

      {:ok,
       Map.merge(normalised, %{
         host: host,
         binds: devices,
         mounts: mounts,
         managed?: managed?,
         ports: ports,
         health: health,
         mount_plan: mount_plan,
         restart: restart
       })}
    end
  end

  defp allowed_host_files(fields, managed?, options) do
    if managed? and Keyword.get(options, :generated_files, false),
      do: fields ++ Enum.map(HostFiles.fields(), &("HostConfig." <> &1)),
      else: fields
  end

  defp mount_plan(normalised, false), do: {:ok, normalised, nil}

  defp mount_plan(normalised, true) do
    with {:ok, plan} <- MountRequest.prepare(normalised.top, normalised.host) do
      host = Map.drop(plan.bind_host, ["ShmSize", "Tmpfs"])
      top = Map.delete(normalised.top, "Volumes")
      {:ok, %{normalised | host: host, top: top}, plan}
    end
  end

  defp without_restart(normalised, true),
    do: update_in(normalised.host, &Map.delete(&1, "RestartPolicy"))

  defp without_restart(normalised, false), do: normalised

  # The stored HostConfig carries the mapped sources, as dockerd stores the
  # body the nested bind policy rewrote. Binds come first, then Mounts, in the
  # order `binds/2` mapped them.
  defp mapped_host(host, []), do: host

  defp mapped_host(host, sources) do
    {binds, sources} = Enum.split(sources, length(host["Binds"] || []))

    host
    |> replace_sources("Binds", binds, fn bind, source ->
      [_ | rest] = String.split(bind, ":")
      Enum.join([source | rest], ":")
    end)
    |> replace_sources("Mounts", sources, &Map.put(&1, "Source", &2))
  end

  defp replace_sources(host, key, sources, replace) do
    case host[key] do
      list when is_list(list) and list != [] ->
        Map.put(host, key, Enum.zip_with(list, sources, replace))

      _ ->
        host
    end
  end

  @doc """
  Merges a prepared body with the nested engine's image inspect. Returns
  `%{spec, hostname, config, devices, docker, labels, autoremove}`, where
  `spec` lacks only the hostname, whose default needs the container ID.
  `log` is the host's default rotation (`Native.Target`'s `log`), which a
  body's `max-size` and `max-file` override one by one, as dockerd merges
  its `log-opts`.
  """
  def finish(
        %{top: top, host: host} = prepared,
        image,
        log \\ Target.default_log(),
        shim_digest \\ nil
      ) do
    image_config = image["Config"] || %{}

    with {:ok, attach} <- attach_spec(top, shim_digest),
         {:ok, process} <- process(top, host, image_config),
         {:ok, ports} <-
           PortRequest.plan(prepared.ports, top["ExposedPorts"], image_config["ExposedPorts"]),
         {:ok, mount_plan} <- completed_mounts(prepared, image) do
      {:ok,
       %{
         spec: process.spec |> Map.put("log", log(host["LogConfig"], log)) |> Map.merge(attach),
         hostname: present(top["Hostname"]),
         config: oci() |> Map.merge(limits(host)) |> Map.merge(Ports.config(ports)),
         devices:
           network(top, host) |> Map.merge(prepared.binds) |> Map.merge(Ports.devices(ports)),
         labels: process.labels,
         autoremove: host["AutoRemove"] == true,
         docker:
           top
           |> docker(host, process, prepared.mounts, image_config, prepared.ports)
           |> mounted_docker(host, mount_plan),
         mount_plan: mount_plan
       }}
    end
  end

  defp completed_mounts(%{mount_plan: nil}, _), do: {:ok, nil}

  defp completed_mounts(%{mount_plan: plan, mounts: binds}, image),
    do: MountRequest.complete(plan, image, binds)

  defp mounted_docker(docker, _, nil), do: docker

  defp mounted_docker(docker, host, _) do
    tmpfs = Map.take(host, ["Tmpfs", "ShmSize"])
    Map.update!(docker, "HostConfig", &Map.merge(&1, tmpfs))
  end

  @doc "The image reference of a prepared body."
  def image(%{top: top}), do: top["Image"]

  defp attach_spec(top, digest) do
    requested = Enum.filter(@attach_fields, &(top[&1] == true))

    cond do
      requested == [] ->
        {:ok, %{}}

      Target.attach_supported?(digest) ->
        enabled =
          for {key, field} <- [
                {"tty", "Tty"},
                {"open_stdin", "OpenStdin"},
                {"stdin_once", "StdinOnce"}
              ],
              top[field] == true,
              into: %{},
              do: {key, true}

        {:ok, Map.put(enabled, "version", 2)}

      true ->
        refused(requested)
    end
  end

  defp image_given(image) when is_binary(image) and image != "", do: :ok
  defp image_given(_), do: {:error, 400, "native engine: a create needs an Image"}

  defp normalise_or_400(body) do
    case normalise(body) do
      {:ok, normalised} -> {:ok, normalised}
      :error -> {:error, 400, "invalid JSON: duplicate field names"}
    end
  end

  defp refused([]), do: :ok

  defp refused(fields),
    do: {:error, 400, "native engine cannot honour: " <> Enum.join(fields, ", ")}

  # -- Normalisation ---------------------------------------------------------

  defp normalise(body) do
    with {:ok, top, unknown} <-
           canonical(body, @groups[:top] ++ ["HostConfig", "NetworkingConfig"], ""),
         {:ok, host, host_unknown} <-
           canonical(top["HostConfig"] || %{}, @groups["HostConfig"], "HostConfig."),
         {:ok, net, net_unknown} <-
           canonical(
             top["NetworkingConfig"] || %{},
             @groups["NetworkingConfig"],
             "NetworkingConfig."
           ) do
      {:ok,
       %{
         top: Map.drop(top, ["HostConfig", "NetworkingConfig"]),
         host: host,
         net: net,
         unknown: unknown ++ host_unknown ++ net_unknown
       }}
    end
  end

  defp canonical(object, names, prefix) when is_map(object) do
    lookup = Map.new(names, &{String.downcase(&1), &1})

    Enum.reduce_while(object, {:ok, %{}, []}, fn {key, value}, {:ok, known, unknown} ->
      case Map.fetch(lookup, String.downcase(key)) do
        {:ok, name} when is_map_key(known, name) -> {:halt, :error}
        {:ok, name} -> {:cont, {:ok, Map.put(known, name, value), unknown}}
        :error -> {:cont, {:ok, known, [{prefix <> key, value} | unknown]}}
      end
    end)
  end

  defp canonical(_, _, _), do: :error

  # -- Refusals --------------------------------------------------------------

  defp refusals(
         %{top: top, host: host, net: net, unknown: unknown},
         managed?,
         port_fields,
         health?,
         attach_fields
       ) do
    fields =
      by_class(top, "", attach_fields) ++
        by_class(host, "HostConfig.", port_fields) ++
        by_class(net, "NetworkingConfig.") ++
        for({field, value} <- unknown, not default?(field, value), do: field) ++
        values(top, host, net, managed?) ++
        health_refusal(top, health?) ++
        for(field <- attach_fields, top[field] not in [nil, false, true], do: field)

    fields |> Enum.uniq() |> Enum.sort()
  end

  defp health_refusal(top, false) do
    if default?("Healthcheck", top["Healthcheck"]), do: [], else: ["Healthcheck"]
  end

  defp health_refusal(_, true), do: []

  defp by_class(object, prefix, permitted \\ []) do
    for {name, value} <- object,
        field = prefix <> name,
        class(field) == "refused" and field not in permitted,
        not default?(field, value),
        do: field
  end

  @doc false
  # A field is at its default when absent, null or its type's zero value,
  # unless its table reason names another default.
  def default?("HostConfig.MemorySwappiness", -1), do: true
  def default?("HostConfig.Isolation", "default"), do: true

  def default?(field, []) when field in ["HostConfig.MaskedPaths", "HostConfig.ReadonlyPaths"],
    do: false

  def default?(_, value), do: value in [nil, false, 0, "", [], %{}]

  # Translated fields whose value native cannot honour.
  defp values(top, host, net, managed?) do
    (host_values(host, managed?) ++
       top_values(top) ++
       network_values(top, host, net, managed?))
    |> Enum.reject(&elem(&1, 1))
    |> Enum.map(&elem(&1, 0))
  end

  defp network_values(top, _, _, true),
    do: [{"NetworkDisabled", top["NetworkDisabled"] in [nil, false]}]

  defp network_values(_, host, net, false),
    do: [{"NetworkingConfig.EndpointsConfig", endpoints?(net["EndpointsConfig"], host)}]

  defp host_values(host, managed?) do
    [
      {"HostConfig.NetworkMode", managed? or network_mode(host) != :error},
      {"HostConfig.RestartPolicy", restart?(host["RestartPolicy"])},
      {"HostConfig.LogConfig", log_config(host["LogConfig"], Target.default_log()) != :error},
      {"HostConfig.Binds", binds_valid?(host["Binds"])},
      {"HostConfig.Mounts", mounts_valid?(host["Mounts"])},
      {"HostConfig.NanoCpus", nano_cpus?(host)},
      {"HostConfig.CpuQuota", cpu_quota?(host)},
      {"HostConfig.Memory", optional_integer?(host["Memory"], 6_291_456)},
      {"HostConfig.PidsLimit", optional?(host["PidsLimit"], &is_integer/1)},
      {"HostConfig.CpusetCpus", optional?(host["CpusetCpus"], &cpuset?/1)},
      {"HostConfig.Dns", strings?(host["Dns"])},
      {"HostConfig.DnsSearch", strings?(host["DnsSearch"])},
      {"HostConfig.GroupAdd", strings?(host["GroupAdd"])}
    ]
  end

  defp top_values(top) do
    [
      {"Entrypoint", strings?(top["Entrypoint"])},
      {"Cmd", strings?(top["Cmd"])},
      {"Env", env?(top["Env"])},
      {"Hostname", optional?(top["Hostname"], &hostname?/1)},
      {"Labels", optional?(top["Labels"], &string_map?/1)},
      {"StopTimeout", optional?(top["StopTimeout"], &is_integer/1)},
      {"StopSignal", optional?(top["StopSignal"], &(Signal.parse(&1) != :error))},
      {"Image", optional?(top["Image"], &is_binary/1)}
    ]
  end

  # Unset (null or empty string) or valid.
  defp optional?(value, _) when value in [nil, ""], do: true
  defp optional?(value, valid?), do: valid?.(value)

  defp nano_cpus?(host) do
    cond do
      not positive?(host["NanoCpus"]) -> true
      positive?(host["CpuQuota"]) or positive?(host["CpuPeriod"]) -> false
      true -> cpu_allowance(host) != :error
    end
  end

  defp network_mode(host) do
    case host["NetworkMode"] || "" do
      mode when mode in @networks -> :default
      "none" -> :none
      _ -> :error
    end
  end

  defp restart?(nil), do: true

  defp restart?(%{} = policy),
    do: (policy["Name"] || "") in ["", "no"] and (policy["MaximumRetryCount"] || 0) == 0

  defp restart?(_), do: false

  defp binds_valid?(nil), do: true

  defp binds_valid?(binds) when is_list(binds),
    do: Enum.all?(binds, &match?({:ok, _}, parse_bind(&1)))

  defp binds_valid?(_), do: false

  defp mounts_valid?(nil), do: true

  defp mounts_valid?(mounts) when is_list(mounts),
    do: Enum.all?(mounts, &match?({:ok, _}, parse_mount(&1)))

  defp mounts_valid?(_), do: false

  defp cpu_quota?(host) do
    quota = host["CpuQuota"]
    period = host["CpuPeriod"]

    cond do
      not optional_integer?(quota, 0) or not optional_integer?(period, 0) -> false
      positive?(period) and not positive?(quota) -> false
      positive?(period) and period not in 1_000..1_000_000 -> false
      positive?(quota) -> quota_allowance?(host)
      true -> true
    end
  end

  # At least 1 ms, and a ratio Incus can hold exactly.
  defp quota_allowance?(host),
    do: host["CpuQuota"] >= 1_000 and cpu_allowance(host) != :error

  defp endpoints?(nil, _), do: true
  defp endpoints?(endpoints, _) when endpoints == %{}, do: true

  defp endpoints?(%{} = endpoints, host) when map_size(endpoints) == 1 do
    [{name, settings}] = Map.to_list(endpoints)
    mode = host["NetworkMode"] || ""

    (name == mode or (mode in @networks and name in @networks)) and
      (settings == nil or
         (is_map(settings) and Enum.all?(settings, fn {k, v} -> default?(k, v) end)))
  end

  defp endpoints?(_, _), do: false

  # -- Process ---------------------------------------------------------------

  # Docker's merge of the create body with the image config (moby `merge`).
  defp process(top, host, image) do
    {entrypoint, cmd} = command(top["Entrypoint"], top["Cmd"], image)
    argv = entrypoint ++ cmd

    if argv == [] do
      {:error, 400, "No command specified"}
    else
      env = merge_env(top["Env"] || [], image["Env"] || [])

      {:ok,
       %{
         entrypoint: entrypoint,
         cmd: cmd,
         env: env,
         labels: Map.merge(image["Labels"] || %{}, top["Labels"] || %{}),
         spec: spec(argv, env, top, host, image)
       }}
    end
  end

  defp spec(argv, env, top, host, image) do
    %{
      "version" => 1,
      "argv" => argv,
      # An entry without `=` unsets the name, as moby's
      # `ReplaceOrAppendEnvValues` does at start. It stays in the spec so the
      # shim also removes its own defaults (`PATH`, `HOSTNAME`) by that name.
      "env" => env,
      "cwd" => inherited(top, image, "WorkingDir") || "/",
      "user" => inherited(top, image, "User") || "",
      "group_add" => host["GroupAdd"] || [],
      "stop_signal" => stop_signal(inherited(top, image, "StopSignal"))
    }
  end

  # The create body's value, or the image config's when the body's is unset.
  defp inherited(top, image, key), do: present(top[key]) || present(image[key])

  # `--entrypoint ""` resets the image entrypoint and keeps only the
  # body's command. An empty entrypoint keeps the image's command.
  defp command([""], cmd, _), do: {[], cmd || []}
  defp command([_ | _] = entrypoint, cmd, _), do: {entrypoint, cmd || []}
  defp command([], cmd, image), do: {[], image_cmd(cmd, image)}
  defp command(nil, cmd, image), do: {image["Entrypoint"] || [], image_cmd(cmd, image)}

  defp image_cmd(cmd, image) when cmd in [nil, []], do: image["Cmd"] || []
  defp image_cmd(cmd, _), do: cmd

  defp stop_signal(nil), do: "SIGTERM"

  defp stop_signal(value) do
    case Signal.parse(value) do
      {:ok, signal} -> signal
      :error -> "SIGTERM"
    end
  end

  defp merge_env([], image), do: image

  defp merge_env(user, image) do
    keys = MapSet.new(user, &env_key/1)
    user ++ Enum.reject(image, &MapSet.member?(keys, env_key(&1)))
  end

  defp env_key(entry), do: entry |> String.split("=", parts: 2) |> hd()

  # -- Incus configuration -----------------------------------------------------

  defp oci do
    %{"oci.entrypoint" => @init, "oci.uid" => "0", "oci.gid" => "0", "oci.cwd" => "/"}
  end

  defp limits(host) do
    [
      {"limits.memory", positive?(host["Memory"]) && "#{host["Memory"]}B"},
      {"limits.cpu.allowance", cpu_allowance(host)},
      {"limits.cpu", present(host["CpusetCpus"])},
      {"limits.processes", positive?(host["PidsLimit"]) && "#{host["PidsLimit"]}"},
      {"oci.dns.nameservers", joined(host["Dns"])},
      {"oci.dns.search", joined(host["DnsSearch"])}
    ]
    |> Enum.filter(fn {_, value} -> is_binary(value) end)
    |> Map.new()
  end

  defp joined([_ | _] = values), do: Enum.join(values, ",")
  defp joined(_), do: nil

  # NanoCpus is CPUs in billionths; CpuQuota and CpuPeriod are microseconds.
  # dockerd runs NanoCpus as a quota over a 100 ms period, truncated to whole
  # microseconds. Returns `nil` without a limit and `:error` for a ratio Incus
  # cannot hold exactly.
  defp cpu_allowance(host) do
    cond do
      positive?(host["NanoCpus"]) ->
        allowance(div(host["NanoCpus"] * 100_000, 1_000_000_000), 100_000)

      positive?(host["CpuQuota"]) ->
        period = if positive?(host["CpuPeriod"]), do: host["CpuPeriod"], else: 100_000
        allowance(host["CpuQuota"], period)

      true ->
        nil
    end
  end

  # Incus takes `limits.cpu.allowance` in whole milliseconds. The quota and
  # period are scaled by the smallest factor that makes both whole while the
  # period stays within the kernel's 1 s limit, so the ratio is kept exactly
  # (1.5 ms per 100 ms becomes 3ms/200ms). A ratio with no such factor is
  # refused rather than rounded.
  defp allowance(quota, period) when quota > 0 and period in 1..1_000_000 do
    Enum.find_value(1..div(1_000_000, period)//1, :error, fn factor ->
      if rem(quota * factor, 1_000) == 0 and rem(period * factor, 1_000) == 0,
        do: "#{div(quota * factor, 1_000)}ms/#{div(period * factor, 1_000)}ms"
    end)
  end

  defp allowance(_, _), do: :error

  defp network(top, host) do
    if network_mode(host) == :none or top["NetworkDisabled"] == true,
      do: %{"eth0" => %{"type" => "none"}},
      else: %{}
  end

  # `prepare/2` refused a log config this cannot read.
  defp log(config, default) do
    {:ok, log} = log_config(config, default)
    log
  end

  defp log_config(nil, default), do: {:ok, spec_log("local", default)}

  defp log_config(%{} = config, default) do
    options = config["Config"] || %{}

    case config["Type"] || "" do
      "none" when options == %{} ->
        {:ok, spec_log("none", default)}

      type when type in ["", "json-file", "local"] ->
        rotation(options, default)

      _ ->
        :error
    end
  end

  defp log_config(_, _), do: :error

  # A body's options override the host's default one by one. The result must
  # be one the shim accepts, or the create is refused rather than the start.
  defp rotation(options, default) when is_map(options) do
    with [] <- Map.keys(options) -- ["max-size", "max-file"],
         {:ok, size} <- size(options["max-size"], default.max_size),
         {:ok, files} <- files(options["max-file"], default.max_files),
         log = %{max_size: size, max_files: files},
         true <- Target.log?(log) do
      {:ok, spec_log("local", log)}
    else
      _ -> :error
    end
  end

  defp rotation(_, _), do: :error

  defp spec_log(driver, %{max_size: size, max_files: files}),
    do: %{"driver" => driver, "max_size" => size, "max_files" => files}

  # go-units `RAMInBytes`, which Docker's log options use.
  defp size(nil, default), do: {:ok, default}
  defp size(value, _), do: size(value)

  defp size(value) when is_binary(value) do
    case Regex.run(~r/\A(\d+(?:\.\d+)?) ?([kmgtp])?i?b?\z/i, value) do
      [_, number, unit | _] ->
        {number, _} = Float.parse(number)
        power = Enum.find_index(["", "k", "m", "g", "t", "p"], &(&1 == String.downcase(unit)))
        {:ok, round(number * Integer.pow(1024, power))}

      [_, number] ->
        {:ok, number |> Float.parse() |> elem(0) |> round()}

      nil ->
        :error
    end
  end

  defp size(_), do: :error

  defp files(nil, default), do: {:ok, default}
  defp files(value, _), do: files(value)

  defp files(value) when is_binary(value) do
    case Integer.parse(value) do
      {files, ""} when files >= 1 -> {:ok, files}
      _ -> :error
    end
  end

  defp files(_), do: :error

  # -- Binds -------------------------------------------------------------------

  defp binds(host, map_source) do
    entries =
      Enum.map(host["Binds"] || [], &elem(parse_bind(&1), 1)) ++
        Enum.map(host["Mounts"] || [], &elem(parse_mount(&1), 1))

    cond do
      entries == [] ->
        {:ok, %{}, []}

      map_source == nil ->
        {:error, 400,
         "native engine cannot honour: HostConfig.Binds (the host maps no bind sources)"}

      true ->
        map_binds(entries, map_source)
    end
  end

  defp map_binds(entries, map_source) do
    entries
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, %{}, []}, fn {entry, index}, {:ok, devices, mounts} ->
      case map_source.(entry.source) do
        {:ok, mapped} when is_binary(mapped) ->
          device = %{
            "type" => "disk",
            "source" => mapped,
            "path" => entry.target,
            "readonly" => to_string(entry.readonly)
          }

          mount = %{
            "Type" => "bind",
            "Source" => mapped,
            "Destination" => entry.target,
            "Mode" => if(entry.readonly, do: "ro", else: ""),
            "RW" => not entry.readonly,
            "Propagation" => "rprivate"
          }

          {:cont, {:ok, Map.put(devices, "bind#{index}", device), mounts ++ [mount]}}

        _ ->
          {:halt,
           {:error, 400, "invalid mount config: bind source path #{entry.source} is not allowed"}}
      end
    end)
  end

  defp parse_bind(bind) when is_binary(bind) do
    case String.split(bind, ":") do
      [source, target] -> bind_entry(source, target, false)
      [source, target, "ro"] -> bind_entry(source, target, true)
      [source, target, "rw"] -> bind_entry(source, target, false)
      _ -> :error
    end
  end

  defp parse_bind(_), do: :error

  @mount_keys ["Type", "Source", "Target", "ReadOnly", "Consistency"]

  defp parse_mount(%{"Type" => "bind", "Source" => source, "Target" => target} = mount) do
    extra = Map.drop(mount, @mount_keys)

    if Enum.all?(extra, fn {k, v} -> default?(k, v) end) and
         mount["ReadOnly"] in [nil, true, false],
       do: bind_entry(source, target, mount["ReadOnly"] == true),
       else: :error
  end

  defp parse_mount(_), do: :error

  defp bind_entry("/" <> _ = source, "/" <> _ = target, readonly) do
    target = Path.expand(target)

    if target == "/" or target == @reserved or String.starts_with?(target, @reserved <> "/"),
      do: :error,
      else: {:ok, %{source: source, target: target, readonly: readonly}}
  end

  defp bind_entry(_, _, _), do: :error

  # -- Inspect configuration -----------------------------------------------------

  # What inspect needs later, kept in `user.opsmaru.containers.config`.
  defp docker(top, host, process, mounts, image, ports) do
    [path | args] = process.spec["argv"]

    %{
      "Path" => path,
      "Args" => args,
      "Mounts" => mounts,
      "Config" => docker_config(top, process, image, ports),
      "HostConfig" => Map.merge(docker_host(host), PortRequest.config(ports))
    }
  end

  defp docker_config(top, process, config, ports) do
    %{
      "Domainname" => "",
      "User" => process.spec["user"],
      "AttachStdin" => top["AttachStdin"] == true,
      "AttachStdout" => top["AttachStdout"] == true,
      "AttachStderr" => top["AttachStderr"] == true,
      "ExposedPorts" => docker_exposed_ports(top, config, ports),
      "Tty" => top["Tty"] == true,
      "OpenStdin" => top["OpenStdin"] == true,
      "StdinOnce" => top["StdinOnce"] == true,
      "Env" => process.env,
      "Cmd" => process.cmd,
      "Image" => top["Image"],
      "Volumes" => combined_volumes(config["Volumes"], top["Volumes"]),
      "WorkingDir" => inherited(top, config, "WorkingDir") || "",
      "Entrypoint" => if(process.entrypoint == [], do: nil, else: process.entrypoint),
      "OnBuild" => nil,
      "Labels" => process.labels,
      "StopSignal" => process.spec["stop_signal"],
      "StopTimeout" => top["StopTimeout"]
    }
  end

  defp docker_exposed_ports(top, config, %{publish_all: true}) do
    {:ok, exposed} = PortRequest.exposed_ports(top["ExposedPorts"], config["ExposedPorts"])
    exposed
  end

  defp docker_exposed_ports(top, config, _), do: top["ExposedPorts"] || config["ExposedPorts"]

  defp combined_volumes(image, nil), do: image
  defp combined_volumes(image, %{} = declared), do: Map.merge(image || %{}, declared)
  defp combined_volumes(image, _), do: image

  @host_defaults %{
    "Memory" => 0,
    "NanoCpus" => 0,
    "CpuQuota" => 0,
    "CpuPeriod" => 0,
    "CpusetCpus" => "",
    "Dns" => [],
    "DnsSearch" => []
  }

  defp docker_host(host) do
    given =
      for {key, value} <- Map.take(host, Map.keys(@host_defaults)),
          value != nil,
          into: %{},
          do: {key, value}

    log = host["LogConfig"] || %{}

    @host_defaults
    |> Map.merge(given)
    |> Map.merge(
      host
      |> Map.take(HostFiles.fields())
      |> Map.reject(fn {_, value} -> value in [nil, []] end)
    )
    |> Map.merge(%{
      "Binds" => host["Binds"],
      "NetworkMode" => present(host["NetworkMode"]) || "bridge",
      "RestartPolicy" => %{"Name" => "no", "MaximumRetryCount" => 0},
      "AutoRemove" => host["AutoRemove"] == true,
      "LogConfig" => %{
        "Type" => present(log["Type"]) || "local",
        "Config" => log["Config"] || %{}
      },
      "PidsLimit" => host["PidsLimit"],
      "GroupAdd" => host["GroupAdd"],
      "Init" => true,
      "Mounts" => host["Mounts"]
    })
  end

  # -- Helpers -------------------------------------------------------------------

  defp present(value) when is_binary(value) and value != "", do: value
  defp present(_), do: nil

  defp positive?(value), do: is_integer(value) and value > 0

  defp optional_integer?(nil, _), do: true
  defp optional_integer?(0, _), do: true
  defp optional_integer?(value, minimum), do: is_integer(value) and value >= minimum

  defp strings?(nil), do: true
  defp strings?(list) when is_list(list), do: Enum.all?(list, &is_binary/1)
  defp strings?(_), do: false

  defp env?(nil), do: true

  defp env?(env) when is_list(env),
    do:
      Enum.all?(
        env,
        &(is_binary(&1) and &1 != "" and not String.starts_with?(&1, "=") and
            not String.contains?(&1, <<0>>))
      )

  defp env?(_), do: false

  defp hostname?(name),
    do:
      is_binary(name) and byte_size(name) <= 64 and
        Regex.match?(~r/\A[a-zA-Z0-9][a-zA-Z0-9.-]*\z/, name)

  defp string_map?(map),
    do: is_map(map) and Enum.all?(map, fn {k, v} -> is_binary(k) and is_binary(v) end)

  defp cpuset?(value),
    do: is_binary(value) and Regex.match?(~r/\A\d+(-\d+)?(,\d+(-\d+)?)*\z/, value)
end
