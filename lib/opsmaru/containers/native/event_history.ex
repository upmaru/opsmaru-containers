defmodule Opsmaru.Containers.Native.EventHistory do
  @moduledoc false

  @window_ms 60_000
  @max_events 512
  @max_bytes 2_097_152
  @max_record_bytes 65_536

  defstruct [:started, :gap_at, queue: :queue.new(), seq: 0, count: 0, bytes: 0, lost: 0]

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

  def gap(history, now) do
    %{history | seq: history.seq + 1, lost: history.seq + 1, gap_at: now}
  end

  # Use the appliance clock for external timestamps, and only monotonic time
  # for the age of a collected event. The two hosts need not agree on UTC.
  def replay(_, nil, nil, _, _), do: {:ok, :live_only, []}

  def replay(history, since_ns, until_ns, appliance_now_ns, now) do
    history = expire(history, now)
    oldest_ns = appliance_now_ns - @window_ms * 1_000_000
    began_ns = appliance_now_ns - max(0, now - history.started) * 1_000_000
    first = since_ns || oldest_ns

    cond do
      (since_ns || until_ns) < oldest_ns ->
        {:ok, :outside_window, []}

      history.gap_at && appliance_now_ns - (now - history.gap_at) * 1_000_000 >= first ->
        {:error, :event_gap}

      true ->
        coverage = if first < began_ns, do: :partial, else: :replay
        {:ok, coverage, replayed(history.queue, since_ns, until_ns)}
    end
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
            |> Map.put(:gap_at, max(history.gap_at || received, received))
            |> expire(now)

          true ->
            history
        end

      :empty ->
        history
    end
  end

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
