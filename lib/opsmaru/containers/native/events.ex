defmodule Opsmaru.Containers.Native.Events do
  @moduledoc false

  use GenServer

  alias Opsmaru.Containers.Context
  alias Opsmaru.Containers.Native.{EventHistory, EventOwnership, RunEvents, Target}

  @startup 5_000
  @activity_poll 50
  # Renewing the readers may miss events, so it ends every open follower. The
  # lease is as long as the longest follower may live.
  @reader_lease 86_400_000
  @lookup 500
  @poll 100
  @sample_budget 800
  @sample_concurrency 4
  @terminal_retries 2
  @idle 60_000
  @max_followers 128
  @recover_delays [250, 1_000, 2_000]

  # This is called only with an admitted host context. The collector owns the
  # Incus readers, so closing this request cannot close a shared subscription.
  def ensure(%Context{target: %{native: %Target{events?: true} = native}} = context, deadline) do
    with {:ok, server} <- open_context(context, native, deadline),
         :ok <- call(server, :ready, deadline) do
      {:ok, server}
    else
      _ -> {:error, :native_events_unavailable}
    end
  end

  def ensure(_, _), do: :disabled

  # Native operations hold the collector through their work, including an
  # image transfer before the instance is written. Passive targets just call
  # the selected operation without opening a process or a backend channel.
  def with_activity(
        %Context{target: %{native: %Target{events?: true} = native}} = context,
        deadline,
        fun
      ) do
    startup = min(deadline, now() + @startup)

    with {:ok, collector} <- open_context(context, native, startup),
         {:ok, cursor, :live_only, []} <- follow_activity(collector, startup) do
      try do
        fun.()
      after
        leave(collector, cursor, now() + @lookup)
      end
    else
      {:error, _} -> {:error, 503, "native engine: Incus events are not available"}
    end
  end

  def with_activity(_, _, fun), do: fun.()

  defp open_context(context, native, deadline) do
    with :ok <- Context.validate(context),
         {:ok, _} <- Context.range(context),
         true <- remaining(deadline) > 0 do
      open(native, deadline)
    else
      _ -> {:error, :native_events_unavailable}
    end
  end

  # Recovery may have closed the old readers but not opened their replacements
  # yet. Wait only to acquire a fresh cursor, before dispatching any mutation.
  defp follow_activity(collector, deadline) do
    case follow(collector, nil, nil, 0, deadline) do
      {:error, :native_events_unavailable} = error ->
        wait = min(remaining(deadline), @activity_poll)

        if wait > 0 and Process.alive?(collector) do
          Process.sleep(wait)
          follow_activity(collector, deadline)
        else
          error
        end

      result ->
        result
    end
  end

  def has_objects?(collector, deadline), do: call(collector, :has_objects, deadline)

  # Open a gap-free sequence cursor and get its retained replay in one call.
  # The future HTTP layer obtains appliance_now from the upstream clock.
  def follow(server, since_ns, until_ns, clock, deadline)
      when (is_nil(since_ns) or is_integer(since_ns)) and
             (is_nil(until_ns) or is_integer(until_ns)) do
    call(server, {:follow, since_ns, until_ns, clock, deadline}, deadline)
  end

  def next(server, cursor, deadline), do: call(server, {:next, cursor}, deadline)
  def leave(server, cursor, deadline), do: call(server, {:leave, cursor}, deadline)

  defp open(native, deadline) do
    name = {:global, {__MODULE__, collector_key(native)}}

    case GenServer.start(__MODULE__, {native, deadline}, name: name, timeout: remaining(deadline)) do
      {:error, {:already_started, server}} -> {:ok, server}
      reply -> reply
    end
  catch
    :exit, _ -> {:error, :native_events_unavailable}
  end

  defp collector_key(native) do
    registry =
      case native.network_registry do
        nil -> nil
        registry -> {registry.project, connection_binding(registry.client)}
      end

    identity = {connection_binding(native.client), native.storage_pool, registry}
    :crypto.hash(:sha256, :erlang.term_to_binary(identity))
  end

  defp connection_binding(client) do
    connection = client.connection

    {connection.owner, connection.transport, connection.address, connection.tls,
     connection.project, connection.member, client.context.identity}
  end

  @impl true
  def init({native, deadline}) do
    Process.flag(:trap_exit, true)
    began = now()

    case bootstrap(native, min(deadline, began + @startup)) do
      {:ok, readers, objects} ->
        state = %{
          native: native,
          readers: readers,
          objects: objects,
          history: EventHistory.new(began),
          followers: %{},
          idle_since: began,
          recovery: @recover_delays,
          run_samples: %{},
          sampler: nil,
          sample_after: nil
        }

        {:ok, tick(state)}

      {:error, reason} ->
        {:stop, reason}
    end
  end

  @impl true
  def handle_call(:ready, _, state), do: {:reply, ready(state), state}

  def handle_call(:has_objects, _, state),
    do: {:reply, {:ok, map_size(state.objects) > 0}, state}

  def handle_call({:follow, since, until, clock, deadline}, {owner, _}, state) do
    with :ok <- ready(state),
         time = now(),
         :ok <- check_follow(state, time, deadline),
         {:ok, coverage, events} <- EventHistory.replay(state.history, since, until, clock, time) do
      cursor = Process.monitor(owner)
      entry = {owner, state.history.seq, finite_window(since, until, clock, time)}
      followers = Map.put(state.followers, cursor, entry)
      {:reply, {:ok, cursor, coverage, events}, %{state | followers: followers, idle_since: time}}
    else
      {:error, _} = error -> {:reply, error, state}
    end
  end

  def handle_call({:next, cursor}, {owner, _}, state) do
    with {^owner, seq, window} <- Map.get(state.followers, cursor),
         {:ok, next_seq, events} <- EventHistory.after_cursor(state.history, seq, now(), window) do
      followers = Map.put(state.followers, cursor, {owner, next_seq, window})
      {:reply, {:ok, events}, %{state | followers: followers}}
    else
      {:error, _} = error -> {:reply, error, state}
      _ -> {:reply, {:error, :invalid_event_cursor}, state}
    end
  end

  def handle_call({:leave, cursor}, {owner, _}, state) do
    case Map.get(state.followers, cursor) do
      {^owner, _, _} ->
        Process.demonitor(cursor, [:flush])
        {:reply, :ok, drop_follower(state, cursor)}

      _ ->
        {:reply, {:error, :invalid_event_cursor}, state}
    end
  end

  @impl true
  def handle_info({:DOWN, cursor, :process, _, _}, state),
    do: {:noreply, drop_follower(state, cursor)}

  def handle_info({:event, reader, event}, state) do
    case Map.fetch(state.readers, reader) do
      {:ok, source} ->
        state = receive_event(state, source, event)
        send(reader, :read)
        {:noreply, state}

      :error ->
        {:noreply, state}
    end
  end

  def handle_info({:source_lost, reader, from}, state) when is_map_key(state.readers, reader),
    do: outage(state, from)

  def handle_info({:EXIT, reader, _}, state) when is_map_key(state.readers, reader),
    do: outage(state, now())

  def handle_info(:recover, state) do
    case bootstrap(state.native, now() + @startup) do
      {:ok, readers, objects} ->
        history = EventHistory.close_outage(state.history, now())

        {:noreply,
         %{
           state
           | readers: readers,
             objects: objects,
             history: history,
             recovery: @recover_delays
         }}

      {:error, _} ->
        schedule_recovery(state)
    end
  end

  def handle_info({:run_samples, worker, results}, %{sampler: worker} = state) do
    state = Enum.reduce(results, %{state | sampler: nil}, &record_sample/2)
    {:noreply, state}
  end

  def handle_info({:EXIT, worker, reason}, %{sampler: worker} = state) do
    history =
      if reason == :normal, do: state.history, else: EventHistory.gap(state.history, now())

    {:noreply, %{state | sampler: nil, history: history}}
  end

  def handle_info(:tick, state) do
    time = now()

    state =
      %{state | history: EventHistory.expire(state.history, time)}
      |> prune_run_samples()
      |> sample_runs()

    cond do
      map_size(state.followers) > 0 or EventOwnership.running?(state.objects) ->
        {:noreply, tick(%{state | idle_since: time})}

      time - state.idle_since >= @idle ->
        {:stop, :normal, state}

      true ->
        {:noreply, tick(state)}
    end
  end

  def handle_info(_, state), do: {:noreply, state}

  @impl true
  def terminate(_, state) do
    close_readers(state.readers)
    stop_sampler(state.sampler)
  end

  # Keep host credentials and resource names out of crash reports.
  @impl true
  def format_status(status) do
    status
    |> Map.replace(:state, :native_event_collector)
    |> Map.replace(:message, :private_event)
  end

  defp bootstrap(native, deadline) do
    readers =
      Map.new(sources(native), fn {source, client} ->
        reader = open_reader(native.backend, client)
        {reader, source}
      end)

    with :ok <- await_readers(readers, deadline),
         {:ok, objects} <- EventOwnership.snapshot(native, deadline),
         true <- remaining(deadline) > 0 do
      Enum.each(Map.keys(readers), &send(&1, :read))
      {:ok, readers, objects}
    else
      _ ->
        Enum.each(Map.keys(readers), &Process.exit(&1, :shutdown))
        {:error, :native_events_unavailable}
    end
  end

  defp sources(%{network_registry: nil, client: client}), do: [workload: client]

  defp sources(native), do: [workload: native.client, registry: native.network_registry.client]

  defp await_readers(readers, deadline) when map_size(readers) > 0 do
    receive do
      {:reader_ready, reader} when is_map_key(readers, reader) ->
        await_readers(Map.delete(readers, reader), deadline)

      {:EXIT, reader, _} when is_map_key(readers, reader) ->
        {:error, :event_source_closed}
    after
      remaining(deadline) -> {:error, :event_source_timeout}
    end
  end

  defp await_readers(_, _), do: :ok

  defp open_reader(backend, client) do
    collector = self()
    # The collector outlives individual Docker requests. Use a separate,
    # finite lease for its event socket and leave the host client unchanged.
    client = %{client | connection: %{client.connection | stream_timeout: @reader_lease}}

    spawn_link(fn ->
      # Native.Incus.subscribe/2 opens a session owned by this reader for the
      # lease. The supplied client keeps its host binding and scope.
      case backend.subscribe(client, now() + @reader_lease) do
        {:ok, channel} ->
          try do
            send(collector, {:reader_ready, self()})
            read(collector, backend, channel, now())
          after
            backend.close_events(channel)
          end

        {:error, _} ->
          :ok
      end
    end)
  end

  defp read(collector, backend, channel, observed) do
    receive do
      :read -> poll(collector, backend, channel, observed)
      :stop -> :ok
    end
  end

  defp poll(collector, backend, channel, observed) do
    began = now()

    case backend.next_event(channel, @poll) do
      {:ok, event} ->
        send(collector, {:event, self(), event})
        read(collector, backend, channel, began)

      :timeout ->
        receive do
          :stop -> :ok
        after
          0 -> poll(collector, backend, channel, began)
        end

      {:error, _} ->
        send(collector, {:source_lost, self(), observed})
    end
  end

  defp close_readers(readers), do: Enum.each(Map.keys(readers), &send(&1, :stop))

  defp receive_event(state, source, event) do
    time = now()

    case EventOwnership.observe(state.objects, state.native, source, event, time + @lookup) do
      {:ok, objects, events} ->
        history = Enum.reduce(events, state.history, &append_event(&2, &1, time))

        active? = EventOwnership.running?(state.objects) or EventOwnership.running?(objects)
        idle_since = if active? or events != [], do: time, else: state.idle_since

        %{state | objects: objects, history: history, idle_since: idle_since}

      {:gap, objects, timestamp} ->
        %{state | objects: objects, history: EventHistory.event_gap(state.history, timestamp)}

      {:gap, objects} ->
        %{state | objects: objects, history: EventHistory.gap(state.history, time)}
    end
  end

  defp outage(state, observed) do
    close_readers(state.readers)
    stop_sampler(state.sampler)
    history = EventHistory.open_outage(state.history, observed)
    schedule_recovery(%{state | readers: %{}, sampler: nil, history: history})
  end

  defp stop_sampler(nil), do: :ok
  defp stop_sampler(worker), do: Process.exit(worker, :shutdown)

  defp prune_run_samples(state) do
    retained =
      Map.filter(state.run_samples, fn {key, {id, _}} ->
        match?(%{id: ^id}, Map.get(state.objects, key))
      end)

    %{state | run_samples: retained}
  end

  # File reads can take appreciable time. Keep them off the lifecycle ingest
  # process and rotate a small batch when many active workloads share a target.
  defp sample_runs(%{sampler: nil, readers: readers} = state) when map_size(readers) > 0 do
    candidates =
      state.objects
      |> Map.values()
      |> Enum.filter(&EventOwnership.pollable?/1)
      |> Enum.sort_by(& &1.key)

    {prior, next} = Enum.split_while(candidates, &(&1.key <= state.sample_after))
    # Advance the cursor only over workloads that have a slot in this batch.
    batch = Enum.take(next ++ prior, @sample_concurrency)

    case List.last(batch) do
      nil ->
        state

      last ->
        collector = self()
        worker = spawn_link(fn -> run_samples(collector, state.native, batch) end)
        %{state | sampler: worker, sample_after: last.key}
    end
  end

  defp sample_runs(state), do: state

  defp run_samples(collector, native, batch) do
    results =
      batch
      |> Task.async_stream(
        fn actor ->
          result = RunEvents.read(native, actor, now() + @sample_budget)
          {actor, result, now()}
        end,
        max_concurrency: @sample_concurrency,
        timeout: @sample_budget,
        on_timeout: :kill_task
      )
      |> Enum.zip(batch)
      |> Enum.map(fn
        {{:ok, result}, _} -> result
        {{:exit, _}, actor} -> {actor, :gap, now()}
      end)

    send(collector, {:run_samples, self(), results})
  end

  # Incus can announce an instance-initiated shutdown from its stop hook
  # before the operation finishes. Wait for the same generation to stop.
  defp record_sample({%{terminal: %{retries: retries}} = actor, {:terminal, :pending}, _}, state)
       when retries < @terminal_retries do
    if state.objects[actor.key] == actor do
      update_in(state.objects[actor.key].terminal.retries, &(&1 + 1))
    else
      state
    end
  end

  defp record_sample({actor, result, observed}, state) do
    if state.objects[actor.key] == actor do
      previous =
        case state.run_samples[actor.key] do
          {id, prior} when id == actor.id -> prior
          _ -> nil
        end

      {position, events} = RunEvents.reconcile(previous, result, actor, observed)
      received = now()
      history = Enum.reduce(events, state.history, &append_event(&2, &1, received))
      samples = Map.put(state.run_samples, actor.key, {actor.id, position})
      objects = Map.put(state.objects, actor.key, Map.delete(actor, :terminal))
      %{state | history: history, run_samples: samples, objects: objects}
    else
      state
    end
  end

  defp append_event(history, {:monotonic_gap, first, last}, _),
    do: EventHistory.gap(history, first, last)

  defp append_event(history, {:appliance_gap, first, last}, _),
    do: EventHistory.event_gap(history, first, last)

  defp append_event(history, :unknown_terminal_gap, observed),
    do: EventHistory.gap(history, history.started, observed)

  defp append_event(history, event, observed), do: EventHistory.append(history, event, observed)

  defp schedule_recovery(%{recovery: [delay | rest]} = state) do
    Process.send_after(self(), :recover, delay)
    {:noreply, %{state | recovery: rest}}
  end

  defp schedule_recovery(state), do: {:stop, :normal, state}

  defp ready(state) when map_size(state.readers) > 0, do: :ok
  defp ready(_), do: {:error, :native_events_unavailable}

  defp tick(state) do
    Process.send_after(self(), :tick, 1_000)
    state
  end

  defp finite_window(_, nil, _, _), do: nil

  defp finite_window(since, until_time, clock, now) when is_integer(clock) do
    offset = clock - System.convert_time_unit(now, :millisecond, :nanosecond)
    finite_window(since, until_time, {offset, offset}, now)
  end

  defp finite_window(since, until_time, offsets, now),
    do: {EventHistory.window_start(since, offsets, now), until_time, offsets}

  defp check_follow(_, now, deadline) when now >= deadline, do: {:error, :deadline}

  defp check_follow(state, _, _) when map_size(state.followers) >= @max_followers,
    do: {:error, :event_follower_limit}

  defp check_follow(_, _, _), do: :ok

  defp drop_follower(state, cursor) do
    %{state | followers: Map.delete(state.followers, cursor), idle_since: now()}
  end

  defp call(server, message, deadline) do
    case remaining(deadline) do
      0 -> {:error, :deadline}
      available -> GenServer.call(server, message, available)
    end
  catch
    :exit, {:timeout, _} -> {:error, :deadline}
    :exit, _ -> {:error, :native_events_unavailable}
  end

  defp now, do: System.monotonic_time(:millisecond)
  defp remaining(deadline), do: max(deadline - now(), 0)
end
