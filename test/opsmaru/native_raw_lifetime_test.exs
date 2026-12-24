defmodule Opsmaru.Containers.Native.RawLifetimeTest do
  # Native raw streams through the same-listener Cowboy handler, with an open
  # limit (admission plus dial) far below the stream limit. Fixtures only: a
  # scripted Incus, and the real Incus client against a local listener.
  use ExUnit.Case, async: true

  alias Opsmaru.Containers.Native.{Attach, Container, LogRecord, RunRecord, Target}
  alias Opsmaru.Containers.Native.Incus, as: NativeIncus
  alias Opsmaru.Containers.TestSupport.{CowboyFixture, EngineFixture, ScriptedIncus}
  alias Opsmaru.Incus

  @admission 700
  @dial 300
  @open @admission + @dial
  @past_open @open + 500

  @log "/.opsmaru/logs/0000000001.log"
  @multiplexed "application/vnd.docker.multiplexed-stream"

  defmodule ExecIncus do
    @moduledoc false
    # Just enough Incus for one exec: the accepted operation, its channels and
    # its exit, which stays pending until the test sets `done`. A channel
    # sends whatever the test sends it.
    @behaviour :cowboy_websocket

    @operation "/1.0/operations/6f1c0a52-0000-4000-8000-000000000001"

    @impl true
    def init(%{path: @operation <> "/websocket", qs: qs} = request, {observer, _}),
      do: {:cowboy_websocket, request, {observer, URI.decode_query(qs)["secret"]}}

    def init(%{path: @operation} = request, {observer, done}) do
      send(observer, :exit_read)

      metadata =
        if :atomics.get(done, 1) == 1,
          do: operation(200, %{"return" => 7}),
          else: operation(103, %{})

      reply(request, 200, "sync", metadata, observer)
    end

    def init(request, {observer, _}) do
      fds = Map.new(["0", "1", "2", "control"], &{&1, "secret-" <> &1})
      reply(request, 202, "async", operation(103, %{"fds" => fds}), observer)
    end

    @impl true
    def websocket_init({observer, secret} = state) do
      send(observer, {:channel, secret, self()})
      {:ok, state}
    end

    @impl true
    def websocket_handle(_, state), do: {:ok, state}

    @impl true
    def websocket_info({:output, bytes}, state), do: {:reply, {:binary, bytes}, state}
    def websocket_info(_, state), do: {:ok, state}

    defp reply(request, status, type, metadata, observer) do
      body =
        Jason.encode!(%{
          "type" => type,
          "status" => metadata["status"],
          "status_code" => if(type == "async", do: 100, else: 200),
          "operation" => if(type == "async", do: @operation, else: ""),
          "error_code" => 0,
          "error" => "",
          "metadata" => metadata
        })

      headers = %{"content-type" => "application/json"}
      {:ok, :cowboy_req.reply(status, headers, body, request), observer}
    end

    defp operation(code, metadata) do
      %{
        "id" => Path.basename(@operation),
        "class" => "websocket",
        "description" => "Executing command",
        "created_at" => "2026-12-25T00:00:00Z",
        "updated_at" => "2026-12-25T00:00:00Z",
        "status" => if(code == 200, do: "Success", else: "Running"),
        "status_code" => code,
        "resources" => %{},
        "metadata" => metadata,
        "may_cancel" => false,
        "err" => "",
        "location" => "none"
      }
    end
  end

  describe "a native raw stream outlives the open limit" do
    test "attached exec keeps both directions and records its exit" do
      job = job(%{session: %{echo: true, exit: 7}})
      {client, head, ""} = start_exec(job)
      assert head =~ @multiplexed

      assert echo(client, "early") == [{1, "early"}]
      Process.sleep(@past_open)
      assert echo(client, "late") == [{1, "late"}]

      :ok = :gen_tcp.shutdown(client, :write)
      assert until_closed(client) == {"", :closed}
      assert %{"Running" => false, "ExitCode" => 7} = exec_record(job)
    end

    test "output-only attach keeps delivering log records" do
      job = job(%{init: "unqualified", log: ["old\n"]})
      {client, head, ""} = attach(job, "stream=1&stdout=1")
      assert head =~ @multiplexed

      append(job, "early\n")
      assert frame(client) == [{1, "early\n"}]
      Process.sleep(@past_open)
      append(job, "late\n")
      assert frame(client) == [{1, "late\n"}]
    end

    test "interactive attach keeps both directions" do
      job = job(%{init: attach_digest(), open_stdin: true, session: %{echo: true}})
      {client, _, ""} = attach(job, "stream=1&stdin=1&stdout=1")

      assert echo(client, "early") == [{1, "early"}]
      Process.sleep(@past_open)
      assert echo(client, "late") == [{1, "late"}]
    end

    test "interactive attach may wait longer than the open limit for its start" do
      job =
        job(%{
          init: attach_digest(),
          open_stdin: true,
          status: "Stopped",
          session: %{echo: true}
        })

      {client, _, ""} = attach(job, "stream=1&stdin=1&stdout=1")
      Process.sleep(@past_open)

      %{native: native, container: container} = job

      assert {:ok, {_, _, 1} = ticket} =
               Attach.prepare(native, container, :missing, now() + 1_000)

      Attach.complete_start(ticket, true)
      assert echo(client, "started") == [{1, "started"}]
    end
  end

  describe "the limits still end what they bound" do
    test "each native raw stream ends at the stream limit" do
      limit = 1_400

      for {options, open} <- [
            {%{session: %{echo: true}}, &start_exec/2},
            {%{init: "unqualified", log: []}, &attach(&1, "stream=1&stdout=1", &2)},
            {%{init: attach_digest(), open_stdin: true, session: %{echo: true}},
             &attach(&1, "stream=1&stdin=1&stdout=1", &2)}
          ] do
        started = now()
        {client, _, ""} = open.(job(options), stream_timeout: limit)
        assert {"", _} = until_closed(client)
        assert (now() - started) in limit..(limit + 1_500)
        if options[:session], do: assert_receive({:incus, :session_close}, 1_000)
      end
    end

    test "an exec Incus does not open is refused at the open limit and sent once" do
      job = job(%{session: fn _, _ -> Process.sleep(:infinity) end})
      started = now()
      {socket, request} = exec_request(job, [])
      :ok = :gen_tcp.send(socket, request)
      assert {status, _, _} = CowboyFixture.recv_response(:gen_tcp, socket)
      assert status in [500, 502]
      assert now() - started < @open + 1_500
      assert_received {:incus, {:exec_session, _, _}}
      refute_received {:incus, {:exec_session, _, _}}
    end
  end

  test "exec channels live until the stream deadline, not the connection's limit" do
    {client, done} = exec_client(timeout: 1_000, stream_timeout: 200)
    day = 86_400_000

    assert {:ok, session} = NativeIncus.exec_session(client, "oc-job", body(), now() + day)
    assert_receive {:channel, "secret-1", stdout}
    Process.sleep(500)
    send(stdout, {:output, "late"})
    assert {:ok, "late"} = NativeIncus.session_output(session, "1", 1_000)

    # No hour cap either, on the channels or on the exit read after them.
    connection = session.operation.client.connection
    assert connection.stream_timeout in (day - 60_000)..day
    assert connection.request_context == nil
    :atomics.put(done, 1, 1)
    assert {:ok, 7} = NativeIncus.session_exit(session, now() + 1_000)
    assert :ok = NativeIncus.session_close(session)
  end

  test "the exit of a process that outlives its output is polled ever more slowly" do
    {client, done} = exec_client(timeout: 1_000, stream_timeout: 60_000)
    assert {:ok, session} = NativeIncus.exec_session(client, "oc-job", body(), now() + 60_000)
    exit = Task.async(fn -> NativeIncus.session_exit(session, now() + 60_000) end)

    # At 0, 50, 150, 350, 750 and 1,550 ms, not every 50 ms.
    assert Task.yield(exit, 2_000) == nil
    assert count(:exit_read) in 4..6
    :atomics.put(done, 1, 1)
    assert Task.await(exit) == {:ok, 7}
    NativeIncus.session_close(session)
  end

  test "exec channels end at a deadline below the connection's limit" do
    {client, _} = exec_client(timeout: 1_000, stream_timeout: 60_000)
    assert {:ok, session} = NativeIncus.exec_session(client, "oc-job", body(), now() + 400)
    Process.sleep(700)
    assert {:error, _} = NativeIncus.session_output(session, "1", 50)
    assert {:error, :deadline} = NativeIncus.exec_session(client, "oc-job", body(), now() - 1)
  end

  # -- Fixtures ------------------------------------------------------------------

  # One native container named `job` with one stored exec, and its host context.
  defp job(options) do
    options =
      Map.merge(
        %{init: "unqualified", open_stdin: false, status: "Running", session: %{}, log: []},
        options
      )

    id = Container.new_id()
    exec_id = Container.new_id()
    instance = Container.instance_name(id)

    keys =
      %{
        id: id,
        name: "job",
        created: DateTime.from_unix!(100),
        image_id: "sha256:" <> String.duplicate("b", 64),
        image_ref: "busybox",
        labels: %{},
        config: %{"Config" => %{"Tty" => false, "OpenStdin" => options.open_stdin}},
        init: options.init,
        autoremove: false
      }
      |> Container.keys()
      |> Map.put(Container.exec_key(exec_id), Jason.encode!(stored_exec(exec_id)))

    source = %{"name" => instance, "status" => options.status, "config" => keys}
    files = %{{instance, @log} => LogRecord.magic() <> records(options.log)}

    files =
      if options.status == "Running",
        do: Map.put(files, {instance, RunRecord.path()}, run_record()),
        else: files

    script = options.session
    session = if is_function(script), do: script, else: fn _, _ -> script end
    native = ScriptedIncus.target(instances: [source], files: files, session: session)
    {:ok, container} = Container.from_instance(source)

    context = EngineFixture.context(EngineFixture.start())
    target = %{context.target | native: native}
    capabilities = %{context.capabilities | target: target}

    %{
      context: %{context | target: target, capabilities: capabilities},
      native: native,
      container: container,
      exec_id: exec_id
    }
  end

  defp stored_exec(id) do
    %{
      "ID" => id,
      "Cmd" => ["cat"],
      "Env" => [],
      "User" => "",
      "WorkingDir" => "",
      "Tty" => false,
      "ConsoleSize" => nil,
      "AttachStdin" => true,
      "AttachStdout" => true,
      "AttachStderr" => true,
      "DetachKeys" => "",
      "Created" => "2026-12-25T00:00:00Z",
      "Started" => false,
      "Running" => false,
      "ExitCode" => nil,
      "Operation" => nil
    }
  end

  defp run_record do
    Jason.encode!(%{
      "version" => 2,
      "run" => 1,
      "pid" => 18,
      "started_at" => "2026-12-25T00:00:00Z"
    })
  end

  defp exec_record(%{native: native, container: container, exec_id: id}) do
    {:ok, row, _} = ScriptedIncus.get_instance(native.client, container.instance, now() + 1_000)
    Jason.decode!(row["config"][Container.exec_key(id)])
  end

  defp append(%{native: native, container: %{instance: instance}}, line) do
    ScriptedIncus.update(native, fn state ->
      current = Map.fetch!(state.files, {instance, @log})
      ScriptedIncus.put_file(state, instance, @log, current <> records([line]))
    end)
  end

  defp records(lines) do
    Enum.map_join(lines, fn line ->
      LogRecord.encode(%LogRecord{stream: :stdout, run: 1, time: 1, data: line})
    end)
  end

  defp attach_digest do
    digest = "70c9c4f081a048a3898d794463a7fb9495a4076d3c69d46ce8b789f79bc50eec"
    assert Target.attach_supported?(digest)
    digest
  end

  defp exec_client(limits) do
    socket = Path.join(System.tmp_dir!(), "ex-#{System.unique_integer([:positive])}.sock")
    ref = {__MODULE__, make_ref()}
    done = :atomics.new(1, [])
    dispatch = :cowboy_router.compile([{:_, [{:_, ExecIncus, {self(), done}}]}])
    transport = %{num_acceptors: 1, socket_opts: [ip: {:local, to_charlist(socket)}, port: 0]}
    {:ok, _} = :cowboy.start_clear(ref, transport, %{env: %{dispatch: dispatch}})

    on_exit(fn ->
      :cowboy.stop_listener(ref)
      File.rm(socket)
    end)

    client = %Incus{
      connection: Incus.Connection.unix!(socket, [owner: :fixture, project: "native"] ++ limits),
      context: Incus.Context.new!(owner: :fixture, identity: :host, ready?: fn -> true end),
      server: nil
    }

    {client, done}
  end

  defp count(message) do
    receive do
      ^message -> 1 + count(message)
    after
      0 -> 0
    end
  end

  defp body do
    %{"command" => ["cat"], "interactive" => false, "wait-for-websocket" => true}
  end

  # -- Client --------------------------------------------------------------------

  defp start_exec(job, limits \\ []), do: job |> exec_request(limits) |> upgrade()

  defp exec_request(job, limits),
    do: request(job, "/exec/#{job.exec_id}/start", ~s({"Detach":false,"Tty":false}), limits)

  defp attach(job, query, limits \\ []),
    do: job |> request("/containers/job/attach?" <> query, "", limits) |> upgrade()

  defp request(job, target, body, limits) do
    limits =
      Keyword.merge(
        [admission_timeout: @admission, dial_timeout: @dial, stream_timeout: 10_000],
        limits
      )

    options = CowboyFixture.handler_opts(EngineFixture.AllowHost, job.context, self(), limits)
    socket = options |> CowboyFixture.start_clear() |> CowboyFixture.connect_tcp()

    {socket,
     "POST /v1.57#{target} HTTP/1.1\r\nHost: docker\r\nConnection: Upgrade\r\nUpgrade: tcp\r\n" <>
       "Content-Type: application/json\r\nContent-Length: #{byte_size(body)}\r\n\r\n" <> body}
  end

  defp upgrade({socket, request}) do
    :ok = :gen_tcp.send(socket, request)
    {head, rest} = CowboyFixture.recv_head(:gen_tcp, socket)
    assert head =~ "HTTP/1.1 101 "
    {socket, head, rest}
  end

  defp echo(socket, bytes) do
    :ok = :gen_tcp.send(socket, bytes)
    frame(socket)
  end

  defp frame(socket) do
    with {:ok, <<stream, 0, 0, 0, size::32>>} <- :gen_tcp.recv(socket, 8, 2_000),
         {:ok, bytes} <- :gen_tcp.recv(socket, size, 2_000),
         do: [{stream, bytes}]
  end

  defp until_closed(socket, acc \\ "") do
    case :gen_tcp.recv(socket, 0, 5_000) do
      {:ok, bytes} -> until_closed(socket, acc <> bytes)
      {:error, reason} -> {acc, reason}
    end
  end

  defp now, do: System.monotonic_time(:millisecond)
end
