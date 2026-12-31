defmodule Opsmaru.Containers.Native.LogsTest do
  use ExUnit.Case, async: true

  alias Elixir.Plug.{Conn, Test}
  alias Opsmaru.Containers.Docker.{Plug, Raw, Relays}
  alias Opsmaru.Containers.Native.{Container, LogRecord, Logs}
  alias Opsmaru.Containers.TestSupport.{CowboyFixture, EngineFixture, ScriptedIncus}
  alias Opsmaru.Containers.Transport.Stream

  @web "aaaa1111" <> String.duplicate("1", 56)
  @job "bbbb2222" <> String.duplicate("2", 56)
  @quiet "cccc3333" <> String.duplicate("3", 56)
  @web_instance "oc-aaaa11111111"
  @job_instance "oc-bbbb22222222"
  @record "/.opsmaru/state/run.json"
  @t 1_795_000_000_000_000_000
  # How long a follow may take to open its SFTP session. Most requests here
  # live for 5 seconds, so a follow that starts this late can still finish.
  @open_within 3_000

  defmodule Socket do
    @moduledoc false
    @behaviour Opsmaru.Containers.Transport.Stream

    @impl true
    def recv(socket, _limit, deadline) do
      case :gen_tcp.recv(socket, 0, max(deadline - System.monotonic_time(:millisecond), 1)) do
        {:ok, bytes} -> {:ok, bytes}
        {:error, :closed} -> :eof
        error -> error
      end
    end

    @impl true
    def send(socket, bytes, _deadline), do: :gen_tcp.send(socket, bytes)

    @impl true
    def shutdown_write(socket, _deadline), do: :gen_tcp.shutdown(socket, :write)

    @impl true
    def close(socket), do: :gen_tcp.close(socket)
  end

  defmodule PeerRouter do
    @moduledoc false
    # The host's Plug pipeline: it sets the peer and serves Docker HTTP.
    def init(opts), do: opts

    def call(conn, {plug_opts, peer}) do
      conn
      |> Conn.put_private(:opsmaru_containers_peer, peer)
      |> Plug.call(plug_opts)
    end
  end

  defmodule HeldHeadRouter do
    @moduledoc false
    # Like PeerRouter, with a `before_send` that reports the request and
    # holds its response head until the test says `:go`.
    def init(opts), do: opts

    def call(conn, {plug_opts, peer, test}) do
      conn
      |> Conn.put_private(:opsmaru_containers_peer, peer)
      |> Conn.register_before_send(fn conn ->
        send(test, {:before_send, self()})

        receive do
          :go -> conn
        end
      end)
      |> Plug.call(plug_opts)
    end
  end

  setup do
    engine = EngineFixture.start()

    native =
      ScriptedIncus.target(
        instances: [
          instance(@web, "web", "Stopped", %{}),
          instance(@job, "job", "Stopped", %{}),
          instance(@quiet, "quiet", "Stopped", %{"LogConfig" => %{"Type" => "none"}})
        ],
        files: %{
          {@web_instance, log(1)} =>
            file([
              rec(:stdout, 1, @t, "one\n"),
              rec(:stderr, 1, @t + 1_000_000_000, "two\n")
            ]),
          {@web_instance, log(2)} => file([rec(:stdout, 1, @t + 2_500_000_000, "three\n")]),
          {@web_instance, @record} => run_record(1, 0)
        }
      )

    context = EngineFixture.context(engine)
    target = %{context.target | native: native}
    context = %{context | target: target, capabilities: %{context.capabilities | target: target}}
    %{context: context, native: native}
  end

  describe "logs" do
    test "streams every record across files as Docker's multiplexed stream", %{
      context: context
    } do
      conn = logs(context, "web", "stdout=1&stderr=1")
      assert conn.status == 200

      assert Conn.get_resp_header(conn, "content-type") == [
               "application/vnd.docker.multiplexed-stream"
             ]

      assert frames(conn.resp_body) == [{1, "one\n"}, {2, "two\n"}, {1, "three\n"}]
      assert_received {:incus, {:sftp_open, @web_instance}}
      assert_received {:incus, {:sftp_close, @web_instance}}
    end

    test "selects streams and prefixes RFC 3339 timestamps with nine digits", %{
      context: context
    } do
      assert frames(logs(context, "web", "stderr=1").resp_body) == [{2, "two\n"}]

      assert frames(logs(context, "web", "stdout=1&timestamps=1").resp_body) == [
               {1, Logs.timestamp(@t) <> " one\n"},
               {1, Logs.timestamp(@t + 2_500_000_000) <> " three\n"}
             ]

      assert Logs.timestamp(@t + 5) =~ ~r/\A\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.000000005Z\z/
    end

    test "TTY records are raw stdout, including timestamped and empty slices", %{
      context: context,
      native: native
    } do
      tty_job(native, "Stopped", run_record(1, 0))

      conn = logs(context, "job", "stdout=1&stderr=1")
      assert conn.status == 200
      assert Conn.get_resp_header(conn, "content-type") == ["application/vnd.docker.raw-stream"]
      assert conn.resp_body == "terminal\r\n"

      selected = logs(context, "job", "stdout=1&timestamps=1&tail=1")
      assert selected.resp_body == Logs.timestamp(@t) <> " terminal\r\n"

      empty = logs(context, "job", "stderr=1")
      assert empty.status == 200
      assert Conn.get_resp_header(empty, "content-type") == ["application/vnd.docker.raw-stream"]
      assert empty.resp_body == ""
    end

    test "legacy non-TTY media type still carries multiplexed frames", %{context: context} do
      for version <- ["1.40", "1.41", "1.42"] do
        expected =
          if version == "1.42",
            do: "application/vnd.docker.multiplexed-stream",
            else: "application/vnd.docker.raw-stream"

        conn = logs(context, "web", "stderr=1", version)
        assert conn.status == 200
        assert Conn.get_resp_header(conn, "content-type") == [expected]
        assert frames(conn.resp_body) == [{2, "two\n"}]
      end
    end

    test "filters by since and until, and tails records from the end", %{context: context} do
      seconds = div(@t, 1_000_000_000)

      assert frames(logs(context, "web", "stdout=1&stderr=1&since=#{seconds + 1}").resp_body) ==
               [{2, "two\n"}, {1, "three\n"}]

      assert frames(logs(context, "web", "stdout=1&stderr=1&until=#{seconds}.5").resp_body) ==
               [{1, "one\n"}]

      assert frames(logs(context, "web", "stdout=1&stderr=1&tail=2").resp_body) ==
               [{2, "two\n"}, {1, "three\n"}]

      # The tail counts records of both streams, then the stream filter applies.
      assert frames(logs(context, "web", "stdout=1&tail=2").resp_body) == [{1, "three\n"}]
      assert frames(logs(context, "web", "stdout=1&stderr=1&tail=0").resp_body) == []

      assert frames(logs(context, "web", "stdout=1&stderr=1&tail=all").resp_body) |> length() ==
               3
    end

    test "a position older than the oldest kept file continues from the oldest", %{
      context: context,
      native: native
    } do
      ScriptedIncus.update(native, fn state ->
        %{state | files: Map.delete(state.files, {@web_instance, log(1)})}
      end)

      assert frames(logs(context, "web", "stdout=1&stderr=1").resp_body) == [{1, "three\n"}]
    end

    test "refuses details, the none driver, no stream and malformed logs", %{
      context: context,
      native: native
    } do
      assert {400, ~s({"message":"native engine cannot honour: details"})} =
               status(logs(context, "web", "stdout=1&details=1"))

      assert {501, ~s({"message":"configured logging driver does not support reading"})} =
               status(logs(context, "quiet", "stdout=1"))

      assert {400, ~s({"message":"Bad parameters: you must choose at least one stream"})} =
               status(logs(context, "web", ""))

      assert {400, _} = status(logs(context, "web", "stdout=1&since=yesterday"))

      ScriptedIncus.update(native, &ScriptedIncus.put_file(&1, @web_instance, log(1), "JUNK"))

      assert {500, ~s({"message":"native engine: the logs of container #{@web} are malformed"})} ==
               status(logs(context, "web", "stdout=1"))
    end

    test "follow reads while the instance runs, then once more after it stops", %{
      context: context,
      native: native
    } do
      ScriptedIncus.update(native, &ScriptedIncus.put_status(&1, @web_instance, "Running"))
      task = Task.async(fn -> logs(context, "web", "stdout=1&stderr=1&follow=1") end)
      await_open(task, @web_instance)
      assert Task.yield(task, 350) == nil

      append(native, @web_instance, log(2), [rec(:stdout, 1, @t + 3_000_000_000, "four\n")])
      Process.sleep(350)

      # Written in the instant before the exit: only the read after the stop sees it.
      ScriptedIncus.update(native, fn state ->
        state
        |> put_log(@web_instance, log(3), file([rec(:stderr, 1, @t + 4_000_000_000, "five\n")]))
        |> ScriptedIncus.put_status(@web_instance, "Stopped")
      end)

      conn = Task.await(task)

      assert frames(conn.resp_body) == [
               {1, "one\n"},
               {2, "two\n"},
               {1, "three\n"},
               {1, "four\n"},
               {2, "five\n"}
             ]

      # One more session after the one awaited above.
      opens = for {:incus, {:sftp_open, @web_instance}} <- messages(), do: :open
      assert length(opens) == 1
    end

    test "the last read may take until the deadline, its opening a minute", %{
      context: context,
      native: native
    } do
      ScriptedIncus.update(native, &ScriptedIncus.put_status(&1, @web_instance, "Running"))
      hour = 3_600_000

      task =
        Task.async(fn ->
          logs(context, "web", "stdout=1&follow=1", nil, stream_timeout: hour)
        end)

      await_open(task, @web_instance)
      assert_receive {:incus, {:sftp_limits, @web_instance, first}}, 1_000
      ScriptedIncus.update(native, &ScriptedIncus.put_status(&1, @web_instance, "Stopped"))
      assert Task.await(task).status == 200

      assert_received {:incus, {:sftp_limits, @web_instance, last}}
      assert first.opening == first.lifetime
      assert last.opening in 50_000..60_000
      assert last.lifetime in (hour - 60_000)..hour
    end

    test "a repeated key takes its first value, as the request's limit does", %{
      context: context,
      native: native
    } do
      ScriptedIncus.update(native, &ScriptedIncus.put_status(&1, @web_instance, "Running"))

      # Follows nothing, so it answers while the container still runs.
      conn = logs(context, "web", "stdout=1&stdout=0&follow=0&follow=1")
      assert frames(conn.resp_body) == [{1, "one\n"}, {1, "three\n"}]

      task = Task.async(fn -> logs(context, "web", "stdout=1&follow=1&follow=0") end)
      assert Task.yield(task, 500) == nil
      ScriptedIncus.update(native, &ScriptedIncus.put_status(&1, @web_instance, "Stopped"))
      assert frames(Task.await(task).resp_body) == [{1, "one\n"}, {1, "three\n"}]
    end

    test "following a TTY streams raw bytes through exit", %{context: context, native: native} do
      tty_job(native, "Running", restart_record(1, nil, false))
      task = Task.async(fn -> logs(context, "job", "stdout=1&stderr=1&follow=1") end)

      await_open(task, @job_instance)
      assert Task.yield(task, 0) == nil
      append(native, @job_instance, log(1), [rec(:stdout, 1, @t + 1, "after\r\n")])
      ScriptedIncus.update(native, &ScriptedIncus.put_status(&1, @job_instance, "Stopped"))

      conn = Task.await(task)
      assert conn.status == 200
      assert Conn.get_resp_header(conn, "content-type") == ["application/vnd.docker.raw-stream"]
      assert conn.resp_body == "terminal\r\nafter\r\n"
    end

    test "follow closes its session once the run finishes, before the instance stops", %{
      context: context,
      native: native
    } do
      # A held SFTP session keeps Incus from completing the stop.
      ScriptedIncus.update(native, fn state ->
        state
        |> ScriptedIncus.put_file(@web_instance, @record, run_record(2, nil))
        |> ScriptedIncus.put_status(@web_instance, "Running")
      end)

      task = Task.async(fn -> logs(context, "web", "stdout=1&follow=1") end)
      await_open(task, @web_instance)
      assert Task.yield(task, 350) == nil

      ScriptedIncus.update(native, fn state ->
        state
        |> put_log(@web_instance, log(3), file([rec(:stdout, 2, @t + 4_000_000_000, "last\n")]))
        |> ScriptedIncus.put_file(@web_instance, @record, run_record(2, 0))
      end)

      Process.sleep(500)
      assert Task.yield(task, 0) == nil
      held = messages()
      assert {:incus, {:sftp_close, @web_instance}} in held
      refute {:incus, {:sftp_open, @web_instance}} in held

      ScriptedIncus.update(native, &ScriptedIncus.put_status(&1, @web_instance, "Stopped"))
      conn = Task.await(task)

      assert frames(conn.resp_body) == [{1, "one\n"}, {1, "three\n"}, {1, "last\n"}]
    end

    test "follow streams both child runs through backoff and closes at the final exit", %{
      context: context,
      native: native
    } do
      host = %{"RestartPolicy" => %{"Name" => "on-failure", "MaximumRetryCount" => 1}}

      ScriptedIncus.update(native, fn state ->
        %{
          state
          | instances:
              Enum.map(state.instances, fn
                %{"name" => @web_instance} -> instance(@web, "web", "Running", host)
                other -> other
              end)
        }
        |> ScriptedIncus.put_file(@web_instance, @record, restart_record(1, nil, false))
      end)

      task = Task.async(fn -> logs(context, "web", "stdout=1&follow=1") end)
      await_open(task, @web_instance)

      ScriptedIncus.update(
        native,
        &ScriptedIncus.put_file(&1, @web_instance, @record, restart_record(1, 7, true))
      )

      assert Task.yield(task, 350) == nil
      refute_received {:incus, {:sftp_close, @web_instance}}

      ScriptedIncus.update(native, fn state ->
        state
        |> put_log(@web_instance, log(3), file([rec(:stdout, 2, @t + 3_000_000_000, "retry\n")]))
        |> ScriptedIncus.put_file(@web_instance, @record, restart_record(2, 0, false))
      end)

      assert_receive {:incus, {:sftp_close, @web_instance}}, 1_500
      assert Task.yield(task, 0) == nil
      ScriptedIncus.update(native, &ScriptedIncus.put_status(&1, @web_instance, "Stopped"))

      assert frames(Task.await(task).resp_body) == [{1, "one\n"}, {1, "three\n"}, {1, "retry\n"}]
    end

    @tag :capture_log
    test "a cancelled follow over Plug.Cowboy ends after its records, with no terminating chunk",
         %{context: context, native: native} do
      ScriptedIncus.update(native, &ScriptedIncus.put_status(&1, @web_instance, "Running"))
      registry = :"native_logs_relays_#{System.unique_integer([:positive])}"
      start_supervised!({Registry, keys: :duplicate, name: registry})
      key = {context, self()}

      plug_opts =
        Plug.init(host: EngineFixture.AllowHost, relay_registry: registry, stream_timeout: 5_000)

      listener =
        CowboyFixture.start_tls(%{
          host: EngineFixture.AllowHost,
          host_peer: key,
          relay_registry: registry,
          fallback: {Elixir.Plug.Cowboy.Handler, {PeerRouter, {plug_opts, key}}}
        })

      socket = CowboyFixture.connect_tls(listener)

      :ok =
        :ssl.send(
          socket,
          "GET /v1.57/containers/web/logs?stdout=1&follow=1 HTTP/1.1\r\nHost: docker\r\n\r\n"
        )

      {head, rest} = CowboyFixture.recv_head(:ssl, socket)
      assert head =~ "HTTP/1.1 200 OK"
      assert head =~ ~r/\r\ntransfer-encoding: chunked/i

      # The records written so far arrive while the run continues.
      {written, rest} = recv_chunks(socket, rest, 2)
      assert frames(written) == [{1, "one\n"}, {1, "three\n"}]

      assert {:ok, 1} = Relays.cancel(registry, key)

      # The response ends where it is: no 403 after the 200, and no
      # terminating chunk, so a client reads it as truncated.
      {after_cancel, :closed} = read_until_closed(socket, rest)
      refute after_cancel =~ "403"
      refute after_cancel =~ "0\r\n\r\n"
      eventually(fn -> Relays.list(registry, key) == [] end)
    end

    @tag :capture_log
    test "a cancel while a follow's head is with before_send sends that head, never a 403",
         %{context: context, native: native} do
      ScriptedIncus.update(native, &ScriptedIncus.put_status(&1, @web_instance, "Running"))
      registry = :"native_logs_relays_#{System.unique_integer([:positive])}"
      start_supervised!({Registry, keys: :duplicate, name: registry})
      key = {context, self()}

      plug_opts =
        Plug.init(host: EngineFixture.AllowHost, relay_registry: registry, stream_timeout: 5_000)

      listener =
        CowboyFixture.start_tls(%{
          host: EngineFixture.AllowHost,
          host_peer: key,
          relay_registry: registry,
          fallback: {Elixir.Plug.Cowboy.Handler, {HeldHeadRouter, {plug_opts, key, self()}}}
        })

      socket = CowboyFixture.connect_tls(listener)

      :ok =
        :ssl.send(
          socket,
          "GET /v1.57/containers/web/logs?stdout=1&follow=1 HTTP/1.1\r\nHost: docker\r\n\r\n"
        )

      # The guard knows the request is responding; its head has not reached
      # Cowboy yet.
      assert_receive {:before_send, request}, 2_000
      [guard] = Relays.list(registry, key)
      cancel = Task.async(fn -> Relays.cancel(registry, key) end)

      eventually(fn ->
        Process.info(guard, :current_function) == {:current_function, {Relays, :end_request, 3}}
      end)

      send(request, :go)
      assert {:ok, 1} = Task.await(cancel)

      {head, rest} = CowboyFixture.recv_head(:ssl, socket)
      assert head =~ "HTTP/1.1 200 OK"
      refute head =~ "403"
      {_, :closed} = read_until_closed(socket, rest)
      refute Process.alive?(request)
    end

    test "follow on a stopped container answers what is written and ends", %{context: context} do
      conn = logs(context, "web", "stdout=1&follow=1")
      assert frames(conn.resp_body) == [{1, "one\n"}, {1, "three\n"}]
    end
  end

  describe "attach" do
    test "serves the next run's output from its first record", %{
      context: context,
      native: native
    } do
      ScriptedIncus.update(native, fn state ->
        state
        |> put_log(@job_instance, log(1), file([rec(:stdout, 1, @t, "old run\n")]))
        |> ScriptedIncus.put_file(@job_instance, @record, run_record(1, 0))
      end)

      assert {:upgrade, response, stream, ""} =
               attach(context, "job", "stream=1&stdout=1&stderr=1")

      assert response.status == 101

      assert {"content-type", "application/vnd.docker.multiplexed-stream"} in response.headers

      # The end of the logs was noted and the session closed before the start.
      assert_received {:incus, {:sftp_close, @job_instance}}

      # The run starts, prints and exits between two polls.
      ScriptedIncus.update(native, fn state ->
        state
        |> put_log(
          @job_instance,
          log(1),
          file([
            rec(:stdout, 1, @t, "old run\n"),
            rec(:stdout, 2, @t + 1, "hello\n"),
            rec(:stderr, 2, @t + 2, "world\n")
          ])
        )
        |> ScriptedIncus.put_file(@job_instance, @record, run_record(2, 0))
      end)

      assert frames(drain(stream)) == [{1, "hello\n"}, {2, "world\n"}]
    end

    test "follows a run that is already going until the instance stops", %{
      context: context,
      native: native
    } do
      ScriptedIncus.update(native, fn state ->
        state
        |> put_log(@job_instance, log(1), file([rec(:stdout, 1, @t, "before\n")]))
        |> ScriptedIncus.put_file(@job_instance, @record, run_record(1, nil))
        |> ScriptedIncus.put_status(@job_instance, "Running")
      end)

      assert {:upgrade, _, stream, ""} = attach(context, "job", "stream=1&stdout=1")

      append(native, @job_instance, log(1), [rec(:stdout, 1, @t + 1, "after\n")])
      Process.sleep(250)

      ScriptedIncus.update(native, fn state ->
        state
        |> ScriptedIncus.put_file(@job_instance, @record, run_record(1, 0))
        |> ScriptedIncus.put_status(@job_instance, "Stopped")
      end)

      assert frames(drain(stream)) == [{1, "after\n"}]
    end

    test "closes its session once the awaited run finishes, before the instance stops", %{
      context: context,
      native: native
    } do
      ScriptedIncus.update(native, fn state ->
        state
        |> put_log(@job_instance, log(1), file([rec(:stdout, 1, @t, "before\n")]))
        |> ScriptedIncus.put_file(@job_instance, @record, run_record(1, nil))
        |> ScriptedIncus.put_status(@job_instance, "Running")
      end)

      assert {:upgrade, _, stream, ""} = attach(context, "job", "stream=1&stdout=1")

      ScriptedIncus.update(native, fn state ->
        state
        |> put_log(
          @job_instance,
          log(1),
          file([rec(:stdout, 1, @t, "before\n"), rec(:stdout, 1, @t + 1, "after\n")])
        )
        |> ScriptedIncus.put_file(@job_instance, @record, run_record(1, 0))
      end)

      Process.sleep(500)

      # The reading session closed and none opened again while the instance runs.
      held = messages()

      sessions =
        for {:incus, {call, @job_instance}} <- held, call in [:sftp_open, :sftp_close], do: call

      assert :sftp_open in sessions
      assert List.last(sessions) == :sftp_close

      ScriptedIncus.update(native, &ScriptedIncus.put_status(&1, @job_instance, "Stopped"))
      assert frames(drain(stream)) == [{1, "after\n"}]
    end

    test "a closed attach ends its reader and session while the container stays quiet", %{
      context: context,
      native: native
    } do
      ScriptedIncus.update(native, fn state ->
        state
        |> put_log(@job_instance, log(1), file([rec(:stdout, 1, @t, "before\n")]))
        |> ScriptedIncus.put_file(@job_instance, @record, run_record(1, nil))
        |> ScriptedIncus.put_status(@job_instance, "Running")
      end)

      assert {:upgrade, _, stream, ""} = attach(context, "job", "stream=1&stdout=1")
      worker = :sys.get_state(stream.handle).state
      watch = Process.monitor(worker)

      # The reader holds a session while it follows the running container.
      Process.sleep(250)
      assert {:incus, {:sftp_open, @job_instance}} in messages()

      Stream.close(stream)
      assert_receive {:DOWN, ^watch, :process, ^worker, :normal}, 1_000

      sessions =
        for {:incus, {call, @job_instance}} <- messages(),
            call in [:sftp_open, :sftp_close],
            do: call

      assert List.last(sessions) == :sftp_close
    end

    test "output-only attach drains one child and ends while the retry keeps running", %{
      context: context,
      native: native
    } do
      host = %{"RestartPolicy" => %{"Name" => "always", "MaximumRetryCount" => 0}}

      ScriptedIncus.update(native, fn state ->
        state
        |> ScriptedIncus.put_instance(@job_instance, fn _ ->
          instance(@job, "job", "Running", host)
        end)
        |> put_log(@job_instance, log(1), file([rec(:stdout, 1, @t, "before\n")]))
        |> ScriptedIncus.put_file(@job_instance, @record, restart_record(1, nil, false))
      end)

      assert {:upgrade, _, stream, ""} = attach(context, "job", "stream=1&stdout=1")

      ScriptedIncus.update(native, fn state ->
        state
        |> put_log(
          @job_instance,
          log(1),
          file([
            rec(:stdout, 1, @t, "before\n"),
            rec(:stdout, 1, @t + 1, "original child\n"),
            rec(:stdout, 2, @t + 2, "retry child\n")
          ])
        )
        |> ScriptedIncus.put_file(@job_instance, @record, restart_record(2, nil, false))
      end)

      assert frames(drain(stream)) == [{1, "original child\n"}]

      assert {:ok, %{"status" => "Running"}} =
               ScriptedIncus.instance_state(native.client, @job_instance, deadline())

      Stream.close(stream)
    end

    test "a run recorded right after a stale stopped read does not end the attach", %{
      context: context,
      native: native
    } do
      ScriptedIncus.update(native, fn state ->
        state
        |> put_log(@job_instance, log(1), file([rec(:stdout, 1, @t, "old run\n")]))
        |> ScriptedIncus.put_file(@job_instance, @record, run_record(1, 0))
      end)

      assert {:upgrade, _, stream, ""} = attach(context, "job", "stream=1&stdout=1")

      # The start is in flight and reads as stopped; the run starts, prints
      # and exits right after that read.
      ScriptedIncus.update(native, fn state ->
        %{
          state
          | after_state: fn state ->
              %{state | after_state: & &1}
              |> put_log(
                @job_instance,
                log(1),
                file([rec(:stdout, 1, @t, "old run\n"), rec(:stdout, 2, @t + 1, "hello\n")])
              )
              |> ScriptedIncus.put_file(@job_instance, @record, run_record(2, 0))
              |> ScriptedIncus.put_status(@job_instance, "Running")
            end
        }
      end)

      refute until_end(stream, now() + 500) == :eof

      ScriptedIncus.update(native, &ScriptedIncus.put_status(&1, @job_instance, "Stopped"))
      early = for {:early, bytes} <- messages(), into: "", do: bytes
      assert frames(early <> drain(stream)) == [{1, "hello\n"}]
    end

    test "refuses stdin, logs and a request without stream", %{context: context} do
      for {query, refused} <- [
            {"stream=1&stdin=1&stdout=1", "stdin attach"},
            {"stream=1&logs=1&stdout=1", "attach logs"},
            {"stdout=1", "attach without stream"}
          ] do
        assert {:http, 501, _, body} = attach(context, "job", query)
        assert Jason.decode!(body) == %{"message" => "native engine cannot honour: " <> refused}
      end
    end

    test "the raw adapter relays attach to the client with half-close", %{
      context: context,
      native: native
    } do
      {:ok, listener} =
        :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, exit_on_close: false])

      {:ok, port} = :inet.port(listener)
      {:ok, client} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
      {:ok, server} = :gen_tcp.accept(listener)

      relay =
        Task.async(fn ->
          request = attach_request(context, "job", "stream=1&stdout=1")

          Raw.relay(EngineFixture.AllowHost, request, tcp_stream(server),
            admission_deadline: deadline(),
            deadline: deadline(),
            request_tail: ""
          )
        end)

      {:ok, head} = :gen_tcp.recv(client, 0, 2_000)
      assert head =~ "HTTP/1.1 101 UPGRADED"
      assert head =~ "content-type: application/vnd.docker.multiplexed-stream"

      # The client sends nothing and half-closes, as `docker run` does.
      :ok = :gen_tcp.shutdown(client, :write)

      ScriptedIncus.update(native, fn state ->
        state
        |> put_log(@job_instance, log(1), file([rec(:stdout, 1, @t, "hi\n")]))
        |> ScriptedIncus.put_file(@job_instance, @record, run_record(1, 0))
      end)

      assert frames(recv_all(client)) == [{1, "hi\n"}]
      assert {:relayed, :ok} = Task.await(relay)
    end
  end

  # -- Helpers --------------------------------------------------------------------

  defp tty_job(native, status, record) do
    job = instance(@job, "job", status, %{}, %{"Tty" => true})

    ScriptedIncus.update(native, fn state ->
      instances =
        Enum.map(state.instances, fn
          %{"name" => @job_instance} -> job
          other -> other
        end)

      %{state | instances: instances}
      |> put_log(@job_instance, log(1), file([rec(:stdout, 1, @t, "terminal\r\n")]))
      |> ScriptedIncus.put_file(@job_instance, @record, record)
    end)
  end

  defp logs(context, name, query, version \\ nil, limits \\ [stream_timeout: 5_000]) do
    prefix = if version, do: "/v" <> version, else: ""

    "GET"
    |> Test.conn(prefix <> "/containers/#{name}/logs?" <> query)
    |> Conn.put_private(:opsmaru_containers_peer, {context, self()})
    |> Plug.call(Plug.init([host: EngineFixture.AllowHost] ++ limits))
  end

  defp status(conn), do: {conn.status, conn.resp_body}

  # Waits until the follow in `task` opens its SFTP session. It has read the
  # instance's status and run by then, so the test may change them. A follow
  # that answers before that fails at once with its answer, and one that
  # crashes ends the linked test with its own reason.
  defp await_open(%Task{ref: ref, pid: pid}, instance) do
    receive do
      {:incus, {:sftp_open, ^instance}} ->
        :ok

      {^ref, conn} ->
        flunk("the follow ended before it opened SFTP: #{inspect(status(conn))}")
    after
      @open_within ->
        flunk("""
        the follow has not ended, nor opened SFTP within #{@open_within} ms
        process: #{inspect(Process.info(pid, [:status, :current_stacktrace]), pretty: true)}
        mailbox: #{inspect(messages(), pretty: true)}
        """)
    end
  end

  # Read `count` HTTP chunks; returns their joined data and what follows.
  defp recv_chunks(socket, buffer, count, acc \\ "")
  defp recv_chunks(_socket, buffer, 0, acc), do: {acc, buffer}

  defp recv_chunks(socket, buffer, count, acc) do
    with [size, rest] <- :binary.split(buffer, "\r\n"),
         size = String.to_integer(size, 16),
         <<data::binary-size(size), "\r\n", rest::binary>> <- rest do
      recv_chunks(socket, rest, count - 1, acc <> data)
    else
      _ ->
        {:ok, bytes} = :ssl.recv(socket, 0, 5_000)
        recv_chunks(socket, buffer <> bytes, count, acc)
    end
  end

  defp eventually(fun, attempts \\ 50) do
    cond do
      fun.() -> :ok
      attempts == 0 -> flunk("condition not met")
      true -> Process.sleep(20) && eventually(fun, attempts - 1)
    end
  end

  defp read_until_closed(socket, acc) do
    case :ssl.recv(socket, 0, 5_000) do
      {:ok, bytes} -> read_until_closed(socket, acc <> bytes)
      {:error, :closed} -> {acc, :closed}
      {:error, reason} -> {acc, reason}
    end
  end

  defp attach(context, name, query) do
    Raw.open(EngineFixture.AllowHost, attach_request(context, name, query),
      admission_deadline: deadline(),
      deadline: deadline()
    )
  end

  defp attach_request(context, name, query) do
    %{
      method: "POST",
      path: "/containers/#{name}/attach",
      query: query,
      peer: {127, 0, 0, 1},
      host_peer: {context, self()},
      headers: [{"upgrade", "tcp"}, {"connection", "Upgrade"}],
      body: ""
    }
  end

  # Reads until the stream ends or the deadline passes, keeping what it read
  # for a later `drain/1`, and returns how it stopped.
  defp until_end(stream, deadline) do
    case Stream.recv(stream, 65_536, deadline) do
      {:ok, bytes} ->
        send(self(), {:early, bytes})
        until_end(stream, deadline)

      other ->
        other
    end
  end

  defp now, do: System.monotonic_time(:millisecond)

  defp drain(stream, acc \\ "") do
    case Stream.recv(stream, 65_536, deadline()) do
      {:ok, bytes} -> drain(stream, acc <> bytes)
      :eof -> acc
    end
  end

  defp recv_all(socket, acc \\ "") do
    case :gen_tcp.recv(socket, 0, 3_000) do
      {:ok, bytes} -> recv_all(socket, acc <> bytes)
      {:error, :closed} -> acc
    end
  end

  defp tcp_stream(socket),
    do: %Stream{adapter: Socket, handle: socket}

  defp messages do
    receive do
      message -> [message | messages()]
    after
      0 -> []
    end
  end

  defp frames(<<stream, 0, 0, 0, size::32, data::binary-size(size), rest::binary>>),
    do: [{stream, data} | frames(rest)]

  defp frames(""), do: []

  defp log(number),
    do: "/.opsmaru/logs/" <> String.pad_leading(Integer.to_string(number), 10, "0") <> ".log"

  defp rec(stream, run, time, data),
    do: %LogRecord{stream: stream, run: run, time: time, data: data}

  defp file(records), do: LogRecord.magic() <> Enum.map_join(records, &LogRecord.encode/1)

  defp put_log(state, instance, path, content),
    do: ScriptedIncus.put_file(state, instance, path, content)

  defp append(native, instance, path, records) do
    ScriptedIncus.update(native, fn state ->
      current = Map.get(state.files, {instance, path}, LogRecord.magic())
      put_log(state, instance, path, current <> Enum.map_join(records, &LogRecord.encode/1))
    end)
  end

  defp run_record(run, code) do
    Jason.encode!(%{
      "version" => 1,
      "run" => run,
      "pid" => 5,
      "started_at" => "2026-11-27T10:00:00Z",
      "finished_at" => if(code, do: "2026-11-27T10:00:04Z"),
      "exit_code" => code,
      "signal" => nil,
      "oom_killed" => false,
      "error" => nil
    })
  end

  defp restart_record(run, code, restarting) do
    run_record(run, code)
    |> Jason.decode!()
    |> Map.merge(%{"version" => 2, "restarting" => restarting})
    |> Jason.encode!()
  end

  defp instance(id, name, status, host_config, config \\ %{}) do
    keys =
      Container.keys(%{
        id: id,
        name: name,
        created: DateTime.from_unix!(100),
        image_id: "sha256:" <> String.duplicate("b", 64),
        image_ref: "busybox",
        labels: %{},
        config: %{"Path" => "sh", "Args" => [], "Config" => config, "HostConfig" => host_config},
        init: "digest",
        autoremove: false
      })

    %{"name" => Container.instance_name(id), "status" => status, "config" => keys}
  end

  defp deadline, do: System.monotonic_time(:millisecond) + 4_000
end
