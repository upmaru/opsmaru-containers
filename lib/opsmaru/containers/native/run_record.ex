defmodule Opsmaru.Containers.Native.RunRecord do
  @moduledoc false
  # The shim's `/.opsmaru/state/run.json`. It is written inside the container,
  # so its root user can change it: it is read as bounded, untrusted input.
  # A record that does not parse, or is too large, is `:malformed`, and the
  # route that needs it answers an error naming the native engine.

  alias Opsmaru.Containers.Native.EventTime

  @path "/.opsmaru/state/run.json"
  @limit 65_536
  @uint32_max 4_294_967_295
  @v2_fields ~w(version run pid started_at finished_at exit_code signal oom_killed error
                restarting restart_count attach_timeout)

  defstruct [
    :run,
    :pid,
    :started_at,
    :finished_at,
    :started_ns,
    :finished_ns,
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
    with {:ok, %{"version" => version, "run" => run} = record} <- Jason.decode(data),
         true <- is_integer(run) and run in 1..@uint32_max,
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
        started_ns: nanos(record["started_at"], started_at),
        finished_ns: nanos(record["finished_at"], finished_at),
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

  def parse(_), do: :malformed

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

  defp nanos(_, nil), do: nil

  defp nanos(value, time) do
    case EventTime.nanos(value) do
      {:ok, exact} -> exact
      _ -> DateTime.to_unix(time, :nanosecond)
    end
  end

  defp optional?(nil, _), do: true
  defp optional?(value, valid?), do: valid?.(value)
end
