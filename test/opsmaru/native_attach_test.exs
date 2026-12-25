defmodule Opsmaru.Containers.Native.AttachTest do
  use ExUnit.Case, async: true

  alias Opsmaru.Containers.Native.{
    Attach,
    Container,
    DetachKeys,
    Lifecycle,
    RunRecord,
    Target,
    Translate
  }

  alias Opsmaru.Containers.TestSupport.ScriptedIncus
  alias Opsmaru.Containers.Transport.Stream

  @directive "/.opsmaru/state/start.json"
  @stdin_query %{"stdin" => "1", "stdout" => "1", "stderr" => "1", "stream" => "1"}

  @tag :tmp_dir
  test "the normal Docker start and attach routes cannot deadlock on the first run record", %{
    tmp_dir: tmp_dir
  } do
    root = Path.expand("../..", __DIR__)
    target = Path.join(tmp_dir, "lib/opsmaru/containers/native/target.ex")
    readme = Path.join(tmp_dir, "priv/native_init/README.md")
    File.mkdir_p!(Path.dirname(target))
    File.mkdir_p!(Path.dirname(readme))
    File.cp!(Path.join(root, "lib/opsmaru/containers/native/target.ex"), target)

    # Only this child VM can opt the scripted backend into the guarded path.
    # The fixture neither executes a shim nor changes the shipped digest list.
    digest = Target.digests()["aarch64"]
    File.cp!(Path.join(root, "priv/native_init/README.md"), readme)
    File.write!(readme, ["\nNative attach V2: ", <<96>>, digest, <<96>>, "\n"], [:append])

    paths = Enum.flat_map(:code.get_path(), &["-pa", List.to_string(&1)])
    fixture = Path.join(root, "test/fixtures/native_attach_start_test.exs")
    arguments = ["--erl", "+S 2:2" | paths] ++ [fixture, "native-attach-fixture", target]

    task =
      Task.async(fn ->
        System.cmd(System.find_executable("elixir"), arguments, stderr_to_stdout: true)
      end)

    {output, status} = Task.await(task, 15_000)
    assert status == 0, output
    assert output =~ "1 test, 0 failures"
  end

  test "accepts the attach before start and saves exact 64 KiB without dropping bytes" do
    {native, container} =
      fixture("Stopped", false, true, %{echo: true, output: [{"2", "immediate stderr"}]})

    deadline = deadline()
    input = String.duplicate("a", 65_536)
    instance = container.instance

    assert {:ok, stream, false} = Attach.open(native, container, @stdin_query, deadline, deadline)
    assert {:ok, 65_536} = Stream.write_credit(stream, 65_536, deadline)
    assert :ok = Stream.send(stream, input, deadline)
    credit = Task.async(fn -> Stream.write_credit(stream, 1_024, deadline) end)
    assert Task.yield(credit, 25) == nil
    refute_received {:incus, {:exec_session, _, _}}

    assert {:ok, ticket} = Attach.prepare(native, container, %RunRecord{run: 7}, deadline)
    assert_receive {:incus, {:push_file, ^instance, @directive, 0o600, bytes}}
    assert Jason.decode!(bytes) == %{"await_attach" => true}
    refute_received {:incus, {:exec_session, _, _}}

    assert :ok = native.backend.update_state(native.client, instance, "start", false, deadline)
    Attach.complete_start(ticket, true)
    assert {:ok, 1_024} = Task.await(credit)
    assert :ok = Stream.send(stream, "after start", deadline)
    assert :ok = Stream.shutdown_write(stream, deadline)

    frames = frames(drain(stream, deadline))
    assert Enum.filter(frames, &(elem(&1, 0) == 2)) == [{2, "immediate stderr"}]
    assert Enum.filter(frames, &(elem(&1, 0) == 1)) == [{1, input}, {1, "after start"}]

    assert_receive {:incus, {:exec_session, ^instance, command}}
    assert command["command"] == ["/.opsmaru/init", "attach", "--stdin", "--run", "8"]
    assert command["interactive"] == false
    assert_receive {:incus, {:session_input, ^input}}
    assert_receive {:incus, {:session_input, "after start"}}
    assert_receive {:incus, :session_close_input}
    assert_receive {:incus, :session_close}
    Stream.close(stream)
    refute_received {:incus, :session_close}
  end

  test "output-only TTY registers before start without holding the child or forwarding stdin" do
    {native, container} =
      fixture("Stopped", true, false, %{output: [{"0", "prompt"}], hold_exit: true})

    deadline = deadline()
    instance = container.instance
    assert {:ok, stream, true} = Attach.open(native, container, @stdin_query, deadline, deadline)
    assert Stream.write_credit(stream, 1_024, deadline) == :eof
    assert {:ok, ticket} = Attach.prepare(native, container, :missing, deadline)
    assert_receive {:incus, {:push_file, ^instance, @directive, 0o600, bytes}}
    assert Jason.decode!(bytes) == %{"await_attach" => false}
    Attach.complete_start(ticket, true)

    assert drain(stream, deadline) == "prompt"
    assert_receive {:incus, {:exec_session, ^instance, command}}
    assert command["command"] == ["/.opsmaru/init", "attach", "--run", "1"]
    assert command["interactive"] == true
    assert_receive {:incus, :session_close_input}
    Stream.close(stream)
    refute_received {:incus, {:session_input, _}}
  end

  test "TTY detach recognizes split keys, keeps ordinary prefixes and does not stop the workload" do
    {native, container} = fixture("Running", true, true, %{echo: true})
    deadline = deadline()
    assert {:ok, stream, true} = Attach.open(native, container, @stdin_query, deadline, deadline)

    assert :ok = Stream.send(stream, <<16>>, deadline)
    assert :ok = Stream.send(stream, "unmatched", deadline)
    assert {:ok, <<16, "unmatched">>} = Stream.recv(stream, 65_536, deadline)

    assert :ok = Stream.send(stream, <<16>>, deadline)
    assert :ok = Stream.send(stream, <<17, "after detach">>, deadline)
    assert drain(stream, deadline) == ""
    assert :eof = Stream.write_credit(stream, 1_024, deadline)
    assert_receive {:incus, {:session_input, <<16, "unmatched">>}}
    assert_receive {:incus, :session_close}
    Stream.close(stream)
    refute_received {:incus, {:session_input, _}}
    refute_received {:incus, {:update_state, _, _, _}}
  end

  test "a rejected start releases the parked attach without running an exec" do
    {native, container} = fixture("Stopped", false, true, %{})
    deadline = deadline()
    assert {:ok, stream, false} = Attach.open(native, container, @stdin_query, deadline, deadline)
    assert {:ok, ticket} = Attach.prepare(native, container, :missing, deadline)
    Attach.complete_start(ticket, false)
    assert {:error, :start_failed} = Stream.recv(stream, 65_536, deadline)
    assert :eof = Stream.write_credit(stream, 1_024, deadline)
    Stream.close(stream)
    refute_received {:incus, {:exec_session, _, _}}
  end

  test "an unqualified shim refuses create flags and preserves the original start flow" do
    {native, container} = fixture("Stopped", false, true, %{})

    assert {:error, 400, "native engine cannot honour: OpenStdin, Tty"} =
             Translate.prepare(%{"Image" => "busybox", "Tty" => true, "OpenStdin" => true}, nil)

    assert {:ok, prepared} =
             Translate.prepare(%{"Image" => "busybox", "Tty" => true}, nil, false, nil,
               attach: true
             )

    assert {:error, 400, "native engine cannot honour: Tty"} =
             Translate.finish(
               prepared,
               %{"Config" => %{"Cmd" => ["true"]}},
               Target.default_log(),
               "unknown"
             )

    assert :ok = Attach.start(native, container, :missing, deadline(), fn -> :ok end)
    refute_received {:incus, {:push_file, _, @directive, _, _}}
    assert {:logs, @stdin_query} = Attach.route(container, @stdin_query)

    assert {:ok, %{"status" => "Stopped"}} =
             Lifecycle.instance_state(native, container, deadline())
  end

  test "known restart delay and finished runs refuse a fresh attach before opening exec" do
    {native, container} = fixture("Running", true, true, %{})

    for fields <- [%{"restarting" => true}, %{"finished_at" => "2026-12-07T00:00:01Z"}] do
      ScriptedIncus.update(
        native,
        &ScriptedIncus.put_file(&1, container.instance, RunRecord.path(), run_record(fields))
      )

      assert {:error, 409, "native engine: container has no current process to attach"} =
               Attach.open(native, container, @stdin_query, deadline(), deadline())
    end

    refute_received {:incus, {:exec_session, _, _}}
  end

  test "a helper that rejected its run binding ends the raw stream as an explicit failure" do
    {native, container} = fixture("Running", false, true, %{exit: 1, hold_exit: true})
    instance = container.instance
    deadline = deadline()

    assert {:ok, stream, false} = Attach.open(native, container, @stdin_query, deadline, deadline)
    assert {:error, :attach_helper} = Stream.recv(stream, 65_536, deadline)
    assert_receive {:incus, {:exec_session, ^instance, command}}
    assert command["command"] == ["/.opsmaru/init", "attach", "--stdin", "--run", "7"]
    assert_receive {:incus, :session_close_input}
    assert_receive {:incus, :session_close}
    refute_received {:incus, {:exec_session, _, _}}
    Stream.close(stream)
  end

  test "an unreadable previous run aborts the pending start instead of letting it attach blindly" do
    {native, container} = fixture("Stopped", true, true, %{})
    deadline = deadline()
    assert {:ok, stream, true} = Attach.open(native, container, @stdin_query, deadline, deadline)

    assert {:error, 409, "native engine: could not identify the next run for attach"} =
             Attach.prepare(native, container, :malformed, deadline)

    assert {:error, :start_failed} = Stream.recv(stream, 65_536, deadline)
    refute_received {:incus, {:push_file, _, @directive, _, _}}
    refute_received {:incus, {:exec_session, _, _}}
    Stream.close(stream)
  end

  test "detach parsing matches Docker's literal and named ASCII keys" do
    assert {:ok, <<16, 17>>} = DetachKeys.parse("")
    assert {:ok, <<1, 127, 92, 28>>} = DetachKeys.parse("ctrl-a,DEL,\\,ctrl-\\")
    assert :error = DetachKeys.parse("CTRL-a")
    assert :error = DetachKeys.parse("ctrl-?")
    assert :error = DetachKeys.parse("ctrl-a,,ctrl-x")
  end

  defp fixture(status, tty?, open_stdin?, script) do
    id = Container.new_id()
    name = "attach-test"
    instance = Container.instance_name(id)

    keys =
      Container.keys(%{
        id: id,
        name: name,
        created: DateTime.from_unix!(100),
        image_id: "sha256:" <> String.duplicate("b", 64),
        image_ref: "busybox",
        labels: %{},
        config: %{"Config" => %{"Tty" => tty?, "OpenStdin" => open_stdin?}},
        init: "unqualified",
        autoremove: false
      })

    source = %{"name" => instance, "status" => status, "config" => keys}
    files = if status == "Running", do: %{{instance, RunRecord.path()} => run_record()}, else: %{}

    native =
      ScriptedIncus.target(instances: [source], files: files, session: fn _, _ -> script end)

    {:ok, container} = Container.from_instance(source)
    {native, container}
  end

  defp run_record(fields \\ %{}) do
    %{"version" => 2, "run" => 7, "pid" => 18, "started_at" => "2026-12-07T00:00:00Z"}
    |> Map.merge(fields)
    |> Jason.encode!()
  end

  defp deadline, do: System.monotonic_time(:millisecond) + 4_000

  defp drain(stream, deadline, acc \\ []) do
    case Stream.recv(stream, 65_536, deadline) do
      {:ok, bytes} -> drain(stream, deadline, [bytes | acc])
      :eof -> acc |> Enum.reverse() |> IO.iodata_to_binary()
    end
  end

  defp frames(<<stream, 0, 0, 0, size::32, data::binary-size(size), rest::binary>>),
    do: [{stream, data} | frames(rest)]

  defp frames(""), do: []
end
