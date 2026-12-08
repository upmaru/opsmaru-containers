defmodule Opsmaru.Containers.Native.RunEvents do
  @moduledoc false

  alias Opsmaru.Containers.Native.{
    Container,
    EventOwnership,
    EventTime,
    ExitHistory,
    HealthRecord,
    RunRecord,
    Shim
  }

  def read(native, %{terminal: %{time: time}, epoch: epoch} = actor, deadline) do
    result =
      with true <- is_integer(epoch) and epoch <= time,
           {:ok, container} <- stopped_cycle(native, actor, deadline),
           {:ok, %RunRecord{} = run} <- RunRecord.read(native, container, deadline),
           {:ok, record} <- terminal_exit(run, epoch, time),
           exits = terminal_history(native, container, run, deadline),
           {:ok, _} <- stopped_cycle(native, actor, deadline) do
        %{exit: record, exits: exits}
      else
        :pending -> :pending
        _ -> :gap
      end

    {:terminal, result}
  end

  def read(native, %{key: {:container, instance}, id: id, watch: watch}, deadline) do
    with {:ok, %{"name" => ^instance} = instance_data, _} <-
           native.backend.get_instance(native.client, instance, deadline),
         {:ok, %Container{id: ^id, status: "Running"} = container} <-
           Container.from_instance(instance_data),
         ^watch <- EventOwnership.watched(container),
         {:ok, runtime, state} <- runtime(native, instance, deadline),
         {:ok, %RunRecord{version: 2, pid: pid, error: nil} = run} when is_integer(pid) <-
           RunRecord.read(native, container, deadline),
         started = run.started_ns,
         true <- started >= elem(runtime, 1),
         {:ok, exits} <- exit_history(native, instance, watch, deadline),
         health = health(native, container, run, state, watch, deadline),
         health = normalize_health(health, started),
         {:ok, ^runtime, _} <- runtime(native, instance, deadline) do
      {:ok,
       %{
         runtime: runtime,
         epoch: EventOwnership.start_epoch(instance_data),
         run: run,
         started: started,
         exits: exits,
         health: health,
         watch: watch
       }}
    else
      {:ok, :malformed} -> :gap
      {:ok, %Container{id: ^id, status: status}} when status != "Running" -> :inactive
      {:ok, %Container{}} -> :gap
      {:error, :not_found} -> :inactive
      {:error, _} -> :gap
      :inactive -> :inactive
      _ -> :pending
    end
  end

  defp stopped_cycle(native, %{key: {:container, instance}, id: id, epoch: epoch}, deadline) do
    with {:ok, %{"name" => ^instance, "type" => "container", "config" => config} = row, _} <-
           native.backend.get_instance(native.client, instance, deadline),
         true <- config["oci.entrypoint"] == Shim.init_path(),
         ^epoch <- EventOwnership.start_epoch(row),
         {:ok, %Container{id: ^id} = container} <- Container.from_instance(row) do
      if container.status == "Stopped" and not Container.stop_hint?(container),
        do: {:ok, container},
        else: :pending
    end
  end

  defp terminal_exit(
         %RunRecord{
           pid: pid,
           error: nil,
           restarting: false,
           run: run,
           started_ns: started,
           finished_ns: finished,
           exit_code: code,
           restart_count: retries
         },
         epoch,
         event_time
       )
       when is_integer(pid) and is_integer(code) and is_integer(finished) and
              epoch <= started and started <= finished and finished <= event_time,
       do: {:ok, %{run: run, started: started, finished: finished, code: code, retries: retries}}

  defp terminal_exit(_, _, _), do: :gap

  # The final run has independent proof in run.json. Missing or unreadable
  # history must not discard that exit, but any skipped runs still leave gaps.
  defp terminal_history(native, container, %RunRecord{version: 2}, deadline) do
    case exit_history(native, container.instance, EventOwnership.watched(container), deadline) do
      {:ok, exits} -> exits
      _ -> []
    end
  end

  defp terminal_history(_, _, _, _), do: []

  defp runtime(native, instance, deadline) do
    case native.backend.instance_state(native.client, instance, deadline) do
      {:ok, %{"status" => "Running", "pid" => pid, "started_at" => stamp} = state}
      when is_integer(pid) and pid > 0 ->
        case EventTime.nanos(stamp) do
          {:ok, time} when time > 0 -> {:ok, {pid, time}, state}
          _ -> :pending
        end

      {:ok, %{"status" => status}} when status != "Running" ->
        :inactive

      {:error, _} ->
        {:error, :runtime}

      _ ->
        :pending
    end
  end

  defp exit_history(native, instance, %{restart?: true}, deadline),
    do: ExitHistory.read(native, instance, deadline)

  defp exit_history(_, _, _, _), do: {:ok, []}

  defp health(native, container, run, state, %{health?: true}, deadline),
    do: HealthRecord.read(native, container, run, deadline, state)

  defp health(_, _, _, _, _, _), do: :none

  defp normalize_health(%{"Status" => "starting"}, _), do: "starting"

  defp normalize_health(%{"Status" => status, "Log" => entries}, started) do
    with %{"End" => finish} <- List.last(entries),
         {:ok, time} when time >= started <- EventTime.nanos(finish) do
      {status, time}
    else
      _ -> :malformed
    end
  end

  defp normalize_health(other, _), do: other

  def reconcile(previous, {:terminal, %{exit: exit, exits: exits}}, actor, observed) do
    {position, events} = reconcile_terminal(previous, exit, exits, actor, observed)
    {%{position | runtime: nil, observed: observed}, events}
  end

  def reconcile(previous, _, %{terminal: %{}} = actor, _),
    do: {previous, [terminal_gap(previous, actor)]}

  def reconcile(previous, {:ok, sample}, actor, observed) do
    if previous && previous.runtime == sample.runtime && previous.epoch == sample.epoch do
      advance(previous, sample, actor, observed)
    else
      baseline(sample, observed)
    end
  end

  def reconcile(nil, :pending, _, _), do: {nil, []}
  def reconcile(previous, :inactive, _, _), do: {previous, []}

  def reconcile(previous, status, _, observed) when status in [:gap, :pending] do
    from = if previous, do: previous.observed, else: observed
    previous = if previous, do: %{previous | observed: observed}
    {previous, [{:monotonic_gap, from, observed}]}
  end

  defp reconcile_terminal(
         %{epoch: epoch, run: run, started: started} = previous,
         %{run: run, started: started} = exit,
         _,
         %{epoch: epoch} = actor,
         _
       ) do
    if previous.die_published?,
      do: {previous, []},
      else: finish_run(%{previous | died?: false}, exit, actor, false)
  end

  defp reconcile_terminal(
         %{epoch: epoch, run: run, started: started} = previous,
         exit,
         exits,
         %{epoch: epoch} = actor,
         _
       )
       when run < exit.run and started <= exit.started do
    exits = Enum.filter(exits, &terminal_retry?(&1, previous, exit))
    position = %{previous | died?: previous.die_published?}
    apply_runs(exits ++ [exit], position, nil, actor)
  end

  defp reconcile_terminal(%{epoch: epoch} = previous, _, _, %{epoch: epoch} = actor, _),
    do: {previous, [terminal_gap(previous, actor)]}

  defp reconcile_terminal(_, exit, exits, actor, observed) do
    # Without a verified cursor for this Incus cycle, the final child is
    # known but the collector has no preceding run from which to replay.
    position = position(nil, actor.epoch, exit.run, exit.started, observed)
    {position, events} = finish_run(position, exit, actor, false)
    earlier? = Enum.any?(exits, &earlier_in_cycle?(&1, actor.epoch, exit))

    gap =
      if exit.retries > 0 or earlier?,
        do: [{:appliance_gap, actor.epoch, max(actor.epoch, exit.started - 1)}],
        else: []

    {position, gap ++ events}
  end

  defp terminal_retry?(entry, previous, exit) do
    earlier_in_cycle?(entry, previous.epoch, exit) and
      (entry.run > previous.run or
         (entry.run == previous.run and entry.started == previous.started))
  end

  defp earlier_in_cycle?(entry, epoch, exit),
    do: entry.run < exit.run and entry.started >= epoch and entry.finished <= exit.started

  defp terminal_gap(%{epoch: epoch, time: time}, %{epoch: epoch} = actor)
       when is_integer(epoch),
       do: EventOwnership.terminal_gap(actor, time)

  defp terminal_gap(_, actor), do: EventOwnership.terminal_gap(actor)

  # The first stable observation establishes a baseline. Incus already
  # supplies the outer start, and records predating collection are not replayed.
  defp baseline(sample, observed) do
    position = position(sample.runtime, sample.epoch, sample.run.run, sample.started, observed)

    position = %{
      position
      | died?: sample.run.finished_at != nil,
        health: health_status(sample.health)
    }

    {position, health_gap(sample.health, observed, observed)}
  end

  defp position(runtime, epoch, run, started, observed) do
    %{
      runtime: runtime,
      epoch: epoch,
      run: run,
      started: started,
      died?: false,
      die_published?: false,
      time: started,
      health: nil,
      observed: observed
    }
  end

  defp advance(previous, sample, actor, observed) when sample.run.run >= previous.run do
    {current, events} =
      if sample.watch.restart? do
        exits = visible_exits(sample, previous.run)
        runs = with_current(exits, sample)
        apply_runs(runs, previous, sample.run, actor)
      else
        {%{previous | run: sample.run.run}, []}
      end

    {status, health} = health_events(previous, sample, actor)
    gaps = health_gap(sample.health, previous.observed, observed)
    {%{current | health: status, observed: observed}, events ++ health ++ gaps}
  end

  defp advance(previous, _, _, observed),
    do: {%{previous | observed: observed}, [{:monotonic_gap, previous.observed, observed}]}

  defp visible_exits(sample, since) do
    {_, epoch} = sample.runtime
    last = sample.run.run - if(sample.run.finished_at == nil, do: 1, else: 0)
    Enum.filter(sample.exits, &(&1.run >= since and &1.run <= last and &1.started >= epoch))
  end

  defp with_current(exits, %{run: %RunRecord{finished_at: nil, run: run}, started: started}),
    do: exits ++ [%{run: run, started: started, finished: nil}]

  defp with_current(exits, %{
         run: %RunRecord{run: run, finished_ns: finished, exit_code: code},
         started: started
       })
       when is_integer(code) do
    case List.last(exits) do
      %{run: ^run} ->
        exits

      _ ->
        exits ++
          [
            %{
              run: run,
              started: started,
              finished: finished,
              code: code
            }
          ]
    end
  end

  defp with_current(exits, _), do: exits

  defp apply_runs(runs, previous, current_run, actor) do
    runs
    |> Enum.zip(Enum.drop(runs, 1) ++ [nil])
    |> Enum.reduce({previous, []}, fn {record, next}, {cursor, events} ->
      restarting? = (next && next.run == record.run + 1) || restart_delay?(current_run, record)
      {cursor, added} = apply_run(cursor, record, actor, restarting?)
      {cursor, [added | events]}
    end)
    |> then(fn {cursor, events} -> {cursor, events |> Enum.reverse() |> List.flatten()} end)
  end

  defp restart_delay?(%RunRecord{run: number, restarting: true}, %{run: number}), do: true
  defp restart_delay?(_, _), do: false

  defp apply_run(cursor, %{run: number}, _, _) when number < cursor.run, do: {cursor, []}

  defp apply_run(cursor, %{run: number} = record, actor, restarting?) when number == cursor.run,
    do: finish_run(cursor, record, actor, restarting?)

  defp apply_run(cursor, record, actor, restarting?) do
    gap = run_gap(cursor, record)

    start = EventOwnership.message(actor, "start", record.started)

    cursor = %{
      cursor
      | run: record.run,
        started: record.started,
        died?: false,
        die_published?: false,
        time: record.started
    }

    {cursor, finished} = finish_run(cursor, record, actor, restarting?)
    {cursor, gap ++ [start | finished]}
  end

  defp run_gap(cursor, record) when record.started < cursor.time,
    do: [{:appliance_gap, record.started, cursor.time}]

  defp run_gap(cursor, record) when record.run != cursor.run + 1 or not cursor.died? do
    first = min(cursor.time + 1, record.started)
    [{:appliance_gap, first, max(first, record.started - 1)}]
  end

  defp run_gap(_, _), do: []

  defp finish_run(%{died?: true} = cursor, _, _, _), do: {cursor, []}
  defp finish_run(cursor, %{finished: nil}, _, _), do: {cursor, []}

  defp finish_run(cursor, %{started: start, finished: finish}, _, _) when finish < start,
    do: {cursor, [{:appliance_gap, finish, start}]}

  defp finish_run(cursor, record, actor, restarting?) do
    duration = div(record.finished - record.started, 1_000_000_000)
    attributes = %{"exitCode" => to_string(record.code), "execDuration" => to_string(duration)}
    attributes = if restarting?, do: Map.put(attributes, "restarting", "true"), else: attributes
    event = EventOwnership.message(actor, "die", record.finished, attributes)
    {%{cursor | died?: true, die_published?: true, time: record.finished}, [event]}
  end

  defp health_events(previous, sample, actor) do
    last = if previous.run == sample.run.run, do: previous.health

    case sample.health do
      {status, time} when last != status ->
        {status, [EventOwnership.message(actor, "health_status: " <> status, time)]}

      value ->
        {health_status(value) || last, []}
    end
  end

  defp health_status("starting"), do: "starting"
  defp health_status({status, _}), do: status
  defp health_status(_), do: nil

  defp health_gap(health, first, last) when health in [:unavailable, :malformed],
    do: [{:monotonic_gap, first, last}]

  defp health_gap(_, _, _), do: []
end
