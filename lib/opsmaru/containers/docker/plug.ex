if Code.ensure_loaded?(Plug.Conn) do
  defmodule Opsmaru.Containers.Docker.Plug do
    @moduledoc """
    Ordinary Docker Engine HTTP on a host-owned Plug adapter.

    Pass the host policy module as `:host`. Use the raw handoff for Docker
    attach, upgraded requests and attached exec.

    Four optional limits, in milliseconds, bound a request. The response
    limits run whether or not data is flowing, and the request's route and
    query choose which one applies:

      * `:admission_timeout` - default `1_000`: the host policy and admission.
      * `:stream_timeout` - default `300_000`, at most 1 hour: every request
        the next two do not cover, including creates.
      * `:follow_timeout` - at most 24 hours: responses that are open-ended by
        design, which are followed container logs, events, streaming stats
        and container wait.
      * `:transfer_timeout` - at most 24 hours: image pull, push, load and
        save, a classic build, and container export and archive.

    The last two default to `:stream_timeout`. The Incus connection and the
    listener have limits of their own, which a host raises with these (see
    "Limits on long responses" in `docs/embedding.md`).

    Set `conn.private[:opsmaru_containers_client]` to a separate host process
    that exits on client disconnect to cancel pending engine I/O.

    The optional `:relay_registry` names a host-started `Registry` with
    duplicate keys, the same one given to `Docker.CowboyHandler`. Each
    request then registers under `conn.private[:opsmaru_containers_peer]`
    before the host policy runs, so `Opsmaru.Containers.Docker.Relays.cancel/3`
    can end it: on Plug.Cowboy over HTTP/1.1 the connection closes, a
    response already started ends without its terminating chunk, and a
    request that has not answered yet gets a Docker-shaped 403 first. On
    other adapters the request process gets the exit signal
    `{:shutdown, :cancelled}`. A request that cannot register, because the
    registry is not running or `:opsmaru_containers_peer` is not set, is
    refused with a Docker-shaped 503 before admission.
    """

    @behaviour Plug
    alias Opsmaru.Containers.Docker.{
      Admission,
      BindPolicy,
      EngineRequest,
      EngineSelection,
      EventsStream,
      Exchange,
      HTTP,
      Lifetime,
      Query,
      Relays,
      Route,
      Routing,
      Version
    }

    alias Opsmaru.Containers.Native.{
      Attach,
      Events,
      Exec,
      Lifecycle,
      Listing,
      Logs,
      NetworkCreate,
      NetworkMembership,
      NetworkRemove,
      Networks,
      Volumes,
      Wait
    }

    alias Opsmaru.Containers.{Context, Transport}
    alias Opsmaru.Containers.Transport.Stream

    @chunk_bytes 65_536
    @event_poll 50
    @event_setup_timeout 5_000
    @max_checked_body 1_048_576
    @max_stream 3_600_000
    @max_lifetime 86_400_000
    @guarded_paths ["/containers/create", "/exec/{name:.*}/start"]
    @exchange_key {__MODULE__, :exchange}
    @guard_key {__MODULE__, :guard}

    @impl Plug
    def init(options) do
      stream = timeout(options, :stream_timeout, 300_000, @max_stream)

      %{
        host: Keyword.fetch!(options, :host),
        admission: timeout(options, :admission_timeout, 1_000, @max_stream),
        stream: stream,
        follow: timeout(options, :follow_timeout, stream, @max_lifetime),
        transfer: timeout(options, :transfer_timeout, stream, @max_lifetime),
        registry: registry(options)
      }
    end

    @doc """
    The limit, in milliseconds, that `call/2` puts on the response to `conn`
    with the options `init/1` returned. A host uses it to keep its listener's
    idle limit above the request's own. A request the Plug would refuse gets
    `:stream_timeout`.
    """
    @spec response_timeout(Plug.Conn.t(), map()) :: pos_integer()
    def response_timeout(%Plug.Conn{} = conn, options) do
      case Admission.route(conn.method, conn.request_path) do
        {:ok, route, _version, _decoded_path} -> limit(options, route, conn.query_string)
        {:error, _, _} -> options.stream
      end
    end

    defp limit(options, route, query), do: Map.fetch!(options, Lifetime.class(route, query))

    defp registry(options) do
      case Keyword.get(options, :relay_registry) do
        registry when is_atom(registry) -> registry
        _ -> raise ArgumentError, "invalid Docker relay_registry"
      end
    end

    @impl Plug
    def call(conn, options) do
      exchange =
        Exchange.start(%{
          adapter: :plug,
          host: options.host,
          method: conn.method,
          peer_address: conn.remote_ip
        })

      Process.put(@exchange_key, exchange)

      try do
        case guard(conn, options, exchange) do
          :ok ->
            serve(conn, options)

          {:error, reason} ->
            error(conn, 503, Relays.refusal_message(reason), :not_ready)
        end
      catch
        kind, reason ->
          # A crash that no path classified ends the exchange without
          # finishing it. Response writes record `:caller_closed` themselves,
          # and an earlier recorded reason still wins.
          interrupt_current_exchange(:killed)
          :erlang.raise(kind, reason, __STACKTRACE__)
      after
        release_guard()
        exchange = Process.get(@exchange_key)
        Process.delete(@exchange_key)
        Exchange.finish(exchange)
      end
    end

    # Registered before admission, so a host that updates its policy and
    # then cancels a peer misses no request (design decision 4 of
    # add-teals-frontend-and-relay-cancel).
    defp guard(_conn, %{registry: nil}, _exchange), do: :ok

    defp guard(conn, options, exchange) do
      key = conn.private[:opsmaru_containers_peer]

      case Relays.guard(options.registry, key, exchange, close_mode(conn)) do
        {:ok, guard} ->
          Process.put(@guard_key, {:waiting, guard})
          :ok

        {:error, _} = error ->
          error
      end
    end

    # Plug.Cowboy over HTTP/1.1 closes through Cowboy's switch_protocol;
    # anything else gets the exit signal.
    defp close_mode(%Plug.Conn{
           adapter: {Plug.Cowboy.Conn, %{pid: pid, streamid: stream_id, version: :"HTTP/1.1"}}
         })
         when is_pid(pid),
         do: {:cowboy, pid, stream_id}

    defp close_mode(_conn), do: :kill

    defp responding do
      case Process.get(@guard_key) do
        {:waiting, guard} ->
          Relays.responding(guard)
          Process.put(@guard_key, {:responding, guard})

        _ ->
          :ok
      end
    end

    # Every response head is committed here, after the guard knows the
    # request is responding, so a cancel either answers 403 itself or leaves
    # the committed status in place.
    defp commit(status, reason \\ nil) do
      responding()
      Exchange.commit(current_exchange(), status, reason)
    end

    # Write a response head, then tell the guard it is with the adapter. A
    # cancel that arrived in between closes the connection from here, after
    # the head (see `Relays.sent/1`).
    defp write_head(fun) do
      result = write_response(fun)

      case Process.get(@guard_key) do
        {:responding, guard} ->
          Process.put(@guard_key, {:sent, guard})
          Relays.sent(guard)

        _ ->
          :ok
      end

      result
    end

    defp release_guard do
      case Process.delete(@guard_key) do
        {_, guard} -> Relays.release(guard)
        nil -> :ok
      end
    end

    defp interrupt_current_exchange(reason) do
      exchange = current_exchange()

      if exchange,
        do: Process.put(@exchange_key, Exchange.interrupt(exchange, reason))
    end

    # A response write that raises or exits means the client went away.
    defp write_response(fun) do
      fun.()
    catch
      kind, reason ->
        interrupt_current_exchange(:caller_closed)
        :erlang.raise(kind, reason, __STACKTRACE__)
    end

    defp serve(conn, options) do
      deadline = now() + options.admission

      request = %{
        method: conn.method,
        path: conn.request_path,
        query: conn.query_string,
        peer: conn.remote_ip,
        host_peer: conn.private[:opsmaru_containers_peer]
      }

      with {:ok, admission} <- Admission.admit(options.host, request, deadline),
           _ <- Exchange.admit_route(current_exchange(), admission.route, conn.request_path),
           :ok <- regular_request(conn, admission.route) do
        case Routing.route(admission, conn.query_string, deadline) do
          :nested ->
            nested(conn, options, request, admission, deadline)

          {:error, status, message} ->
            refuse(conn, status, message)

          native ->
            serve_native(native, conn, admission, response_deadline(conn, options, admission))
        end
      else
        {:error, status, message} -> refuse(conn, status, message)
      end
    end

    defp response_deadline(conn, options, admission),
      do: now() + limit(options, admission.route, conn.query_string)

    defp serve_native({:list, containers}, conn, admission, deadline),
      do: native_list(conn, admission, containers, deadline)

    defp serve_native({:prune, containers}, conn, admission, deadline),
      do: native_prune(conn, admission, containers, deadline)

    defp serve_native({:network_list, networks}, conn, admission, deadline),
      do: network_list(conn, admission, networks, deadline)

    defp serve_native({:network_prune, networks}, conn, admission, deadline),
      do: network_prune(conn, admission, networks, deadline)

    defp serve_native({:network_remove, network}, conn, admission, deadline),
      do: reply(conn, admission, NetworkRemove.remove(admission.context, network, deadline))

    defp serve_native({:network_membership, action, network}, conn, admission, deadline) do
      case read_checked_body(conn) do
        {:ok, body, conn} ->
          result =
            NetworkMembership.route(
              admission.context,
              action,
              network,
              body,
              admission.maximum,
              deadline
            )

          case result do
            :nested ->
              relay(conn, admission, body, {:length, byte_size(body)}, deadline)

            result ->
              Exchange.request_bytes(current_exchange(), byte_size(body))
              reply(conn, admission, result)
          end

        {:error, status, message} ->
          refuse(conn, status, message)
      end
    end

    defp serve_native({:network, network}, conn, admission, _deadline),
      do: json(conn, admission, 200, Networks.response(network))

    defp serve_native({:volume_list, volumes}, conn, admission, deadline),
      do: volume_list(conn, admission, volumes, deadline)

    defp serve_native({:volume_prune, volumes}, conn, admission, deadline),
      do: volume_prune(conn, admission, volumes, deadline)

    defp serve_native({:volume, :inspect, volume}, conn, admission, _deadline),
      do: reply(conn, admission, Volumes.inspect_volume(admission.context, volume))

    defp serve_native({:volume, :remove, volume}, conn, admission, deadline) do
      force? = Volumes.force?(conn.query_string)
      reply(conn, admission, Volumes.remove(admission.context, volume, deadline, force?))
    end

    defp serve_native({:native, container}, conn, admission, deadline),
      do: native(conn, admission, container, deadline)

    defp serve_native({:native_exec, container, exec_id}, conn, admission, deadline),
      do: native_exec(conn, admission, container, exec_id, deadline)

    defp refuse(conn, status, message),
      do: error(conn, status, message, Exchange.refusal_reason(status, message))

    defp nested(conn, options, request, admission, deadline) do
      case prepare_body(conn, options.host, request, admission, deadline) do
        {:ok, conn, body, framing} ->
          relay(conn, admission, body, framing, response_deadline(conn, options, admission))

        {:network_create, conn, bytes, :native} ->
          reply(
            conn,
            admission,
            NetworkCreate.create(
              admission.context,
              bytes,
              admission.maximum,
              now() + options.stream
            )
          )

        {:network_create, conn, bytes, :nested} ->
          nested_network_create(conn, admission, bytes, now() + options.stream)

        {:volume_create, conn, fields} ->
          deadline = now() + options.stream

          reply(
            conn,
            admission,
            Volumes.create(admission.context, fields, admission.maximum, deadline)
          )

        {:nested_volume_create, conn, bytes, name} ->
          nested_volume_create(conn, admission, bytes, name, now() + options.stream)

        {:nested_container_create, conn, bytes, names} ->
          nested_container_create(conn, admission, bytes, names, now() + options.stream)

        {:native_create, conn, body} ->
          query = URI.decode_query(conn.query_string)
          deadline = now() + options.stream

          reply(
            conn,
            admission,
            Lifecycle.create(
              admission.context,
              options.host,
              query,
              body,
              admission.maximum,
              deadline,
              admission.version
            )
          )

        {:error, status, message} ->
          refuse(conn, status, message)
      end
    end

    defp nested_network_create(conn, admission, bytes, deadline) do
      relay_request = fn ->
        relay(conn, admission, bytes, {:length, byte_size(bytes)}, deadline)
      end

      case NetworkCreate.check_nested(admission.context, bytes, relay_request, deadline) do
        {:error, _, _} = error -> reply(conn, admission, error)
        conn -> conn
      end
    end

    defp nested_volume_create(conn, admission, bytes, name, deadline) do
      relay_request = fn ->
        relay(conn, admission, bytes, {:length, byte_size(bytes)}, deadline)
      end

      case Volumes.check_nested(admission.context, name, relay_request, deadline) do
        {:error, _, _} = error -> reply(conn, admission, error)
        conn -> conn
      end
    end

    defp nested_container_create(conn, admission, bytes, names, deadline) do
      relay_request = fn ->
        relay(conn, admission, bytes, {:length, byte_size(bytes)}, deadline)
      end

      case Volumes.check_nested_container(admission.context, names, relay_request, deadline) do
        {:error, _, _} = error -> reply(conn, admission, error)
        conn -> conn
      end
    end

    defp volume_list(conn, admission, volumes, deadline) do
      target = append_query(admission.path, conn.query_string)

      with {:ok, entries} <- Volumes.entries(admission.context, volumes, conn.query_string),
           {:ok, 200, nested} <- engine(admission, "GET", target, deadline),
           {:ok, result} <- Volumes.merge(nested, entries) do
        json(conn, admission, 200, result)
      else
        {:ok, status, body} -> json(conn, admission, status, body)
        {:error, status, message} -> reply(conn, admission, {:error, status, message})
        {:error, :engine} -> error(conn, 502, "Docker engine connection failed", :upstream_failed)
      end
    end

    defp volume_prune(conn, admission, volumes, deadline) do
      target = append_query(admission.path, conn.query_string)

      with {:ok, candidates} <-
             Volumes.prune_candidates(volumes, conn.query_string, admission.version),
           {:ok, 200, nested} <- engine(admission, "POST", target, deadline),
           {:ok, result} <- Volumes.prune(admission.context, candidates, nested, deadline) do
        json(conn, admission, 200, result)
      else
        {:ok, status, body} -> json(conn, admission, status, body)
        {:error, status, message} -> reply(conn, admission, {:error, status, message})
        {:error, :engine} -> error(conn, 502, "Docker engine connection failed", :upstream_failed)
      end
    end

    # The nested engine answers first, so its own validation and errors reach
    # the client unchanged. Native entries are merged into its answer.
    defp native_list(conn, admission, containers, deadline) do
      target = append_query(admission.path, conn.query_string)

      with {:ok, query} <- Listing.list_query(conn.query_string),
           {:ok, 200, nested} when is_list(nested) <- engine(admission, "GET", target, deadline),
           {:ok, native} <-
             Listing.entries(
               admission.context,
               containers,
               query,
               admission.maximum,
               admission.version,
               deadline
             ) do
        json(conn, admission, 200, Listing.merge(nested, native, query))
      else
        {:ok, status, body} -> json(conn, admission, status, body)
        {:error, status, message} -> refuse(conn, status, message)
        {:error, :engine} -> error(conn, 502, "Docker engine connection failed", :upstream_failed)
      end
    end

    defp network_list(conn, admission, networks, deadline) do
      target = append_query(admission.path, conn.query_string)

      with {:ok, entries} <- Networks.entries(networks, conn.query_string),
           {:ok, 200, nested} when is_list(nested) <- engine(admission, "GET", target, deadline) do
        json(conn, admission, 200, nested ++ entries)
      else
        {:ok, 200, _} -> error(conn, 502, "Invalid Docker network listing", :upstream_failed)
        {:ok, status, body} -> json(conn, admission, status, body)
        {:error, status, message} -> reply(conn, admission, {:error, status, message})
        {:error, :engine} -> error(conn, 502, "Docker engine connection failed", :upstream_failed)
      end
    end

    defp network_prune(conn, admission, networks, deadline) do
      target = append_query(admission.path, conn.query_string)

      with {:ok, candidates} <- NetworkRemove.prune_candidates(networks, conn.query_string),
           {:ok, 200, %{} = nested} <- engine(admission, "POST", target, deadline),
           names when is_list(names) <- nested["NetworksDeleted"] || [] do
        deleted = NetworkRemove.prune(admission.context, candidates, deadline)
        json(conn, admission, 200, Map.put(nested, "NetworksDeleted", names ++ deleted))
      else
        {:ok, 200, _} ->
          error(conn, 502, "Invalid Docker network prune response", :upstream_failed)

        {:ok, status, body} ->
          json(conn, admission, status, body)

        {:error, status, message} ->
          reply(conn, admission, {:error, status, message})

        _ ->
          error(conn, 502, "Docker engine connection failed", :upstream_failed)
      end
    end

    defp native_prune(conn, admission, containers, deadline) do
      target = append_query(admission.path, conn.query_string)

      with {:ok, filters} <- Listing.prune_query(conn.query_string),
           {:ok, 200, %{} = nested} <- engine(admission, "POST", target, deadline),
           {:ok, deleted} <- Listing.prune(admission.context, containers, filters, deadline) do
        body = %{
          "ContainersDeleted" => (nested["ContainersDeleted"] || []) ++ deleted,
          "SpaceReclaimed" => nested["SpaceReclaimed"] || 0
        }

        json(conn, admission, 200, body)
      else
        {:ok, status, body} -> json(conn, admission, status, body)
        {:error, status, message} -> refuse(conn, status, message)
        {:error, :engine} -> error(conn, 502, "Docker engine connection failed", :upstream_failed)
      end
    end

    @native_routes %{
      "/containers/{name:.*}/start" => :start,
      "/containers/{name:.*}/resize" => :resize,
      "/containers/{name:.*}/stop" => :stop,
      "/containers/{name:.*}/kill" => :kill,
      "/containers/{name:.*}/restart" => :restart,
      "/containers/{name:.*}/pause" => :pause,
      "/containers/{name:.*}/unpause" => :unpause,
      "/containers/{name:.*}/rename" => :rename,
      "/containers/{name:.*}" => :remove,
      "/containers/{name:.*}/json" => :inspect,
      "/containers/{name:.*}/wait" => :wait,
      "/containers/{name:.*}/exec" => :exec_create,
      "/containers/{name:.*}/logs" => :logs
    }

    # A request for a container the native engine owns. Nothing reaches the
    # nested engine except name checks and image handoff reads.
    defp native(conn, admission, container, deadline) do
      query = Query.decode(conn.query_string)
      context = admission.context

      case Map.get(@native_routes, admission.route["path"]) do
        nil ->
          {:error, status, message} = Routing.unavailable(admission.route)
          refuse(conn, status, message)

        :wait ->
          native_wait(conn, admission, container, query, deadline)

        :logs ->
          native_logs(conn, admission, container, query, deadline)

        :exec_create ->
          case read_checked_body(conn) do
            {:ok, body, conn} ->
              Exchange.request_bytes(current_exchange(), byte_size(body))
              reference = Route.reference(admission.route, admission.decoded_path)
              reply(conn, admission, Exec.create(context, container, reference, body, deadline))

            {:error, status, message} ->
              refuse(conn, status, message)
          end

        operation ->
          result =
            with {:ok, container} <- observe_lifecycle(operation, context, container, deadline) do
              lifecycle(operation, context, container, query, admission, deadline)
            end

          reply(conn, admission, result)
      end
    end

    # Inspect gets live state itself. Rename and resize need only metadata.
    defp observe_lifecycle(operation, _, container, _)
         when operation in [:inspect, :rename, :resize],
         do: {:ok, container}

    defp observe_lifecycle(_, context, container, deadline),
      do: Lifecycle.observe_status(context.target.native, container, deadline)

    # A request for an exec record on a native container.
    defp native_exec(conn, admission, container, exec_id, deadline) do
      context = admission.context

      case admission.route["path"] do
        "/exec/{id:.*}/json" ->
          reply(conn, admission, Exec.inspect(context, container, exec_id, deadline))

        "/exec/{name:.*}/resize" ->
          query = URI.decode_query(conn.query_string)
          reply(conn, admission, Exec.resize(exec_id, container.execs[exec_id], query))

        "/exec/{name:.*}/start" ->
          with {:ok, body, conn} <- read_checked_body(conn),
               _ <- Exchange.request_bytes(current_exchange(), byte_size(body)),
               {:ok, %{detach: true}} <- Exec.start_options(body) do
            reply(conn, admission, Exec.start_detached(context, container, exec_id, deadline))
          else
            {:ok, _} ->
              refuse(conn, 501, "Docker attached exec requires the host's raw adapter")

            {:error, status, message} ->
              refuse(conn, status, message)
          end

        _ ->
          {:error, status, message} = Routing.unavailable(admission.route)
          refuse(conn, status, message)
      end
    end

    # Logs use raw TTY output or Docker's multiplexed frames. The status line is
    # sent with the first record, or once the records already written are
    # read, so a malformed log before any output is still an error status.
    defp native_logs(conn, admission, container, query, deadline) do
      case Logs.options(container, query) do
        {:ok, options} -> stream_logs(conn, admission, container, options, deadline)
        {:error, status, message} -> refuse(conn, status, message)
      end
    end

    defp stream_logs(conn, admission, container, options, deadline) do
      key = {__MODULE__, :logs_conn}
      Process.put(key, {:pending, conn})
      native = admission.context.target.native

      headers = [
        {"content-type", logs_content_type(options.tty?, admission.version)},
        {"api-version", admission.maximum}
      ]

      try do
        with_client_monitor(conn, fn monitor ->
          emit = &logs_emit(&1, key, headers, monitor)

          native
          |> Logs.stream(container, options, emit, deadline)
          |> logs_result(key, headers, monitor)
        end)
      after
        Process.delete(key)
      end
    end

    defp logs_content_type(true, _), do: "application/vnd.docker.raw-stream"

    defp logs_content_type(false, version) do
      if Version.parse(version) >= {:ok, {1, 42}},
        do: "application/vnd.docker.multiplexed-stream",
        else: "application/vnd.docker.raw-stream"
    end

    defp logs_result(:ok, key, headers, monitor) do
      logs_emit(:begin, key, headers, monitor)
      {_, conn} = Process.get(key)
      conn
    end

    # An error after the status line went out ends the stream.
    defp logs_result({:error, status, message}, key, _, _) do
      case Process.get(key) do
        {:pending, conn} -> refuse(conn, status, message)
        {_, conn} -> conn
      end
    end

    defp logs_emit(:poll, _, _, monitor), do: if(client_gone?(monitor), do: :halt, else: :ok)

    defp logs_emit(:begin, key, headers, _) do
      case Process.get(key) do
        {:pending, conn} ->
          Exchange.sent(current_exchange(), :sent)
          commit(200)

          conn = Plug.Conn.merge_resp_headers(conn, headers)

          Process.put(key, {:open, write_head(fn -> Plug.Conn.send_chunked(conn, 200) end)})
          :ok

        {:open, _} ->
          :ok

        {:closed, _} ->
          :halt
      end
    end

    defp logs_emit({:data, data}, key, headers, monitor) do
      with :ok <- logs_emit(:begin, key, headers, monitor) do
        {:open, conn} = Process.get(key)
        bytes = IO.iodata_to_binary(data)

        case chunk(conn, bytes) do
          {:ok, conn} ->
            Exchange.response_bytes(current_exchange(), byte_size(bytes))
            Process.put(key, {:open, conn})
            :ok

          {:error, _} ->
            Exchange.interrupt(current_exchange(), :caller_closed)
            Process.put(key, {:closed, conn})
            :halt
        end
      end
    end

    defp lifecycle(:start, context, container, _, admission, deadline),
      do: Lifecycle.start(context, container, deadline, admission.host)

    defp lifecycle(:resize, context, container, query, _, deadline),
      do: Attach.resize(context.target.native, container, query, deadline)

    defp lifecycle(:stop, context, container, query, admission, deadline),
      do: Lifecycle.stop(context, container, query, deadline, admission.host)

    defp lifecycle(:kill, context, container, query, admission, deadline),
      do: Lifecycle.kill(context, container, query, deadline, admission.host)

    defp lifecycle(:restart, context, container, query, admission, deadline),
      do: Lifecycle.restart(context, container, query, deadline, admission.host)

    defp lifecycle(:pause, context, container, _, _, deadline),
      do: Lifecycle.pause(context, container, deadline)

    defp lifecycle(:unpause, context, container, _, _, deadline),
      do: Lifecycle.unpause(context, container, deadline)

    defp lifecycle(:rename, context, container, query, admission, deadline),
      do: Lifecycle.rename(context, container, query, admission.maximum, deadline)

    defp lifecycle(:remove, context, container, query, admission, deadline),
      do: Lifecycle.remove(context, container, query, deadline, admission.host)

    defp lifecycle(:inspect, context, container, _, _, deadline),
      do: Lifecycle.inspect(context, container, deadline)

    defp reply(conn, admission, {:ok, status, body}), do: json(conn, admission, status, body)

    defp reply(conn, admission, {:ok, status}) do
      Exchange.sent(current_exchange(), :sent)
      commit(status)
      conn = Plug.Conn.put_resp_header(conn, "api-version", admission.maximum)
      write_head(fn -> Plug.Conn.send_resp(conn, status, "") end)
    end

    # dockerd names its API version on every reply, errors included.
    defp reply(conn, admission, {:error, status, message}) do
      conn
      |> Plug.Conn.put_resp_header("api-version", admission.maximum)
      |> refuse(status, message)
    end

    # dockerd sends the status line before it waits, so a client sees the
    # wait begin. The result follows as the only body chunk. A client that
    # disconnects ends the wait with no answer and no removal.
    defp native_wait(conn, admission, container, query, deadline) do
      with {:ok, condition} <- Wait.condition(query["condition"]),
           {:ok, waiter} <- Wait.begin(admission.context, container, condition, deadline) do
        try do
          Exchange.sent(current_exchange(), :sent)
          commit(200)

          conn =
            conn
            |> Plug.Conn.put_resp_content_type("application/json", nil)
            |> Plug.Conn.put_resp_header("api-version", admission.maximum)

          conn = write_head(fn -> Plug.Conn.send_chunked(conn, 200) end)

          with_client_monitor(conn, fn monitor ->
            case Wait.run(waiter, deadline, fn -> client_gone?(monitor) end) do
              {:ok, body} ->
                wait_chunk(conn, body)

              :cancelled ->
                Exchange.interrupt(current_exchange(), :caller_closed)
                conn

              {:error, _, message} ->
                wait_chunk(conn, %{"StatusCode" => -1, "Error" => %{"Message" => message}})
            end
          end)
        after
          Wait.close(waiter)
        end
      else
        {:error, status, message} -> refuse(conn, status, message)
      end
    end

    defp wait_chunk(conn, body) do
      encoded = Jason.encode!(body) <> "\n"

      case chunk(conn, encoded) do
        {:ok, conn} ->
          Exchange.response_bytes(current_exchange(), byte_size(encoded))
          conn

        {:error, _} ->
          Exchange.interrupt(current_exchange(), :caller_closed)
          conn
      end
    end

    defp client_gone?(nil), do: false

    defp client_gone?(monitor) do
      receive do
        {:DOWN, ^monitor, :process, _, _} -> true
      after
        0 -> false
      end
    end

    defp engine(admission, method, target, deadline) do
      Exchange.sent(current_exchange(), Exchange.dialed_outcome(method))
      body = if method == "POST", do: "", else: nil

      case EngineRequest.json(admission.context, method, target, body, deadline) do
        {:ok, _, _} = result -> result
        {:error, _} -> {:error, :engine}
      end
    end

    defp json(conn, admission, status, body) do
      Exchange.sent(current_exchange(), :sent)
      commit(status)
      encoded = Jason.encode!(body)
      Exchange.response_bytes(current_exchange(), byte_size(encoded))

      conn =
        conn
        |> Plug.Conn.put_resp_content_type("application/json", nil)
        |> Plug.Conn.put_resp_header("api-version", admission.maximum)

      write_head(fn -> Plug.Conn.send_resp(conn, status, encoded) end)
    end

    defp regular_request(conn, route) do
      if Plug.Conn.get_req_header(conn, "upgrade") != [] or
           route["takeover"] in ["websocket", "h2c_upgrade"] or
           route["path"] == "/containers/{name:.*}/attach" do
        {:error, 501, "Docker stream requires the host's raw adapter"}
      else
        :ok
      end
    end

    defp prepare_body(
           conn,
           host,
           request,
           %{route: %{"path" => "/networks/create"}} = admission,
           deadline
         ) do
      if EngineSelection.selects?(host) or Networks.configured?(admission.context) or
           Context.compose_placement?(admission.context) do
        with {:ok, bytes, conn} <- read_checked_body(conn),
             _ <- Exchange.request_bytes(current_exchange(), byte_size(bytes)),
             engine when engine in [:native, :nested] <-
               EngineSelection.select(host, request, admission, bytes, deadline) do
          {:network_create, conn, bytes, engine}
        end
      else
        unchecked_body(conn)
      end
    end

    defp prepare_body(
           conn,
           host,
           request,
           %{route: %{"path" => "/volumes/create"}} = admission,
           deadline
         ) do
      with {:ok, bytes, conn} <- read_checked_body(conn),
           _ <- Exchange.request_bytes(current_exchange(), byte_size(bytes)) do
        volume_body(conn, host, request, admission, bytes, deadline)
      end
    end

    defp prepare_body(conn, host, request, %{route: %{"path" => path}} = admission, deadline)
         when path in @guarded_paths do
      with {:ok, bytes, conn} <- read_checked_body(conn),
           _ <- Exchange.request_bytes(current_exchange(), byte_size(bytes)),
           :ok <- detached_exec(path, bytes) do
        checked_body(conn, host, request, admission, bytes, deadline)
      end
    end

    defp prepare_body(conn, _, _, _, _), do: unchecked_body(conn)

    defp unchecked_body(conn) do
      case request_framing(conn) do
        {:error, _, _} = failure -> failure
        framing -> {:ok, conn, :stream, framing}
      end
    end

    defp volume_body(conn, host, request, admission, bytes, deadline) do
      if Volumes.configured?(admission.context),
        do: selected_volume_body(conn, host, request, admission, bytes, deadline),
        else: checked_body(conn, host, request, admission, bytes, deadline)
    end

    defp selected_volume_body(conn, host, request, admission, bytes, deadline) do
      with {:ok, fields} <- BindPolicy.volume_fields(bytes) do
        case EngineSelection.select(host, request, admission, bytes, deadline) do
          :native -> {:volume_create, conn, fields}
          :nested -> {:nested_volume_create, conn, bytes, fields["name"]}
          {:error, _, _} = error -> error
        end
      end
    end

    defp checked_body(conn, host, request, admission, bytes, deadline) do
      case EngineSelection.select(host, request, admission, bytes, deadline) do
        :native ->
          {:native_create, conn, bytes}

        :nested ->
          with {:ok, bytes} <- BindPolicy.apply(host, admission, bytes, deadline),
               do: {:ok, conn, bytes, {:length, byte_size(bytes)}}

        {:nested, names} ->
          with {:ok, bytes} <- BindPolicy.apply(host, admission, bytes, deadline),
               do: {:nested_container_create, conn, bytes, names}

        {:error, _, _} = error ->
          error
      end
    end

    defp detached_exec("/exec/{name:.*}/start", bytes) do
      case Jason.decode(bytes, objects: :ordered_objects) do
        {:ok, %Jason.OrderedObject{values: fields}} -> require_detached(fields)
        _ -> {:error, 400, "Invalid Docker JSON request"}
      end
    end

    defp detached_exec(_, _), do: :ok

    defp require_detached(fields) do
      detach_fields = for {key, value} <- fields, String.downcase(key) == "detach", do: value

      if detach_fields == [true],
        do: :ok,
        else: {:error, 501, "Docker attached exec requires the host's raw adapter"}
    end

    defp read_checked_body(conn) do
      case Plug.Conn.read_body(conn, length: @max_checked_body, read_length: @chunk_bytes) do
        {:ok, body, conn} when byte_size(body) <= @max_checked_body -> {:ok, body, conn}
        {:more, _, _} -> {:error, 413, "Docker JSON request is too large"}
        _ -> {:error, 400, "Invalid Docker request body"}
      end
    end

    defp request_framing(conn) do
      lengths = Plug.Conn.get_req_header(conn, "content-length")
      transfer = Plug.Conn.get_req_header(conn, "transfer-encoding")

      case {lengths, transfer} do
        {[], []} when conn.method not in ["POST", "PUT", "PATCH"] -> :none
        {[], []} -> :chunked
        {[], ["chunked"]} -> :chunked
        {[length], []} -> length_header(length)
        _ -> {:error, 400, "Invalid Docker request framing"}
      end
    end

    defp length_header(value) do
      with true <- Regex.match?(~r/\A[0-9]{1,19}\z/, value),
           {length, ""} <- Integer.parse(value) do
        {:length, length}
      else
        _ -> {:error, 400, "Invalid Docker request framing"}
      end
    end

    defp relay(conn, admission, body, framing, deadline) do
      context = admission.context

      case Transport.dial(context.dialer, context.target, deadline) do
        {:ok, stream} ->
          Exchange.sent(current_exchange(), Exchange.dialed_outcome(conn.method))

          try do
            with_client_monitor(conn, fn monitor ->
              exchange(conn, admission, stream, body, framing, deadline, monitor)
            end)
          after
            Stream.close(stream)
          end

        {:error, _} ->
          error(conn, 503, "Docker engine is not ready", :engine_unavailable)
      end
    end

    defp with_client_monitor(conn, fun) do
      client = conn.private[:opsmaru_containers_client]
      monitor = if is_pid(client) and client != self(), do: Process.monitor(client)

      try do
        fun.(monitor)
      after
        if monitor, do: Process.demonitor(monitor, [:flush])
      end
    end

    defp exchange(conn, admission, stream, body, framing, deadline, monitor) do
      target = append_query(admission.path, conn.query_string)
      sent = event_clock_start(admission)

      case HTTP.send_head(stream, conn.method, target, conn.req_headers, framing, deadline) do
        :ok ->
          conn
          |> request_body(stream, body, framing, deadline, monitor)
          |> respond_to_exchange(admission, monitor, sent)

        {:error, _} ->
          error(conn, 502, "Docker engine connection failed", :upstream_failed)
      end
    end

    defp event_clock_start(%{
           route: %{"path" => "/events", "native" => %{"class" => "translated"}},
           context: %{target: %{native: %{events?: true}}}
         }),
         do: System.monotonic_time(:nanosecond)

    defp event_clock_start(_), do: nil

    # Dockerd sees the original request and supplies the HTTP status before
    # native query restrictions are considered or a response is committed.
    defp respond_to_exchange({conn, {:ok, %{status: 200} = response}}, admission, monitor, sent)
         when is_integer(sent) do
      receipt = {sent, System.monotonic_time(:nanosecond)}
      Exchange.sent(current_exchange(), :sent)
      respond_events(conn, response, admission, monitor, receipt)
    end

    defp respond_to_exchange({conn, {:ok, response}}, admission, monitor, _),
      do: respond_nested(conn, response, admission, monitor)

    defp respond_to_exchange({conn, {:error, _}}, _, _, _),
      do: error(conn, 502, "Docker engine connection failed", :upstream_failed)

    defp request_body(conn, stream, _, :none, deadline, monitor) do
      {conn,
       read_engine(monitor, deadline, fn -> HTTP.receive_head(stream, conn.method, deadline) end)}
    end

    defp request_body(conn, stream, body, framing, deadline, monitor) do
      with_task(fn -> HTTP.receive_head(stream, conn.method, deadline) end, fn reader ->
        upload = %{
          stream: stream,
          framing: framing,
          deadline: deadline,
          reader: reader.ref,
          monitor: monitor
        }

        case send_body(conn, body, upload) do
          {:ok, conn} -> {conn, await_head(upload)}
          {:response, result, conn} -> {conn, result}
          {:write_error, conn} -> {conn, await_head(upload)}
        end
      end)
    end

    defp send_body(conn, body, upload) when is_binary(body) do
      send_piece(conn, upload, fn ->
        HTTP.send_chunk(upload.stream, body, upload.framing, upload.deadline)
      end)
    end

    defp send_body(conn, :stream, upload), do: send_stream(conn, upload, upload.framing)

    defp send_stream(conn, upload, remaining) do
      case wait_for_io(upload.reader, nil, upload.monitor, 0) do
        {:response, result} -> {:response, result, close_after_response(conn)}
        :pending -> read_upload(conn, upload, remaining)
      end
    end

    defp read_upload(conn, upload, remaining) do
      with timeout when timeout > 0 <- upload.deadline - now(),
           {status, bytes, conn} when status in [:ok, :more] <-
             Plug.Conn.read_body(conn,
               length: @chunk_bytes,
               read_length: @chunk_bytes,
               read_timeout: timeout
             ) do
        forward_upload(conn, upload, remaining, status, bytes)
      else
        _ -> invalid_upload(conn, upload)
      end
    end

    defp forward_upload(conn, upload, remaining, status, bytes) do
      case consume(remaining, bytes) do
        {:ok, remaining} ->
          Exchange.request_bytes(current_exchange(), byte_size(bytes))

          sender = fn ->
            HTTP.send_chunk(upload.stream, bytes, upload.framing, upload.deadline)
          end

          with {:ok, conn} <- send_piece(conn, upload, sender, status == :more),
               do: finish_stream(status, conn, upload, remaining)

        {:error, _} ->
          invalid_upload(conn, upload)
      end
    end

    defp finish_stream(:more, conn, upload, remaining), do: send_stream(conn, upload, remaining)

    defp finish_stream(:ok, conn, _upload, {:length, 0}), do: {:ok, conn}

    defp finish_stream(:ok, conn, upload, :chunked) do
      send_piece(conn, upload, fn ->
        HTTP.finish(upload.stream, upload.framing, upload.deadline)
      end)
    end

    defp finish_stream(_, conn, upload, _), do: invalid_upload(conn, upload)

    defp invalid_upload(conn, upload) do
      conn = close_after_response(conn)

      case wait_for_io(upload.reader, nil, upload.monitor, 0) do
        {:response, result} ->
          {:response, result, conn}

        :pending ->
          Exchange.interrupt(current_exchange(), :invalid_request)
          {:response, {:error, :invalid_request_length}, conn}
      end
    end

    defp send_piece(conn, upload, fun, unread? \\ false) do
      case wait_for_io(upload.reader, nil, upload.monitor, 0) do
        {:response, result} ->
          {:response, result, early_connection(conn, unread?)}

        :pending ->
          with_task(fun, &await_write(conn, upload, &1.ref, unread?))
      end
    end

    defp await_write(conn, upload, writer, unread?) do
      case wait_for_io(upload.reader, writer, upload.monitor, remaining(upload.deadline)) do
        {:response, result} -> {:response, result, early_connection(conn, unread?)}
        {:sent, :ok} -> {:ok, conn}
        _ -> {:write_error, early_connection(conn, unread?)}
      end
    end

    defp await_head(upload), do: await_read(upload.reader, upload.monitor, upload.deadline)

    defp read_engine(nil, _, fun), do: fun.()

    defp read_engine(monitor, deadline, fun) do
      with_task(fun, fn reader -> await_read(reader.ref, monitor, deadline) end)
    end

    defp await_read(reader, monitor, deadline) do
      case wait_for_io(reader, nil, monitor, remaining(deadline)) do
        {:response, result} -> result
        :pending -> {:error, :deadline}
      end
    end

    defp wait_for_io(reader, writer, monitor, timeout) do
      receive do
        {^reader, result} -> {:response, result}
        {^writer, result} when is_reference(writer) -> {:sent, result}
        {:DOWN, ^monitor, :process, _, _} -> caller_closed()
      after
        timeout -> :pending
      end
    end

    defp caller_closed do
      Exchange.interrupt(current_exchange(), :caller_closed)
      exit(:shutdown)
    end

    defp with_task(fun, handle) do
      task = Task.async(fun)

      try do
        handle.(task)
      after
        Task.shutdown(task, :brutal_kill)
      end
    end

    defp early_connection(conn, true), do: close_after_response(conn)
    defp early_connection(conn, false), do: conn

    defp close_after_response(%{adapter: {adapter, _}} = conn) do
      if function_exported?(adapter, :get_http_protocol, 1) and
           Plug.Conn.get_http_protocol(conn) in [:"HTTP/1", :"HTTP/1.0", :"HTTP/1.1"] do
        Plug.Conn.put_resp_header(conn, "connection", "close")
      else
        conn
      end
    end

    defp remaining(deadline), do: max(0, deadline - now())

    defp consume(:chunked, _bytes), do: {:ok, :chunked}

    defp consume({:length, remaining}, bytes) when byte_size(bytes) <= remaining,
      do: {:ok, {:length, remaining - byte_size(bytes)}}

    defp consume(_, _), do: {:error, :invalid_request_length}

    defp respond_nested(conn, response, admission, monitor) do
      Exchange.sent(current_exchange(), :sent)
      caps = admission.context.capabilities
      rewrite? = caps.maximum != admission.maximum or caps.minimum != admission.minimum
      version? = admission.route["path"] == "/version" and response.status == 200

      cond do
        response.mode in [:complete, {:length, 0}] ->
          commit(response.status)

          conn = response_headers(conn, response, admission, true)
          write_head(fn -> Plug.Conn.send_resp(conn, response.status, "") end)

        version? and rewrite? ->
          respond_version(conn, response, admission, monitor)

        true ->
          commit(response.status)

          conn = response_headers(conn, response, admission, false)

          fn -> Plug.Conn.send_chunked(conn, response.status) end
          |> write_head()
          |> stream_response(response, monitor)
      end
    end

    defp respond_events(conn, response, admission, monitor, receipt) do
      deadline = min(response.deadline, now() + @event_setup_timeout)

      with {:ok, query} <- EventsStream.query(conn.query_string),
           {:ok, collector} <- Events.ensure(admission.context, deadline),
           :ok <- allowed_event_filters(query, collector, deadline),
           {:ok, source} <- EventsStream.open(response, admission.version),
           {:ok, clock} <- EventsStream.appliance_time(query, response.headers, receipt),
           {:ok, cursor, _coverage, replay} <-
             Events.follow(collector, query.since, query.until, clock, deadline) do
        state = %{
          collector: collector,
          cursor: cursor,
          query: query,
          source: source,
          deadline: response.deadline,
          monitor: monitor
        }

        merge_events(conn, response, admission, state, replay)
      else
        :nested -> respond_nested(conn, response, admission, monitor)
        {:error, status, message} -> refuse(conn, status, message)
        {:error, :event_gap} -> refuse(conn, 503, "native engine: event history is incomplete")
        {:error, _} -> refuse(conn, 503, "native engine: Incus events are not available")
      end
    end

    defp allowed_event_filters(query, collector, deadline) do
      case EventsStream.unsupported(query) do
        [] ->
          :ok

        [key | _] ->
          case Events.has_objects?(collector, deadline) do
            {:ok, true} ->
              {:error, 400, "native engine: unsupported event filter #{inspect(key)}"}

            {:ok, false} ->
              :nested

            error ->
              error
          end
      end
    end

    defp merge_events(conn, response, admission, state, replay) do
      commit(200)
      conn = response_headers(conn, response, admission, false)
      conn = native_event_coverage(conn, state.query)
      conn = write_head(fn -> Plug.Conn.send_chunked(conn, 200) end)

      case write_native_events(conn, state, replay) do
        {:ok, conn} -> event_loop(conn, state)
        {:closed, conn} -> conn
      end
    after
      Events.leave(state.collector, state.cursor, now() + @event_poll)
    end

    # Incus lifecycle delivery has no ingestion watermark. Keep following
    # native records through nested EOF, and disclose that a finite merged
    # range may miss records that have not yet arrived at the collector.
    defp native_event_coverage(conn, %{until: nil}), do: conn

    defp native_event_coverage(conn, _),
      do: Plug.Conn.put_resp_header(conn, "x-opsmaru-native-event-history", "partial")

    # The upstream protocol gives no boundary between Docker history and
    # live records. Emit the retained native prefix first, then interleave
    # complete Docker records and fresh native events while the relay is open.
    defp event_loop(conn, state) do
      case with_task(fn -> EventsStream.next(state.source) end, fn reader ->
             await_event(conn, state, reader.ref)
           end) do
        {:next, conn, source} -> event_loop(conn, %{state | source: source})
        {:closed, conn} -> conn
      end
    end

    defp await_event(conn, state, reader) do
      case wait_for_io(reader, nil, state.monitor, min(@event_poll, remaining(state.deadline))) do
        {:response, {:ok, frame, source}} ->
          with {:ok, conn} <- write_event(conn, frame),
               {:ok, conn} <- flush_native_events(conn, state) do
            {:next, conn, source}
          end

        {:response, :eof} ->
          with {:ok, conn} <- flush_native_events(conn, state), do: {:closed, conn}

        {:response, {:error, _}} ->
          event_stream_failed(:backend_closed)

        :pending ->
          if remaining(state.deadline) == 0, do: event_stream_failed(:deadline)

          with {:ok, conn} <- flush_native_events(conn, state),
               do: await_event(conn, state, reader)
      end
    end

    defp flush_native_events(conn, state) do
      case Events.next(
             state.collector,
             state.cursor,
             min(state.deadline, now() + @event_setup_timeout)
           ) do
        {:ok, events} -> write_native_events(conn, state, events)
        {:error, :deadline} -> event_stream_failed(:deadline)
        {:error, _} -> event_stream_failed(:backend_closed)
      end
    end

    defp write_native_events(conn, state, events) do
      events
      |> Elixir.Stream.filter(&EventsStream.matches?(&1, state.query))
      |> Enum.reduce_while({:ok, conn}, fn event, {:ok, conn} ->
        case write_event(conn, EventsStream.encode(state.source, event)) do
          {:ok, _} = reply -> {:cont, reply}
          closed -> {:halt, closed}
        end
      end)
    end

    defp write_event(conn, bytes) do
      case chunk(conn, bytes) do
        {:ok, conn} ->
          Exchange.response_bytes(current_exchange(), IO.iodata_length(bytes))
          {:ok, conn}

        {:error, _} ->
          Exchange.interrupt(current_exchange(), :caller_closed)
          {:closed, conn}
      end
    end

    defp event_stream_failed(reason) do
      Exchange.interrupt(current_exchange(), reason)
      raise "Docker event stream ended before completion"
    end

    defp respond_version(conn, response, admission, monitor) do
      with {:ok, body} <-
             read_engine(monitor, response.deadline, fn ->
               HTTP.collect(response, @max_checked_body)
             end),
           {:ok, %{"ApiVersion" => _, "MinAPIVersion" => _} = version} <- Jason.decode(body) do
        body =
          version
          |> Map.merge(%{"ApiVersion" => admission.maximum, "MinAPIVersion" => admission.minimum})
          |> Jason.encode!()

        commit(200)
        Exchange.response_bytes(current_exchange(), byte_size(body))
        conn = response_headers(conn, response, admission, false)
        write_head(fn -> Plug.Conn.send_resp(conn, 200, body) end)
      else
        _ -> error(conn, 502, "Invalid Docker engine version response", :upstream_failed)
      end
    end

    defp response_headers(conn, response, admission, preserve_length?) do
      headers =
        response.headers
        |> HTTP.end_to_end()
        |> Enum.reject(fn {name, _} -> name == "content-length" and not preserve_length? end)
        |> Enum.map(fn
          {"api-version", _} -> {"api-version", admission.maximum}
          header -> header
        end)

      %{conn | resp_headers: headers ++ conn.resp_headers}
    end

    defp stream_response(conn, response, monitor) do
      case read_engine(monitor, response.deadline, fn -> HTTP.next(response) end) do
        {:ok, bytes, response} ->
          case chunk(conn, bytes) do
            {:ok, conn} ->
              Exchange.response_bytes(current_exchange(), byte_size(bytes))
              stream_response(conn, response, monitor)

            {:error, _} ->
              Exchange.interrupt(current_exchange(), :caller_closed)
              conn
          end

        :eof ->
          conn

        {:error, reason} ->
          Exchange.interrupt(
            current_exchange(),
            if(reason == :deadline, do: :deadline, else: :backend_closed)
          )

          raise "Docker upstream response ended before completion"
      end
    end

    defp chunk(conn, bytes), do: write_response(fn -> Plug.Conn.chunk(conn, bytes) end)

    defp error(conn, status, message, reason) do
      body = Jason.encode!(%{message: message})
      commit(status, reason)
      Exchange.response_bytes(current_exchange(), byte_size(body))

      # Exactly `application/json`, as dockerd sends it: the Docker CLI
      # decodes an error body only for that media type, without a charset.
      conn = Plug.Conn.put_resp_content_type(conn, "application/json", nil)
      write_head(fn -> Plug.Conn.send_resp(conn, status, body) end)
    end

    defp current_exchange, do: Process.get(@exchange_key)

    defp append_query(path, ""), do: path
    defp append_query(path, raw_query), do: path <> "?" <> raw_query

    defp timeout(options, key, default, maximum) do
      case Keyword.get(options, key, default) do
        value when is_integer(value) and value in 1..maximum//1 -> value
        _ -> raise ArgumentError, "invalid Docker #{key}"
      end
    end

    defp now, do: System.monotonic_time(:millisecond)
  end
end
