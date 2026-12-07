defmodule Opsmaru.Containers.Native.RunRecord do
  @moduledoc false
  # The shim's `/.opsmaru/state/run.json`. It is written inside the container,
  # so its root user can change it: it is read as bounded, untrusted input.
  # A record that does not parse, or is too large, is `:malformed`, and the
  # route that needs it answers an error naming the native engine.

  @path "/.opsmaru/state/run.json"
  @limit 65_536
  @exits "/.opsmaru/state/exits.log"
  @exit_line_limit 1_024
  @exit_lines 512
  @exit_limit @exit_lines * @exit_line_limit
  @uint32_max 4_294_967_295
  @v2_fields ~w(version run pid started_at finished_at exit_code signal oom_killed error
                restarting restart_count attach_timeout)
  @exit_fields ~w(version run started_at finished_at exit_code signal oom_killed)

  defstruct [
    :run,
    :pid,
    :started_at,
    :finished_at,
    :exit_code,
    :signal,
    :error,
    version: 1,
    oom_killed: false,
    restarting: false,
    restart_count: 0,
    attach_timeout: false
  ]

  @type t :: %__MODULE__{}

  def path, do: @path
  def limit, do: @limit

  @doc """
  Reads a container's run record: `{:ok, record | :missing | :malformed}`,
  or an error when Incus cannot be read.
  """
  def read(native, container, deadline) do
    case native.backend.read_file(native.client, container.instance, @path, @limit, deadline) do
      {:ok, data} -> {:ok, parse(data)}
      {:error, :not_found} -> {:ok, :missing}
      {:error, reason} when reason in [:too_large, :not_a_file] -> {:ok, :malformed}
      {:error, _} = error -> error
    end
  end

  @doc "Parses a record, or returns `:malformed` for one that is not valid."
  def parse(data) when is_binary(data) and byte_size(data) <= @limit do
    case Jason.decode(data) do
      {:ok, record} -> parse_record(record)
      _ -> :malformed
    end
  end

  def parse(_), do: :malformed

  @doc false
  # The shim commits complete lines only. An interrupted append may leave a
  # bounded partial tail, but every committed line must be valid and ordered.
  def exit(native, container, run, deadline) do
    case native.backend.read_file(
           native.client,
           container.instance,
           @exits,
           @exit_limit,
           deadline
         ) do
      {:ok, data} when is_binary(data) and byte_size(data) <= @exit_limit ->
        {:ok, read_exits(data, run, 0, 0, :missing)}

      {:ok, _} ->
        {:ok, :malformed}

      {:error, :not_found} ->
        {:ok, :missing}

      {:error, reason} when reason in [:too_large, :not_a_file] ->
        {:ok, :malformed}

      {:error, _} = error ->
        error
    end
  end

  defp read_exits(data, target, previous, count, found) do
    case :binary.match(data, "\n", scope: {0, min(byte_size(data), @exit_line_limit)}) do
      :nomatch when byte_size(data) < @exit_line_limit ->
        found

      {index, 1} when count < @exit_lines ->
        <<line::binary-size(index), "\n", rest::binary>> = data

        case parse_exit(line) do
          %__MODULE__{run: run} = record when run > previous ->
            read_exits(rest, target, run, count + 1, retain_exit(record, target, found))

          _ ->
            :malformed
        end

      _ ->
        :malformed
    end
  end

  defp retain_exit(%__MODULE__{run: run} = record, run, _), do: record
  defp retain_exit(_, _, found), do: found

  defp parse_exit(line) do
    with {:ok, %{"version" => 2} = map} <- Jason.decode(line),
         true <- Map.keys(map) -- @exit_fields == [],
         %__MODULE__{finished_at: %DateTime{}, exit_code: code} = record <- parse_record(map),
         true <- is_integer(code) do
      record
    else
      _ -> :malformed
    end
  end

  defp parse_record(%{"version" => version, "run" => run} = record) do
    with true <- is_integer(run) and run in 1..@uint32_max,
         {:ok, started_at} <- time(record["started_at"]),
         {:ok, finished_at} <- optional_time(record["finished_at"]),
         true <- optional?(record["pid"], &(is_integer(&1) and &1 > 0)),
         true <- optional?(record["exit_code"], &(is_integer(&1) and &1 in 0..255)),
         true <- optional?(record["signal"], &(is_binary(&1) and byte_size(&1) <= 16)),
         true <- optional?(record["error"], &(is_binary(&1) and byte_size(&1) <= 4_096)),
         true <- is_boolean(Map.get(record, "oom_killed", false)),
         {:ok, restarting, restart_count, attach_timeout} <- version_fields(version, record) do
      %__MODULE__{
        version: version,
        run: run,
        pid: record["pid"],
        started_at: started_at,
        finished_at: finished_at,
        exit_code: record["exit_code"],
        signal: record["signal"],
        error: record["error"],
        oom_killed: Map.get(record, "oom_killed", false),
        restarting: restarting,
        restart_count: restart_count,
        attach_timeout: attach_timeout
      }
    else
      _ -> :malformed
    end
  end

  defp parse_record(_), do: :malformed

  defp version_fields(1, _), do: {:ok, false, 0, false}

  defp version_fields(2, record) do
    restarting = Map.get(record, "restarting", false)
    restart_count = Map.get(record, "restart_count", 0)
    attach_timeout = Map.get(record, "attach_timeout", false)

    if map_size(Map.drop(record, @v2_fields)) == 0 and is_boolean(restarting) and
         is_boolean(attach_timeout) and is_integer(restart_count) and
         restart_count in 0..@uint32_max,
       do: {:ok, restarting, restart_count, attach_timeout},
       else: :error
  end

  defp version_fields(_, _), do: :error

  defp time(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, time, _} -> {:ok, time}
      _ -> :error
    end
  end

  defp time(_), do: :error

  defp optional_time(nil), do: {:ok, nil}
  defp optional_time(value), do: time(value)

  defp optional?(nil, _), do: true
  defp optional?(value, valid?), do: valid?.(value)
end
