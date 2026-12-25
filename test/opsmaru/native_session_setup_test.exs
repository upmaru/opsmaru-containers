defmodule Opsmaru.Containers.Native.SessionSetupTest do
  @moduledoc false
  # Opening an exec, SFTP or event session with the real Incus client against
  # a backend that is slow to answer, on a connection that would wait 10
  # seconds for it.
  use ExUnit.Case, async: true

  alias Opsmaru.Containers.Native.Incus, as: NativeIncus
  alias Opsmaru.Incus
  alias Opsmaru.Incus.SFTP

  @setup 250
  # Enough for a busy machine to connect and get a first answer.
  @ample 1_000
  # Far below the connection's own limit, and generous for a busy machine.
  @late 5_000

  @operation "/1.0/operations/6f1c0a52-0000-4000-8000-000000000002"

  describe "a backend that takes the connection and never answers" do
    setup do
      %{client: client(serve(fn _socket -> Process.sleep(:infinity) end))}
    end

    test "an event session is given up at its deadline", %{client: client} do
      assert {:error, _} = timed(fn -> NativeIncus.subscribe(client, now() + @setup) end)
    end

    test "an exec session is given up at its deadline", %{client: client} do
      assert {:error, _} =
               timed(fn -> NativeIncus.exec_session(client, "c1", body(), now() + @setup) end)
    end

    test "an SFTP session is given up when its opening must end, however long it may live",
         %{client: client} do
      assert {:error, _} =
               timed(fn ->
                 NativeIncus.sftp_open(client, "c1", now() + @setup, now() + @setup)
               end)

      assert {:error, _} =
               timed(fn ->
                 NativeIncus.sftp_open(client, "c1", now() + 60_000, now() + @setup)
               end)
    end
  end

  test "an exec whose channels never open is given up at its deadline and sent once" do
    observer = self()

    client =
      client(
        serve(fn socket ->
          case request(socket) do
            "POST " <> _ ->
              send(observer, :exec_sent)
              :ok = :gen_tcp.send(socket, accepted_exec())

            "GET " <> _ ->
              send(observer, :channel_requested)
          end

          Process.sleep(:infinity)
        end)
      )

    assert {:error, _} =
             timed(fn -> NativeIncus.exec_session(client, "c1", body(), now() + @ample) end)

    assert_received :exec_sent
    refute_received :exec_sent
    assert_received :channel_requested
    refute_received :channel_requested
  end

  test "an SFTP session outlives its opening and the connection's limit, and ends at its deadline" do
    client = client(serve(&sftp/1), stream_timeout: @ample)
    opened = now()

    assert {:ok, session} =
             NativeIncus.sftp_open(client, "c1", opened + 3 * @ample, opened + @ample)

    Process.sleep(div(3 * @ample, 2))
    assert {:ok, %{}} = SFTP.extensions(session)

    monitor = Process.monitor(session.pid)
    assert_receive {:DOWN, ^monitor, :process, _, _}, @late
    assert (now() - opened) in (3 * @ample - 100)..@late
  end

  test "a session whose deadline has passed is never opened" do
    client = client("/unused.sock")

    for {deadline, open_by} <- [{now(), now() + 1_000}, {now() + 1_000, now()}] do
      assert {:error, :deadline} = NativeIncus.sftp_open(client, "c1", deadline, open_by)
    end

    assert {:error, :deadline} = NativeIncus.subscribe(client, now())
    assert {:error, :deadline} = NativeIncus.exec_session(client, "c1", body(), now())
  end

  defp timed(fun) do
    started = now()
    result = fun.()
    assert now() - started < @late, "took #{now() - started} ms"
    result
  end

  # Runs `handler` in a process of its own for every accepted connection.
  defp serve(handler) do
    path = Path.join(System.tmp_dir!(), "ss-#{System.unique_integer([:positive])}.sock")
    options = [:binary, active: false, ip: {:local, String.to_charlist(path)}]
    {:ok, listener} = :gen_tcp.listen(0, options)
    start_supervised!({Task, fn -> accept(listener, handler) end})

    on_exit(fn -> File.rm(path) end)
    :ok = :gen_tcp.controlling_process(listener, self())
    path
  end

  defp accept(listener, handler) do
    {:ok, socket} = :gen_tcp.accept(listener)
    worker = spawn_link(fn -> receive do: (:go -> handler.(socket)) end)
    :ok = :gen_tcp.controlling_process(socket, worker)
    send(worker, :go)
    accept(listener, handler)
  end

  defp request(socket, acc \\ "") do
    {:ok, bytes} = :gen_tcp.recv(socket, 0)
    acc = acc <> bytes
    if acc =~ "\r\n\r\n", do: acc, else: request(socket, acc)
  end

  # Incus's upgrade, then an SFTP server's version, and nothing more.
  defp sftp(socket) do
    assert request(socket) =~ ~r/upgrade: sftp/i

    :ok =
      :gen_tcp.send(
        socket,
        "HTTP/1.1 101 Switching Protocols\r\nUpgrade: sftp\r\nConnection: Upgrade\r\n\r\n"
      )

    {:ok, <<5::32, 1, _version::32>>} = :gen_tcp.recv(socket, 9)
    :ok = :gen_tcp.send(socket, <<5::32, 2, 3::32>>)
    Process.sleep(:infinity)
  end

  defp accepted_exec do
    fds = Map.new(["0", "1", "2", "control"], &{&1, "secret-" <> &1})

    body =
      Jason.encode!(%{
        "type" => "async",
        "status" => "Operation created",
        "status_code" => 100,
        "operation" => @operation,
        "error_code" => 0,
        "error" => "",
        "metadata" => %{
          "id" => Path.basename(@operation),
          "class" => "websocket",
          "description" => "Executing command",
          "created_at" => "2026-12-25T00:00:00Z",
          "updated_at" => "2026-12-25T00:00:00Z",
          "status" => "Running",
          "status_code" => 103,
          "resources" => %{},
          "metadata" => %{"fds" => fds},
          "may_cancel" => false,
          "err" => "",
          "location" => "none"
        }
      })

    "HTTP/1.1 202 Accepted\r\nContent-Type: application/json\r\n" <>
      "Content-Length: #{byte_size(body)}\r\n\r\n" <> body
  end

  defp body, do: %{"command" => ["cat"], "interactive" => false, "wait-for-websocket" => true}

  defp client(socket, limits \\ []) do
    %Incus{
      connection:
        Incus.Connection.unix!(
          socket,
          [owner: :fixture, project: "native", timeout: 10_000] ++ limits
        ),
      context: Incus.Context.new!(owner: :fixture, identity: :host, ready?: fn -> true end),
      server: nil
    }
  end

  defp now, do: System.monotonic_time(:millisecond)
end
