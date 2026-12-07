defmodule Opsmaru.Containers.Docker.EventsStream do
  @moduledoc false

  alias Opsmaru.Containers.Docker.{HTTP, Version}

  @filters ~w(type container event label network volume image)
  @fuzzy_actions ~w(health_status exec_create exec_start)
  @line_types ~w(application/json application/jsonl application/x-ndjson)
  @sequence "application/json-seq"
  @max_record 65_536
  @date ~r/\A[A-Za-z]{3}, (\d\d) ([A-Za-z]{3}) (\d{4}) (\d\d:\d\d:\d\d) GMT\z/
  @months ~w(Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec)

  defstruct [:response, :prefix, :legacy?, buffer: ""]

  def query(raw) do
    # Go's form Get returns the first value of a repeated parameter.
    fields = raw |> URI.query_decoder() |> Enum.reverse() |> Map.new()

    with {:ok, since} <- time_param(fields["since"]),
         {:ok, until_time} <- time_param(fields["until"]),
         {:ok, filters} <- filters(fields["filters"]) do
      {:ok, %{since: since, until: until_time, filters: filters}}
    else
      _ -> {:error, 400, "Invalid Docker event query"}
    end
  rescue
    ArgumentError -> {:error, 400, "Invalid Docker event query"}
  end

  def unsupported(%{filters: filters}), do: Map.keys(filters) -- @filters

  def appliance_time(%{since: nil, until: nil}, _, _), do: {:ok, 0}

  def appliance_time(_, headers, {sent, received})
      when is_integer(sent) and is_integer(received) and sent <= received do
    # Date is rounded down to a second on the appliance. Its original sample
    # can have been taken anywhere between our send and header receipt.
    with [header] <- values(headers, "date"),
         [_, day, month, year, time] <- Regex.run(@date, header),
         month_index when is_integer(month_index) <- Enum.find_index(@months, &(&1 == month)),
         month <- Integer.to_string(month_index + 1) |> String.pad_leading(2, "0"),
         {:ok, date, _} <- DateTime.from_iso8601("#{year}-#{month}-#{day}T#{time}Z") do
      date_ns = DateTime.to_unix(date, :nanosecond)
      {:ok, {date_ns - received, date_ns + 999_999_999 - sent}}
    else
      _ -> unknown_clock()
    end
  end

  def appliance_time(_, _, _), do: unknown_clock()

  defp unknown_clock, do: {:error, 502, "Docker engine did not supply a clock for event replay"}

  # A finite range wholly before Date has no live tail. A loss after the
  # replay snapshot cannot invalidate those already retained records.
  def historical_only?(%{until: until_ns}, {earliest, _}, {_, received})
      when is_integer(until_ns),
      do: until_ns < earliest + received

  def historical_only?(_, _, _), do: false

  def open(response, version) do
    with {:ok, parsed} <- Version.parse(version),
         true <- values(response.headers, "content-encoding") in [[], ["identity"]],
         [type] <- values(response.headers, "content-type"),
         {:ok, prefix} <- framing(type) do
      {:ok, %__MODULE__{response: response, prefix: prefix, legacy?: parsed < {1, 52}}}
    else
      _ -> {:error, 502, "Invalid Docker event stream framing"}
    end
  end

  def encode(stream, event) do
    body = if stream.legacy?, do: legacy(event), else: event
    [stream.prefix, Jason.encode_to_iodata!(body), "\n"]
  end

  defp legacy(%{"Type" => "container", "Actor" => actor, "Action" => action} = event) do
    Map.merge(event, %{
      "id" => actor["ID"],
      "status" => action,
      "from" => actor["Attributes"]["image"] || ""
    })
  end

  defp legacy(event), do: event

  # Docker records can cross HTTP chunk boundaries. Forward the complete
  # original record bytes so an injected native record never splits a record.
  def next(%__MODULE__{buffer: buffer} = stream) do
    case :binary.match(buffer, "\n") do
      {offset, 1} when offset <= @max_record ->
        <<line::binary-size(offset), _lf, rest::binary>> = buffer

        if valid_record?(line, stream.prefix),
          do: {:ok, [line, "\n"], %{stream | buffer: rest}},
          else: {:error, :invalid_event_record}

      :nomatch when byte_size(buffer) <= @max_record ->
        fill(stream)

      _ ->
        {:error, :event_record_limit}
    end
  end

  defp fill(stream) do
    case HTTP.next(stream.response) do
      {:ok, bytes, response} ->
        next(%{stream | response: response, buffer: stream.buffer <> bytes})

      :eof when stream.buffer == "" ->
        :eof

      :eof ->
        {:error, :truncated_event_record}

      {:error, _} = error ->
        error
    end
  end

  defp valid_record?(<<0x1E, body::binary>>, <<0x1E>>), do: object?(body)
  defp valid_record?(line, ""), do: object?(line)
  defp valid_record?(_, _), do: false

  defp object?(line), do: match?({:ok, value} when is_map(value), Jason.decode(line))

  def matches?(event, query) do
    event_time = event["timeNano"]

    (is_nil(query.until) or event_time <= query.until) and
      Enum.all?(query.filters, &matches_filter?(&1, event))
  end

  defp matches_filter?({_, values}, _) when map_size(values) == 0, do: true
  defp matches_filter?({"type", values}, event), do: Map.get(values, event["Type"], false)

  defp matches_filter?({"event", values}, event) do
    if Enum.any?(@fuzzy_actions, &Map.has_key?(values, &1)),
      do: fuzzy?(values, event["Action"]),
      else: Map.get(values, event["Action"], false)
  end

  defp matches_filter?({"label", values}, event) do
    attrs = event["Actor"]["Attributes"]

    Enum.all?(values, fn {label, _} ->
      case String.split(label, "=", parts: 2) do
        [key, value] -> Map.fetch(attrs, key) == {:ok, value}
        [key] -> Map.has_key?(attrs, key)
      end
    end)
  end

  defp matches_filter?({"image", values}, event) do
    actor = event["Actor"]
    names = [actor["ID"], actor["Attributes"]["image"] || ""]
    Enum.any?(names ++ Enum.map(names, &familiar_name/1), &Map.get(values, &1, false))
  end

  defp matches_filter?({key, values}, event) when key in ~w(container network volume) do
    actor = event["Actor"]
    fuzzy?(values, actor["ID"]) or fuzzy?(values, actor["Attributes"]["name"] || "")
  end

  defp matches_filter?(_, _), do: false

  defp fuzzy?(values, candidate),
    do: Enum.any?(values, fn {value, _} -> String.starts_with?(candidate, value) end)

  defp familiar_name(value) do
    parts = value |> String.split("@", parts: 2) |> hd() |> String.split("/")
    {last, path} = List.pop_at(parts, -1)
    name = last |> String.split(":", parts: 2) |> hd()

    case path do
      [registry, "library"] when registry in ~w(docker.io index.docker.io) ->
        name

      [registry | rest] when registry in ~w(docker.io index.docker.io) ->
        Enum.join(rest ++ [name], "/")

      ["library"] ->
        name

      _ ->
        Enum.join(path ++ [name], "/")
    end
  end

  defp time_param(value) when value in [nil, ""], do: {:ok, nil}

  defp time_param(value) do
    with [seconds | suffix] <- String.split(value, ".", parts: 2),
         {integer, ""} <- Integer.parse(seconds),
         true <- integer in -9_223_372_036_854_775_808..9_223_372_036_854_775_807,
         {:ok, nanos} <- fraction(suffix) do
      {:ok, integer * 1_000_000_000 + nanos}
    else
      _ -> :error
    end
  end

  defp fraction(suffix) when suffix in [[], [""]], do: {:ok, 0}

  defp fraction([value]) do
    if Regex.match?(~r/\A[0-9]{1,20}\z/, value) do
      {:ok, value |> String.slice(0, 9) |> String.pad_trailing(9, "0") |> String.to_integer()}
    else
      :error
    end
  end

  defp filters(raw) when raw in [nil, ""], do: {:ok, %{}}

  defp filters(raw) do
    case Jason.decode(raw) do
      {:ok, nil} -> {:ok, %{}}
      {:ok, decoded} when is_map(decoded) -> normalize(decoded)
      _ -> :error
    end
  end

  defp normalize(decoded) do
    Enum.reduce_while(decoded, {:ok, %{}}, fn {key, values}, {:ok, acc} ->
      case values_map(values) do
        {:ok, typed} -> {:cont, {:ok, Map.put(acc, key, typed)}}
        :error -> {:halt, :error}
      end
    end)
  end

  defp values_map(nil), do: {:ok, %{}}

  defp values_map(values) when is_list(values) do
    if Enum.all?(values, &is_binary/1),
      do: {:ok, Map.new(values, &{&1, true})},
      else: :error
  end

  defp values_map(values) when is_map(values) do
    if Enum.all?(Map.values(values), &is_boolean/1), do: {:ok, values}, else: :error
  end

  defp values_map(_), do: :error

  defp framing(@sequence), do: {:ok, <<0x1E>>}
  defp framing(type) when type in @line_types, do: {:ok, ""}
  defp framing(_), do: :error

  defp values(headers, name), do: for({^name, value} <- headers, do: value)
end
