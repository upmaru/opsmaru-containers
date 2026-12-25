defmodule Opsmaru.Containers.Docker.Query do
  @moduledoc false
  # Query strings as dockerd reads them. The nested engine gets a request's
  # query unchanged, so whatever checks, routes, limits or serves the request
  # here must read the value dockerd will.

  # What dockerd reads as false, in any case.
  @false_values ["", "0", "no", "false", "none"]

  @doc "The query's keys, each with its first value, which is the one dockerd takes."
  @spec decode(String.t()) :: %{String.t() => String.t()}
  def decode(query) do
    query
    |> URI.query_decoder()
    |> Enum.reduce(%{}, fn {key, value}, decoded -> Map.put_new(decoded, key, value) end)
  end

  @doc "Whether dockerd reads a value as true. An absent one is `nil`, and false."
  @spec true?(String.t() | nil) :: boolean()
  def true?(value), do: is_binary(value) and String.downcase(value) not in @false_values
end
