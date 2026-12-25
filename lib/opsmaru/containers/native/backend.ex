defmodule Opsmaru.Containers.Native.Backend do
  @moduledoc false
  # The Incus calls the native engine makes, all through opsmaru_incus. Each
  # takes a client (the native project's, or the nested engine's for work in
  # the engine instance) and an absolute monotonic deadline in milliseconds.
  # `Native.Target`'s backend field selects the implementation, so tests can
  # script Incus. Mutations are never retried here: a lost reply is
  # `{:error, :uncertain}`.

  alias Opsmaru.Incus

  @type deadline :: integer()
  @type result(value) :: {:ok, value} | {:error, term()}

  @callback list_instances(Incus.t(), deadline()) :: result([map()])
  @callback read_file(Incus.t(), String.t(), Path.t(), pos_integer(), deadline()) ::
              result(binary())
  @callback stream_file(Incus.t(), String.t(), Path.t(), (binary() -> :ok), deadline()) ::
              :ok | {:error, term()}
  @callback delete_instance(Incus.t(), String.t(), deadline()) :: :ok | {:error, term()}
  @callback exec(Incus.t(), String.t(), [String.t()], deadline()) ::
              result(%{status: integer(), stdout: binary(), stderr: binary()})
  @callback list_images(Incus.t(), deadline()) :: result([map()])
  @callback import_image(Incus.t(), map(), binary(), Enumerable.t(), deadline()) ::
              result(String.t())
  @callback delete_image(Incus.t(), String.t(), deadline()) :: :ok | {:error, term()}
  @callback create_instance(Incus.t(), map(), deadline()) :: :ok | {:error, term()}
  @callback instance_state(Incus.t(), String.t(), deadline()) :: result(map())
  @callback get_instance(Incus.t(), String.t(), deadline()) ::
              {:ok, map(), binary()} | {:error, term()}
  @callback patch_instance_devices(Incus.t(), String.t(), map(), binary(), deadline()) ::
              :ok | {:error, term()}
  @callback change_endpoint(Incus.t(), String.t(), :patch | :put, map(), binary(), deadline()) ::
              :ok | {:error, term()}
  @callback replace_dns_records(Incus.t(), String.t(), binary(), deadline()) ::
              :ok | {:error, term()}
  @optional_callbacks get_instance: 3,
                      patch_instance_devices: 5,
                      change_endpoint: 6,
                      replace_dns_records: 4
  @doc "An Incus state change: `start`, `stop`, `freeze` or `unfreeze`."
  @callback update_state(Incus.t(), String.t(), String.t(), boolean(), deadline()) ::
              :ok | {:error, term()}
  @doc "Merges keys into the instance config. An empty value removes a key."
  @callback patch_config(Incus.t(), String.t(), map(), deadline()) :: :ok | {:error, term()}
  @doc """
  A compare-and-set on the instance config. `fun` gets the current config and
  answers `{:ok, keys, result}` to merge `keys` (as `patch_config/4`) only if
  the config is unchanged since it was read, or `{:refuse, reason}`. A lost
  race reads again and calls `fun` again. Returns `{:ok, result}`,
  `{:refused, reason}` or an error.
  """
  @callback update_config(
              Incus.t(),
              String.t(),
              (map() -> {:ok, map(), term()} | {:refuse, term()}),
              deadline()
            ) :: {:ok, term()} | {:refused, term()} | {:error, term()}
  @callback head_file(Incus.t(), String.t(), Path.t(), deadline()) :: result(map())
  @doc "Writes a file (iodata) or creates a directory (`:directory`) owned by root."
  @callback push_file(
              Incus.t(),
              String.t(),
              Path.t(),
              iodata() | :directory,
              integer(),
              deadline()
            ) ::
              :ok | {:error, term()}
  @doc "Subscribes to the client project's lifecycle events, until the deadline."
  @callback subscribe(Incus.t(), deadline()) :: result(term())
  @doc "The next event (`{:ok, map}`), `:timeout`, or an error once the stream is gone."
  @callback next_event(term(), non_neg_integer()) :: {:ok, map()} | :timeout | {:error, term()}
  @callback close_events(term()) :: :ok

  @doc """
  Starts an Incus exec with open channels, owned by the calling process. The
  channels last until the deadline.
  """
  @callback exec_session(Incus.t(), String.t(), map(), deadline()) :: result(term())
  @doc "The next bytes on a channel, `:timeout` while it stays open, or `:eof`."
  @callback session_output(term(), String.t(), pos_integer()) ::
              {:ok, binary()} | :timeout | :eof | {:error, term()}
  @callback session_input(term(), binary()) :: :ok | {:error, term()}
  @callback session_close_input(term()) :: :ok | {:error, term()}
  @callback session_resize(term(), pos_integer(), pos_integer()) :: :ok | {:error, term()}
  @doc "The exec's exit status, once Incus reports the operation complete."
  @callback session_exit(term(), deadline()) :: result(integer())
  @callback session_close(term()) :: :ok
  @doc "Starts an Incus exec without channels and returns its operation URL."
  @callback exec_detached(Incus.t(), String.t(), map(), deadline()) :: result(String.t())
  @doc "Whether a detached exec's operation finished, and its exit status."
  @callback operation_result(Incus.t(), String.t(), deadline()) ::
              result(%{done: boolean(), exit_code: integer() | nil})
  @doc """
  Opens an SFTP session on an instance, owned by the calling process. The
  session lasts until the first deadline, and is opened by the second.
  """
  @callback sftp_open(Incus.t(), String.t(), deadline(), deadline()) :: result(term())
  @doc "A directory's entries; a missing directory has none."
  @callback sftp_list(term(), Path.t()) ::
              result([%{name: String.t(), size: non_neg_integer()}])
  @doc "Up to `count` bytes of a file from `offset`; fewer at its end."
  @callback sftp_read(term(), Path.t(), non_neg_integer(), pos_integer()) :: result(binary())
  @callback sftp_close(term()) :: :ok
