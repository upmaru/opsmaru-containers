# Run in a separate BEAM so production code and the main test VM keep the
# repository's unqualified Target module.
case System.argv() do
  ["native-attach-fixture", qualified_source] ->
    Code.compiler_options(ignore_module_conflict: true)
    Code.compile_file(qualified_source)
    Code.compiler_options(ignore_module_conflict: false)
    {:ok, _} = Application.ensure_all_started(:opsmaru_containers)
    {:ok, _} = Application.ensure_all_started(:plug)
    ExUnit.start()

    defmodule Opsmaru.Containers.Native.AttachStartFixture do
      use ExUnit.Case

      alias Elixir.Plug.{Conn, Test}
      alias Opsmaru.Containers.Docker.{Plug, Raw}
      alias Opsmaru.Containers.Native.{Attach, Container, RunRecord, Target}
      alias Opsmaru.Containers.TestSupport.{EngineFixture, ScriptedIncus}
      alias Opsmaru.Containers.Transport.Stream

      @directive "/.opsmaru/state/start.json"

      test "an accepted Docker start opens the parked attach before it can observe a run record" do
        test = self()
        digest = Target.digests()["aarch64"]
        assert Target.attach_supported?(digest)

        source = stopped_container(digest)
        instance = source["name"]
        id = source["config"]["user.opsmaru.containers.id"]
        native = ScriptedIncus.target(instances: [source])
        engine = EngineFixture.start()
        context = EngineFixture.context(engine)
        target = %{context.target | native: native}

        context = %{
          context
          | target: target,
            capabilities: %{context.capabilities | target: target}
        }

        peer = {context, test}
        deadline = System.monotonic_time(:millisecond) + 5_000

        ScriptedIncus.update(native, fn state ->
          %{
            state
            | on_state: fn ^instance, "start", state ->
                directive = Map.fetch!(state.files, {instance, @directive})
                send(test, {:start_accepted, Jason.decode!(directive)})
                state
              end,
              session: fn ^instance, _ ->
                # Withhold the shim's run record until Incus has accepted start
                # and the real start path has opened the parked attach helper.
                ScriptedIncus.update(
                  native,
                  &ScriptedIncus.put_file(&1, instance, RunRecord.path(), running_record())
                )

                %{output: [{"0", "ready\n"}], echo: true, hold_exit: true}
              end
          }
        end)

        request = %{
          method: "POST",
          path: "/v1.57/containers/#{id}/attach",
          query: "stream=1&stdin=1&stdout=1",
          headers: [{"connection", "Upgrade"}, {"upgrade", "tcp"}],
          body: "",
          host_peer: peer
        }

        assert {:upgrade, %{status: 101}, %Stream{adapter: Attach} = stream, ""} =
                 Raw.open(EngineFixture.AllowHost, request,
                   admission_deadline: deadline,
                   deadline: deadline
                 )

        assert :ok = Stream.send(stream, "early input\n", deadline)
        refute_received {:incus, {:exec_session, ^instance, _}}

        start =
          Task.async(fn ->
            "POST"
            |> Test.conn("/v1.57/containers/#{id}/start")
            |> Conn.put_private(:opsmaru_containers_peer, peer)
            |> Plug.call(Plug.init(host: EngineFixture.AllowHost, stream_timeout: 5_000))
          end)

        assert_receive {:incus, {:push_file, ^instance, @directive, 0o600, bytes}}, 1_000
        assert Jason.decode!(bytes) == %{"await_attach" => true}
        assert_receive {:start_accepted, %{"await_attach" => true}}, 1_000

        assert_receive {:incus, {:exec_session, ^instance, %{"command" => command}}}, 1_000
        assert command == ["/.opsmaru/init", "attach", "--stdin", "--run", "1"]
        assert_receive {:incus, {:session_input, "early input\n"}}, 1_000

        assert %{status: 204} = Task.await(start)
        assert :ok = Stream.shutdown_write(stream, deadline)
        assert IO.iodata_to_binary(drain(stream, deadline)) == "ready\nearly input\n"
        Stream.close(stream)
      end

      defp stopped_container(digest) do
        id = Container.new_id()

        keys =
          Container.keys(%{
            id: id,
            name: "attach-ordering",
            created: DateTime.from_unix!(100),
            image_id: "sha256:" <> String.duplicate("b", 64),
            image_ref: "busybox",
            labels: %{},
            config: %{"Config" => %{"Tty" => true, "OpenStdin" => true}},
            init: digest,
            autoremove: false
          })

        %{"name" => Container.instance_name(id), "status" => "Stopped", "config" => keys}
      end

      defp running_record do
        Jason.encode!(%{
          "version" => 2,
          "run" => 1,
          "pid" => 18,
          "started_at" => "2026-12-07T00:00:00Z"
        })
      end

      defp drain(stream, deadline) do
        case Stream.recv(stream, 65_536, deadline) do
          {:ok, bytes} -> [bytes | drain(stream, deadline)]
          :eof -> []
        end
      end
    end

  _ ->
    :ok
end
