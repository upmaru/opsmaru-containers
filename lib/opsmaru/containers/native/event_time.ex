defmodule Opsmaru.Containers.Native.EventTime do
  @moduledoc false

  @timestamp ~r/\A\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.([0-9]{1,9}))?(?:Z|[+-]\d\d:\d\d)\z/

  def nanos(timestamp) when is_binary(timestamp) and byte_size(timestamp) <= 35 do
    with [_, fraction] <- Regex.run(@timestamp, timestamp, capture: [0, 1], return: :binary),
         {:ok, datetime, _} <- DateTime.from_iso8601(timestamp) do
      fraction = fraction |> String.pad_trailing(9, "0") |> String.to_integer()
      {:ok, DateTime.to_unix(datetime) * 1_000_000_000 + fraction}
    else
      _ -> :invalid_time
    end
  end

  def nanos(_), do: :invalid_time
end
