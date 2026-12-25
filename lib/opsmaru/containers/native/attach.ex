defmodule Opsmaru.Containers.Native.Attach do
  @moduledoc false

  use GenServer
  @behaviour Opsmaru.Containers.Transport.Stream

  alias Opsmaru.Containers.Native.{DetachKeys, Exec, Lifecycle, Pipe, RunRecord, Shim, Target}
  alias Opsmaru.Containers.Transport.Stream

  @input_limit 65_536
  @poll 100
  @exit_status_timeout 1_000
  @max_run 4_294_967_295
  @running ~w(Running Starting)
  @start_file "/.opsmaru/state/start.json"

  def route(container, query) do
    cond do
      not Target.attach_supported?(container.init) ->
        {:logs, query}

      config(container, "Tty") or (config(container, "OpenStdin") and flag?(query["stdin"])) ->
        {:session, query}

      true ->
        {:logs, Map.delete(query, "stdin")}
    end
  end

  # The stream is open by `deadline` and lives until `stream_deadline`.
  def open(native, container, query, deadline, stream_deadline) do
    with {:ok, options} <- options(container, query),
         {:ok, %{"status" => status}} <- Lifecycle.instance_state(native, container, deadline),
         {:ok, run} <- run_target(native, container, status, deadline),
         {:ok, output} <- Pipe.open(%{start: fn _ -> {:ok, nil} end}, deadline) do
      args = {native, container, options, run, output, self(), stream_deadline}
      open_broker(args, output, options, deadline)
    end
  end

  defp open_broker(args, output, options, deadline) do
    case GenServer.start(__MODULE__, args, timeout: remaining(deadline)) do
      {:ok, broker} ->
        {:ok, %Stream{adapter: __MODULE__, handle: {broker, output}}, options.tty?}

      {:error, reason} ->
        Stream.close(output)
        broker_error(reason)
    end
  end

  defp broker_error(:already_attached),
    do: {:error, 409, "native engine: container already attached"}

  defp broker_error(_), do: {:error, 503, "native engine: attach is not available"}

  defp options(container, query) do
    with {:ok, detach} <- DetachKeys.parse(query["detachKeys"]),
         :ok <- streaming(query) do
      tty? = config(container, "Tty")

      {:ok,
       %{
         tty?: tty?,
         stdin?: flag?(query["stdin"]) and config(container, "OpenStdin"),
         stdout?: flag?(query["stdout"]),
         stderr?: flag?(query["stderr"]),
         detach: if(tty?, do: detach)
       }}
    else
      :error -> {:error, 400, "Invalid detach keys provided"}
      error -> error
    end
  end

  defp streaming(query) do
    cond do
      flag?(query["logs"]) ->
        {:error, 501, "native engine cannot honour: interactive attach logs"}

      not flag?(query["stream"]) ->
        {:error, 501, "native engine cannot honour: attach without stream"}

      true ->
        :ok
    end
  end

  defp run_target(_, container, "Frozen", _),
    do:
      {:error, 409, "container #{container.name} is paused, unpause the container before attach"}

  defp run_target(_, _, "Stopped", _), do: {:ok, :before_start}

  defp run_target(native, container, status, deadline) when status in @running do
    case Lifecycle.record(native, container, deadline) do
      {:ok,
       %RunRecord{
         run: run,
         pid: pid,
         error: nil,
         exit_code: nil,
         finished_at: nil,
         restarting: false
       }}
      when is_integer(pid) ->
        {:ok, run}

      {:ok, :malformed} ->
        {:error, 500, "native engine: the container's run record is malformed"}

      {:ok, _} ->
        {:error, 409, "native engine: container has no current process to attach"}

      error ->
        error
    end
  end

  defp run_target(_, _, _, _),
    do: {:error, 409, "native engine: container is not ready to attach"}

  defp flag?(value),
    do: is_binary(value) and String.downcase(value) not in ["", "0", "false", "no", "none"]

  defp config(container, key), do: get_in(container.config, ["Config", key]) == true

  # Prepare a fresh directive before each opted-in start. Only a pending
  # live broker is armed; callbacks for V1 shims remain entirely passive.
  def start(native, container, previous, deadline, update) do
    if Target.attach_supported?(container.init) do
      nodes = [node() | Node.list()]
      lock = {{binding(native, container), :start}, self()}

      if :global.set_lock(lock, nodes, 0) do
        try do
          with {:ok, ticket} <- prepare(native, container, previous, deadline) do
            outcome = update.()
            complete_start(ticket, outcome == :ok)
            outcome
          end
        after
          :global.del_lock(lock, nodes)
        end
      else
        {:error, 409, "native engine: a start is already in progress"}
      end
    else
      update.()
    end
  end

  @doc false
  def prepare(native, container, previous, deadline) do
    {armed, await?} = arm(native, container, deadline)

    with {:ok, ticket} <- next_run(armed, previous) do
      body = Jason.encode!(%{"await_attach" => await?})

      case native.backend.push_file(
             native.client,
             container.instance,
             @start_file,
             body,
             0o600,
             deadline
           ) do
        :ok ->
          {:ok, ticket}

        {:error, _} ->
          complete_start(ticket, false)
          {:error, 503, "native engine: could not prepare attach before start"}
      end
    end
  end

  defp next_run(nil, _), do: {:ok, nil}
  defp next_run({pid, token}, :missing), do: {:ok, {pid, token, 1}}

  defp next_run({pid, token}, %RunRecord{run: run})
       when is_integer(run) and run > 0 and run < @max_run,
       do: {:ok, {pid, token, run + 1}}

  defp next_run({pid, token}, _) do
    send(pid, {:start, token, :failed})
    {:error, 409, "native engine: could not identify the next run for attach"}
  end

  defp arm(native, container, deadline) do
    with pid when is_pid(pid) <- :global.whereis_name(binding(native, container)),
         {:ok, token, await?} <- call(pid, :arm, deadline) do
      {{pid, token}, await?}
    else
      _ -> {nil, false}
    end
  end

  def complete_start(nil, _accepted?), do: :ok
  def complete_start({pid, token, run}, true), do: send(pid, {:start, token, run})
  def complete_start({pid, token, _}, false), do: send(pid, {:start, token, :failed})

  def resize(native, container, query, deadline) do
    with true <- Target.attach_supported?(container.init) and config(container, "Tty"),
         {:ok, width, height} <- Exec.resize_dimensions(query),
         pid when is_pid(pid) <- :global.whereis_name(binding(native, container)),
         :ok <- call(pid, {:resize, width, height}, deadline) do
      {:ok, 200}
    else
      false -> {:error, 409, "native engine: container has no supported TTY to resize"}
      {:error, _, _} = error -> error
      _ -> {:error, 409, "native engine: container TTY is not attached"}
    end
  end

  @impl Stream
  def recv({_, output}, limit, deadline), do: Stream.recv(output, limit, deadline)

  @impl Stream
  def send({broker, _}, bytes, deadline),
    do: call(broker, {:input, IO.iodata_to_binary(bytes)}, deadline)

  @impl Stream
  def write_credit({broker, _}, limit, deadline), do: call(broker, {:credit, limit}, deadline)

  @impl Stream
  def shutdown_write({broker, _}, deadline), do: call(broker, :eof, deadline)

  @impl Stream
  def close({broker, output}) do
    GenServer.stop(broker, :normal, 1_000)
  catch
    :exit, _ -> :ok
  after
    Stream.close(output)
  end

  @impl GenServer
  def init({native, container, options, run, output, owner, deadline}) do
    Process.flag(:trap_exit, true)

    case :global.register_name(binding(native, container), self()) do
      :yes ->
        Process.send_after(self(), :deadline, remaining(deadline))

        state = %{
          native: native,
          container: container,
          options: options,
          output: output,
          owner: Process.monitor(owner),
          deadline: deadline,
          pending: "",
          escape: "",
          size: nil,
          eof?: false,
          input_closed?: false,
          phase: :waiting,
          token: nil,
          credit: nil,
          worker: nil,
          session: nil
        }

        if is_integer(run), do: send(self(), {:connect, run})
        {:ok, state}

      :no ->
        {:stop, :already_attached}
    end
  end

  @impl GenServer
  def handle_call(:arm, _, %{phase: :waiting, token: nil} = state) do
    token = make_ref()
    {:reply, {:ok, token, state.options.stdin?}, %{state | token: token}}
  end

  def handle_call(:arm, _, state), do: {:reply, {:error, :unavailable}, state}

  def handle_call({:credit, limit}, from, state) do
    case available(state, limit) do
      0 -> {:noreply, %{state | credit: {from, limit}}}
      reply -> {:reply, reply, state}
    end
  end

  def handle_call({:input, _}, _, %{eof?: true} = state), do: {:reply, :ok, state}
  def handle_call({:input, _}, _, %{phase: :done} = state), do: {:reply, :ok, state}
  def handle_call({:input, _}, _, %{options: %{stdin?: false}} = state), do: {:reply, :ok, state}

  def handle_call({:input, bytes}, _, state) do
    case DetachKeys.split(state.options.detach, state.escape, bytes) do
      {:more, bytes, escape} ->
        {reply, state} = input(%{state | escape: escape}, bytes)
        {:reply, reply, state}

      {:detach, bytes} ->
        {reply, state} = input(%{state | escape: ""}, bytes)
        {:reply, reply, finish(state, :eof)}
    end
  end

  def handle_call(:eof, _, %{eof?: false, options: %{stdin?: true}, phase: phase} = state)
      when phase != :done do
    case input(%{state | escape: ""}, state.escape) do
      {:ok, state} ->
        {reply, state} = close_input(%{state | eof?: true})
        {:reply, reply, state}

      {error, state} ->
        {:reply, error, state}
    end
  end

  def handle_call(:eof, _, state), do: {:reply, :ok, state}

  def handle_call({:output_finished, worker}, _, %{worker: worker, phase: :active} = state) do
    {result, state} = close_input(%{state | eof?: true})
    {:reply, result, release_credit(state)}
  end

  def handle_call({:output_finished, _}, _, state), do: {:reply, {:error, :closed}, state}

  def handle_call({:resize, _, _}, _, %{phase: :done} = state),
    do: {:reply, {:error, :closed}, state}

  def handle_call({:resize, width, height}, _, %{session: nil} = state),
    do: {:reply, :ok, %{state | size: {width, height}}}

  def handle_call({:resize, width, height}, _, state) do
    {:reply, state.native.backend.session_resize(state.session, width, height), state}
  end

  @impl GenServer
  def handle_info({:start, token, :failed}, %{token: token, phase: :waiting} = state),
    do: {:noreply, finish(state, {:error, :start_failed})}

  def handle_info({:start, token, run}, %{token: token, phase: :waiting} = state)
      when is_integer(run),
      do: {:noreply, connect(state, run)}

  def handle_info({:connect, run}, %{phase: :waiting} = state),
    do: {:noreply, connect(state, run)}

  def handle_info({:connected, worker, session}, %{worker: worker, phase: :connecting} = state) do
    state = %{state | phase: :active, session: session}

    with :ok <- resize_pending(state),
         {result, state} <- input(state, state.pending),
         :ok <- result,
         {:ok, state} <- close_if_eof(state) do
      {:noreply, release_credit(%{state | pending: ""})}
    else
      _ -> {:noreply, finish(state, {:error, :attach_input})}
    end
  end

  def handle_info({:ended, worker, result}, %{worker: worker} = state),
    do: {:noreply, finish(state, result)}

  def handle_info({:EXIT, worker, _}, %{worker: worker, phase: phase} = state)
      when phase != :done,
      do: {:noreply, finish(state, {:error, :attach_closed})}

  def handle_info({:DOWN, ref, :process, _, _}, %{owner: ref} = state),
    do: {:stop, :normal, state}

  def handle_info(:deadline, state), do: {:noreply, finish(state, {:error, :deadline})}
  def handle_info(_, state), do: {:noreply, state}

  @impl GenServer
  def terminate(_, state) do
    close_worker(state)
    Stream.close(state.output)
  end

  defp available(%{phase: :done}, _), do: :eof
  defp available(%{eof?: true}, _), do: :eof
  defp available(%{options: %{stdin?: false}}, _), do: :eof
  defp available(%{phase: :active}, limit), do: {:ok, limit}

  defp available(state, limit) do
    available = min(limit, @input_limit - byte_size(state.pending) - byte_size(state.escape))
    if available > 0, do: {:ok, available}, else: 0
  end

  defp input(state, ""), do: {:ok, state}

  defp input(%{session: nil} = state, bytes) do
    if byte_size(state.pending) + byte_size(bytes) + byte_size(state.escape) <= @input_limit,
      do: {:ok, %{state | pending: state.pending <> bytes}},
      else: {{:error, :input_limit}, state}
  end

  defp input(state, bytes), do: {state.native.backend.session_input(state.session, bytes), state}

  defp resize_pending(%{size: nil}), do: :ok

  defp resize_pending(%{size: {width, height}} = state),
    do: state.native.backend.session_resize(state.session, width, height)

  defp close_if_eof(%{eof?: true} = state), do: close_input(state)
  defp close_if_eof(state), do: {:ok, state}

  defp close_input(%{session: nil} = state), do: {:ok, state}
  defp close_input(%{input_closed?: true} = state), do: {:ok, state}

  defp close_input(state) do
    result = state.native.backend.session_close_input(state.session)
    {result, %{state | input_closed?: result == :ok}}
  end

  defp release_credit(%{credit: nil} = state), do: state

  defp release_credit(%{credit: {from, limit}} = state) do
    GenServer.reply(from, available(state, limit))
    %{state | credit: nil}
  end

  defp connect(state, run) do
    broker = self()
    worker = spawn_link(fn -> run_session(broker, state, run) end)
    %{state | worker: worker, phase: :connecting}
  end

  defp run_session(broker, state, run) do
    %{native: native, container: container, options: options, deadline: deadline} = state
    input = if options.stdin?, do: ["--stdin"], else: []
    command = [Shim.init_path(), "attach"] ++ input ++ ["--run", Integer.to_string(run)]

    body = %{
      "command" => command,
      "interactive" => options.tty?,
      "wait-for-websocket" => true,
      "record-output" => false,
      "user" => 0,
      "group" => 0
    }

    case native.backend.exec_session(native.client, container.instance, body, deadline) do
      {:ok, session} ->
        send(broker, {:connected, self(), session})
        result = session_result(broker, state, session, relay(state, session))
        send(broker, {:ended, self(), result})

        # Keep ownership of the websocket processes until the broker
        # closes the session. A linked exit also closes an unfinished dial.
        receive do
          :closed -> :ok
        end

      {:error, _} ->
        send(broker, {:ended, self(), {:error, :attach_unavailable}})
    end
  end

  defp session_result(broker, state, session, :eof) do
    deadline = min(state.deadline, System.monotonic_time(:millisecond) + @exit_status_timeout)

    # In particular for interactive exec, Incus can keep the operation open
    # until the input channel has sent its barrier. Output has already ended,
    # so this cannot terminate an active workload's input ahead of its output.
    call(broker, {:output_finished, self()}, deadline)

    case state.native.backend.session_exit(session, deadline) do
      {:ok, 0} -> :eof
      _ -> {:error, :attach_helper}
    end
  end

  defp session_result(_, _, _, error), do: error

  defp relay(state, session) do
    sender = self()

    workers =
      for {channel, stream, selected?} <- channels(state.options) do
        spawn_link(fn ->
          result = output(state, session, channel, stream, selected?)
          send(sender, {:channel_end, result})
        end)
      end

    results = for _ <- workers, do: receive(do: ({:channel_end, result} -> result))
    if Enum.all?(results, &(&1 == :eof)), do: :eof, else: {:error, :attach_output}
  end

  defp channels(%{tty?: true} = options),
    do: [{"0", :raw, options.stdout? or options.stderr?}]

  defp channels(options), do: [{"1", 1, options.stdout?}, {"2", 2, options.stderr?}]

  defp output(state, session, channel, stream, selected?) do
    case state.native.backend.session_output(
           session,
           channel,
           min(@poll, max(1, remaining(state.deadline)))
         ) do
      {:ok, bytes} ->
        if selected?, do: Pipe.push(state.output.handle, Exec.frame(stream, bytes))
        output(state, session, channel, stream, selected?)

      :timeout ->
        if remaining(state.deadline) > 0,
          do: output(state, session, channel, stream, selected?),
          else: {:error, :deadline}

      result ->
        result
    end
  end

  defp finish(%{phase: :done} = state, _), do: state

  defp finish(state, result) do
    Pipe.finish(state.output.handle, result)
    close_worker(state)
    release_credit(%{state | phase: :done, pending: "", session: nil, worker: nil})
  end

  defp close_worker(%{worker: nil}), do: :ok

  defp close_worker(state) do
    if state.session do
      state.native.backend.session_close(state.session)
    end

    Process.exit(state.worker, :shutdown)
  end

  defp binding(native, container) do
    connection = native.client.connection

    target =
      {connection.owner, connection.transport, connection.address, connection.tls,
       connection.project, connection.member, native.client.context.identity}

    {__MODULE__, :crypto.hash(:sha256, :erlang.term_to_binary(target)), container.id}
  end

  defp call(_, _, deadline) when not is_integer(deadline), do: {:error, :deadline}

  defp call(pid, request, deadline) do
    GenServer.call(pid, request, remaining(deadline))
  catch
    :exit, {:timeout, _} -> {:error, :deadline}
    :exit, _ -> {:error, :closed}
  end

  defp remaining(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)
end
