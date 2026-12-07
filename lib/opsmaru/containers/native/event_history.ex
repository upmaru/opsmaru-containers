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
    :older_gap,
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
      gap(history, now)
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

  def gap(history, from, through) do
    seq = history.seq + 1
    %{history | seq: seq, lost: seq} |> remember_gap({from, through})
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
    first = since_ns || oldest_ns

    cond do
      (since_ns || until_ns) < oldest_ns ->
        {:ok, :outside_window, []}

      overlaps_gap?(history, offsets, first, until_ns) ->
        {:error, :event_gap}

      true ->
        coverage = if first < began_ns, do: :partial, else: :replay
        {:ok, coverage, replayed(history.queue, since_ns, until_ns)}
    end
  end

  def replay(_, _, _, _, _), do: {:error, :event_clock_unavailable}

  defp to_ns(milliseconds), do: milliseconds * @nanoseconds_per_ms

  defp overlaps_gap?(history, offsets, first, last) do
    intervals = [history.older_gap | :queue.to_list(history.gaps)]
    Enum.any?(intervals, &overlaps?(&1, offsets, first, last))
  end

  defp overlaps?(nil, _, _, _), do: false

  defp overlaps?({from, through}, {earliest, latest}, first, last) do
    gap_begin = to_ns(from) + earliest
    gap_end = to_ns(through + 1) - 1 + latest
    gap_end >= first and (is_nil(last) or gap_begin <= last)
  end

  def after_cursor(history, cursor, now) do
    history = expire(history, now)

    if cursor < history.lost do
      {:error, :event_gap}
    else
      events = for {seq, _, _, event} <- :queue.to_list(history.queue), seq > cursor, do: event
      {:ok, history.seq, events}
    end
  end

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
      {:value, {seq, received, size, _}} ->
        cond do
          now - received > @window_ms ->
            history |> drop(seq, size) |> expire(now)

          history.count > @max_events or history.bytes > @max_bytes ->
            history
            |> drop(seq, size)
            |> remember_gap({received, received})
            |> expire(now)

          true ->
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
    {{:value, oldest}, retained} = :queue.out(history.gaps)
    %{history | gaps: :queue.in(gap, retained), older_gap: combine(history.older_gap, oldest)}
  end

  defp combine(nil, gap), do: gap
  defp combine({a, b}, {c, d}), do: {min(a, c), max(b, d)}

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
