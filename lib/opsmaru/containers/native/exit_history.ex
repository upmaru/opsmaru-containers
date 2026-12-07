defmodule Opsmaru.Containers.Native.ExitHistory do
  @moduledoc false

  alias Opsmaru.Containers.Native.EventTime

  @path "/.opsmaru/state/exits.log"
  @max_lines 512
  @max_line 1_024
  @limit @max_lines * @max_line
  @max_run 4_294_967_295

  # Only the shim's newline-terminated records are committed. An append
  # still in progress is ignored and can be picked up by the next sample.
  def read(native, instance, deadline) do
    case native.backend.read_file(native.client, instance, @path, @limit, deadline) do
      {:ok, data} -> parse(data)
      {:error, :not_found} -> {:ok, []}
      {:error, reason} when reason in [:too_large, :not_a_file] -> {:error, :exit_history}
      {:error, _} = error -> error
    end
  end

  def parse(data) when is_binary(data) and byte_size(data) <= @limit,
    do: lines(data, [], 0, 0)

  def parse(_), do: {:error, :exit_history}

  defp lines(data, records, previous, count) do
    case :binary.match(data, "\n") do
      {size, 1} when size < @max_line and count < @max_lines ->
        <<line::binary-size(size), _newline, rest::binary>> = data

        case record(line, previous) do
          {:ok, record} -> lines(rest, [record | records], record.run, count + 1)
          :error -> {:error, :exit_history}
        end

      :nomatch when byte_size(data) < @max_line ->
        {:ok, Enum.reverse(records)}

      _ ->
        {:error, :exit_history}
    end
  end

  defp record(line, previous) do
    with {:ok,
          %{
            "version" => 2,
            "run" => run,
            "started_at" => start,
            "finished_at" => finish,
            "exit_code" => code,
            "signal" => signal,
            "oom_killed" => oom?
          } = fields} <- Jason.decode(line),
         true <-
           map_size(fields) == 7 and is_integer(run) and run in 1..@max_run and run > previous,
         true <- is_integer(code) and code in 0..255 and is_boolean(oom?),
         true <- is_nil(signal) or (is_binary(signal) and byte_size(signal) <= 16),
         {:ok, started} <- EventTime.nanos(start),
         {:ok, finished} when finished >= started <- EventTime.nanos(finish) do
      {:ok, %{run: run, started: started, finished: finished, code: code}}
    else
      _ -> :error
    end
  end
end
