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
  def read(native, container, record, deadline, runtime_started_at \\ nil) do
    if configured?(container) do
      read_current(native, container, record, runtime_started_at, deadline)
    else
      :none
    end
  end

  defp configured?(%{config: %{"Config" => %{"Healthcheck" => %{"Test" => [mode, _ | _]}}}}),
    do: mode in ["CMD", "CMD-SHELL"]

  defp configured?(_), do: false

  defp read_current(_, %{status: status}, %RunRecord{version: 2, pid: nil}, _, _)
       when status not in @running,
       do: :none

  defp read_current(native, container, %RunRecord{version: 2} = run, runtime_started_at, deadline) do
    if current_run?(container, run, runtime_started_at) do
      case native.backend.read_file(native.client, container.instance, @path, @limit, deadline) do
        {:ok, bytes} -> parse(bytes, run.run)
        {:error, :not_found} -> :pending
        {:error, reason} when reason in [:too_large, :not_a_file] -> :malformed
        {:error, _} -> :unavailable
      end
    else
      :pending
    end
  end

  defp read_current(_, %{status: status}, :missing, _, _) when status not in @running, do: :none
  defp read_current(_, _, _, _, _), do: :pending

  defp current_run?(%{status: status}, run, runtime_started_at) when status in @running do
    is_nil(run.finished_at) and is_integer(run.pid) and
      started_with_runtime?(run.started_at, runtime_started_at)
  end

  defp current_run?(_, run, _), do: is_integer(run.pid)

  defp started_with_runtime?(started_at, runtime_started_at) do
    case utc_time(runtime_started_at) do
      {:ok, runtime} -> DateTime.compare(started_at, runtime) != :lt
      _ -> true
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
    with {:ok, _} <- utc_time(start),
         {:ok, _} <- utc_time(finish) do
      {:ok, %{"Start" => start, "End" => finish, "ExitCode" => code, "Output" => output}}
    else
      _ -> :malformed
    end
  end

  defp log_entry(_), do: :malformed

  defp utc_time(value) when is_binary(value) and byte_size(value) <= 35 do
    case DateTime.from_iso8601(value) do
      {:ok, time, 0} -> {:ok, time}
      _ -> :error
    end
  end

  defp utc_time(_), do: :error
end
