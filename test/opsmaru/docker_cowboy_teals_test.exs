defmodule Opsmaru.Containers.Docker.CowboyTealsTest do
  # add-teals-frontend-and-relay-cancel: the Docker Cowboy handler on a real
  # `Teals.Ranch` (rustls) listener with `Teals.Cowboy.StreamHandler`, and
  # host cancellation of raw relays on OTP `:ssl` and teals. The engine is
  # scripted; the clients are OTP `:ssl` and the Go `crypto/tls` client.
  # Telemetry handlers are VM-global, so this runs serially.
  use ExUnit.Case, async: false

  import Opsmaru.Containers.TestSupport.TelemetryCapture, only: [assert_exchange: 0]

  alias Opsmaru.Containers.Docker.Relays

  alias Opsmaru.Containers.TestSupport.{
    CowboyFixture,
    EngineFixture,
    GoClient,
    TelemetryCapture
  }

  alias Opsmaru.Containers.TestSupport.EngineFixture.AllowHost

  @moduletag :capture_log

  @exec_body ~s({"Detach":false,"Tty":false})

  defmodule PeerHost do
    @moduledoc false
    # Allows every request; `host_peer` carries a peer label beside the
    # context, so relays can register under different keys.
    @behaviour Opsmaru.Containers.Host

    @impl Opsmaru.Containers.Host
    def context(%{host_peer: {context, observer, _peer}}) do
      send(observer, :context_called)
      {:ok, context}
    end

    @impl Opsmaru.Containers.Host
    def authorize(_context, _request), do: :allow
  end

  defmodule SlowPeerHost do
    @moduledoc false
    # Reports its callback process, then holds admission for a second.
    @behaviour Opsmaru.Containers.Host

    @impl Opsmaru.Containers.Host
    def context(%{host_peer: {context, observer, _peer}}) do
      send(observer, {:opening, self()})
      Process.sleep(1_000)
      {:ok, context}
    end

    @impl Opsmaru.Containers.Host
    def authorize(_context, _request), do: :allow
  end

  setup do
    engine = EngineFixture.start()
    TelemetryCapture.attach()
    %{engine: engine}
  end

  defp teals_listener(engine, extra \\ []) do
    opts = CowboyFixture.handler_opts(AllowHost, EngineFixture.context(engine), self(), extra)
    CowboyFixture.start_teals(opts)
  end

  # One context per test, so listeners given the same peer share a key.
  defp peer_opts(context, peer, extra, host \\ PeerHost) do
    CowboyFixture.handler_opts(host, context, self(), extra)
    |> Map.put(:host_peer, {context, self(), peer})
  end

  defp exec_start(extra \\ "") do
    "POST /v1.57/exec/fixture/start HTTP/1.1\r\nHost: docker\r\n" <>
      "Content-Type: application/json\r\nConnection: Upgrade\r\nUpgrade: tcp\r\n" <>
      "Content-Length: #{byte_size(@exec_body)}\r\n\r\n" <> @exec_body <> extra
  end

  defp accept_upgrade(engine, tail) do
    backend = EngineFixture.accept(engine)
    {head, body, rest} = EngineFixture.read_request(backend)
    :ok = :gen_tcp.send(backend, EngineFixture.upgraded(tail))
    {backend, head, body, rest}
  end

  # An OTP `:ssl` client with an upgraded raw stream: returns the client
  # socket, the engine side and the relay that dialed.
  defp open_stream(listener, engine) do
    socket = CowboyFixture.connect_tls(listener)
    :ok = :ssl.send(socket, exec_start())
    assert_receive {:dialed, relay}, 2_000
    {backend, _head, _body, ""} = accept_upgrade(engine, "")
    {head, ""} = CowboyFixture.recv_head(:ssl, socket)
    assert head =~ "HTTP/1.1 101 Switching Protocols"
    {socket, backend, relay}
  end

  defp registry do
    name = :"opsmaru_containers_relays_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: name})
    name
  end

  defp stops(0, acc), do: acc

  defp stops(count, acc) do
    assert_receive {:docker_event, [:opsmaru_containers, :docker, :exchange, :stop], measurements,
                    meta},
                   5_000

    stops(count - 1, [{measurements, meta} | acc])
  end

  defp eventually(fun, attempts \\ 50) do
    cond do
      fun.() -> :ok
      attempts == 0 -> flunk("condition never held")
      true -> eventually_later(fun, attempts)
    end
  end

  defp eventually_later(fun, attempts) do
    Process.sleep(20)
    eventually(fun, attempts - 1)
  end

  describe "teals transport" do
    test "buffered stdin, the engine tail and tunnelled bytes in both directions",
         %{engine: engine} do
      listener = teals_listener(engine)
      socket = CowboyFixture.connect_tls(listener)
      :ok = :ssl.send(socket, exec_start("early-stdin"))

      {backend, head, body, rest} = accept_upgrade(engine, "engine-tail")
      assert head =~ "POST /v1.57/exec/fixture/start HTTP/1.1"
      assert body == @exec_body

      {client_head, client_rest} = CowboyFixture.recv_head(:ssl, socket)
      assert client_head =~ "HTTP/1.1 101 Switching Protocols"
      assert client_head =~ "\r\nupgrade: tcp"

      {tail, ""} = CowboyFixture.recv_exactly(:ssl, socket, client_rest, 11)
      assert tail == "engine-tail"
      {early, ""} = EngineFixture.read_exactly(backend, rest, 11)
      assert early == "early-stdin"

      # More than teals' 64 KiB per message, so several arms carry it.
      large = :binary.copy("0123456789abcdef", 16_384)
      :ok = :ssl.send(socket, large)
      {received, ""} = EngineFixture.read_exactly(backend, "", byte_size(large))
      assert received == large

      :ok = :gen_tcp.send(backend, "output")
      {output, ""} = CowboyFixture.recv_exactly(:ssl, socket, "", 6)
      assert output == "output"

      # Engine EOF reaches the OTP client as close_notify. How the OTP client
      # then ends is a race in OTP, not in the relay: usually it closes TCP
      # without a close_notify of its own, which teals reports as a
      # `:truncated` read error (`:caller_closed`); sometimes its close_notify
      # gets out first and the exchange ends cleanly. The Go client (the
      # Docker CLI's TLS stack) always ends cleanly; see the engine-first
      # test below.
      :ok = :gen_tcp.shutdown(backend, :write)
      assert {:error, :closed} = :ssl.recv(socket, 0, 2_000)
      assert {"", :eof} = EngineFixture.read_to_eof(backend)

      {stop, meta} = assert_exchange().stop
      assert %{adapter: :cowboy, status: 101} = meta
      assert otp_client_end?(meta)
      assert stop.request_bytes == 11 + byte_size(large)
      assert stop.response_bytes == 11 + 6
    end

    @tag :go
    test "client close_notify after stdin: the engine sees EOF and later output still arrives",
         %{engine: engine} do
      listener = teals_listener(engine)
      port = GoClient.run(GoClient.build!(), listener, "client-first")

      {backend, _head, _body, rest} = accept_upgrade(engine, "")
      assert {"client-input", :eof} = EngineFixture.read_to_eof(backend, rest)

      # Written after the client's stdin EOF: lost on OTP :ssl, kept on teals.
      :ok = :gen_tcp.send(backend, "output-after-client-eof")
      :ok = :gen_tcp.shutdown(backend, :write)

      lines = GoClient.lines(port)
      assert lines["WROTE"] == "ok"
      assert lines["CLOSEWRITE"] == "ok"
      assert lines["OUTPUT"] == "output-after-client-eof"
      assert lines["READ"] == "ok"

      {stop, meta} = assert_exchange().stop
      assert %{outcome: :ok, reason: nil} = meta
      assert stop.request_bytes == byte_size("client-input")
      assert stop.response_bytes == byte_size("output-after-client-eof")
    end

    @tag :go
    test "no stdin: close_notify right after the 101, then all engine output",
         %{engine: engine} do
      listener = teals_listener(engine)
      port = GoClient.run(GoClient.build!(), listener, "no-stdin")

      {backend, _head, _body, rest} = accept_upgrade(engine, "")
      assert {"", :eof} = EngineFixture.read_to_eof(backend, rest)

      :ok = :gen_tcp.send(backend, "first ")
      Process.sleep(50)
      :ok = :gen_tcp.send(backend, "second")
      :ok = :gen_tcp.shutdown(backend, :write)

      lines = GoClient.lines(port)
      assert lines["CLOSEWRITE"] == "ok"
      assert lines["OUTPUT"] == "first second"
      assert lines["READ"] == "ok"

      assert {_, %{outcome: :ok, reason: nil}} = assert_exchange().stop
    end

    @tag :go
    test "1 MiB of stdin, close_notify, then the engine's digest of it", %{engine: engine} do
      listener = teals_listener(engine)
      port = GoClient.run(GoClient.build!(), listener, "big-stdin")

      {backend, _head, _body, rest} = accept_upgrade(engine, "")
      {input, :eof} = EngineFixture.read_to_eof(backend, rest, 5_000)
      expected = for i <- 0..(1_048_576 - 1), into: <<>>, do: <<rem(i, 251)>>
      assert input == expected

      digest = :crypto.hash(:sha256, input) |> Base.encode16(case: :lower)
      :ok = :gen_tcp.send(backend, digest)
      :ok = :gen_tcp.shutdown(backend, :write)

      lines = GoClient.lines(port)
      assert lines["OUTPUT"] == digest

      {stop, %{outcome: :ok}} = assert_exchange().stop
      assert stop.request_bytes == 1_048_576
    end

    @tag :go
    test "engine EOF first sends close_notify and the client's later bytes still arrive",
         %{engine: engine} do
      listener = teals_listener(engine)
      port = GoClient.run(GoClient.build!(), listener, "engine-first")

      {backend, _head, _body, ""} = accept_upgrade(engine, "")
      :ok = :gen_tcp.send(backend, "all-output")
      :ok = :gen_tcp.shutdown(backend, :write)

      lines = GoClient.lines(port)
      assert lines["OUTPUT"] == "all-output"
      assert lines["READ"] == "ok"
      assert lines["WROTE"] == "ok"
      assert lines["CLOSEWRITE"] == "ok"

      assert {"late-input", :eof} = EngineFixture.read_to_eof(backend)
      assert {_, %{outcome: :ok, reason: nil}} = assert_exchange().stop
    end
  end

  describe "relay cancellation" do
    test "cancelling a peer ends its relays on :ssl and teals within 5 s; other peers keep streaming",
         %{engine: engine} do
      registry = registry()
      extra = [relay_registry: registry]
      context = EngineFixture.context(engine)

      ssl = CowboyFixture.start_tls(peer_opts(context, :revoked, extra))
      teals = CowboyFixture.start_teals(peer_opts(context, :revoked, extra))
      other = CowboyFixture.start_teals(peer_opts(context, :kept, extra))

      {ssl_socket, ssl_backend, ssl_relay} = open_stream(ssl, engine)
      {teals_socket, teals_backend, teals_relay} = open_stream(teals, engine)
      {kept_socket, kept_backend, kept_relay} = open_stream(other, engine)

      # Every relay is mid-stream.
      for {socket, backend} <- [{ssl_socket, ssl_backend}, {teals_socket, teals_backend}] do
        :ok = :ssl.send(socket, "in")
        assert {"in", ""} = EngineFixture.read_exactly(backend, "", 2)
      end

      # Each relay registered under its listener's host_peer.
      revoked_key = registered_key(registry, ssl_relay)
      kept_key = registered_key(registry, kept_relay)
      assert {_, _, :revoked} = revoked_key
      assert {_, _, :kept} = kept_key
      assert Enum.sort(Relays.list(registry, revoked_key)) == Enum.sort([ssl_relay, teals_relay])
      assert Relays.list(registry, kept_key) == [kept_relay]

      started = System.monotonic_time(:millisecond)
      assert {:ok, 2} = Relays.cancel(registry, revoked_key)

      assert {:error, :closed} = :ssl.recv(ssl_socket, 0, 5_000)
      assert {:error, :closed} = :ssl.recv(teals_socket, 0, 5_000)
      assert {"", :eof} = EngineFixture.read_to_eof(ssl_backend, "", 5_000)
      assert {"", :eof} = EngineFixture.read_to_eof(teals_backend, "", 5_000)
      assert System.monotonic_time(:millisecond) - started < 5_000

      for {measurements, meta} <- stops(2, []) do
        assert %{reason: :cancelled, outcome: :sent, status: 101} = meta
        assert measurements.request_bytes == 2
      end

      assert Relays.list(registry, revoked_key) == []

      # The other peer's relay still runs in both directions.
      assert Process.alive?(kept_relay)
      :ok = :ssl.send(kept_socket, "still")
      assert {"still", ""} = EngineFixture.read_exactly(kept_backend, "", 5)
      :ok = :gen_tcp.send(kept_backend, "here")
      assert {"here", ""} = CowboyFixture.recv_exactly(:ssl, kept_socket, "", 4)

      # Once its exchange ends, the registry lists it no longer.
      :ok = :gen_tcp.shutdown(kept_backend, :write)
      assert {:error, :closed} = :ssl.recv(kept_socket, 0, 2_000)
      :ssl.close(kept_socket)
      # Not cancelled: it ends as an OTP client does, as in the
      # first teals test.
      assert [{_, %{status: 101} = kept_meta}] = stops(1, [])
      assert otp_client_end?(kept_meta)
      eventually(fn -> Relays.list(registry, kept_key) == [] end)
      assert Registry.count(registry) == 0
    end

    test "a relay cancelled during admission answers 403 and never dials", %{engine: engine} do
      registry = registry()

      opts =
        peer_opts(EngineFixture.context(engine), :slow, [relay_registry: registry], SlowPeerHost)

      listener = CowboyFixture.start_tls(opts)
      socket = CowboyFixture.connect_tls(listener)
      :ok = :ssl.send(socket, exec_start())

      assert_receive {:opening, callback}, 2_000
      {:parent, relay} = Process.info(callback, :parent)
      assert Relays.list(registry, opts.host_peer) == [relay]
      assert {:ok, 1} = Relays.cancel(registry, opts.host_peer)

      {status, _head, body} = CowboyFixture.recv_response(:ssl, socket)
      assert status == 403
      assert Jason.decode!(body) == %{"message" => "Docker stream cancelled by the host"}

      {_, meta} = assert_exchange().stop
      assert %{status: 403, outcome: :not_sent, reason: :cancelled} = meta
      refute_receive {:dialed, _}, 1_200
      :ssl.close(socket)
    end

    test "a relay cancelled after the engine accepted the upgrade closes after the 101",
         %{engine: engine} do
      registry = registry()
      opts = peer_opts(EngineFixture.context(engine), :late, relay_registry: registry)
      listener = CowboyFixture.start_teals(opts)
      socket = CowboyFixture.connect_tls(listener)
      :ok = :ssl.send(socket, exec_start())

      assert_receive {:dialed, relay}, 2_000
      {:parent, handler} = Process.info(relay, :parent)
      backend = EngineFixture.accept(engine)
      {_head, _body, ""} = EngineFixture.read_request(backend)

      # Hold the handler so the relay's upgrade waits in its mailbox: the
      # window between the engine's 101 and the switch_protocol cast.
      true = :erlang.suspend_process(handler)
      :ok = :gen_tcp.send(backend, EngineFixture.upgraded())
      eventually(fn -> Process.info(handler, :message_queue_len) != {:message_queue_len, 0} end)

      assert {:ok, 1} = Relays.cancel(registry, opts.host_peer)
      assert {"", :eof} = EngineFixture.read_to_eof(backend)
      true = :erlang.resume_process(handler)

      # The engine accepted the upgrade, so the 101 was already committed;
      # the connection then closes with no stream bytes.
      {head, rest} = CowboyFixture.recv_head(:ssl, socket)
      assert head =~ "HTTP/1.1 101 Switching Protocols"
      assert rest == ""
      assert {:error, :closed} = :ssl.recv(socket, 0, 5_000)

      {stop, meta} = assert_exchange().stop
      assert %{status: 101, outcome: :sent, reason: :cancelled} = meta
      assert stop.request_bytes == 0 and stop.response_bytes == 0
      refute_receive {:dialed, _}, 200
      :ssl.close(socket)
    end

    test "a registry that is not running refuses with 503 before any dial", %{engine: engine} do
      listener = teals_listener(engine, relay_registry: :opsmaru_containers_no_such_registry)
      socket = CowboyFixture.connect_tls(listener)
      :ok = :ssl.send(socket, exec_start())

      {status, _head, body} = CowboyFixture.recv_response(:ssl, socket)
      assert status == 503
      assert Jason.decode!(body) == %{"message" => "Docker relay registry is not available"}

      {_, meta} = assert_exchange().stop
      assert %{status: 503, outcome: :not_sent, reason: :not_ready} = meta
      refute_receive :context_called, 100
      refute_receive {:dialed, _}, 200
      :ssl.close(socket)
    end

    test "without :relay_registry no relay registers", %{engine: engine} do
      registry = registry()
      listener = teals_listener(engine)
      {socket, backend, relay} = open_stream(listener, engine)

      assert Registry.keys(registry, relay) == []
      assert Registry.count(registry) == 0

      :ok = :gen_tcp.shutdown(backend, :write)
      assert {:error, :closed} = :ssl.recv(socket, 0, 2_000)
      :ssl.close(socket)
      # Ends as an OTP client does, as in the first teals test.
      assert {_, %{status: 101} = meta} = assert_exchange().stop
      assert otp_client_end?(meta)
    end

    test "a relay that traps exits is killed after half the timeout" do
      registry = registry()
      test = self()

      relay =
        spawn(fn ->
          Process.flag(:trap_exit, true)
          {:ok, _} = Registry.register(registry, :peer, nil)
          send(test, :registered)
          Process.sleep(:infinity)
        end)

      assert_receive :registered
      monitor = Process.monitor(relay)
      started = System.monotonic_time(:millisecond)
      assert {:ok, 1} = Relays.cancel(registry, :peer, 400)
      assert_received {:DOWN, ^monitor, :process, ^relay, :killed}
      assert (System.monotonic_time(:millisecond) - started) in 190..400
    end

    test "cancelling a key with no relays is a no-op" do
      assert {:ok, 0} = Relays.cancel(registry(), :nobody)
    end
  end

  # The two ways an OTP `:ssl` client's end after the server's close_notify
  # reaches teals (see the first teals test).
  defp otp_client_end?(%{outcome: :ok, reason: nil}), do: true
  defp otp_client_end?(%{outcome: :sent, reason: :caller_closed}), do: true
  defp otp_client_end?(_), do: false

  defp registered_key(registry, relay) do
    [key] = Registry.keys(registry, relay)
    key
  end
end
