defmodule Opsmaru.Containers.Native.MountRequest do
  @moduledoc false

  alias Opsmaru.Containers.Native.Volume

  @reserved "/.opsmaru"
  @shm "/dev/shm"
  @protected ~w(/.opsmaru /proc /sys /dev /etc/hosts /etc/hostname /etc/resolv.conf)
  @max_mounts 256
  @max_size 9_223_372_036_854_775_807
  @default_mode 0o1777

  # Split the mount forms before applying the existing bind source policy.
  def prepare(top, host) do
    with {:ok, binds, bind_entries} <- partition(host["Binds"], &parse_bind/1),
         {:ok, mounts, typed_entries} <- partition(host["Mounts"], &parse_mount/1),
         {:ok, tmpfs} <- tmpfs_map(host["Tmpfs"]),
         {:ok, declared} <- declared(top["Volumes"]),
         {:ok, shm_size} <- size(host["ShmSize"]) do
      filtered = host |> replace_list("Binds", binds) |> replace_list("Mounts", mounts)

      {:ok,
       %{
         bind_host: filtered,
         entries: bind_entries ++ typed_entries ++ tmpfs,
         declared: declared,
         shm_size: shm_size
       }}
    end
  end

  def requested?(plan), do: plan.entries != [] or plan.declared != [] or plan.shm_size > 0

  def restore_host(host, mapped) do
    host
    |> reinsert("Binds", mapped["Binds"], &bind_form?/1)
    |> reinsert("Mounts", mapped["Mounts"], &typed_bind?/1)
  end

  def complete(plan, image, binds) do
    bind_targets = Enum.map(binds, & &1["Destination"])

    with {:ok, image_volumes} <- declared(get_in(image, ["Config", "Volumes"])),
         {:ok, explicit} <- explicit_shm(plan.entries, plan.shm_size),
         :ok <- validate_binds(bind_targets),
         :ok <- validate_count(explicit) do
      targets = bind_targets ++ Enum.map(explicit, & &1.target)
      declared = Enum.sort(Enum.uniq(plan.declared ++ image_volumes))
      entries = explicit ++ implicit_volumes(declared, targets)

      with :ok <- validate_count(entries),
           :ok <- validate_overlap(entries, bind_targets) do
        {:ok, entries}
      end
    end
  end

  defp implicit_volumes(declared, targets) do
    {_, volumes} =
      Enum.reduce(declared, {targets, []}, fn path, {covered, volumes} ->
        if covered?(covered, path),
          do: {covered, volumes},
          else: {[path | covered], [volume(path) | volumes]}
      end)

    Enum.reverse(volumes)
  end

  defp validate_count(entries) when length(entries) <= @max_mounts, do: :ok
  defp validate_count(_), do: invalid("mount count exceeds #{@max_mounts}")

  defp explicit_shm(entries, 0), do: {:ok, entries}

  defp explicit_shm(entries, size) do
    if Enum.any?(entries, &(&1.target == @shm)),
      do: invalid("HostConfig.ShmSize conflicts with an explicit /dev/shm mount"),
      else: {:ok, entries ++ [tmpfs(@shm, size, @default_mode)]}
  end

  defp validate_binds(targets) do
    if Enum.all?(targets, &(match?({:ok, _}, target(&1)) and &1 != @shm)),
      do: validate_overlap(Enum.map(targets, &%{target: &1}), []),
      else: invalid("bind target overlaps a protected filesystem")
  end

  defp validate_overlap(entries, binds) do
    Enum.reduce_while(entries, {:ok, binds}, fn entry, {:ok, paths} ->
      if Enum.any?(paths, &overlap?(&1, entry.target)),
        do: {:halt, invalid("overlapping mount target #{entry.target}")},
        else: {:cont, {:ok, [entry.target | paths]}}
    end)
    |> case do
      {:ok, _} -> :ok
      error -> error
    end
  end

  defp overlap?(first, second), do: covered?([first], second) or covered?([second], first)

  defp covered?(paths, path),
    do: Enum.any?(paths, &(path == &1 or String.starts_with?(path, &1 <> "/")))

  defp partition(nil, _), do: {:ok, [], []}

  defp partition(list, parser) when is_list(list) do
    list
    |> Enum.reduce_while({:ok, [], []}, fn item, {:ok, binds, translated} ->
      case parser.(item) do
        :bind -> {:cont, {:ok, [item | binds], translated}}
        {:ok, entry} -> {:cont, {:ok, binds, [entry | translated]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, binds, translated} -> {:ok, Enum.reverse(binds), Enum.reverse(translated)}
      error -> error
    end
  end

  defp partition(_, _), do: invalid("Binds or Mounts")

  defp parse_bind(value) when is_binary(value) do
    case String.split(value, ":", parts: 4) do
      [path] -> parse_volume(nil, path, false, false, %{})
      ["/" <> _, _ | _] -> :bind
      [source, target] -> parse_volume(source, target, false, false, %{})
      [source, target, mode] -> parse_volume_bind(source, target, mode)
      _ -> invalid("HostConfig.Binds")
    end
  end

  defp parse_bind(_), do: invalid("HostConfig.Binds")

  defp parse_volume_bind(source, target, mode) do
    modes = String.split(mode, ",")

    if modes -- ~w(ro rw nocopy) == [] and not ("ro" in modes and "rw" in modes),
      do: parse_volume(source, target, "ro" in modes, "nocopy" in modes, %{}),
      else: invalid("HostConfig.Binds volume mode")
  end

  defp parse_mount(%{"Type" => "bind"}), do: :bind

  defp parse_mount(%{"Type" => "volume"} = mount) do
    with :ok <- allowed(mount, ~w(Type Source Target ReadOnly VolumeOptions)),
         {:ok, read_only} <- boolean(mount["ReadOnly"], "Mounts.ReadOnly"),
         {:ok, no_copy, labels} <- volume_options(mount["VolumeOptions"]) do
      parse_volume(mount["Source"], mount["Target"], read_only, no_copy, labels)
    end
  end

  defp parse_mount(%{"Type" => "tmpfs"} = mount) do
    with :ok <- allowed(mount, ~w(Type Target TmpfsOptions)),
         {:ok, path} <- target(mount["Target"]),
         {:ok, size, mode} <- tmpfs_options(mount["TmpfsOptions"]) do
      {:ok, tmpfs(path, size, mode)}
    end
  end

  defp parse_mount(_), do: invalid("HostConfig.Mounts type")

  defp parse_volume(source, path, read_only, no_copy, labels) do
    with true <- source in [nil, ""] or Volume.name?(source),
         {:ok, path} <- target(path),
         true <- path != @shm do
      {:ok,
       %{volume(path) | name: source, read_only: read_only, no_copy: no_copy, labels: labels}}
    else
      false -> invalid("volume source or target")
      error -> error
    end
  end

  defp volume(path),
    do: %{type: :volume, target: path, name: nil, read_only: false, no_copy: false, labels: %{}}

  defp volume_options(nil), do: {:ok, false, %{}}

  defp volume_options(options) do
    with :ok <- allowed(options, ~w(NoCopy Labels DriverConfig)),
         {:ok, no_copy} <- boolean(options["NoCopy"], "VolumeOptions.NoCopy"),
         :ok <- driver(options["DriverConfig"]),
         {:ok, labels} <- labels(options["Labels"]) do
      {:ok, no_copy, labels}
    end
  end

  defp driver(nil), do: :ok

  defp driver(%{} = driver) do
    if driver["Name"] in [nil, "", "local"],
      do: allowed(driver, ["Name"]),
      else: invalid("volume driver #{inspect(driver["Name"], printable_limit: 128)}")
  end

  defp driver(_), do: invalid("VolumeOptions.DriverConfig")

  defp labels(nil), do: {:ok, %{}}

  defp labels(%{} = labels) do
    if Enum.all?(labels, fn {k, v} -> is_binary(k) and is_binary(v) end),
      do: {:ok, labels},
      else: invalid("VolumeOptions.Labels")
  end

  defp labels(_), do: invalid("VolumeOptions.Labels")

  defp tmpfs_map(nil), do: {:ok, []}

  defp tmpfs_map(%{} = map) do
    map
    |> Enum.sort()
    |> Enum.reduce_while({:ok, []}, fn {path, flags}, {:ok, mounts} ->
      with {:ok, target} <- target(path), {:ok, size, mode} <- tmpfs_flags(flags) do
        {:cont, {:ok, [tmpfs(target, size, mode) | mounts]}}
      else
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, mounts} -> {:ok, Enum.reverse(mounts)}
      error -> error
    end
  end

  defp tmpfs_map(_), do: invalid("HostConfig.Tmpfs")

  defp tmpfs_options(nil), do: {:ok, 0, @default_mode}

  defp tmpfs_options(options) do
    with :ok <- allowed(options, ~w(SizeBytes Mode)),
         {:ok, bytes} <- size(options["SizeBytes"]),
         {:ok, mode} <- mode(options["Mode"]) do
      {:ok, bytes, mode}
    end
  end

  defp tmpfs_flags(flags) when is_binary(flags) do
    flags
    |> String.split(",", trim: true)
    |> Enum.reduce_while({:ok, %{}}, &tmpfs_flag/2)
    |> case do
      {:ok, fields} -> {:ok, fields[:size] || 0, fields[:mode] || @default_mode}
      error -> error
    end
  end

  defp tmpfs_flags(_), do: invalid("HostConfig.Tmpfs options")

  defp tmpfs_flag("rw", acc), do: {:cont, acc}

  defp tmpfs_flag("size=" <> value, {:ok, fields}),
    do: put_flag(fields, :size, size_string(value))

  defp tmpfs_flag("mode=" <> value, {:ok, fields}),
    do: put_flag(fields, :mode, integer_mode(value))

  defp tmpfs_flag(_, _), do: {:halt, invalid("HostConfig.Tmpfs option")}

  defp put_flag(fields, key, {:ok, value}) when not is_map_key(fields, key),
    do: {:cont, {:ok, Map.put(fields, key, value)}}

  defp put_flag(_, _, _), do: {:halt, invalid("HostConfig.Tmpfs option")}

  defp size_string(text) do
    case Regex.run(~r/\A([0-9]+)([kKmMgG]?[bB]?)\z/, text, capture: :all_but_first) do
      [amount, suffix] ->
        prefix = suffix |> String.downcase() |> String.trim_trailing("b")

        scale =
          Map.fetch!(%{"" => 1, "k" => 1024, "m" => 1_048_576, "g" => 1_073_741_824}, prefix)

        size(String.to_integer(amount) * scale)

      _ ->
        invalid("tmpfs size")
    end
  end

  defp integer_mode(text) do
    case Integer.parse(text, 8) do
      {value, ""} when value in 0..0o7777 -> {:ok, value}
      _ -> invalid("tmpfs mode")
    end
  end

  defp size(nil), do: {:ok, 0}
  defp size(size) when is_integer(size) and size in 0..@max_size, do: {:ok, size}
  defp size(_), do: invalid("tmpfs size")

  defp mode(nil), do: {:ok, @default_mode}
  defp mode(0), do: {:ok, @default_mode}
  defp mode(mode) when is_integer(mode) and mode in 1..0o7777, do: {:ok, mode}
  defp mode(_), do: invalid("tmpfs mode")

  defp tmpfs(path, size, mode),
    do: %{
      type: :tmpfs,
      target: path,
      size: if(path == @shm and size == 0, do: 67_108_864, else: size),
      mode: mode
    }

  defp declared(nil), do: {:ok, []}

  defp declared(%{} = paths) do
    Enum.reduce_while(paths, {:ok, []}, fn {path, value}, {:ok, acc} ->
      with true <- value in [nil, %{}], {:ok, path} <- target(path), true <- path != @shm do
        {:cont, {:ok, [path | acc]}}
      else
        _ -> {:halt, invalid("declared volume target")}
      end
    end)
  end

  defp declared(_), do: invalid("Volumes")

  defp target("/" <> _ = path) do
    clean = Path.expand(path)

    if clean in ["/", "/etc", @reserved] or reserved?(clean) or String.contains?(path, <<0>>) do
      invalid("mount target")
    else
      {:ok, clean}
    end
  end

  defp target(_), do: invalid("mount target")

  defp reserved?(@shm), do: false
  defp reserved?(path), do: Enum.any?(@protected, &overlap?(&1, path))

  defp boolean(nil, _), do: {:ok, false}
  defp boolean(value, _) when is_boolean(value), do: {:ok, value}
  defp boolean(_, field), do: invalid(field)

  defp allowed(%{} = object, keys) do
    case Enum.find(Map.drop(object, keys), fn {_, value} ->
           value not in [nil, false, 0, "", [], %{}]
         end) do
      nil -> :ok
      {key, _} -> invalid("mount option #{inspect(key, printable_limit: 128)}")
    end
  end

  defp allowed(_, _), do: invalid("mount options")

  defp replace_list(host, key, []) do
    if is_nil(host[key]), do: host, else: Map.put(host, key, [])
  end

  defp replace_list(host, key, list), do: Map.put(host, key, list)

  defp reinsert(host, key, mapped, bind?) when is_list(mapped) do
    {entries, []} =
      Enum.map_reduce(host[key], mapped, fn current, remaining ->
        if bind?.(current) do
          [updated | rest] = remaining
          {updated, rest}
        else
          {current, remaining}
        end
      end)

    Map.put(host, key, entries)
  end

  defp reinsert(host, _, _, _), do: host

  defp bind_form?(value), do: match?(:bind, parse_bind(value))
  defp typed_bind?(value), do: match?(%{"Type" => "bind"}, value)

  defp invalid(field), do: {:error, 400, "native engine cannot honour: #{field}"}
end
