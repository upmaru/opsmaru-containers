defmodule Opsmaru.Containers.Native.Lifecycle do
  @moduledoc false
  # Create and lifecycle of native containers (design decisions 4, 12 and
  # 13). Each operation returns `{:ok, status}`, `{:ok, status, body}` or a
  # Docker-shaped `{:error, status, message}`, with dockerd's status codes and
  # messages where a client may match them.

  alias Opsmaru.Containers.Host

  alias Opsmaru.Containers.Native.{
    Attach,
    Container,
    DNS,
    Endpoints,
    Events,
    HealthRecord,
    HealthRequest,
    Images,
    Listing,
    MountRequest,
    Names,
    Networks,
    Ports,
    Resolver,
    RestartPolicy,
    RunRecord,
    Shim,
    Signal,
    Target,
    Translate,
    VolumeMounts
  }

  @poll 100
  @record_attempts 5
  @record_pause 200
  @default_stop 10
  @backstop 10_000
  @exec_grace 2_000
  @kill_wait 10_000
  @create_cleanup_window 10_000
  @create_cleanup_step 3_000
  @running ["Running", "Starting", "Stopping"]
  @zero_time "0001-01-01T00:00:00Z"
  @not_recorded "native: exit status not recorded"

  # -- Create ------------------------------------------------------------------

  @doc """
  Creates a native container from a create body the host routed to native.
  Body and network admission precede image handoff. Managed endpoints are
  checked again and their addresses claimed with the stopped instance write.
  """
  def create(context, host, query, body, api_version, deadline, request_version \\ nil)

  def create(%{target: %{native: nil}}, _, _, _, _, _, _),
    do: {:error, 501, "native engine: the target has no native project"}

  def create(context, host, query, body, api_version, deadline, request_version) do
    native = context.target.native
    health_version = if Target.healthchecks?(native), do: request_version || api_version

    with {:ok, decoded} <- decode(body),
         {:ok, name} <- create_name(query["name"]),
         {:ok, prepared} <-
           Translate.prepare(
             decoded,
             mapper(host, context, deadline),
             Networks.configured?(context),
             health_version,
             mounts: Target.mounts_supported?(native),
             attach: Target.attach_configured?(native),
             generated_files: Target.generated_files?(native),
             restart: Target.restart_policies?(native),
             standalone_ports: Target.published_ports?(native)
           ),
         :ok <- Ports.authorize(native, prepared.ports, deadline),
         {:ok, endpoints} <- Endpoints.prepare(prepared, context, body, api_version, deadline),
         {:ok, containers} <- Resolver.containers(context, deadline),
         :nested <- Names.check_native(containers, name, :create),
         :ok <- nested_name(context, name, api_version, deadline),
         {:ok, image} <-
           Images.inspect_image(context, Translate.image(prepared), api_version, deadline),
         {:ok, shim} <- shim(native, image["Architecture"]),
         {:ok, prepared} <- mount_shim(prepared, shim),
         {:ok, translated} <- Translate.finish(prepared, image, native.log, shim.sha256),
         {:ok, translated} <- HealthRequest.apply(translated, prepared.health, image, shim),
         {:ok, translated} <- RestartPolicy.apply(translated, prepared.restart, shim),
         {:ok, dns} <- DNS.plan(shim, name, prepared, endpoints, native.host_gateway),
         {:ok, fingerprint} <-
           Images.ensure_image(context, image["Id"], image["Architecture"], deadline) do
      attributes = %{
        name: name,
        fingerprint: fingerprint,
        image: image,
        image_ref: Translate.image(prepared),
        shim: shim,
        translated: translated,
        endpoints: endpoints,
        dns: dns
      }

      Events.with_activity(context, deadline, fn ->
        create_with_mounts(context, attributes, api_version, deadline)
        |> created()
      end)
    end
  end

  defp mount_shim(%{mount_plan: nil} = prepared, _), do: {:ok, prepared}

  defp mount_shim(prepared, shim) do
    cond do
      Target.mounts_supported?(shim) ->
        {:ok, prepared}

      MountRequest.requested?(prepared.mount_plan) ->
        {:error, 400, "native engine: the image architecture has no qualified mount shim"}

      true ->
        {:ok, %{prepared | mount_plan: nil}}
    end
  end

  defp create_with_mounts(context, attributes, api_version, deadline) do
    native = context.target.native

    VolumeMounts.with_mounts(
      context,
      attributes.translated,
      attributes.image["Id"],
      api_version,
      deadline,
      fn translated, rollback ->
        create = fn id, instance ->
          create_instance(
            native,
            %{attributes | translated: translated},
            id,
            instance,
            deadline,
            rollback
          )
        end

        case Container.create(deadline, create) do
          {:error, :deadline} ->
            error = {:error, 503, "native engine: Incus is not available"}
            rollback_error(rollback, error)

          result ->
            result
        end
      end
    )
  end

  defp created({:ok, id}), do: {:ok, 201, %{"Id" => id, "Warnings" => []}}
  defp created({:error, :deadline}), do: {:error, 503, "native engine: Incus is not available"}
  defp created(error), do: error

  defp create_instance(native, attributes, id, instance, deadline, rollback) do
    %{translated: translated, image: image} = attributes
    short = binary_part(id, 0, 12)
    hostname = translated.hostname || short
    spec = Map.put(translated.spec, "hostname", hostname)
    docker = put_in(translated.docker, ["Config", "Hostname"], hostname)

    keys =
      Container.keys(%{
        id: id,
        name: attributes.name || instance,
        created: DateTime.utc_now(),
        image_id: image["Id"],
        image_ref: attributes.image_ref,
        labels: translated.labels,
        config: docker,
        init: attributes.shim.sha256,
        autoremove: translated.autoremove
      })

    config = translated.config |> Map.merge(keys) |> Map.merge(DNS.config(attributes.dns))

    body = %{
      "name" => instance,
      "type" => "container",
      "source" => %{"type" => "image", "fingerprint" => attributes.fingerprint},
      "config" => config,
      "devices" => translated.devices,
      "start" => false
    }

    result =
      Endpoints.claim(attributes.endpoints, native, instance, deadline, fn devices, metadata ->
        request =
          body
          |> Map.update!("devices", &Map.merge(&1, devices))
          |> Map.update!("config", &Map.merge(&1, metadata))

        native.backend.create_instance(native.client, request, deadline)
      end)

    case result do
      :ok ->
        push(native, instance, id, attributes, spec, deadline, rollback)

      {:error, :uncertain} ->
        cleanup_create(
          native,
          instance,
          id,
          {:error, 500,
           "native engine: the instance create outcome is unknown; it was not retried"},
          rollback
        )

      failure ->
        create_rejected(failure, rollback)
    end
  end

  defp create_rejected({:error, :conflict} = error, _), do: error
  defp create_rejected({:error, _, _} = error, rollback), do: rollback_error(rollback, error)

  defp create_rejected({:error, reason}, rollback)
       when reason in [:rejected, :not_found, :deadline],
       do: rollback_error(rollback, {:error, 500, "native engine: Incus refused the instance"})

  defp create_rejected({:error, %Opsmaru.Incus.Error{kind: :operation_failed}}, rollback),
    do: rollback_error(rollback, {:error, 500, "native engine: Incus refused the instance"})

  defp create_rejected({:error, _}, _),
    do: {:error, 500, "native engine: Incus refused the instance"}

  defp rollback_error(rollback, {:error, status, message}),
    do: {:error, status, VolumeMounts.rollback_message(rollback.(), message)}

  defp push(native, instance, id, attributes, spec, deadline, rollback) do
    case DNS.install(native, instance, id, attributes.shim, spec, attributes.dns, deadline) do
      :ok ->
        DNS.refresh(native, Enum.map(attributes.endpoints, & &1.network.id), deadline)
        {:ok, id}

      error ->
        cleanup_create(native, instance, :created, error, rollback)
    end
  end

  # Cleanup has its own bound after the request. Leave time to observe a
  # delete whose reply was lost, without sending another mutation.
  defp cleanup_create(native, instance, create, {:error, status, message} = error, rollback) do
    started = now()
    observe_until = started + @create_cleanup_step
    delete_until = observe_until + @create_cleanup_step
    finish_by = started + @create_cleanup_window

    if created_here?(native, instance, create, observe_until) and
         removed?(native, instance, delete_until, finish_by) do
      rollback_error(rollback, error)
    else
      {:error, status,
       "#{message}. Incus cleanup could not be confirmed for instance #{instance}"}
    end
  end

  defp created_here?(_native, _instance, :created, _deadline), do: true

  defp created_here?(native, instance, id, deadline) do
    # The Incus name has only the first 12 hex characters. For an ambiguous
    # create, confirm the full Docker ID before deleting anything.
    with {:ok, instances} <- native.backend.list_instances(native.client, deadline),
         %{} = candidate <- Enum.find(instances, &(&1["name"] == instance)),
         {:ok, %Container{id: ^id}} <- Container.from_instance(candidate) do
      true
    else
      _ -> false
    end
  end

  defp removed?(native, instance, delete_until, finish_by) do
    case native.backend.delete_instance(native.client, instance, delete_until) do
      :ok ->
        true

      {:error, :not_found} ->
        true

      {:error, _} ->
        native.backend.instance_state(native.client, instance, finish_by) == {:error, :not_found}
    end
  end

  defp decode(body) do
    case Jason.decode(body) do
      {:ok, %{} = decoded} -> {:ok, decoded}
      _ -> {:error, 400, "Invalid Docker JSON request"}
    end
  end

  defp create_name(nil), do: {:ok, nil}
  defp create_name(""), do: {:ok, nil}

  defp create_name(name) do
    if Container.valid_name?(name),
      do: {:ok, String.trim_leading(name, "/")},
      else: invalid_name(name)
  end

  defp invalid_name(name),
    do:
      {:error, 400,
       "Invalid container name (#{name}), only [a-zA-Z0-9][a-zA-Z0-9_.-] are allowed"}

  defp nested_name(_, nil, _, _), do: :ok

  defp nested_name(context, name, api, deadline),
    do: Names.check_nested(context, name, api, deadline)

  defp mapper(host, context, deadline) do
    if Code.ensure_loaded?(host) and function_exported?(host, :map_bind_source, 2),
      do: &map_source(host, context, &1, deadline)
  end

  defp map_source(host, context, source, deadline) do
    case Host.decide(host, :map_bind_source, [context, source], deadline) do
      {:ok, {:ok, "/" <> _ = mapped}} ->
        if Regex.match?(~r/[[:cntrl:]]/, mapped), do: :deny, else: {:ok, mapped}

      _ ->
        :deny
    end
  end

  defp shim(native, architecture) do
    case Target.shim(native, architecture) do
      {:ok, shim} ->
        {:ok, shim}

      {:error, _} ->
        {:error, 400,
         "native engine: no init shim is configured for image architecture #{inspect(architecture)}"}
    end
  end

  # -- Start -------------------------------------------------------------------

  @doc """
  Starts a container and waits until the shim reports the run started or
  failed. A failed `execve` is answered as dockerd answers it.
  """
  def start(context, container, deadline, host \\ nil) do
    cond do
      container.status == "Frozen" ->
        {:error, 409, "cannot start a paused container, try unpause instead"}

      container.status in @running ->
        {:ok, 304}

      true ->
        Events.with_activity(context, deadline, fn ->
          start_selected(context, container, deadline, host)
        end)
    end
  end

  defp start_selected(context, container, deadline, host) do
    native = context.target.native

    start = fn ->
      with {:ok, previous} <- record(native, container, deadline),
           {:ok, bindings} when is_list(bindings) <- Ports.claim(native, container, deadline),
           {:ok, record} <- start_run(native, container, previous, deadline, bindings),
           {:ok, launched?} <- start_result(native, container, previous, record, deadline) do
        restart = RestartPolicy.started(native, container, launched?, deadline)
        {:started, {bindings, restart}}
      end
    end

    with {:started, {bindings, restart}, dns} <- DNS.start(native, container, deadline, start) do
      Ports.notify_current(host, context, container, bindings, deadline)
      with :ok <- restart, :ok <- dns, do: {:ok, 204}
    end
  end

  defp start_result(_, _, _, %RunRecord{error: nil, version: version, pid: pid}, _),
    do: {:ok, version == 2 and is_integer(pid)}

  defp start_result(native, container, previous, record, deadline) do
    if RestartPolicy.prior_child?(native, container, run(previous), record, deadline),
      do: {:ok, true},
      else: start_failed(record)
  end

  defp start_failed(%RunRecord{error: error, exit_code: code}) do
    status = if code in [126, 127], do: 400, else: 500
    {:error, status, "native engine: failed to start container process: " <> error}
  end

  # Incus may report a failed start when the entrypoint exits at once. The
  # shim's record, when it wrote one, still says why.
  defp start_run(native, container, previous_record, deadline, bindings) do
    previous = run(previous_record)

    outcome =
      Attach.start(native, container, previous_record, deadline, fn ->
        native.backend.update_state(native.client, container.instance, "start", false, deadline)
      end)

    case start_outcome(outcome, container, bindings) do
      :ok ->
        started(native, container, previous, deadline)

      {:occupied, error} ->
        case await_stopped(native, container, deadline) do
          :ok -> error
          :timeout -> change_result(outcome, container, "start")
        end

      {:refused, error} ->
        error

      error ->
        case new_run(native, container, previous, deadline) do
          {:ok, %RunRecord{} = record} -> {:ok, record}
          _ -> error
        end
    end
  end

  defp start_outcome({:error, _, _} = error, _, _), do: {:refused, error}

  defp start_outcome({:error, reason} = outcome, container, bindings) do
    case Ports.allocated_error(reason, bindings) do
      nil -> change_result(outcome, container, "start")
      error -> {:occupied, error}
    end
  end

  defp start_outcome(outcome, container, _), do: change_result(outcome, container, "start")

  defp started(native, container, previous, deadline) do
    with {:ok, :pending} <- new_run(native, container, previous, deadline),
         {:ok, %{"status" => status}} when status != "Stopped" <-
           instance_state(native, container, deadline) do
      if now() + @poll < deadline do
        Process.sleep(@poll)
        started(native, container, previous, deadline)
      else
        {:error, 500, "native engine: the container did not report its start in time"}
      end
    else
      {:ok, %RunRecord{} = record} ->
        {:ok, record}

      {:ok, %{"status" => "Stopped"}} ->
        stopped_before_record(native, container, previous, deadline)

      error ->
        error
    end
  end

  # The record may have landed between the two reads.
  defp stopped_before_record(native, container, previous, deadline) do
    case new_run(native, container, previous, deadline) do
      {:ok, %RunRecord{} = record} ->
        {:ok, record}

      {:ok, :pending} ->
        {:error, 500,
         "native engine: container #{container.id} stopped before its init shim recorded a start"}

      error ->
        error
    end
  end

  # The run after `previous`, once the shim recorded its start or failure.
  defp new_run(native, container, previous, deadline) do
    case record(native, container, deadline) do
      {:ok, %RunRecord{run: run} = record} when run > previous ->
        if record.pid != nil or record.error != nil or record.finished_at != nil,
          do: {:ok, record},
          else: {:ok, :pending}

      {:ok, :malformed} ->
        {:error, 500, "native engine: the run record of container #{container.id} is malformed"}

      {:ok, _} ->
        {:ok, :pending}

      error ->
        error
    end
  end

  # -- Stop, kill, restart -------------------------------------------------------

  @doc "Docker stop: the stop signal through the shim, SIGKILL after `t`."
  def stop(context, container, query, deadline, host \\ nil) do
    with {:ok, timeout} <- stop_timeout(query["t"], container),
         {:ok, signal} <- optional_signal(query["signal"]),
         {:running, true} <- {:running, container.status in ["Frozen" | @running]},
         :ok <- halt(context.target.native, container, signal, timeout, deadline) do
      Ports.notify(host, context, container, [], deadline)
      {:ok, 204}
    else
      {:running, false} -> {:ok, 304}
      error -> error
    end
  end

  @doc "Docker restart: stop with the same rules, then start."
  def restart(context, container, query, deadline, host \\ nil) do
    with {:ok, timeout} <- stop_timeout(query["t"], container),
         {:ok, signal} <- optional_signal(query["signal"]) do
      Events.with_activity(context, deadline, fn ->
        restart_run(context, container, signal, timeout, deadline, host)
      end)
    end
  end

  defp restart_run(context, container, signal, timeout, deadline, host) do
    native = context.target.native

    result =
      with :ok <- restart_halt(native, container, signal, timeout, deadline),
           {:ok, status} when status in [204, 304] <-
             start_selected(context, %{container | status: "Stopped"}, deadline, host) do
        {:ok, 204}
      end

    case result do
      {:ok, 204} ->
        result

      failure ->
        Ports.notify_stopped(host, context, container, deadline)
        failure
    end
  end

  defp restart_halt(native, container, signal, timeout, deadline) do
    if container.status in ["Frozen" | @running],
      do: halt(native, container, signal, timeout, deadline),
      else: :ok
  end

  defp halt(native, container, signal, timeout, deadline) do
    command =
      [Shim.init_path(), "stop", "--timeout", Integer.to_string(timeout)] ++
        if(signal, do: ["--signal", signal], else: [])

    backstop = if timeout < 0, do: deadline, else: now() + timeout * 1_000 + @backstop

    with :ok <- thaw(native, container, deadline) do
      wait_until =
        case shim(native, container, command, deadline) do
          :ok -> min(backstop, deadline)
          :failed -> min(now() + @exec_grace, deadline)
        end

      stopped_or_forced(native, container, wait_until, deadline)
    end
  end

  @doc "Docker kill: any signal through the shim; SIGKILL falls back to a forced stop."
  def kill(context, container, query, deadline, host \\ nil) do
    native = context.target.native
    value = if query["signal"] in [nil, ""], do: "SIGKILL", else: query["signal"]

    case Signal.parse(value) do
      :error ->
        {:error, 400, "Invalid signal: #{value}"}

      {:ok, signal} ->
        with {:ok, 204} = result <- deliver(native, container, signal, deadline) do
          Ports.notify_current(host, context, container, Ports.plan(container), deadline)
          result
        end
    end
  end

  defp deliver(native, container, signal, deadline) do
    cond do
      container.status not in ["Frozen" | @running] ->
        {:error, 409, "container #{container.id} is not running"}

      container.status == "Frozen" and signal != "SIGKILL" ->
        {:error, 409,
         "Container #{container.id} is paused. Unpause the container before stopping or killing"}

      container.status == "Frozen" ->
        with :ok <- force(native, container, deadline), do: {:ok, 204}

      true ->
        signal_running(native, container, signal, deadline)
    end
  end

  defp signal_running(native, container, signal, deadline) do
    case {shim(native, container, [Shim.init_path(), "kill", signal], deadline), signal} do
      {:ok, "SIGKILL"} ->
        with :ok <-
               stopped_or_forced(native, container, min(now() + @kill_wait, deadline), deadline),
             do: {:ok, 204}

      {:ok, _} ->
        {:ok, 204}

      {:failed, "SIGKILL"} ->
        with :ok <- force(native, container, deadline), do: {:ok, 204}

      {:failed, _} ->
        {:error, 409, "container #{container.id} is not running"}
    end
  end

  # -- Pause, unpause --------------------------------------------------------------

  # dockerd 29.10.0's answers: pause conflicts are 409 with a lowercase
  # "container"; unpause of a container that is not paused is a plain error,
  # so dockerd answers 500 with a capitalised one.
  def pause(context, container, deadline) do
    case container.status do
      "Frozen" -> {:error, 409, "container #{container.id} is already paused"}
      status when status in @running -> changed(context, container, "freeze", deadline)
      _ -> {:error, 409, "container #{container.id} is not running"}
    end
  end

  def unpause(context, %{status: "Frozen"} = container, deadline) do
    DNS.unpause(context.target.native, container, deadline, fn ->
      changed(context, container, "unfreeze", deadline)
    end)
  end

  def unpause(_, container, _), do: {:error, 500, "Container #{container.id} is not paused"}

  defp changed(context, container, action, deadline) do
    with :ok <- change(context.target.native, container, action, false, deadline), do: {:ok, 204}
  end

  # -- Rename ----------------------------------------------------------------------

  @doc "Docker rename: rewrites the name key. The instance name stays."
  def rename(context, container, query, api_version, deadline) do
    native = context.target.native
    name = query["name"] || ""
    bare = String.trim_leading(name, "/")

    cond do
      bare == "" ->
        {:error, 400, "Neither old nor new names may be empty"}

      not Container.valid_name?(name) ->
        invalid_name(name)

      bare == container.name ->
        {:error, 400, "Renaming a container with the same name as its current name"}

      true ->
        with :ok <- DNS.rename(native, container, bare),
             {:ok, containers} <- Resolver.containers(context, deadline),
             :nested <- Names.check_native(containers, bare, :rename),
             :ok <- Names.check_nested(context, bare, api_version, deadline, :rename),
             :ok <- patch(native, container, %{Container.name_key() => bare}, deadline) do
          DNS.refresh(native, DNS.networks(container), deadline)
          {:ok, 204}
        end
    end
  end

  # -- Remove ----------------------------------------------------------------------

  @doc "Docker remove: a running container needs `force`, which kills it first."
  def remove(context, container, query, deadline, host \\ nil) do
    native = context.target.native

    cond do
      truthy?(query["link"]) ->
        {:error, 400, "native engine: native containers have no links to remove"}

      container.status in ["Frozen" | @running] and not truthy?(query["force"]) ->
        {:error, 409,
         ~s(cannot remove container "/#{container.name}": container is running: ) <>
           "stop the container before removing or force remove"}

      true ->
        with :ok <- remove_running(native, container, deadline),
             :ok <- remove_container(context, container, truthy?(query["v"]), host, deadline) do
          {:ok, 204}
        end
    end
  end

  defp remove_container(
         %{target: %{native: native}} = context,
         container,
         volumes?,
         host,
         deadline
       ) do
    VolumeMounts.with_cleanup(native, container, volumes? or container.autoremove, deadline, fn ->
      with :ok <- delete_instance(native, container, deadline) do
        Ports.notify(host, context, container, [], deadline)
        DNS.refresh(native, DNS.networks(container), deadline)
      end
    end)
  end

  defp remove_running(native, container, deadline) do
    if container.status in ["Frozen" | @running],
      do: force(native, container, deadline),
      else: :ok
  end

  @doc false
  def delete(native, container, deadline) do
    VolumeMounts.with_cleanup(native, container, container.autoremove, deadline, fn ->
      with :ok <- delete_instance(native, container, deadline),
           do: DNS.refresh(native, DNS.networks(container), deadline)
    end)
  end

  # Incus can report an OCI instance as stopped a moment before it accepts
  # the delete, and refuses it as running until then. That refusal alone is
  # retried, within the deadline.
  defp delete_instance(native, container, deadline) do
    case native.backend.delete_instance(native.client, container.instance, deadline) do
      result when result in [:ok, {:error, :not_found}] ->
        :ok

      {:error, :running} ->
        if System.monotonic_time(:millisecond) + @poll < deadline do
          Process.sleep(@poll)
          delete_instance(native, container, deadline)
        else
          delete_error(container)
        end

      {:error, :uncertain} ->
        case native.backend.get_instance(native.client, container.instance, deadline) do
          {:error, :not_found} -> :ok
          _ -> delete_error(container)
        end

      _ ->
        delete_error(container)
    end
  end

  defp delete_error(container),
    do: {:error, 500, "native engine: Incus could not delete container #{container.id}"}

  # -- Inspect ---------------------------------------------------------------------

  @doc "Docker inspect, synthesised from the instance, its state, config and run record."
  def inspect(context, container, deadline) do
    native = context.target.native

    with {:ok, state} <- instance_state(native, container, deadline),
         {:ok, record} <- record(native, container, deadline),
         :ok <- well_formed(record, container) do
      container = %{container | status: state["status"]}
      health = HealthRecord.read(native, container, record, deadline, state)
      inspect_health(container, state, record, health)
    end
  end

  defp well_formed(:malformed, container) do
    {:error, 500, "native engine: the run record of container #{container.id} is malformed"}
  end

  defp well_formed(_, _), do: :ok

  defp inspect_health(container, _, _, :malformed),
    do:
      {:error, 500, "native engine: the health record of container #{container.id} is malformed"}

  defp inspect_health(_, _, _, :unavailable),
    do: {:error, 503, "native engine: Incus health records are not available"}

  defp inspect_health(container, state, record, health) do
    health = HealthRecord.project(container, record, health)
    {:ok, 200, inspect_body(container, state, record, health)}
  end

  defp inspect_body(container, state, record, health) do
    config = container.config
    docker_state = docker_state(container, record)

    docker_state =
      if is_map(health), do: Map.put(docker_state, "Health", health), else: docker_state

    host_config = config["HostConfig"] || %{}

    %{
      "Id" => container.id,
      "Created" => DateTime.to_iso8601(container.created),
      "Path" => config["Path"],
      "Args" => config["Args"] || [],
      "State" => docker_state,
      "Image" => container.image_id,
      "ResolvConfPath" => "",
      "HostnamePath" => "",
      "HostsPath" => "",
      "LogPath" => "",
      "Name" => "/" <> container.name,
      "RestartCount" => restart_count(container, record),
      "Driver" => "incus",
      "Platform" => "linux",
      "MountLabel" => "",
      "ProcessLabel" => "",
      "AppArmorProfile" => "",
      "ExecIDs" => exec_ids(container),
      "HostConfig" => host_config,
      "GraphDriver" => %{"Name" => "incus", "Data" => nil},
      "Mounts" => config["Mounts"] || [],
      "Config" => Map.put(config["Config"] || %{}, "Labels", container.labels),
      "NetworkSettings" => network_settings(container, host_config["NetworkMode"], state)
    }
  end

  defp restart_count(container, %RunRecord{version: 2, restart_count: count}),
    do: if(RestartPolicy.active?(container), do: count, else: 0)

  defp restart_count(_, _), do: 0

  defp docker_state(container, record) do
    summary = Listing.state(container, record, DateTime.utc_now())
    finished? = summary.state == "exited"

    error =
      cond do
        not finished? -> ""
        match?(%RunRecord{exit_code: nil}, record) -> @not_recorded
        match?(%RunRecord{error: e} when is_binary(e), record) -> record.error
        true -> ""
      end

    %{
      "Status" => summary.state,
      "Running" => summary.state in ["running", "paused", "restarting"],
      "Paused" => summary.state == "paused",
      "Restarting" => summary.state == "restarting",
      "OOMKilled" => match?(%RunRecord{oom_killed: true}, record) and finished?,
      "Dead" => false,
      "Pid" => pid(summary.state, record),
      "ExitCode" => summary.exit_code,
      "Error" => error,
      "StartedAt" => time(summary.started_at),
      "FinishedAt" => time(summary.finished_at)
    }
  end

  defp pid(state, %RunRecord{pid: pid}) when state in ["running", "paused"] and is_integer(pid),
    do: pid

  defp pid(_, _), do: 0

  defp time(nil), do: @zero_time
  defp time(%DateTime{} = time), do: DateTime.to_iso8601(time)

  defp exec_ids(%{execs: execs}) when map_size(execs) == 0, do: nil
  defp exec_ids(%{execs: execs}), do: Map.keys(execs)

  defp network_settings(container, mode, state) do
    networks = container.networks || legacy_networks(mode, state)
    ports = container |> Ports.active(state["status"]) |> Ports.inspect_ports()
    %{"Networks" => networks, "Ports" => ports, "SandboxID" => "", "SandboxKey" => ""}
  end

  defp legacy_networks(mode, state) do
    case {mode || "bridge", address(state)} do
      {"none", _} -> %{}
      {name, address} -> %{name => endpoint(address, state)}
    end
  end

  defp address(state) do
    get_in(state, ["network", "eth0", "addresses"])
    |> List.wrap()
    |> Enum.find(&(is_map(&1) and &1["family"] == "inet" and &1["scope"] in [nil, "global"]))
  end

  defp endpoint(address, state) do
    %{
      "IPAddress" => (address && address["address"]) || "",
      "IPPrefixLen" => prefix(address),
      "MacAddress" => get_in(state, ["network", "eth0", "hwaddr"]) || "",
      "Gateway" => "",
      "NetworkID" => "",
      "EndpointID" => "",
      "Aliases" => nil,
      "DNSNames" => nil
    }
  end

  defp prefix(%{"netmask" => netmask}) when is_binary(netmask) do
    case Integer.parse(netmask) do
      {bits, ""} -> bits
      _ -> 0
    end
  end

  defp prefix(_), do: 0

  # -- Shared --------------------------------------------------------------------

  @doc false
  # The files API can fail while an instance starts or stops (Incus 7.0.1
  # answers 500 when its fork helper's socket resets), and a failed read can
  # take seconds to fail. A failed read is retried up to four times, 200 ms
  # apart, within the deadline.
  def record(native, container, deadline),
    do: record(native, container, deadline, @record_attempts)

  defp record(native, container, deadline, attempts) do
    case RunRecord.read(native, container, deadline) do
      {:ok, record} ->
        {:ok, record}

      {:error, _} ->
        if attempts > 1 and now() + @record_pause < deadline do
          Process.sleep(@record_pause)
          record(native, container, deadline, attempts - 1)
        else
          {:error, 503, "native engine: Incus is not available"}
        end
    end
  end

  defp run(%RunRecord{run: run}), do: run
  defp run(_), do: 0

  @doc false
  def observe_status(native, container, deadline) do
    if Container.stop_hint?(container) do
      with {:ok, %{"status" => status}} <- instance_state(native, container, deadline) do
        {:ok, %{container | status: status}}
      end
    else
      {:ok, container}
    end
  end

  @doc false
  def instance_state(native, container, deadline) do
    case native.backend.instance_state(native.client, container.instance, deadline) do
      {:ok, %{"status" => status} = state} when is_binary(status) -> {:ok, state}
      {:error, :not_found} -> {:error, 404, "No such container: #{container.id}"}
      _ -> {:error, 503, "native engine: Incus is not available"}
    end
  end

  defp change(native, container, action, force, deadline) do
    outcome =
      native.backend.update_state(native.client, container.instance, action, force, deadline)

    change_result(outcome, container, action)
  end

  defp change_result(:ok, _, _), do: :ok

  defp change_result({:error, :not_found}, container, _),
    do: {:error, 404, "No such container: #{container.id}"}

  defp change_result(_, container, action),
    do: {:error, 500, "native engine: Incus could not #{action} container #{container.id}"}

  @doc false
  def patch(native, container, config, deadline) do
    case native.backend.patch_config(native.client, container.instance, config, deadline) do
      :ok -> :ok
      {:error, :not_found} -> {:error, 404, "No such container: #{container.id}"}
      _ -> {:error, 500, "native engine: Incus could not update container #{container.id}"}
    end
  end

  # Incus refuses exec into a frozen instance.
  defp thaw(native, %{status: "Frozen"} = container, deadline),
    do: change(native, container, "unfreeze", false, deadline)

  defp thaw(_, _, _), do: :ok

  defp shim(native, container, command, deadline) do
    case native.backend.exec(native.client, container.instance, command, deadline) do
      {:ok, %{status: 0}} -> :ok
      _ -> :failed
    end
  end

  # Waits for the instance to stop, then forces the stop as the backstop.
  defp stopped_or_forced(native, container, wait_until, deadline) do
    case await_stopped(native, container, wait_until) do
      :ok -> :ok
      :timeout -> force(native, container, deadline)
      error -> error
    end
  end

  defp force(native, container, deadline) do
    with :ok <- change(native, container, "stop", true, deadline) do
      case await_stopped(native, container, deadline) do
        :timeout -> {:error, 500, "native engine: container #{container.id} did not stop"}
        result -> result
      end
    end
  end

  defp await_stopped(native, container, until) do
    case native.backend.instance_state(native.client, container.instance, until) do
      {:ok, %{"status" => "Stopped"}} ->
        :ok

      {:error, :not_found} ->
        :ok

      _ ->
        if now() + @poll < until do
          Process.sleep(@poll)
          await_stopped(native, container, until)
        else
          :timeout
        end
    end
  end

  defp stop_timeout(nil, container), do: {:ok, configured_timeout(container)}
  defp stop_timeout("", container), do: {:ok, configured_timeout(container)}

  defp stop_timeout(value, _) do
    case Integer.parse(value) do
      {timeout, ""} when timeout >= -1 -> {:ok, timeout}
      _ -> {:error, 400, "invalid value for t: #{value}"}
    end
  end

  defp configured_timeout(container) do
    case get_in(container.config, ["Config", "StopTimeout"]) do
      timeout when is_integer(timeout) -> timeout
      _ -> @default_stop
    end
  end

  defp optional_signal(value) when value in [nil, ""], do: {:ok, nil}

  defp optional_signal(value) do
    case Signal.parse(value) do
      {:ok, signal} -> {:ok, signal}
      :error -> {:error, 400, "Invalid signal: #{value}"}
    end
  end

  defp truthy?(value), do: value in ["1", "true", "True", "TRUE"]

  defp now, do: System.monotonic_time(:millisecond)
end
