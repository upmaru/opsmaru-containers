defmodule Opsmaru.Containers.Native.DetachKeys do
  @moduledoc false

  @max_encoded_keys 256
  @control ~c"@abcdefghijklmnopqrstuvwxyz[\\]^_"

  def parse(value) when value in [nil, ""], do: {:ok, <<16, 17>>}

  def parse(value) when is_binary(value) and byte_size(value) <= @max_encoded_keys do
    keys = value |> :binary.split(",", [:global]) |> Enum.map(&key/1)
    if :error in keys, do: :error, else: {:ok, :erlang.list_to_binary(keys)}
  end

  def parse(_), do: :error

  defp key(<<byte>>), do: byte
  defp key("DEL"), do: 127

  defp key(<<"ctrl-", char>>) do
    Enum.find_index(@control, &(&1 == char)) || :error
  end

  defp key(_), do: :error

  # Preserve the longest suffix that could start the next chunk's escape.
  # False prefixes and a partial prefix at input EOF remain client data.
  def split(nil, _, bytes), do: {:more, bytes, ""}

  def split(keys, pending, bytes) do
    data = pending <> bytes

    case :binary.match(data, keys) do
      {size, _} ->
        {:detach, binary_part(data, 0, size)}

      :nomatch ->
        matched = suffix_size(keys, data, min(byte_size(data), byte_size(keys) - 1))
        size = byte_size(data) - matched
        <<output::binary-size(size), suffix::binary>> = data
        {:more, output, suffix}
    end
  end

  defp suffix_size(_, _, 0), do: 0

  defp suffix_size(keys, data, length) do
    if binary_part(data, byte_size(data) - length, length) == binary_part(keys, 0, length),
      do: length,
      else: suffix_size(keys, data, length - 1)
  end
end
