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

  With a registry configured, the key must be set. A request whose
  `host_peer` or `:opsmaru_containers_peer` is unset (`nil`) is refused
  with a Docker-shaped 503 "Docker request peer is not set" before
  admission: under `nil` it would share one key with every other such
  request, and a cancel for the peer's real key would never reach it.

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
  upstream handshake is answered with a Docker-shaped 403. Once the relay
  has handed the engine's accepted upgrade to the handler, a relay cancelled
  after that, even before Cowboy writes the 101, sends the 101 and then
  closes the connection. A cancel between the engine's acceptance and that
  handoff still gets the 403, with `outcome: :sent`: the status the exchange
  reports is always the one the client receives. An upstream request that
  may have been accepted is never retried.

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
      A request whose response head is on its way to Cowboy, for example
      in a `before_send` callback, sends that head and then closes the
      connection itself, so an ordinary request never gets a 101.
    * Any other adapter, or HTTP/2: the request process gets the exit signal
      `{:shutdown, :cancelled}`, and the adapter decides how the connection
      ends.

  The guard is linked to the registry. If the registry stops, the guard
  ends its request the same way, with a Docker-shaped 503 instead of the
  403, and the exchange records `reason: :not_ready`: a request that
  `cancel/3` could no longer find does not keep running.
  """

  alias Opsmaru.Containers.Docker.Exchange

  @exit {:shutdown, :cancelled}

  @doc false
  # The exit reason `cancel/3` sends; the handler answers a relay that exits
  # with it before handing over an accepted upgrade with a 403.
  def exit_reason, do: @exit

  @doc false
  # Register the calling relay under `key`. `{:error, :no_peer}` when the
  # host set no peer term: under `nil` every such request would share one
  # key that no peer's cancel reaches. `{:error, :unavailable}` when the
  # registry is not running or refuses a second entry for the key.
  def register(_registry, nil, _value), do: {:error, :no_peer}

  def register(registry, key, value) do
    case Registry.register(registry, key, value) do
      {:ok, _} -> :ok
      {:error, _} -> {:error, :unavailable}
    end
  rescue
    _ -> {:error, :unavailable}
  catch
    _, _ -> {:error, :unavailable}
  end

  @doc false
  # The Docker-shaped 503 message for a request that could not register.
  def refusal_message(:no_peer), do: "Docker request peer is not set"
  def refusal_message(:unavailable), do: "Docker relay registry is not available"

  # --- Plug request guards ----------------------------------------------------

  @doc false
  # Register a guard for the calling Plug request (design decision 4 of
  # add-teals-frontend-and-relay-cancel). `close` is `{:cowboy, connection,
  # stream_id}` for Plug.Cowboy over HTTP/1.1, else `:kill`. Returns
  # `{:ok, guard}`, or `{:error, reason}` as `register/3` when the guard
  # cannot register.
  def guard(_registry, nil, _exchange, _close), do: {:error, :no_peer}

  def guard(registry, key, exchange, close) do
    owner = self()
    ref = make_ref()

    {pid, monitor} =
      spawn_monitor(fn -> guard_init(registry, key, exchange, owner, close, ref) end)

    receive do
      {^ref, result} ->
        Process.demonitor(monitor, [:flush])
        if result == :ok, do: {:ok, pid}, else: result

      {:DOWN, ^monitor, :process, ^pid, _} ->
        {:error, :unavailable}
    end
  end

  @doc false
  # Called before the request's first response head is handed to the
  # adapter. From then on a cancel no longer answers 403 itself: it waits
  # for `sent/1`.
  def responding(guard), do: call_guard(guard, :responding)

  @doc false
  # Called once the request has handed its response head to the adapter.
  # If a cancel arrived in between, the guard answers `{:close, connection,
  # stream_id}` and the request closes the connection itself: the head and
  # the close then reach Cowboy from one process, in order, so Cowboy never
  # answers an ordinary request with a 101. The request process then waits
  # for Cowboy to end it.
  def sent(guard) do
    case call_guard(guard, :sent) do
      {:close, connection, stream_id} ->
        close_cowboy(connection, stream_id)

        receive do
        after
          1_000 -> exit(@exit)
        end

      _ ->
        :ok
    end
  end

  @doc false
  # End the guard and its registration before the request process moves on.
  def release(guard), do: call_guard(guard, :release)

  defp call_guard(guard, request) do
    monitor = Process.monitor(guard)
    send(guard, {request, self(), monitor})

    receive do
      {^monitor, reply} ->
        Process.demonitor(monitor, [:flush])
        reply

      {:DOWN, ^monitor, :process, _, _} ->
        :ok
    end
  end

  defp guard_init(registry, key, exchange, owner, close, ref) do
    # Trapping before registering: a cancel can arrive the moment the guard
    # is listed.
    Process.flag(:trap_exit, true)

    case register(registry, key, {:plug, exchange, owner}) do
      :ok ->
        send(owner, {ref, :ok})

        guard_loop(%{
          registry: registry,
          key: key,
          exchange: exchange,
          owner: owner,
          monitor: Process.monitor(owner),
          close: close,
          phase: :waiting
        })

      {:error, _} = error ->
        send(owner, {ref, error})
    end
  end

  defp guard_loop(%{monitor: monitor} = state) do
    receive do
      {:EXIT, _, @exit} ->
        end_request(state, :cancelled)

      {:EXIT, _, _} ->
        # The only link is the registry partition's: the registration is
        # gone, so `cancel/3` could no longer reach this request. End it
        # rather than let it run unregistered.
        Exchange.interrupt(state.exchange, :not_ready)
        end_request(state, :not_ready)

      {:responding, from, ref} ->
        send(from, {ref, :ok})
        guard_loop(%{state | phase: :responding})

      {:sent, from, ref} ->
        send(from, {ref, :ok})
        guard_loop(%{state | phase: :sent})

      {:release, from, ref} ->
        unregister(state)
        send(from, {ref, :ok})

      {:DOWN, ^monitor, :process, _, _} ->
        :ok
    end
  end

  # A registry that is gone has dropped the entry already.
  defp unregister(state) do
    Registry.unregister(state.registry, state.key)
  rescue
    ArgumentError -> :ok
  end

  # The guard has about a second to end its request before it kills it.
  defp end_request(state, reason) do
    end_request(state, reason, now() + 1_000)
  end

  defp end_request(
         %{close: {:cowboy, connection, stream_id}, phase: :waiting} = state,
         reason,
         deadline
       ) do
    {status, message} = refusal(reason)
    body = Jason.encode!(%{message: message})
    Exchange.commit(state.exchange, status, reason)
    Exchange.response_bytes(state.exchange, byte_size(body))
    headers = %{"content-type" => "application/json", "connection" => "close"}
    send(connection, {{connection, stream_id}, {:response, status, headers, body}})
    close_cowboy(connection, stream_id)
    await_owner(state, deadline)
  end

  defp end_request(
         %{close: {:cowboy, connection, stream_id}, phase: :responding} = state,
         _reason,
         deadline
       ) do
    # The head may be on its way to Cowboy: a close sent from here could
    # overtake it and turn into a 101. The request closes the connection
    # itself once its head is handed over (see `sent/1`).
    monitor = state.monitor

    receive do
      {:sent, from, ref} ->
        send(from, {ref, {:close, connection, stream_id}})
        await_owner(state, deadline)

      {:release, from, ref} ->
        # The request ended without handing over a head.
        send(from, {ref, :ok})

      {:DOWN, ^monitor, :process, _, _} ->
        :ok
    after
      max(deadline - now(), 0) -> kill_owner(state)
    end
  end

  defp end_request(%{close: {:cowboy, connection, stream_id}} = state, _reason, deadline) do
    # Cowboy stops the request process itself and sends no terminating
    # chunk; killing it here could reach Cowboy first and end the response
    # cleanly.
    close_cowboy(connection, stream_id)
    await_owner(state, deadline)
  end

  defp end_request(state, _reason, deadline) do
    Process.exit(state.owner, @exit)
    await_owner(state, deadline)
  end

  defp refusal(:cancelled), do: {403, "Docker request cancelled by the host"}
  defp refusal(:not_ready), do: {503, "Docker relay registry is not available"}

  # Cowboy's switch_protocol to a protocol that only closes the socket: the
  # response, if any, ends where it is.
  defp close_cowboy(connection, stream_id) do
    closer = Opsmaru.Containers.Docker.CowboyCloser
    send(connection, {{connection, stream_id}, {:switch_protocol, %{}, closer, nil}})
  end

  defp await_owner(%{monitor: monitor} = state, deadline) do
    receive do
      {:DOWN, ^monitor, :process, _, _} -> :ok
    after
      max(deadline - now(), 0) -> kill_owner(state)
    end
  end

  defp kill_owner(%{monitor: monitor, owner: owner}) do
    Process.exit(owner, :kill)

    receive do
      {:DOWN, ^monitor, :process, _, _} -> :ok
    after
      500 -> :ok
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
  it, within about 1.5 seconds. A raw relay still alive after half of
  `timeout` (milliseconds, default 5,000) is killed. A guard is never killed
  from here, nor the request process it saved, which after a release may be
  serving a later request: the guard alone ends its request, and keeps
  doing so after `cancel/3` returns. Returns `{:ok, count}` with the number
  of relays and requests ended, or `{:error, :timeout}` if one is still
  alive at the end of `timeout`.

  Raises `ArgumentError` if `registry` is not running.
  """
  @spec cancel(Registry.registry(), term(), pos_integer()) ::
          {:ok, non_neg_integer()} | {:error, :timeout}
  def cancel(registry, key, timeout \\ 5_000) when is_integer(timeout) and timeout > 0 do
    entries = Registry.lookup(registry, key)
    started = now()

    relays =
      for {pid, value} <- entries do
        {exchange, kind} = entry(value)
        Exchange.interrupt(exchange, :cancelled)
        monitor = Process.monitor(pid)
        Process.exit(pid, @exit)
        {monitor, pid, kind}
      end

    # Only a relay that traps exits outlives the signal, and it is killed. A
    # guard is never killed, and neither is the request process it saved:
    # after a release that process may already serve a later request. The
    # guard ends its own request within about 1.5 s and never lets the
    # request go while doing so, so a guard still alive here is reported as
    # a timeout, not forced.
    stragglers = await(relays, started + div(timeout, 2))

    for {_, pid, :relay} <- stragglers, do: Process.exit(pid, :kill)

    case await(stragglers, started + timeout) do
      [] ->
        {:ok, length(relays)}

      left ->
        Enum.each(left, fn {monitor, _, _} -> Process.demonitor(monitor, [:flush]) end)
        {:error, :timeout}
    end
  end

  defp entry({:plug, exchange, _owner}), do: {exchange, :guard}
  defp entry(exchange), do: {exchange, :relay}

  # The entries still alive at `deadline`. Each one is checked: a later
  # entry may have exited while an earlier one was awaited.
  defp await(relays, deadline) do
    Enum.reject(relays, fn {monitor, _, _} ->
      receive do
        {:DOWN, ^monitor, :process, _, _} -> true
      after
        max(deadline - now(), 0) -> false
      end
    end)
  end

  defp now, do: System.monotonic_time(:millisecond)
end
