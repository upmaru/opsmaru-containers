defmodule Opsmaru.Containers.Native.VolumeMounts do
  @moduledoc false

  alias Opsmaru.Containers.Native.{Container, Volume, Volumes}

  @staging "/.opsmaru/mnt"
  @cleanup_key "NativeAnonymousVolumes"
  @cleanup_timeout 4_000
  @digest ~r/\Asha256:[0-9a-f]{64}\z/

  def with_mounts(_, %{mount_plan: nil} = translated, _, _, _, create),
    do: create.(translated, fn -> :ok end)

  def with_mounts(context, translated, image_id, maximum, deadline, create) do
    with true <- is_binary(image_id) and Regex.match?(@digest, image_id),
         {:ok, entries, volumes} <- prepared(translated.mount_plan) do
      stage(context, translated, entries, volumes, image_id, maximum, deadline, create)
    else
      false -> {:error, 503, "native engine: image identity for volume copy-up is unverified"}
      error -> error
    end
  end

  defp prepared(entries) do
    entries
    |> Enum.reduce_while({:ok, [], %{}}, fn
      %{type: :tmpfs} = entry, {:ok, plans, volumes} ->
        {:cont, {:ok, [entry | plans], volumes}}

      %{type: :volume} = entry, {:ok, plans, volumes} ->
        case Volume.prepare(entry.name, entry.labels) do
          {:ok, volume} ->
            next = Map.put(entry, :volume, volume.name)
            {:cont, {:ok, [next | plans], Map.put_new(volumes, volume.name, volume)}}

          {:error, _} ->
            {:halt, {:error, 400, "native engine: invalid volume identity"}}
        end
    end)
    |> case do
      {:ok, plans, volumes} -> {:ok, Enum.reverse(plans), volumes}
      error -> error
    end
  end

  defp stage(context, translated, entries, volumes, image_id, maximum, deadline, create) do
    names = Enum.sort(Map.keys(volumes))

    finalize = fn actual, created ->
      realized = realize(context.target.native, translated, entries, actual, image_id)
      create.(realized, fn -> rollback(context, created) end)
    end

    Volumes.with_names(context, names, deadline, fn ->
      stage_locked(context, names, volumes, maximum, deadline, finalize)
    end)
  end

  defp stage_locked(context, names, volumes, maximum, deadline, finalize) do
    with {:ok, ready} <- preflight(context, names, volumes, maximum, deadline),
         {:ok, actual, created} <- allocate(context, names, volumes, ready, deadline) do
      finalize.(actual, created)
    else
      {:error, _, _, _} = error -> stage_failed(context, error)
      error -> error
    end
  end

  defp preflight(context, names, volumes, maximum, deadline) do
    Enum.reduce_while(names, {:ok, %{}}, fn name, {:ok, ready} ->
      case Volumes.prepare_mount(context, Map.fetch!(volumes, name), maximum, deadline) do
        {:ok, nil} -> {:cont, {:ok, ready}}
        {:ok, volume, :reused} -> {:cont, {:ok, Map.put(ready, name, volume)}}
        error -> {:halt, error}
      end
    end)
  end

  defp allocate(context, names, volumes, ready, deadline) do
    names
    |> Enum.reject(&Map.has_key?(ready, &1))
    |> Enum.reduce_while({:ok, ready, []}, &allocate_one(&1, &2, context, volumes, deadline))
  end

  defp allocate_one(name, {:ok, volumes, created}, context, requested, deadline) do
    case Volumes.create_mount(context, Map.fetch!(requested, name), deadline) do
      {:ok, volume, :created} ->
        {:cont, {:ok, Map.put(volumes, name, volume), [volume | created]}}

      {:ok, volume, :reused} ->
        {:cont, {:ok, Map.put(volumes, name, volume), created}}

      {:error, status, message} ->
        {:halt, {:error, status, message, created}}
    end
  end

  defp stage_failed(context, {:error, status, message, created}) do
    {:error, status, rollback_message(rollback(context, created), message)}
  end

  def rollback_message(:ok, message), do: message
  def rollback_message(_, message), do: message <> ". Volume cleanup could not be confirmed"

  defp rollback(context, created) do
    until = System.monotonic_time(:millisecond) + @cleanup_timeout
    results = Enum.map(created, &Volumes.delete_owned(context, &1, until))

    if Enum.all?(results, &(&1 in [:ok, {:error, :not_found}])),
      do: :ok,
      else: {:error, :volume_cleanup}
  end

  defp realize(native, translated, entries, volumes, image_id) do
    parts =
      entries
      |> Enum.with_index()
      |> Enum.reduce(%{devices: %{}, mounts: [], shim: [], anonymous: []}, fn {entry, index},
                                                                              acc ->
        append_entry(native, entry, index, acc, volumes, image_id)
      end)

    spec = %{translated.spec | "version" => 2} |> Map.put("mounts", Enum.reverse(parts.shim))

    docker =
      translated.docker
      |> Map.update!("Mounts", &(&1 ++ Enum.reverse(parts.mounts)))
      |> record_cleanup(native.storage_pool, parts.anonymous)

    %{
      translated
      | spec: spec,
        docker: docker,
        devices: Map.merge(translated.devices, parts.devices)
    }
  end

  defp append_entry(native, %{type: :volume} = entry, index, parts, volumes, image_id) do
    volume = Map.fetch!(volumes, entry.volume)
    source = "#{@staging}/#{index}"

    device = %{
      "type" => "disk",
      "pool" => native.storage_pool,
      "source" => volume.incus_name,
      "path" => source,
      "readonly" => "false"
    }

    shim = %{
      "type" => "volume",
      "source" => source,
      "target" => entry.target,
      "read_only" => entry.read_only,
      "no_copy" => entry.no_copy
    }

    shim =
      if entry.no_copy,
        do: shim,
        else: Map.put(shim, "copy_owner", copy_owner(image_id, entry.target))

    shim = if volume.layout, do: Map.put(shim, "layout", volume.layout), else: shim

    mount = %{
      "Type" => "volume",
      "Name" => volume.name,
      "Source" => guest_path(native, volume),
      "Destination" => entry.target,
      "Driver" => "local",
      "Mode" => if(entry.read_only, do: "ro", else: ""),
      "RW" => not entry.read_only,
      "Propagation" => ""
    }

    anonymous =
      if entry.name in [nil, ""] and volume.anonymous,
        do: [%{"name" => volume.name, "created" => volume.created} | parts.anonymous],
        else: parts.anonymous

    %{
      parts
      | devices: Map.put(parts.devices, "volume#{index}", device),
        shim: [shim | parts.shim],
        mounts: [mount | parts.mounts],
        anonymous: anonymous
    }
  end

  defp append_entry(_, %{type: :tmpfs} = entry, _, parts, _, _) do
    shim = %{
      "type" => "tmpfs",
      "target" => entry.target,
      "size" => entry.size,
      "mode" => entry.mode
    }

    %{parts | shim: [shim | parts.shim]}
  end

  defp guest_path(native, volume),
    do:
      Volume.response(volume, native.storage_pool, native.client.connection.project)["Mountpoint"]

  defp copy_owner(image_id, target),
    do: "sha256:" <> Base.encode16(:crypto.hash(:sha256, [image_id, <<0>>, target]), case: :lower)

  defp record_cleanup(docker, _, []), do: docker

  defp record_cleanup(docker, pool, entries),
    do: Map.put(docker, @cleanup_key, %{"pool" => pool, "volumes" => entries})

  def with_cleanup(native, container, remove?, deadline, delete) do
    case Map.get(container.config, @cleanup_key) do
      nil -> delete.()
      metadata -> cleanup_recorded(native, container.id, metadata, remove?, deadline, delete)
    end
  end

  defp cleanup_recorded(
         %{storage_pool: pool} = native,
         owner,
         %{"pool" => pool, "volumes" => records},
         remove?,
         deadline,
         delete
       )
       when is_binary(pool) and is_list(records) do
    context = %{target: %{native: native}}

    if Enum.all?(records, &valid_record?/1) do
      names = Enum.map(records, & &1["name"])

      Volumes.with_names(context, names, deadline, fn ->
        delete_recorded(context, records, owner, remove?, deadline, delete)
      end)
    else
      unverified_cleanup()
    end
  end

  defp cleanup_recorded(_, _, _, _, _, _), do: unverified_cleanup()

  defp delete_recorded(context, records, owner, remove?, deadline, delete) do
    with {:ok, volumes} <- prepare_cleanup(context, records, owner, remove?, deadline),
         :ok <- delete.() do
      delete_pending(context, volumes, deadline)
    end
  end

  defp prepare_cleanup(context, records, owner, remove?, deadline) do
    Enum.reduce_while(records, {:ok, []}, fn %{"name" => name, "created" => generation},
                                             {:ok, volumes} ->
      with {:ok, volume} <- recorded_volume(context, name, generation, deadline),
           {:ok, pending} <- prepare_volume(context, volume, owner, remove?, deadline) do
        {:cont, {:ok, List.wrap(pending) ++ volumes}}
      else
        error -> {:halt, error}
      end
    end)
  end

  defp recorded_volume(context, name, generation, deadline) do
    case Volumes.lookup(context, name, deadline) do
      {:ok, nil} -> {:ok, nil}
      {:ok, %Volume{anonymous: true, created: ^generation} = volume} -> {:ok, volume}
      _ -> unverified_cleanup()
    end
  end

  defp prepare_volume(_, nil, _, _, _), do: {:ok, nil}

  defp prepare_volume(%{target: %{native: native}} = context, volume, owner, remove?, deadline) do
    sole_owner? = volume.used_by == [Volume.owner_ref(owner, native.client.connection.project)]

    case {remove? and sole_owner?, volume.cleanup_owner} do
      {true, ^owner} -> {:ok, volume}
      {true, nil} -> change_cleanup(context, volume, owner, deadline)
      {false, ^owner} -> clear_cleanup(context, volume, deadline)
      _ -> {:ok, nil}
    end
  end

  defp clear_cleanup(context, volume, deadline) do
    with {:ok, _} <- change_cleanup(context, volume, nil, deadline), do: {:ok, nil}
  end

  defp change_cleanup(%{target: %{native: native}} = context, volume, owner, deadline) do
    expected = %{volume | cleanup_owner: owner}

    case native.backend.change_volume_cleanup(
           native.client,
           native.storage_pool,
           volume,
           owner,
           deadline
         ) do
      :ok -> {:ok, expected}
      {:error, :uncertain} -> observe_cleanup(context, expected, deadline)
      _ -> unverified_cleanup()
    end
  end

  defp observe_cleanup(context, expected, deadline) do
    with {:ok, %Volume{} = current} <- Volumes.lookup(context, expected.name, deadline),
         true <- Volume.same_identity?(expected, current) do
      {:ok, current}
    else
      _ -> unverified_cleanup()
    end
  end

  defp valid_record?(%{"name" => name, "created" => time})
       when is_binary(name) and is_binary(time),
       do:
         Regex.match?(~r/\A[0-9a-f]{64}\z/, name) and
           match?({:ok, _, _}, DateTime.from_iso8601(time))

  defp valid_record?(_), do: false

  defp delete_pending(context, volumes, deadline) do
    results = Enum.map(volumes, &finish_remove(context, &1, deadline))
    Enum.find(results, :ok, &(&1 != :ok))
  end

  defp finish_remove(context, volume, deadline) do
    case Volumes.delete_owned(context, volume, deadline) do
      result when result in [:ok, {:error, :not_found}] -> :ok
      {:error, :in_use} -> retain_shared(context, volume, deadline)
      {:error, :uncertain} -> confirm_removed(context, volume, deadline)
      _ -> unverified_cleanup()
    end
  end

  defp retain_shared(%{target: %{native: native}} = context, expected, deadline) do
    owner = Volume.owner_ref(expected.cleanup_owner, native.client.connection.project)

    with {:ok, %Volume{used_by: [_ | _]} = current} <-
           observe_cleanup(context, expected, deadline),
         true <- Enum.any?(current.used_by, &(&1 != owner)),
         {:ok, nil} <- clear_cleanup(context, current, deadline) do
      :ok
    else
      _ -> unverified_cleanup()
    end
  end

  defp confirm_removed(context, volume, deadline) do
    case Volumes.lookup(context, volume.name, deadline) do
      {:ok, nil} -> :ok
      _ -> unverified_cleanup()
    end
  end

  # Only the host calls the reaper. Confirm the owner is gone directly, so an
  # absent or unrecognized row in a listing never authorizes volume deletion.
  def reap(%{storage_pool: pool} = native, deadline) when is_binary(pool) do
    context = %{target: %{native: native}}

    with {:ok, volumes} <- Volumes.list(context, deadline) do
      results =
        for %Volume{anonymous: true, cleanup_owner: owner} = volume <- volumes,
            is_binary(owner) do
          reap_locked(context, native, volume, deadline)
        end

      Enum.find(results, :ok, &(&1 != :ok))
    end
  end

  def reap(_, _), do: :ok

  defp reap_locked(context, native, volume, deadline) do
    Volumes.with_names(context, [volume.name], deadline, fn ->
      reap_volume(context, native, volume, deadline)
    end)
  end

  defp reap_volume(context, native, expected, deadline) do
    owner = Container.instance_name(expected.cleanup_owner)

    case native.backend.get_instance(native.client, owner, deadline) do
      {:error, :not_found} ->
        case Volumes.lookup(context, expected.name, deadline) do
          {:ok, %Volume{} = current} -> reap_observed(context, expected, current, deadline)
          {:ok, nil} -> :ok
          error -> error
        end

      {:ok, _, _} ->
        :ok

      _ ->
        unverified_cleanup()
    end
  end

  defp reap_observed(context, expected, current, deadline) do
    if Volume.same_identity?(expected, current) do
      case current.used_by do
        [] -> finish_remove(context, current, deadline)
        [_ | _] -> retain_shared(context, current, deadline)
      end
    else
      :ok
    end
  end

  defp unverified_cleanup,
    do: {:error, 503, "native engine: anonymous volume cleanup could not be confirmed"}
end
