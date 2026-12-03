if Code.ensure_loaded?(:cowboy_req) do
  defmodule Opsmaru.Containers.Transport.CowboyStream do
    @moduledoc false
    # Adapts a Cowboy `{transport, socket}` pair (`ranch_tcp`, `ranch_ssl` or
    # `Teals.Ranch`) to `Transport.Stream` for the relay after
    # `CowboyTunnel.takeover/7`.
    #
    # One reader process owns the socket and reads in `active: :once` mode,
    # armed only while a `recv/3` waits, so a slow backend applies
    # backpressure to the client. Active mode is required: OTP surfaces a
    # TLS peer's `close_notify` only as `{:ssl_closed, _}` (a passive recv
    # never reports it). The reader takes its message tags from the
    # transport's `messages/0`, so any Ranch transport works.
    #
    # The transport's closed message is reported as `:eof`. What it means
    # for writing depends on the transport:
    #
    #   * `ranch_tcp`: the peer's FIN. The socket is switched to
    #     `exit_on_close: false`, so a client half-close keeps the write side
    #     open.
    #   * `ranch_ssl`: OTP ended the session on the peer's `close_notify`.
    #     Later writes are never delivered, and OTP may still accept some of
    #     them.
    #   * `Teals.Ranch`: both directions ended.
    #
    # For every transport but `ranch_tcp` the reader flags the peer as closed
    # before it reports EOF, and `send/3` refuses to write after it, so the
    # relay reports `:caller_closed` rather than counting bytes the client
    # will never see (design decision 4 of add-cowboy-gateway-embedding). An
    # unknown transport is treated like TLS: refusing is safe.
    #
    # teals reports a peer `close_notify` that leaves writing open as
    # `{:teals_read_closed, socket}`, outside `messages/0`. That is read EOF
    # without the flag, so engine output keeps flowing after the client's
    # stdin EOF, as over TCP (design decision 1 of
    # add-teals-frontend-and-relay-cancel). Only options `Teals.Ranch`
    # accepts are set: `active`, `send_timeout`, `send_timeout_close`, and
    # `exit_on_close`, which it ignores.
    #
    # `send/3`, `shutdown_write/2` and `close/1` run in the caller. Cowboy's
    # already-buffered bytes never come through `recv/3`: they travel to
    # `Raw.run/4` as `request_tail`.

    @behaviour Opsmaru.Containers.Transport.Stream

    defstruct [:reader, :monitor, :transport, :socket, :peer_closed]

    # teals' read EOF that keeps writing open; not part of `messages/0`.
    @read_closed :teals_read_closed

    @doc false
    def start(transport, socket, owner, deadline) do
      ref = make_ref()
      peer_closed = :atomics.new(1, [])
      reader = spawn(fn -> reader_init(transport, socket, owner, ref, peer_closed) end)

      case transport.controlling_process(socket, reader) do
        :ok ->
          remaining = max(deadline - System.monotonic_time(:millisecond), 1)
          _ = setopts(transport, socket, send_timeout: remaining, send_timeout_close: true)
          _ = setopts(transport, socket, exit_on_close: false)
          monitor = Process.monitor(reader)
          send(reader, {:owned, ref})

          %__MODULE__{
            reader: reader,
            monitor: monitor,
            transport: transport,
            socket: socket,
            peer_closed: peer_closed
          }

        {:error, reason} ->
          Process.exit(reader, :kill)
          raise "CowboyStream cannot transfer the socket: #{inspect(reason)}"
      end
    end

    defp setopts(transport, socket, options) do
      transport.setopts(socket, options)
    catch
      _, _ -> :error
    end

    @impl Opsmaru.Containers.Transport.Stream
    def recv(%__MODULE__{reader: reader, monitor: monitor}, limit, deadline) do
      remaining = deadline - System.monotonic_time(:millisecond)

      if remaining > 0 do
        ref = make_ref()
        send(reader, {:recv, self(), ref, limit, deadline})

        receive do
          {^ref, result} -> result
          {:DOWN, ^monitor, :process, _, _} -> {:error, :closed}
        after
          remaining -> {:error, :deadline}
        end
      else
        {:error, :deadline}
      end
    end

    @impl Opsmaru.Containers.Transport.Stream
    def send(%__MODULE__{transport: transport, socket: socket} = stream, bytes, deadline) do
      cond do
        deadline <= System.monotonic_time(:millisecond) ->
          {:error, :deadline}

        :atomics.get(stream.peer_closed, 1) == 1 ->
          {:error, :closed}

        true ->
          case transport.send(socket, bytes) do
            :ok -> :ok
            {:error, _} -> {:error, :closed}
          end
      end
    end

    # A peer that already ended the connection (TLS `close_notify`, after
    # which OTP closes the session) has nothing left to lose from our EOF.
    @impl Opsmaru.Containers.Transport.Stream
    def shutdown_write(%__MODULE__{} = stream, _deadline) do
      case stream.transport.shutdown(stream.socket, :write) do
        :ok -> :ok
        {:error, _} -> if peer_closed?(stream), do: :ok, else: {:error, :closed}
      end
    end

    defp peer_closed?(%__MODULE__{reader: reader, monitor: monitor}) do
      ref = make_ref()
      send(reader, {:closed?, self(), ref})

      receive do
        {^ref, closed?} -> closed?
        {:DOWN, ^monitor, :process, _, _} -> false
      after
        1_000 -> false
      end
    end

    @impl Opsmaru.Containers.Transport.Stream
    def close(%__MODULE__{reader: reader, monitor: monitor, transport: transport, socket: socket}) do
      send(reader, :stop)

      receive do
        {:DOWN, ^monitor, :process, _, _} -> :ok
      after
        1_000 -> Process.exit(reader, :kill)
      end

      transport.close(socket)
      :ok
    catch
      _, _ -> :ok
    end

    # --- Reader -----------------------------------------------------------------

    defp reader_init(transport, socket, owner, ref, peer_closed) do
      owner_monitor = Process.monitor(owner)

      receive do
        {:owned, ^ref} -> :ok
        {:DOWN, ^owner_monitor, :process, _, _} -> exit(:normal)
      end

      loop(%{
        transport: transport,
        socket: socket,
        tags: tags(transport),
        half_close: transport == :ranch_tcp,
        owner_monitor: owner_monitor,
        peer_closed: peer_closed,
        buffer: "",
        closed: false,
        error: nil,
        pending: nil,
        armed: false
      })
    end

    # `{data, closed, error, passive}`. Ranch 2 transports return all four;
    # an older three-tuple has no passive message.
    defp tags(transport) do
      case transport.messages() do
        {data, closed, error, passive} -> {data, closed, error, passive}
        {data, closed, error} -> {data, closed, error, nil}
      end
    end

    defp loop(%{tags: {data_tag, closed_tag, error_tag, passive_tag}} = state) do
      receive do
        {:recv, from, ref, limit, deadline} ->
          loop(recv_request(state, {from, ref, limit, deadline}))

        {:closed?, from, ref} ->
          send(from, {ref, state.closed})
          loop(state)

        {^data_tag, _socket, data} when is_binary(data) ->
          loop(deliver(%{state | armed: false, buffer: state.buffer <> data}))

        {@read_closed, _socket} ->
          # The peer ended writing and the socket can still send.
          loop(deliver(%{state | armed: false, closed: true}))

        {^closed_tag, _socket} ->
          # Flagged before EOF is reported, so no write ordered after it
          # reaches the transport.
          if not state.half_close, do: :atomics.put(state.peer_closed, 1, 1)
          loop(deliver(%{state | armed: false, closed: true}))

        {^error_tag, _socket, reason} ->
          loop(deliver(%{state | armed: false, error: reason}))

        {^passive_tag, _socket} when passive_tag != nil ->
          # Only `active: n` sends it; the reader arms with `:once`.
          loop(state)

        {:DOWN, monitor, :process, _, _} when monitor == state.owner_monitor ->
          exit(:normal)

        :stop ->
          exit(:normal)
      end
    end

    defp recv_request(state, pending) do
      # A recv the caller gave up on is replaced; its late answer is ignored.
      deliver(%{state | pending: pending})
    end

    defp deliver(%{pending: nil} = state), do: state

    defp deliver(%{pending: {from, ref, limit, _deadline}} = state) do
      cond do
        state.buffer != "" ->
          size = min(limit, byte_size(state.buffer))
          <<chunk::binary-size(size), rest::binary>> = state.buffer
          send(from, {ref, {:ok, chunk}})
          %{state | buffer: rest, pending: nil}

        state.error != nil ->
          send(from, {ref, {:error, state.error}})
          %{state | pending: nil}

        state.closed ->
          send(from, {ref, :eof})
          %{state | pending: nil}

        state.armed ->
          state

        true ->
          case state.transport.setopts(state.socket, active: :once) do
            :ok -> %{state | armed: true}
            {:error, reason} -> deliver(%{state | error: reason})
          end
      end
    end
  end
end