end

defmodule Opsmaru.Containers.Native.Incus do
  @moduledoc false
  @behaviour Opsmaru.Containers.Native.Backend

  alias Opsmaru.Containers.Native.{Container, Volume}
  alias Opsmaru.Incus

  alias Opsmaru.Incus.{
    Error,
    Events,
    Files,
    Images,
    Model,
    Operation,
    RequestContext,
    Response,
    Session,
    SFTP,
    Transfer
  }

  @max_exec_output 1_048_576

  @impl true
  def list_instances(client, deadline) do
    with {:ok, client} <- scope(client, deadline),
         {:ok, %Response{metadata: models}} <-
           Incus.call(client, "GetInstances", %{"instance_type" => "container"}) do
      {:ok, Enum.map(models, fn %Model{data: data} -> data end)}
    end
  end

  @impl true
  def read_file(client, instance, path, limit, deadline) do
    {:ok, buffer} = Agent.start_link(fn -> {[], 0} end)

    sink = fn bytes -> Agent.get_and_update(buffer, &append(&1, bytes, limit)) end

    try do
      with :ok <- stream_file(client, instance, path, sink, deadline),
           do: {:ok, Agent.get(buffer, &collected/1)}
    after
      Agent.stop(buffer)
    end
  end

  defp append({parts, size}, bytes, limit) do
    size = size + byte_size(bytes)
    if size <= limit, do: {:ok, {[bytes | parts], size}}, else: {:too_large, {parts, size}}
  end

  defp collected({parts, _}), do: parts |> Enum.reverse() |> IO.iodata_to_binary()

  @impl true
  def stream_file(client, instance, path, sink, deadline) do
    with {:ok, client} <- scope(client, deadline) do
      case Files.read(client, instance, path, sink) do
        {:ok, %Transfer{result: %{type: "file"}}} -> :ok
        {:ok, %Transfer{}} -> {:error, :not_a_file}
        {:error, %Error{http_status: 404}} -> {:error, :not_found}
        {:error, %Error{kind: :sink_failed}} -> {:error, :too_large}
        {:error, _} = error -> error
      end
    end
  end

  @impl true
  def delete_instance(client, instance, deadline) do
    with {:ok, client} <- scope(client, deadline) do
      case Incus.call(client, "DeleteInstance", %{"name" => instance}) do
        # Incus reports an OCI instance stopped shortly before it accepts the
        # delete. The caller retries this refusal.
        {:error, %Error{kind: :native, http_status: 400, message: "Instance is running"}} ->
          {:error, :running}

        result ->
          result |> await(client) |> ok()
      end
    end
  end

  @impl true
  def exec(client, instance, command, deadline) do
    {:ok, output} = Agent.start_link(fn -> %{"1" => [], "2" => []} end)

    sink = fn channel ->
      &Agent.update(output, fn acc -> Map.update!(acc, channel, fn p -> [&1 | p] end) end)
    end

    body = %{"command" => command, "wait-for-websocket" => true, "interactive" => false}

    try do
      with {:ok, client} <- scope(client, deadline),
           timeout when timeout > 0 <- remaining(deadline),
           {:ok, %{exit_status: status}} <-
             Session.run(client, instance, body, "", sink.("1"), sink.("2"),
               timeout: min(timeout, client.connection.stream_timeout),
               max_output_bytes: min(@max_exec_output, client.connection.max_stream_bytes)
             ) do
        collected = Agent.get(output, & &1)

        {:ok,
         %{
           status: status,
           stdout: collected["1"] |> Enum.reverse() |> IO.iodata_to_binary(),
           stderr: collected["2"] |> Enum.reverse() |> IO.iodata_to_binary()
         }}
      else
        0 -> {:error, :deadline}
        {:error, _} = error -> error
        other -> {:error, other}
      end
    after
      Agent.stop(output)
    end
  end

  @impl true
  def list_images(client, deadline) do
    with {:ok, client} <- scope(client, deadline),
         {:ok, %Response{metadata: models}} <- Incus.call(client, "GetImages", %{}) do
      {:ok, Enum.map(models, fn %Model{data: data} -> data end)}
    end
  end

  def list_volumes(client, pool, deadline) do
    with {:ok, client} <- volume_client(client, pool, deadline),
         {:ok, %Response{metadata: models}} <-
           Incus.call(client, "GetStoragePoolVolumes", %{"pool" => pool}),
         {:ok, volumes} <- observe_volumes(models, client.connection.project) do
      {:ok, Enum.reverse(volumes)}
    end
  end

  def get_volume(client, pool, incus_name, deadline) do
    with {:ok, client} <- volume_client(client, pool, deadline) do
      read_volume(client, pool, incus_name)
    end
  end

  # Incus can expose a database row before the driver creates the backing.
  # A positive usage read goes through the storage driver rather than the row.
  def volume_backed?(client, pool, incus_name, deadline) do
    with true <- Volume.incus_name?(incus_name),
         {:ok, client} <- volume_client(client, pool, deadline),
         {:ok, %Response{metadata: %Model{data: %{"usage" => %{"used" => bytes}}}}} <-
           Incus.call(client, "GetStoragePoolVolumeState", volume_args(pool, incus_name)) do
      is_integer(bytes) and bytes > 0
    else
      _ -> false
    end
  end

  # Each create submits the caller's prepared Incus key once. The caller can
  # observe that same key after an uncertain response without issuing a POST.
  def create_volume(client, pool, %Volume{} = volume, deadline) do
    with true <- Volume.incus_name?(volume.incus_name),
         {:ok, client} <- volume_client(client, pool, deadline) do
      client
      |> Incus.call("CreateStoragePoolVolume", %{"pool" => pool},
        body: Volume.create_body(volume)
      )
      |> volume_mutation(client)
    else
      false -> {:error, :invalid_volume_identity}
      {:error, _} = error -> error
    end
  end

  def delete_volume(client, pool, %Volume{} = volume, deadline) do
    with {:ok, client} <- volume_client(client, pool, deadline),
         {:ok, observed} <- read_volume(client, pool, volume.incus_name),
         true <- Volume.same_identity?(volume, observed),
         [] <- observed.used_by,
         {:ok, client} <- scope(client, deadline) do
      client
      |> Incus.call("DeleteStoragePoolVolume", volume_args(pool, volume.incus_name))
      |> volume_mutation(client)
    else
      false -> {:error, :invalid_volume_identity}
      [_ | _] -> {:error, :in_use}
      {:error, _} = error -> error
    end
  end

  # Persist the exact cleanup owner on the volume before its instance may
  # disappear. Carry forward the complete writable config under the ETag.
  def change_volume_cleanup(client, pool, %Volume{} = volume, owner, deadline) do
    with {:ok, client} <- volume_client(client, pool, deadline),
         {:ok, observed, data, etag} <- volume_snapshot(client, pool, volume.incus_name),
         true <- is_binary(etag) and etag != "",
         true <- Volume.cleanup_change?(volume, observed, owner, client.connection.project),
         {:ok, client} <- scope(client, deadline) do
      body = %{
        "config" => Volume.cleanup_config(data["config"], owner),
        "description" => data["description"] || ""
      }

      client
      |> Incus.call("UpdateStoragePoolVolume", volume_args(pool, volume.incus_name),
        body: body,
        etag: etag
      )
      |> volume_mutation(client)
    else
      false -> {:error, :invalid_volume_identity}
      {:error, _} = error -> error
    end
  end

  @impl true
  def import_image(client, properties, metadata, rootfs, deadline) do
    image = %{"properties" => properties, "public" => false}

    options = [
      rootfs: rootfs,
      metadata_name: "metadata.tar",
      rootfs_name: "rootfs.tar.gz",
      type: "container"
    ]

    with {:ok, client} <- scope(client, deadline),
         {:ok, operation} <- client |> Images.import(image, [metadata], options) |> await(client) do
      fingerprint(Operation.data(operation))
    end
  end

  # A completed upload whose operation names no fingerprint is still uncertain.
  defp fingerprint(%{"metadata" => %{"fingerprint" => fingerprint}}) when is_binary(fingerprint),
    do: {:ok, fingerprint}

  defp fingerprint(_), do: {:error, :uncertain}

  @impl true
  def delete_image(client, fingerprint, deadline) do
    with {:ok, client} <- scope(client, deadline) do
      client
      |> Incus.call("DeleteImage", %{"fingerprint" => fingerprint})
      |> await(client)
      |> ok()
    end
  end

  @impl true
  def create_instance(client, body, deadline) do
    with {:ok, client} <- scope(client, deadline) do
      client
      |> Incus.call("CreateInstance", %{}, body: body)
      |> await(client)
      |> ok()
    end
  end

  @impl true
  def get_instance(client, instance, deadline) do
    with {:ok, client} <- scope(client, deadline) do
      case Incus.call(client, "GetInstance", %{"name" => instance}) do
        {:ok, %Response{metadata: %Model{data: data}, etag: etag}} -> {:ok, data, etag}
        {:error, %Error{http_status: 404}} -> {:error, :not_found}
        _ -> {:error, :unavailable}
      end
    end
  end

  @impl true
  def patch_instance_devices(client, instance, body, etag, deadline) do
    with {:ok, client} <- scope(client, deadline) do
      case patch_instance(client, %{"name" => instance}, body, etag) do
        {:error, %Error{http_status: 404}} -> {:error, :not_found}
        {:error, %Error{}} -> {:error, :rejected}
        result -> result
      end
    end
  end

  @impl true
  def change_endpoint(client, instance, method, body, etag, deadline)
      when method in [:patch, :put] and is_binary(etag) and etag != "" do
    with {:ok, client} <- scope(client, deadline) do
      submit_endpoint(client, method, %{"name" => instance}, body, etag)
    end
  end

  defp submit_endpoint(client, :patch, args, body, etag),
    do: patch_instance(client, args, body, etag)

  defp submit_endpoint(client, :put, args, body, etag) do
    client
    |> Incus.call("UpdateInstance", args, body: body, etag: etag)
    |> await(client)
    |> ok()
  end

  defp patch_instance(client, args, body, etag) do
    result = Incus.call(client, "PatchInstance", args, body: body, etag: etag)

    case result do
      {:ok, %Response{type: "sync"}} -> :ok
      {:error, %Error{http_status: 412}} -> {:error, :precondition}
      {:error, %Error{http_status: 404}} -> result
      {:error, %Error{kind: :native, http_status: status}} when status in 400..499 -> result
      _ -> {:error, :uncertain}
    end
  end

  # A stopped OCI instance can briefly read as Stopped before its stop
  # hook completes (the observed Invalid PID window was about 700 ms).
  @stop_confirmation 900

  @impl true
  def instance_state(client, instance, deadline) do
    with {:ok, client} <- scope(client, deadline),
         {:ok, %{"status" => "Stopped"} = state} <- read_instance_state(client, instance) do
      confirm_stopped(client, instance, state, deadline)
    end
  end

  defp read_instance_state(client, instance) do
    case Incus.call(client, "GetInstanceState", %{"name" => instance}) do
      {:ok, %Response{metadata: %Model{data: state}}} ->
        {:ok, state}

      {:error, %Error{http_status: 404}} ->
        {:error, :not_found}

      {:error, %Error{kind: :native, http_status: 500, message: "Invalid PID" <> _}} ->
        {:ok, %{"status" => "Stopping"}}

      {:error, _} = error ->
        error

      {:ok, _} ->
        {:error, :invalid_response}
    end
  end

  defp confirm_stopped(client, instance, state, deadline) do
    case Incus.call(client, "GetInstance", %{"name" => instance}) do
      {:ok, %Response{metadata: %Model{data: %{"status" => "Stopped", "config" => config}}}}
      when is_map(config) ->
        if Container.stop_hint?("Stopped", config["volatile.last_state.power"]) do
          reread_stopped(client, instance, deadline)
        else
          {:ok, state}
        end

      {:ok, %Response{metadata: %Model{data: %{"status" => status}}}}
      when status in ["Running", "Starting", "Stopping", "Frozen"] ->
        {:ok, %{"status" => "Stopping"}}

      {:error, %Error{http_status: 404}} ->
        {:error, :not_found}

      {:error, _} = error ->
        error

      {:ok, _} ->
        {:error, :invalid_response}
    end
  end

  # Shutdown restores the previous power marker even for instances that
  # will not autostart. Bound the ambiguity to two live state reads.
  defp reread_stopped(client, instance, deadline) do
    if remaining(deadline) > @stop_confirmation do
      Process.sleep(@stop_confirmation)
      read_instance_state(client, instance)
    else
      {:error, :deadline}
    end
  end

  @impl true
  def update_state(client, instance, action, force, deadline) do
    body = %{"action" => action, "timeout" => -1, "force" => force, "stateful" => false}

    with {:ok, client} <- scope(client, deadline) do
      client
      |> Incus.call("UpdateInstanceState", %{"name" => instance}, body: body)
      |> await(client)
      |> ok()
    end
  end

  @impl true
  # opsmaru_incus sends PatchInstance only as a conditional write, so the
  # instance's ETag is read first. A write that lost a race to another change
  # (412) is read and sent again: each patch names only its own keys.
  def patch_config(client, instance, config, deadline) do
    case update_config(client, instance, fn _ -> {:ok, config, :ok} end, deadline) do
      {:ok, :ok} -> :ok
      error -> error
    end
  end

  @impl true
  # The same conditional write, with the keys decided from the config read
  # under the ETag, so a lost race decides again from the newer config.
  def update_config(client, instance, fun, deadline) do
    with {:ok, client} <- scope(client, deadline), do: update_etag(client, instance, fun, 5)
  end

  defp update_etag(client, instance, fun, attempts) do
    case Incus.call(client, "GetInstance", %{"name" => instance}) do
      {:ok, %Response{etag: etag, metadata: %Model{data: %{"config" => config}}}}
      when etag != "" and is_map(config) ->
        case fun.(config) do
          {:ok, keys, result} ->
            client
            |> Incus.call("PatchInstance", %{"name" => instance},
              body: %{"config" => keys},
              etag: etag
            )
            |> updated(client, instance, fun, attempts, result)

          {:refuse, reason} ->
            {:refused, reason}
        end

      {:error, %Error{http_status: 404}} ->
        {:error, :not_found}

      {:ok, %Response{}} ->
        {:error, :rejected}

      {:error, _} = error ->
        error
    end
  end

  defp updated({:ok, _}, _, _, _, _, result), do: {:ok, result}

  defp updated({:error, %Error{http_status: 412}}, client, instance, fun, attempts, _)
       when attempts > 1,
       do: update_etag(client, instance, fun, attempts - 1)

  defp updated({:error, %Error{http_status: 404}}, _, _, _, _, _), do: {:error, :not_found}

  defp updated({:error, %Error{kind: :native, http_status: status}}, _, _, _, _, _)
       when status < 500,
       do: {:error, :rejected}

  defp updated({:error, _}, _, _, _, _, _), do: {:error, :uncertain}

  @impl true
  def head_file(client, instance, path, deadline) do
    with {:ok, client} <- scope(client, deadline) do
      case Files.head(client, instance, path) do
        {:ok, %{result: metadata}} -> {:ok, metadata}
        {:error, %Error{http_status: 404}} -> {:error, :not_found}
        {:error, _} = error -> error
      end
    end
  end

  @impl true
  def push_file(client, instance, path, content, mode, deadline) do
    {type, source} =
      if content == :directory,
        do: {"directory", []},
        else: {"file", chunks(IO.iodata_to_binary(content))}

    with {:ok, client} <- scope(client, deadline) do
      case Files.create(client, instance, path, source, type: type, mode: mode, uid: 0, gid: 0) do
        {:ok, _} ->
          :ok

        {:error, %Error{kind: :native, http_status: status}} when status < 500 ->
          {:error, :rejected}

        {:error, _} ->
          {:error, :uncertain}
      end
    end
  end

  # opsmaru_incus 0.2.10 reports a multi-megabyte single-chunk upload as
  # uncertain against real Incus, while the same bytes in 64 KiB chunks
  # succeed. The Incus CLI also streams files in pieces.
  @push_chunk 65_536
  defp chunks(<<chunk::binary-size(@push_chunk), rest::binary>>), do: [chunk | chunks(rest)]
  defp chunks(""), do: []
  defp chunks(chunk), do: [chunk]

  @impl true
  def subscribe(client, deadline) do
    with {:ok, client} <- session(client, deadline, deadline),
         {:ok, channel} <- Events.subscribe(client, types: ["lifecycle"]) do
      {:ok, {channel, deadline}}
    end
  end

  @impl true
  def next_event({_channel, deadline}, 0), do: event_result(:timeout, deadline)

  def next_event({channel, deadline}, timeout),
    do: channel |> Events.next(timeout) |> event_result(deadline)

  # The SDK uses :deadline for both a quiet receive and expiration of the
  # subscription itself. Only a live subscription can keep polling.
  defp event_result(result, deadline) do
    if remaining(deadline) > 0,
      do: active_event_result(result),
      else: {:error, %Error{kind: :deadline}}
  end

  defp active_event_result(result) do
    case result do
      {:ok, %Model{data: event}} -> {:ok, event}
      {:error, %Error{kind: kind}} when kind in [:timeout, :deadline] -> :timeout
      :timeout -> :timeout
      :eof -> {:error, :closed}
      {:error, _} = error -> error
    end
  end

  @impl true
  def close_events({channel, _deadline}) do
    Events.close(channel)
    :ok
  end

  @impl true
  def exec_session(client, instance, body, deadline) do
    with {:ok, client} <- session(client, deadline, deadline),
         do: Session.exec(client, instance, body)
  end

  @impl true
  def session_output(session, channel, timeout),
    do: output_result(Session.output(session, channel, timeout))

  @doc false
  # One received frame as `session_output/3` answers it.
  def output_result({:ok, {:binary, data}}), do: {:ok, data}
  # Incus ends an output stream with an empty text frame, its write barrier.
  # An interactive exec's ws 0 stays open after it, until the client sends
  # its own barrier, so no close frame follows.
  def output_result({:ok, {:text, ""}}), do: :eof
  def output_result({:ok, _frame}), do: {:ok, ""}
  def output_result(:eof), do: :eof

  def output_result({:error, %Error{kind: kind}}) when kind in [:deadline, :timeout],
    do: :timeout

  def output_result({:error, _} = error), do: error

  @impl true
  def session_input(session, bytes), do: ok(Session.input(session, bytes))

  @impl true
  def session_close_input(session), do: ok(Session.close_input(session))

  @impl true
  def session_resize(session, width, height), do: ok(Session.resize(session, width, height))

  # A process can outlive its output by hours, so the poll slows down.
  @impl true
  def session_exit(session, deadline), do: session_exit(session, deadline, 50)

  defp session_exit(session, deadline, interval) do
    case Session.exit_status(session) do
      {:ok, status} ->
        {:ok, status}

      {:error, %Error{kind: :operation_pending}} = pending ->
        if remaining(deadline) > 50 do
          Process.sleep(min(interval, remaining(deadline)))
          session_exit(session, deadline, min(2 * interval, 1_000))
        else
          pending
        end

      {:error, _} = error ->
        error
    end
  end

  @impl true
  def session_close(session) do
    Session.close(session)
    :ok
  end

  @impl true
  def exec_detached(client, instance, body, deadline) do
    body = Map.merge(body, %{"wait-for-websocket" => false, "interactive" => false})

    with {:ok, client} <- scope(client, deadline),
         {:ok, response} <-
           Incus.call(client, "ExecInstance", %{"instanceName" => instance}, body: body),
         {:ok, operation} <- Operation.from_response(client, response) do
      {:ok, operation.url}
    end
  end

  @impl true
  def operation_result(client, url, deadline) do
    with {:ok, client} <- scope(client, deadline) do
      case Operation.poll(%Operation{client: client, url: url}) do
        {:ok, current} ->
          code = get_in(Operation.data(current), ["metadata", "return"])
          {:ok, %{done: Operation.completed?(current), exit_code: if(is_integer(code), do: code)}}

        {:error, %Error{http_status: 404}} ->
          {:error, :not_found}

        {:error, _} = error ->
          error
      end
    end
  end

  @impl true
  def replace_dns_records(client, instance, data, deadline) do
    with {:ok, session} <- sftp_open(client, instance, deadline, deadline) do
      try do
        put_dns_records(session, data)
      after
        sftp_close(session)
      end
    end
  end

  defp put_dns_records(session, data) do
    root = "/.opsmaru"
    directory = root <> "/state"

    with {:ok, _} <- SFTP.has_extension(session, "posix-rename@openssh.com"),
         {:ok, parent} <- SFTP.lstat(session, root),
         {:ok, state} <- SFTP.lstat(session, directory),
         true <- SFTP.Stat.dir?(parent) and SFTP.Stat.dir?(state) do
      suffix = Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
      temporary = directory <> "/.dns-" <> suffix

      with {:ok, file} <- SFTP.open_file(session, temporary, [:create, :exclusive, :write_only]) do
        written = write_dns_temp(file, data)
        closed = SFTP.File.close(file)
        publish_dns_file(session, temporary, directory <> "/dns.json", written, closed)
      end
    else
      _ -> {:error, :dns_directory_unavailable}
    end
  end

  defp write_dns_temp(file, data) do
    with :ok <- SFTP.File.chmod(file, 0o600),
         do: SFTP.File.write(file, data)
  end

  defp publish_dns_file(session, temporary, destination, :ok, :ok) do
    case SFTP.posix_rename(session, temporary, destination) do
      :ok ->
        :ok

      {:error, %Error{kind: :sftp_status}} ->
        SFTP.remove(session, temporary)
        {:error, :dns_rename_refused}

      _ ->
        {:error, :uncertain}
    end
  end

  defp publish_dns_file(session, temporary, _, _, _) do
    SFTP.remove(session, temporary)
    {:error, :dns_temp_write_failed}
  end

  @impl true
  def sftp_open(client, instance, deadline, open_by) do
    with {:ok, client} <- session(client, deadline, open_by), do: SFTP.instance(client, instance)
  end

  @impl true
  def sftp_list(session, dir) do
    case SFTP.read_dir(session, dir) do
      {:ok, entries} -> {:ok, Enum.map(entries, &%{name: &1.name, size: &1.size})}
      {:error, %Error{response: %{class: :not_exist}}} -> {:ok, []}
      {:error, _} = error -> error
    end
  end

  @impl true
  def sftp_read(session, path, offset, count) do
    with {:ok, file} <- SFTP.open(session, path) do
      try do
        case SFTP.File.read_at(file, offset, count) do
          {:ok, data} -> {:ok, data}
          {:eof, data} -> {:ok, data}
          {:error, _} = error -> error
        end
      after
        SFTP.File.close(file)
      end
    end
  end

  @impl true
  def sftp_close(session) do
    SFTP.close(session)
    :ok
  end

  # A project without local custom volumes would resolve these calls to default.
  defp volume_client(%Incus{connection: %{project: project}} = client, pool, deadline)
       when is_binary(project) and project not in ["", "default"] and
              is_binary(pool) and byte_size(pool) > 0 do
    with {:ok, client} <- scope(client, deadline),
         {:ok, %Response{metadata: %Model{data: data}}} <-
           Incus.call(client, "GetProject", %{"name" => project}),
         %{"name" => ^project, "config" => %{"features.storage.volumes" => "true"}} <- data do
      scope(client, deadline)
    else
      {:error, _} = error -> error
      _ -> {:error, :isolated_volume_project_required}
    end
  end

  defp volume_client(_, _, _), do: {:error, :isolated_volume_project_required}

  defp observe_volumes(models, project),
    do: Enum.reduce_while(models, {:ok, []}, &observe_volume(&1, &2, project))

  defp observe_volume(%Model{data: data}, {:ok, volumes}, project) do
    case Volume.observe(data, project) do
      {:ok, %Volume{incus_name: key, name: name} = volume} ->
        if Volume.key(name) == key,
          do: {:cont, {:ok, [volume | volumes]}},
          else: {:halt, {:error, :invalid_volume_identity}}

      :foreign ->
        {:cont, {:ok, volumes}}

      {:error, _} = error ->
        {:halt, error}
    end
  end

  defp read_volume(client, pool, name) do
    with {:ok, volume, _, _} <- volume_snapshot(client, pool, name), do: {:ok, volume}
  end

  defp volume_snapshot(client, pool, name) do
    with true <- Volume.incus_name?(name),
         {:ok, %Response{metadata: %Model{data: %{"name" => ^name} = data}, etag: etag}} <-
           Incus.call(client, "GetStoragePoolVolume", volume_args(pool, name)),
         {:ok, volume} <- Volume.observe(data, client.connection.project) do
      {:ok, volume, data, etag}
    else
      {:error, %Error{kind: :native, http_status: 404}} -> {:error, :not_found}
      :foreign -> {:error, :unowned_volume}
      {:error, _} = error -> error
      _ -> {:error, :invalid_volume_identity}
    end
  end

  defp volume_args(pool, name), do: %{"pool" => pool, "volType" => "custom", "name" => name}

  defp volume_mutation({:ok, %Response{type: "sync"}}, _), do: :ok

  defp volume_mutation(
         {:error,
          %Error{kind: :native, http_status: 400, message: "The storage volume is still in use"}},
         _
       ),
       do: {:error, :in_use}

  defp volume_mutation(result, client), do: result |> await(client) |> ok()

  defp scope(client, deadline) do
    case remaining(deadline) do
      0 ->
        {:error, :deadline}

      timeout ->
        context = RequestContext.new!(timeout: min(timeout, 3_600_000))
        {:ok, Incus.with_context(client, context)}
    end
  end

  # The client that opens an exec, SFTP or event session. Such a session ends
  # after its connection's `stream_timeout`, 60 seconds by default, and with
  # its request context, which is capped at an hour, so it gets a private copy
  # of the client with the time left until `deadline` and no context. It still
  # ends with the process that opened it.
  #
  # Without a context, only the connection's `timeout` bounds opening the
  # session, so the copy has no more of it than is left until `open_by`. That
  # covers all of an event or SFTP session's opening, and each request of an
  # exec's: the exec itself, then every channel. Later requests on the session
  # keep that timeout.
  defp session(client, deadline, open_by) do
    lifetime = remaining(deadline)
    setup = min(lifetime, remaining(open_by))

    if setup > 0 do
      connection = %{
        client.connection
        | timeout: min(client.connection.timeout, setup),
          stream_timeout: lifetime,
          request_context: nil
      }

      {:ok, %{client | connection: connection}}
    else
      {:error, :deadline}
    end
  end

  # A mutation whose outcome is unknown is never replayed: it is reported as
  # uncertain for the caller to reconcile by reading Incus.
  defp await({:ok, %Response{} = response}, client) do
    with {:ok, operation} <- Operation.from_response(client, response),
         timeout when timeout > 0 <- remaining(client.connection.request_context.deadline),
         {:ok, operation} <- Operation.wait(operation, timeout: timeout) do
      {:ok, operation}
    else
      {:error, %Error{kind: :operation_failed} = error} -> {:error, error}
      _ -> {:error, :uncertain}
    end
  end

  defp await({:error, %Error{kind: :native, http_status: 409}}, _), do: {:error, :conflict}
  defp await({:error, %Error{kind: :native, http_status: 404}}, _), do: {:error, :not_found}

  defp await({:error, %Error{kind: :native, http_status: status}}, _) when status < 500,
    do: {:error, :rejected}

  defp await({:error, _}, _), do: {:error, :uncertain}

  defp ok({:ok, _}), do: :ok
  defp ok(error), do: error

  defp remaining(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)
end
