defmodule Opsmaru.Containers.Docker.LifetimeTest do
  # Telemetry events are VM-global, so this suite runs serially.
  use ExUnit.Case, async: false

  import Opsmaru.Containers.TestSupport.TelemetryCapture, only: [assert_exchange: 0]

  alias Elixir.Plug.{Conn, Test}
  alias Opsmaru.Containers.{Context, Transport}
  alias Opsmaru.Containers.Docker.{Capabilities, Plug, Relays}
  alias Opsmaru.Containers.Nested.Target
  alias Opsmaru.Containers.TestSupport.{CowboyFixture, EngineFixture, TelemetryCapture}
  alias Opsmaru.Containers.Transport.Stream
  alias Opsmaru.Incus

  @tick 20
  @lines 15

  defmodule TickingEngine do
    @moduledoc false
    # An engine that answers every request with a chunked response, then a
    # line every 20 ms: a given number of them, `:endless`, or `:silent` for
    # no answer at all.
    @behaviour Transport
    @behaviour Stream

    @head "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n"

    @impl Transport
    def dial(_target, {observer, script}, _deadline) do
      send(observer, :dialed)
      {:ok, state} = Agent.start_link(fn -> {:head, script} end)
      {:ok, %Stream{adapter: __MODULE__, handle: {observer, state}}}
    end

    @impl Stream
    def recv({_, state}, _limit, deadline) do
      left = deadline - System.monotonic_time(:millisecond)

      case Agent.get(state, & &1) do
        {_, :silent} -> wait(left, :infinity, state, "", :silent)
        {:head, script} -> wait(left, 0, state, @head, {:body, script})
        {:body, 0} -> wait(left, 0, state, "0\r\n\r\n", :ended)
        {:body, script} -> wait(left, 20, state, "5\r\nline\n\r\n", {:body, less(script)})
        :ended -> :eof
      end
    end

    defp wait(left, delay, state, bytes, next) do
      if delay < left do
        Process.sleep(delay)
        Agent.update(state, fn _ -> next end)
        {:ok, bytes}
      else
        Process.sleep(max(left, 0))
        {:error, :deadline}
      end
    end

    defp less(:endless), do: :endless
    defp less(count), do: count - 1

    @impl Stream
    def send(_, _, _), do: :ok

    @impl Stream
    def shutdown_write(_, _), do: :ok

    @impl Stream
    def close({observer, _}), do: Kernel.send(observer, :engine_closed)
  end

  defmodule PeerRouter do
    @moduledoc false
    def init(opts), do: opts

    def call(conn, {plug_opts, peer}) do
      conn
      |> Conn.put_private(:opsmaru_containers_peer, peer)
      |> Plug.call(plug_opts)
    end
  end

  describe "response_timeout/2" do
    setup do
      %{options: options(stream_timeout: 1, follow_timeout: 2, transfer_timeout: 3)}
    end

    test "open-ended reads get the follow limit", %{options: options} do
      for {method, target} <- [
            {"GET", "/v1.57/containers/web/logs?stdout=1&follow=1"},
            {"GET", "/containers/web/logs?follow=TRUE&stdout=1"},
            {"GET", "/v1.57/events"},
            {"GET", "/v1.57/events?since=1&until=2"},
            {"GET", "/v1.57/containers/web/stats"},
            {"GET", "/v1.57/containers/web/stats?stream=1"},
            # dockerd reads the first value of a repeated key.
            {"GET", "/v1.57/containers/web/logs?stdout=1&follow=1&follow=0"},
            {"GET", "/v1.57/containers/web/stats?stream=1&stream=0"},
            {"POST", "/v1.57/containers/web/wait"},
            {"POST", "/v1.57/containers/web/wait?condition=removed"}
          ] do
        assert timeout(method, target, options) == 2, "#{method} #{target}"
      end
    end

    test "image and file transfers get the transfer limit", %{options: options} do
      for {method, target} <- [
            {"POST", "/v1.57/images/create?fromImage=alpine"},
            {"POST", "/v1.57/images/load"},
            {"POST", "/v1.57/images/registry.example/team/app/push"},
            {"POST", "/v1.57/build?t=app"},
            {"GET", "/v1.57/images/get?names=app"},
            {"GET", "/v1.57/images/team/app/get"},
            {"GET", "/v1.57/containers/web/export"},
            {"GET", "/v1.57/containers/web/archive?path=/"},
            {"PUT", "/v1.57/containers/web/archive?path=/"}
          ] do
        assert timeout(method, target, options) == 3, "#{method} #{target}"
      end
    end

    test "everything else keeps the ordinary limit", %{options: options} do
      for {method, target} <- [
            {"GET", "/v1.57/containers/web/logs?stdout=1"},
            {"GET", "/v1.57/containers/web/logs?follow=0"},
            {"GET", "/v1.57/containers/web/stats?stream=false"},
            {"GET", "/v1.57/containers/web/stats?stream="},
            {"GET", "/v1.57/containers/web/logs?stdout=1&follow=0&follow=1"},
            {"GET", "/v1.57/containers/web/logs?stdout=1&follow&follow=1"},
            {"GET", "/v1.57/containers/web/stats?stream=0&stream=1"},
            {"GET", "/v1.57/containers/json"},
            {"POST", "/v1.57/containers/create"},
            {"POST", "/v1.57/containers/web/rename?name=api"},
            {"POST", "/v1.57/networks/create"},
            {"POST", "/v1.57/volumes/create"},
            {"POST", "/v1.57/containers/web/stop"},
            {"DELETE", "/v1.57/containers/web"},
            {"POST", "/v1.57/build/prune"},
            {"GET", "/v1.57/nowhere"}
          ] do
        assert timeout(method, target, options) == 1, "#{method} #{target}"
      end
    end
  end

  test "both new limits default to the ordinary one and take at most 24 hours" do
    assert %{stream: 300_000, follow: 300_000, transfer: 300_000} = options([])
    assert %{stream: 9, follow: 9, transfer: 9} = options(stream_timeout: 9)

    day = 86_400_000
    assert %{follow: ^day, transfer: ^day} = options(follow_timeout: day, transfer_timeout: day)

    for key <- [:follow_timeout, :transfer_timeout], value <- [0, -1, day + 1, 1.5, nil] do
      assert_raise ArgumentError, ~r/#{key}/, fn -> options([{key, value}]) end
    end

    assert_raise ArgumentError, ~r/stream_timeout/, fn -> options(stream_timeout: 3_600_001) end
  end

  @follow "/containers/web/logs?stdout=1&follow=1"

  test "a flowing follow outlives the ordinary limit and ends with the engine" do
    conn = call("GET", @follow, @lines, stream_timeout: 5 * @tick, follow_timeout: 5_000)
    assert conn.resp_body == String.duplicate("line\n", @lines)
    assert_received :engine_closed
  end

  test "a flowing response is cut at the limit of its route" do
    for {target, limits} <- [
          # Only the ordinary limit is set, as before these options.
          {@follow, [stream_timeout: 5 * @tick]},
          # A finite read does not get the follow limit.
          {"/containers/web/logs?stdout=1", [stream_timeout: 5 * @tick, follow_timeout: 5_000]},
          # A follow is bounded too.
          {@follow, [follow_timeout: 5 * @tick]}
        ] do
      TelemetryCapture.attach()
      started = now()

      assert_raise RuntimeError, ~r/ended before completion/, fn ->
        call("GET", target, :endless, limits)
      end

      assert (now() - started) in (4 * @tick)..2_000
      assert %{stop: {_, %{outcome: :sent, reason: :backend_closed}}} = assert_exchange()
      assert_received :engine_closed
    end
  end

  test "a create without an answer ends at the ordinary limit and is sent once" do
    started = now()

    conn =
      call("POST", "/containers/create", :silent,
        stream_timeout: 5 * @tick,
        follow_timeout: 60_000,
        transfer_timeout: 60_000
      )

    assert conn.status == 502
    assert now() - started < 2_000
    assert_received :dialed
    refute_received :dialed
  end

  test "cancelling a peer ends a follow with most of its limit left" do
    registry = :"lifetime_relays_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: registry})
    peer = {context(:endless), self()}
    options = options(relay_registry: registry, follow_timeout: 86_400_000)

    listener =
      CowboyFixture.start_teals(%{
        host: EngineFixture.AllowHost,
        host_peer: peer,
        relay_registry: registry,
        fallback: {Elixir.Plug.Cowboy.Handler, {PeerRouter, {options, peer}}}
      })

    socket = CowboyFixture.connect_tls(listener)
    :ok = :ssl.send(socket, "GET #{@follow} HTTP/1.1\r\nHost: docker\r\n\r\n")
    {head, _} = CowboyFixture.recv_head(:ssl, socket)
    assert head =~ "HTTP/1.1 200 OK"

    started = now()
    assert {:ok, 1} = Relays.cancel(registry, peer)
    refute read_until_closed(socket, "") =~ "\r\n0\r\n\r\n"
    assert now() - started < 5_000
  end

  defp read_until_closed(socket, acc) do
    case :ssl.recv(socket, 0, 5_000) do
      {:ok, bytes} ->
        read_until_closed(socket, acc <> bytes)

      {:error, reason} ->
        assert reason != :timeout
        acc
    end
  end

  defp timeout(method, target, options),
    do: method |> Test.conn(target) |> Plug.response_timeout(options)

  defp options(options), do: Plug.init([host: EngineFixture.AllowHost] ++ options)

  defp call(method, target, script, limits) do
    method
    |> Test.conn(target, if(method == "POST", do: "{}", else: ""))
    |> Conn.put_private(:opsmaru_containers_peer, {context(script), self()})
    |> Plug.call(options(limits))
  end

  defp context(script) do
    client = %Incus{
      connection: Incus.Connection.unix!("/unused", owner: :fixture, project: "fixtures"),
      context: Incus.Context.new!(owner: :fixture, identity: :host, ready?: fn -> true end),
      server: nil
    }

    target = %Target{client: client, instance: "engine"}

    %Context{
      identity: :verified_peer,
      dialer: {TickingEngine, {self(), script}},
      target: target,
      ready?: true,
      capabilities: %Capabilities{
        target: target,
        minimum: "1.40",
        maximum: "1.57",
        expires_at: now() + 5_000
      }
    }
  end

  defp now, do: System.monotonic_time(:millisecond)
end
