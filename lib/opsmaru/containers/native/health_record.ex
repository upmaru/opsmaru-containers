defmodule Opsmaru.Containers.Native.HealthRecord do
  @moduledoc false

  alias Opsmaru.Containers.Native.RunRecord

  @path "/.opsmaru/state/health.json"
  @limit 128 * 1024
  @max_log 5
  @max_run 4_294_967_295
  @max_streak 9_223_372_036_854_775_807
  @statuses ~w(starting healthy unhealthy)
  @running ~w(Running Starting Stopping Frozen)

  # The stored Docker config authorizes the extra read. An unconfigured
  # container can have an obsolete health file or one supplied by its image.
  def read(native, container, record, deadline, runtime \\ :observe) do
    if configured?(container) do
      read_current(native, container, record, runtime, deadline)
    else
      :none
    end
  end

  def configured?(%{config: %{"Config" => %{"Healthcheck" => %{"Test" => [mode, _ | _]}}}}),
    do: mode in ["CMD", "CMD-SHELL"]

  def configured?(_), do: false

  # Docker initializes health at a successful launch, even if the child
  # exits before a probe. This is an API projection of pending evidence.
  # Filters and event collection still consume the unprojected record.
  @starting %{"Status" => "starting", "FailingStreak" => 0, "Log" => []}

  def project(_, :malformed, health), do: health

  def project(%{status: status}, _, :pending) when status in @running, do: @starting

  def project(
        _,
        %RunRecord{
          version: 2,
          pid: pid,
          error: nil,
          started_ns: started,
          finished_ns: finished,
          exit_code: code
        },
        :pending
      )
      when is_integer(pid) and is_integer(code) and is_integer(finished) and finished >= started,
      do: @starting

  def project(_, _, health), do: health

  defp read_current(_, %{status: status}, %RunRecord{version: 2, pid: nil}, _, _)
       when status not in @running,
       do: :none

  defp read_current(
         native,
         %{status: status} = container,
         %RunRecord{version: 2, finished_at: nil, pid: pid} = run,
         runtime,
         deadline
       )
       when status in @running and is_integer(pid) do
    read_running(native, container, run, runtime, deadline)
  end

  defp read_current(
         native,
         %{status: status} = container,
         %RunRecord{version: 2} = run,
         _,
         deadline
       )
       when status not in @running,
       do: read_file(native, container, run, deadline)

  defp read_current(_, %{status: status}, :missing, _, _) when status not in @running, do: :none
  defp read_current(_, _, _, _, _), do: :pending

  # The guest's workload PID and the appliance's Incus init PID are in
  # different namespaces. Compare the start times, then check the same
  # appliance PID and start time again before reporting active health.
  defp read_running(native, container, run, runtime, deadline) do
    with {:ok, {_, started}} = identity <- runtime_identity(native, container, runtime, deadline),
         true <- DateTime.compare(run.started_at, started) != :lt,
         %{} = health <- read_file(native, container, run, deadline),
         ^identity <- runtime_identity(native, container, :observe, deadline) do
      health
    else
      result when result in [:malformed, :unavailable] -> result
      _ -> :pending
    end
  end

  defp runtime_identity(native, container, :observe, deadline) do
    case native.backend.instance_state(native.client, container.instance, deadline) do
      {:ok, state} -> runtime_identity(native, container, state, deadline)
      _ -> :pending
    end
  end

  defp runtime_identity(
         _,
         %{status: status},
         %{"status" => status, "pid" => pid, "started_at" => started_at},
         _
       )
       when is_integer(pid) and pid > 0 do
    with {:ok, time, _} <- parse_time(started_at),
         true <- time.year > 1 do
      {:ok, {pid, time}}
    else
      _ -> :pending
    end
  end

  defp runtime_identity(_, _, _, _), do: :pending

  defp read_file(native, container, run, deadline) do
    case native.backend.read_file(native.client, container.instance, @path, @limit, deadline) do
      {:ok, bytes} -> parse(bytes, run.run)
      {:error, :not_found} -> :pending
      {:error, reason} when reason in [:too_large, :not_a_file] -> :malformed
      {:error, _} -> :unavailable
    end
  end

  defp parse(bytes, expected_run) when is_binary(bytes) and byte_size(bytes) <= @limit do
    with {:ok,
          %{
            "version" => 2,
            "run" => run,
            "status" => status,
            "failing_streak" => streak,
            "log" => entries
          } = record} <- Jason.decode(bytes),
         true <- map_size(record) == 5 and is_integer(run) and run in 1..@max_run,
         true <- status in @statuses and is_integer(streak) and streak in 0..@max_streak,
         true <- is_list(entries) and length(entries) <= @max_log,
         {:ok, log} <- log_entries(entries) do
      if run == expected_run,
        do: %{"Status" => status, "FailingStreak" => streak, "Log" => log},
        else: :pending
    else
      _ -> :malformed
    end
  end

  defp parse(_, _), do: :malformed

  defp log_entries(entries) do
    entries
    |> Enum.reduce_while({:ok, []}, fn entry, {:ok, values} ->
      case log_entry(entry) do
        {:ok, result} -> {:cont, {:ok, [result | values]}}
        :malformed -> {:halt, :malformed}
      end
    end)
    |> case do
      {:ok, results} -> {:ok, Enum.reverse(results)}
      :malformed -> :malformed
    end
  end

  defp log_entry(
         %{"start" => start, "end" => finish, "exit_code" => code, "output" => output} = entry
       )
       when map_size(entry) == 4 and is_integer(code) and code in -1..255 and is_binary(output) do
    with {:ok, _, 0} <- parse_time(start),
         {:ok, _, 0} <- parse_time(finish) do
      {:ok, %{"Start" => start, "End" => finish, "ExitCode" => code, "Output" => output}}
    else
      _ -> :malformed
    end
  end

  defp log_entry(_), do: :malformed

  defp parse_time(value) when is_binary(value) and byte_size(value) <= 35,
    do: DateTime.from_iso8601(value)

  defp parse_time(_), do: :error
end
