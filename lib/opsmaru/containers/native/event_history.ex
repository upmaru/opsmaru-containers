defmodule Opsmaru.Containers.Native.EventHistory do
  @moduledoc false

  @window_ms 60_000
  @max_events 512
  @max_bytes 2_097_152
  @max_record_bytes 65_536
  @max_gaps 512
  @nanoseconds_per_ms 1_000_000

  defstruct [
    :started,
    :outage,
    older_gaps: %{},
    queue: :queue.new(),
    gaps: :queue.new(),
    gap_count: 0,
    seq: 0,
    count: 0,
    bytes: 0,
    lost: 0
  ]

  def new(now), do: %__MODULE__{started: now}

  def append(history, event, now) do
    bytes = event |> Jason.encode_to_iodata!() |> IO.iodata_length()

    if bytes > @max_record_bytes do
      event_gap(history, event["timeNano"])
    else
      seq = history.seq + 1

      history = %{
        history
        | seq: seq,
          queue: :queue.in({seq, now, bytes, event}, history.queue),
          count: history.count + 1,
          bytes: history.bytes + bytes
      }

      expire(history, now)
    end
  end

  def gap(history, at), do: gap(history, at, at)

  def gap(history, from, through),
    do: history |> lose() |> remember_gap({:monotonic, from, through})

  def event_gap(history, time), do: event_gap(history, time, time)

  def event_gap(history, from, through),
    do: history |> lose() |> remember_gap({:appliance, from, through})

  def open_outage(history, now), do: %{lose(history) | outage: now}

  def close_outage(history, now) do
    %{history | outage: nil} |> remember_gap({:monotonic, history.outage, now})
  end

  defp lose(history) do
    seq = history.seq + 1
    %{history | seq: seq, lost: seq}
  end

  # Use the appliance clock for external timestamps, and only monotonic time
  # for the age of a collected event. The two hosts need not agree on UTC.
  def replay(_, nil, nil, _, _), do: {:ok, :live_only, []}

  def replay(history, since_ns, until_ns, appliance_now_ns, now)
      when is_integer(appliance_now_ns) do
    offset = appliance_now_ns - to_ns(now)
    replay(history, since_ns, until_ns, {offset, offset}, now)
  end

  def replay(history, since_ns, until_ns, {earliest_offset, latest_offset} = offsets, now)
      when is_integer(earliest_offset) and is_integer(latest_offset) and
             earliest_offset <= latest_offset do
    history = expire(history, now)
    oldest_ns = earliest_offset + to_ns(now - @window_ms)
    began_ns = latest_offset + to_ns(history.started)
    first = window_start(since_ns, offsets, now)

    cond do
      (since_ns || until_ns) < oldest_ns ->
        {:ok, :outside_window, []}

      overlaps_gap?(history, offsets, first, until_ns, now) ->
        {:error, :event_gap}

      true ->
        coverage = if first < began_ns, do: :partial, else: :replay
        {:ok, coverage, replayed(history.queue, first, until_ns)}
    end
  end

  def replay(_, _, _, _, _), do: {:error, :event_clock_unavailable}

  defp to_ns(milliseconds), do: milliseconds * @nanoseconds_per_ms

  defp overlaps_gap?(_, _, first, last, _) when is_integer(last) and last < first, do: false

  defp overlaps_gap?(history, offsets, first, last, now) do
    intervals = Map.values(history.older_gaps) ++ :queue.to_list(history.gaps)

    intervals =
      if history.outage, do: [{:monotonic, history.outage, now} | intervals], else: intervals

    Enum.any?(intervals, &overlaps?(&1, offsets, first, last))
  end

  defp overlaps?({:monotonic, from, through}, {earliest, latest}, first, last) do
    interval = {:appliance, to_ns(from) + earliest, to_ns(through + 1) - 1 + latest}
    overlaps?(interval, nil, first, last)
  end

  defp overlaps?({:appliance, from, through}, _, first, last),
    do: through >= first and (is_nil(last) or from <= last)

  def window_start(since_ns, {earliest, _}, now) do
    oldest = earliest + to_ns(now - @window_ms)
    max(since_ns || oldest, oldest)
  end

  def after_cursor(history, cursor, now, window \\ nil) do
    history = expire(history, now)

    if lost_after?(history, cursor, now, window) do
      {:error, :event_gap}
    else
      events =
        for {seq, _, _, event} <- :queue.to_list(history.queue),
            seq > cursor and in_window?(event, window),
            do: event

      {:ok, history.seq, events}
    end
  end

  defp lost_after?(history, cursor, _, nil), do: cursor < history.lost

  defp lost_after?(history, _, now, {first, last, offsets}),
    do: overlaps_gap?(history, offsets, first, last, now)

  defp in_window?(_, nil), do: true

  defp in_window?(%{"timeNano" => time}, {first, last, _}), do: first <= time and time <= last

  defp replayed(queue, since_ns, until_ns) do
    queue
    |> :queue.to_list()
    |> Enum.filter(fn {_, _, _, %{"timeNano" => time}} ->
      (is_nil(since_ns) or time >= since_ns) and (is_nil(until_ns) or time <= until_ns)
    end)
    |> Enum.sort_by(fn {seq, _, _, event} -> {event["timeNano"], seq} end)
    |> Enum.map(&elem(&1, 3))
  end

  def expire(history, now) do
    case :queue.peek(history.queue) do
      {:value, {seq, received, size, event}} ->
        if now - received > @window_ms or history.count > @max_events or
             history.bytes > @max_bytes do
          history
          |> drop(seq, size)
          |> remember_gap({:appliance, event["timeNano"], event["timeNano"]})
          |> expire(now)
        else
          history
        end

      :empty ->
        history
    end
  end

  # Gap metadata is count-bounded independently from event bodies. Keeping
  # old intervals lets a rounded appliance clock still detect a loss near
  # the history cutoff. Only after exhausting the bound coalesce the oldest
  # intervals conservatively, so ordinary finite disjoint windows can replay.
  defp remember_gap(history, gap) when history.gap_count < @max_gaps do
    %{history | gaps: :queue.in(gap, history.gaps), gap_count: history.gap_count + 1}
  end

  defp remember_gap(history, gap) do
    {{:value, {basis, _, _} = oldest}, retained} = :queue.out(history.gaps)
    older_gaps = Map.update(history.older_gaps, basis, oldest, &combine(&1, oldest))
    %{history | gaps: :queue.in(gap, retained), older_gaps: older_gaps}
  end

  defp combine({basis, a, b}, {basis, c, d}), do: {basis, min(a, c), max(b, d)}

  defp drop(history, seq, size) do
    %{
      history
      | queue: :queue.drop(history.queue),
        count: history.count - 1,
        bytes: history.bytes - size,
        lost: max(history.lost, seq)
    }
  end
end
