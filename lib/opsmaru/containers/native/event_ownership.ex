defmodule Opsmaru.Containers.Native.EventOwnership do
  @moduledoc false

  alias Opsmaru.Containers.Native.{
    Container,
    EventTime,
    HealthRecord,
    NetworkRegistry,
    Networks,
    Volume,
    Volumes
  }

  @max_objects 1_024
  @max_actor_bytes 16_384
  @running ~w(Running Starting Stopping Frozen)
  @instance_actions %{
    "instance-created" => "create",
    "instance-started" => "start",
    "instance-deleted" => "destroy",
    "instance-paused" => "pause",
    "instance-resumed" => "unpause"
  }
  @terminal_events ~w(instance-stopped instance-shutdown)
  @instance_events Map.keys(@instance_actions) ++ @terminal_events ++ ["instance-updated"]
  @network_events ~w(network-created network-updated network-deleted)
  @volume_events ~w(storage-volume-created storage-volume-deleted)

  def snapshot(native, deadline) do
    context = %{target: %{native: native}}

    with {:ok, instances} <- native.backend.list_instances(native.client, deadline),
         {:ok, networks} <- Networks.list(context, deadline),
         {:ok, volumes} <- snapshot_volumes(context, deadline) do
      owned =
        for row <- instances,
            {:ok, value} <- [Container.from_instance(row)],
            do: container(value, row)

      objects = owned ++ Enum.map(networks, &network/1) ++ Enum.map(volumes, &volume/1)

      if length(objects) <= @max_objects and Enum.all?(objects, &bounded?/1),
        do: {:ok, Map.new(objects, &{&1.key, &1})},
        else: {:error, :event_ownership_limit}
    end
  end

  def running?(objects), do: Enum.any?(objects, fn {_, object} -> object.status in @running end)

  def observe(objects, native, source, event, deadline) do
    case identify(native, source, event) do
      {:ok, action, key, time} ->
        case observed(native, key, action, deadline) do
          {:ok, {:registry, ready}} -> reconcile_networks(objects, ready, time)
          {:ok, object} -> update(objects, action, Map.get(objects, key), object, time)
          {:error, _} -> unconfirmed(objects, action, Map.get(objects, key), time)
        end

      :ignore ->
        {:ok, objects, []}

      :invalid ->
        {:gap, objects}
    end
  end

  defp snapshot_volumes(context, deadline) do
    if Volumes.configured?(context), do: Volumes.list(context, deadline), else: {:ok, []}
  end

  defp identify(
         native,
         source,
         %{
           "type" => "lifecycle",
           "metadata" => %{"action" => action, "source" => path},
           "timestamp" => timestamp
         } = event
       ) do
    project = source_project(native, source)

    with {:ok, segments, query_project} <- resource(path),
         true <- event["project"] in [nil, "", project],
         true <- query_project in [nil, project],
         key when is_tuple(key) <- key(native, source, action, segments),
         {:ok, time} <- EventTime.nanos(timestamp) do
      {:ok, action, key, time}
    else
      :invalid_time -> :invalid
      _ -> :ignore
    end
  end

  defp identify(_, _, _), do: :ignore

  defp source_project(native, :workload), do: native.client.connection.project
  defp source_project(_, :registry), do: "default"

  defp resource(path) when is_binary(path) and byte_size(path) <= 2_048 do
    with %{scheme: nil, host: nil, fragment: nil, path: "/1.0/" <> rest, query: query} <-
           URI.parse(path),
         projects <- for({"project", project} <- URI.query_decoder(query || ""), do: project),
         true <- length(projects) <= 1 do
      {:ok, rest |> String.split("/") |> Enum.map(&URI.decode/1), List.first(projects)}
    else
      _ -> :ignore
    end
  rescue
    ArgumentError -> :ignore
  end

  defp resource(_), do: :ignore

  defp key(_, :workload, action, ["instances", "oc-" <> suffix = instance])
       when action in @instance_events do
    if Regex.match?(~r/\A[0-9a-f]{12}\z/, suffix), do: {:container, instance}
  end

  defp key(%{storage_pool: pool}, :workload, action, [
         "storage-pools",
         pool,
         "volumes",
         "custom",
         key
       ])
       when is_binary(pool) and action in @volume_events do
    if Volume.incus_name?(key), do: {:volume, key}
  end

  defp key(%{network_registry: %NetworkRegistry{}}, :registry, action, [
         "networks",
         "ocn-" <> suffix = bridge
       ])
       when action in @network_events do
    if Regex.match?(~r/\A[0-9a-f]{10}\z/, suffix), do: {:network, bridge}
  end

  defp key(
         %{network_registry: %NetworkRegistry{project: project}},
         :workload,
         "project-updated",
         ["projects", project]
       ),
       do: {:registry, project}

  defp key(_, _, _, _), do: nil

  defp observed(_, _, action, _)
       when action in ~w(instance-deleted network-deleted storage-volume-deleted),
       do: {:ok, nil}

  defp observed(native, {:container, instance}, _, deadline) do
    case native.backend.get_instance(native.client, instance, deadline) do
      {:ok, %{"name" => ^instance} = data, _} ->
        case Container.from_instance(data) do
          {:ok, value} -> {:ok, container(value, data)}
          :ignore -> {:ok, nil}
        end

      {:error, :not_found} ->
        {:ok, nil}

      _ ->
        {:error, :unconfirmed}
    end
  end

  defp observed(native, {:network, bridge}, _, deadline) do
    registry = native.network_registry

    with {:ok, data, _} <- registry.backend.get_network(registry.client, bridge, deadline),
         %{} = owned <- Networks.owned(data, registry.project),
         true <- owned.bridge == bridge,
         {:ok, config} <- NetworkRegistry.workload(registry, deadline) do
      if bridge in NetworkRegistry.access(config), do: {:ok, network(owned)}, else: {:ok, nil}
    else
      value when value in [:missing, nil, false] -> {:ok, nil}
      _ -> {:error, :unconfirmed}
    end
  end

  defp observed(native, {:registry, _}, _, deadline) do
    case Networks.list(%{target: %{native: native}}, deadline) do
      {:ok, ready} -> {:ok, {:registry, ready}}
      error -> error
    end
  end

  defp observed(native, {:volume, key}, _, deadline) do
    with {:ok, %Volume{incus_name: ^key} = value} <-
           native.backend.get_volume(native.client, native.storage_pool, key, deadline),
         true <- Volume.key(value.name) == key,
         true <- native.backend.volume_backed?(native.client, native.storage_pool, key, deadline) do
      {:ok, volume(value)}
    else
      {:error, reason} when reason in [:not_found, :unowned_volume] -> {:ok, nil}
      _ -> {:error, :unconfirmed}
    end
  end

  # A delayed lifecycle event for a vanished or replaced instance has no
  # current identity proof. Keep the last verified actor for its deletion.
  defp update(objects, action, %{key: {:container, _}} = previous, nil, time)
       when action in ["instance-started" | @terminal_events],
       do: unconfirmed(objects, action, previous, time)

  defp update(objects, action, %{id: cached} = previous, %{id: actual}, time)
       when action in ["instance-started" | @terminal_events] and cached != actual,
       do: unconfirmed(objects, action, previous, time)

  defp update(objects, action, previous, nil, time) do
    status = if previous, do: Map.delete(objects, previous.key), else: objects
    events = lost_terminal(previous, nil) ++ translated(action, previous, nil, time)
    {:ok, status, events}
  end

  defp update(objects, action, previous, object, time) do
    if bounded?(object) and (previous || map_size(objects) < @max_objects) do
      object = retain_terminal(object, previous, action, time)
      events = lost_terminal(previous, object) ++ translated(action, previous, object, time)
      {:ok, Map.put(objects, object.key, object), events}
    else
      {:gap, objects, time}
    end
  end

  # Retain the first hint for this start cycle when a second lifecycle signal
  # or an unrelated update arrives before the bounded file reader runs.
  defp retain_terminal(
         %{id: id, epoch: epoch} = actor,
         %{id: id, epoch: epoch, terminal: terminal},
         _,
         _
       ),
       do: Map.put(actor, :terminal, terminal)

  defp retain_terminal(%{key: {:container, _}} = actor, _, action, time)
       when action in @terminal_events,
       do: Map.put(actor, :terminal, %{time: time, retries: 0})

  defp retain_terminal(actor, _, _, _), do: actor

  defp lost_terminal(%{id: id, epoch: epoch}, %{id: id, epoch: epoch}), do: []

  defp lost_terminal(%{terminal: %{}} = actor, _), do: [terminal_gap(actor)]
  defp lost_terminal(_, _), do: []

  defp unconfirmed(objects, action, previous, time) when action in @terminal_events do
    actor = %{epoch: previous && previous.epoch, terminal: %{time: time}}
    {:ok, objects, [terminal_gap(actor)]}
  end

  defp unconfirmed(objects, _, _, time), do: {:gap, objects, time}

  def terminal_gap(%{epoch: epoch, terminal: %{time: time}}, last_known \\ nil) do
    cond do
      is_integer(last_known) and last_known <= time ->
        {:appliance_gap, last_known, time}

      is_integer(epoch) and epoch <= time ->
        {:appliance_gap, epoch, time}

      true ->
        :unknown_terminal_gap
    end
  end

  # A bridge becomes visible only after the project grant is confirmed.
  # Losing visibility alone is not a confirmed bridge deletion.
  defp reconcile_networks(objects, ready, time) do
    initial = {:ok, objects, []}

    Enum.reduce_while(ready, initial, fn network, {:ok, cache, events} ->
      object = network(network)

      case update(cache, "network-updated", Map.get(cache, object.key), object, time) do
        {:ok, updated, emitted} -> {:cont, {:ok, updated, emitted ++ events}}
        {:gap, _, _} -> {:halt, {:gap, objects, time}}
      end
    end)
  end

  defp translated("instance-deleted", %{key: {:container, _}} = previous, nil, time),
    do: [message(previous, "destroy", time)]

  defp translated("network-deleted", %{key: {:network, _}} = previous, nil, time),
    do: [message(previous, "destroy", time)]

  defp translated("storage-volume-deleted", %{key: {:volume, _}} = previous, nil, time),
    do: [message(previous, "destroy", time)]

  defp translated(action, nil, %{key: {:network, _}} = object, time)
       when action in ~w(network-created network-updated),
       do: [message(object, "create", time)]

  defp translated("storage-volume-created", _, %{key: {:volume, _}} = object, time),
    do: [message(object, "create", time)]

  defp translated("instance-updated", %{name: prior}, %{name: name} = object, time)
       when prior != name,
       do: [message(object, "rename", time, %{"oldName" => "/" <> prior})]

  defp translated(action, _, %{key: {:container, _}} = object, time)
       when is_map_key(@instance_actions, action),
       do: [message(object, Map.fetch!(@instance_actions, action), time)]

  defp translated(_, _, _, _), do: []

  defp container(container, row) do
    attributes = Map.put(container.labels, "name", container.name)

    attributes =
      if container.image_ref in [nil, ""],
        do: attributes,
        else: Map.put(attributes, "image", container.image_ref)

    actor(
      :container,
      container.instance,
      container.id,
      container.name,
      container.status,
      attributes
    )
    |> Map.put(:watch, watched(container))
    |> Map.put(:epoch, start_epoch(row))
  end

  # Incus persists this value in the LXC pre-start hook. The stopped state
  # response lacks a process start time, so use the instance's last start.
  def start_epoch(%{"last_used_at" => timestamp}) do
    case EventTime.nanos(timestamp) do
      {:ok, value} when value > 0 -> value
      _ -> nil
    end
  end

  def start_epoch(_), do: nil

  def watched(container) do
    restart = get_in(container.config, ["HostConfig", "RestartPolicy", "Name"])

    %{
      restart?: restart in ["always", "unless-stopped", "on-failure"],
      health?: HealthRecord.configured?(container)
    }
  end

  def pollable?(%{terminal: %{}}), do: true

  def pollable?(%{status: "Running", watch: %{restart?: restart?, health?: health?}}),
    do: restart? or health?

  def pollable?(_), do: false

  defp network(network) do
    attributes = %{"name" => network.name, "type" => "bridge"}
    actor(:network, network.bridge, network.id, network.name, nil, attributes)
  end

  defp volume(volume) do
    attributes = %{"driver" => "local"}
    actor(:volume, volume.incus_name, volume.name, volume.name, nil, attributes)
  end

  defp actor(type, key, id, name, status, attrs),
    do: %{key: {type, key}, id: id, name: name, status: status, attrs: attrs}

  defp bounded?(object),
    do: object.attrs |> Jason.encode_to_iodata!() |> IO.iodata_length() <= @max_actor_bytes

  def message(%{key: {type, _}} = object, action, time, additional \\ %{}) do
    %{
      "Type" => Atom.to_string(type),
      "Action" => action,
      "Actor" => %{"ID" => object.id, "Attributes" => Map.merge(additional, object.attrs)},
      "scope" => "local",
      "time" => Integer.floor_div(time, 1_000_000_000),
      "timeNano" => time
    }
  end
end
