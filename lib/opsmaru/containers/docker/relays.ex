defmodule Opsmaru.Containers.Docker.Relays do
  @moduledoc """
  Host-owned registry of the raw relays `Docker.CowboyHandler` runs, so the
  host can end them, for example when it revokes a client certificate.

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

  The library starts no process for this. Use a registry dedicated to Docker
  relays: `cancel/3` ends every process registered under the key.

  ## Keys

  Each relay registers under the request's `host_peer`, the same term the
  host callbacks receive as `request.host_peer`. A host that wants to cancel
  per client certificate wraps the handler and passes a per-request
  `host_peer`, such as the certificate's fingerprint, with the other options.
  A static `host_peer` puts every relay under one key.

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

  @doc """
  The relay processes currently registered under `key`.

  Raises `ArgumentError` if `registry` is not running.
  """
  @spec list(Registry.registry(), term()) :: [pid()]
  def list(registry, key) do
    for {pid, _} <- Registry.lookup(registry, key), do: pid
  end

  @doc """
  End every relay registered under `key` and wait until each has exited.

  Each relay's exchange records `reason: :cancelled`, then the relay gets the
  exit signal `{:shutdown, :cancelled}`. A relay still alive after half of
  `timeout` (milliseconds, default 5,000) is killed. Returns `{:ok, count}`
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
