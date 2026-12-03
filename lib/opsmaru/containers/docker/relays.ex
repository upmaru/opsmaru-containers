defmodule Opsmaru.Containers.Docker.Relays do
  @moduledoc """
  Host-owned registry of the raw relays `Docker.CowboyHandler` runs and the
  requests `Docker.Plug` serves, so the host can end every Docker stream of
  a peer, for example when it revokes a client certificate.

  After Cowboy hands a raw connection over, the relay that owns the client
  socket and the engine stream runs in a process the handler spawned. Ending
  the Cowboy request process does not end it. To get a handle on it, start a
  `Registry` with duplicate keys in your own supervision tree and name it in
  the handler's `:relay_registry` option:

      children = [
        {Registry, keys: :duplicate, name: MyApp.DockerRelays},
        # ... the Cowboy listener
      ]

      # handler options
      [host: MyApp.DockerHost, fallback: ..., relay_registry: MyApp.DockerRelays,
       host_peer: fingerprint]

  Pass the same name as `:relay_registry` to `Docker.Plug`. A long Plug
  response, such as a `wait` long-poll or followed logs, runs in the
  adapter's request process, and on Cowboy ending that process finishes the
  response cleanly and keeps the connection, so the Plug needs its own
  handling (see "Plug requests" below).

  The library starts no process for this. Use a registry dedicated to Docker
  relays: `cancel/3` ends every process registered under the key.

  ## Keys

  Each relay registers under the request's `host_peer`, the same term the
  host callbacks receive as `request.host_peer`. A host that wants to cancel
  per client certificate wraps the handler and passes a per-request
  `host_peer`, such as the certificate's fingerprint, with the other options.
  A static `host_peer` puts every relay under one key. A Plug request
  registers under `conn.private[:opsmaru_containers_peer]`; set it to the
  same term.

  ## Ordering

  A relay registers before the host's `context/1` and `authorize/2` run for
  its request. So a host that first makes its policy refuse a peer and then
  calls `cancel/3` ends every relay of that peer: a relay registered before
  `cancel/3` read the registry is cancelled, and one registered afterwards is
  admitted only through the updated policy. If the relay cannot register,
  because the registry is not running, the request is refused with a
  Docker-shaped 503 before any dial.

  The registry must take duplicate keys. A unique-key registry cannot be
  told apart: its first relay for a key registers and works, and only a
  second concurrent relay for that key is refused with a 503.

  ## Cancelling

  A cancelled relay ends in any phase: during admission and the dial, while
  Cowboy hands the connection over, and while it relays. Its engine stream
  and client connection close, without a graceful EOF; on TLS the client
  connection closes once the socket's owner is gone (OTP `:ssl` at once,
  teals within its `close_timeout`). The exchange's stop event reports
  `reason: :cancelled`. A relay cancelled during admission, the dial or the
  upstream handshake is answered with a Docker-shaped 403. Once the engine
  has accepted the upgrade the 101 is committed, so a relay cancelled after
  that, even before Cowboy writes the 101, sends the 101 and then closes the
  connection. An upstream request that may have been accepted is never
  retried.

  On TLS both OTP `:ssl` and teals end a cancelled connection with
  `close_notify`, so a client reads a clean end of a raw stream. `docker
  exec` then takes its exit code from `ExecInspect`, which is 0 while the
  command still runs: update the host policy first, so that call is refused.

  ## Plug requests

  Each Plug request registers a small guard process, spawned for it, and
  unregisters when it ends, so an adapter that serves several requests in
  one process never has a later request cancelled for an earlier one. On
  cancel:

    * Plug.Cowboy over HTTP/1.1: the connection is closed through Cowboy's
      `switch_protocol`, so a response already started ends without its
      terminating chunk and reads as truncated. A request that has not
      answered yet gets a Docker-shaped 403 with `connection: close` first.
    * Any other adapter, or HTTP/2: the request process gets the exit signal
      `{:shutdown, :cancelled}`, and the adapter decides how the connection
      ends.
  """

  alias Opsmaru.Containers.Docker.Exchange

  @exit {:shutdown, :cancelled}

  @doc false
  # The exit reason `cancel/3` sends; the handler answers a relay that exits
  # with it before the engine accepted the upgrade with a 403.
  def exit_reason, do: @exit

  @doc false
  # Register the calling relay under `key`. `:error` when the registry is
  # not running or refuses a second entry for the key.
  def register(registry, key, exchange) do
    case Registry.register(registry, key, exchange) do
      {:ok, _} -> :ok
      {:error, _} -> :error
    end
  rescue
    _ -> :error
  catch
    _, _ -> :error
  end

  # --- Plug request guards ----------------------------------------------------

  @doc false
  # Register a guard for the calling Plug request (design decision 4 of
  # add-teals-frontend-and-relay-cancel). `close` is `{:cowboy, connection,
  # stream_id}` for Plug.Cowboy over HTTP/1.1, else `:kill`. Returns
  # `{:ok, guard}` or `:error` when the guard cannot register.
  def guard(registry, key, exchange, close) do
    owner = self()
    ref = make_ref()

    {pid, monitor} =
      spawn_monitor(fn -> guard_init(registry, key, exchange, owner, close, ref) end)

    receive do
      {^ref, result} ->
        Process.demonitor(monitor, [:flush])
        if result == :ok, do: {:ok, pid}, else: :error

      {:DOWN, ^monitor, :process, ^pid, _} ->
        :error
    end
  end

  @doc false
  # Called before the request's first response write. Once the guard has
  # answered, a cancel no longer sends a 403 head.
  def responding(guard), do: call_guard(guard, :responding)

  @doc false
  # End the guard and its registration before the request process moves on.
  def release(guard), do: call_guard(guard, :release)

  defp call_guard(guard, request) do
    monitor = Process.monitor(guard)
    send(guard, {request, self(), monitor})

    receive do
      {^monitor, :ok} -> Process.demonitor(monitor, [:flush])
      {:DOWN, ^monitor, :process, _, _} -> :ok
    end

    :ok
  end

  defp guard_init(registry, key, exchange, owner, close, ref) do
    # Trapping before registering: a cancel can arrive the moment the guard
    # is listed.
    Process.flag(:trap_exit, true)

    case register(registry, key, exchange) do
      :ok ->
        send(owner, {ref, :ok})

        guard_loop(%{
          registry: registry,
          key: key,
          exchange: exchange,
          owner: owner,
          monitor: Process.monitor(owner),
          close: close,
          responding: false
        })

      :error ->
        send(owner, {ref, :error})
    end
  end

  defp guard_loop(%{monitor: monitor} = state) do
    receive do
      {:EXIT, _, @exit} ->
        cancel_request(state)

      {:responding, from, ref} ->
        send(from, {ref, :ok})
        guard_loop(%{state | responding: true})

      {:release, from, ref} ->
        Registry.unregister(state.registry, state.key)
        send(from, {ref, :ok})

      {:DOWN, ^monitor, :process, _, _} ->
        :ok

      {:EXIT, _, _} ->
        guard_loop(state)
    end
  end

  defp cancel_request(%{close: {:cowboy, connection, stream_id}} = state) do
    if not state.responding do
      body = Jason.encode!(%{message: "Docker request cancelled by the host"})
      Exchange.commit(state.exchange, 403, :cancelled)
      Exchange.response_bytes(state.exchange, byte_size(body))
      headers = %{"content-type" => "application/json", "connection" => "close"}
      send(connection, {{connection, stream_id}, {:response, 403, headers, body}})
    end

    # Cowboy stops the request process itself and sends no terminating
    # chunk; killing it here could reach Cowboy first and end the response
    # cleanly.
    closer = Opsmaru.Containers.Docker.CowboyCloser
    send(connection, {{connection, stream_id}, {:switch_protocol, %{}, closer, nil}})
    await_owner(state, 1_000)
  end

  defp cancel_request(state) do
    Process.exit(state.owner, @exit)
    await_owner(state, 1_000)
  end

  defp await_owner(%{monitor: monitor, owner: owner}, timeout) do
    receive do
      {:DOWN, ^monitor, :process, _, _} -> :ok
    after
      timeout ->
        Process.exit(owner, :kill)

        receive do
          {:DOWN, ^monitor, :process, _, _} -> :ok
        after
          500 -> :ok
        end
    end
  end

  @doc """
  The processes currently registered under `key`: raw relays, and the guards
  of Plug requests.

  Raises `ArgumentError` if `registry` is not running.
  """
  @spec list(Registry.registry(), term()) :: [pid()]
  def list(registry, key) do
    for {pid, _} <- Registry.lookup(registry, key), do: pid
  end

  @doc """
  End every relay and Plug request registered under `key` and wait until
  each has exited.

  Each exchange records `reason: :cancelled`, then each registered process
  gets the exit signal `{:shutdown, :cancelled}`. A raw relay exits at once;
  a Plug request's guard ends its request as described above and exits after
  it, within about a second. A process still alive after half of `timeout`
  (milliseconds, default 5,000) is killed. Returns `{:ok, count}`
  with the number of relays ended, or `{:error, :timeout}` if one is still
  alive at the end of `timeout`.

  Raises `ArgumentError` if `registry` is not running.
  """
  @spec cancel(Registry.registry(), term(), pos_integer()) ::
          {:ok, non_neg_integer()} | {:error, :timeout}
  def cancel(registry, key, timeout \\ 5_000) when is_integer(timeout) and timeout > 0 do
    entries = Registry.lookup(registry, key)
    started = now()

    relays =
      for {pid, exchange} <- entries do
        Exchange.interrupt(exchange, :cancelled)
        monitor = Process.monitor(pid)
        Process.exit(pid, @exit)
        {monitor, pid}
      end

    # Only a relay that traps exits outlives the signal.
    stragglers = await(relays, started + div(timeout, 2))
    Enum.each(stragglers, fn {_, pid} -> Process.exit(pid, :kill) end)

    case await(stragglers, started + timeout) do
      [] ->
        {:ok, length(relays)}

      left ->
        Enum.each(left, fn {monitor, _} -> Process.demonitor(monitor, [:flush]) end)
        {:error, :timeout}
    end
  end

  defp await([], _deadline), do: []

  defp await([{monitor, _} | rest] = relays, deadline) do
    receive do
      {:DOWN, ^monitor, :process, _, _} -> await(rest, deadline)
    after
      max(deadline - now(), 0) -> relays
    end
  end

  defp now, do: System.monotonic_time(:millisecond)
end
