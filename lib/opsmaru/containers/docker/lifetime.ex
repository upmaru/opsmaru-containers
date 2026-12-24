defmodule Opsmaru.Containers.Docker.Lifetime do
  @moduledoc false
  # Which of the Plug's limits bounds a request's response. A follow has no
  # end of its own, a transfer ends with its data, and everything else is
  # expected to finish soon (design decision 1 of
  # bound-responses-by-purpose).

  @follow [{"GET", "/events"}, {"POST", "/containers/{name:.*}/wait"}]

  @transfer [
    {"POST", "/images/create"},
    {"POST", "/images/load"},
    {"POST", "/images/{name:.*}/push"},
    {"POST", "/build"},
    {"GET", "/images/get"},
    {"GET", "/images/{name:.*}/get"},
    {"GET", "/containers/{name:.*}/export"},
    {"GET", "/containers/{name:.*}/archive"},
    {"PUT", "/containers/{name:.*}/archive"}
  ]

  # What dockerd reads as false, in any case.
  @false_values ["", "0", "no", "false", "none"]

  @doc "The class of a matched route: `:follow`, `:transfer` or `:stream`."
  def class(%{"method" => method, "path" => path}, query) do
    case {method, path} do
      {"GET", "/containers/{name:.*}/logs"} -> follow_if(query, "follow", false)
      {"GET", "/containers/{name:.*}/stats"} -> follow_if(query, "stream", true)
      route when route in @follow -> :follow
      route when route in @transfer -> :transfer
      _ -> :stream
    end
  end

  def class(_, _), do: :stream

  defp follow_if(query, key, default),
    do: if(flag?(query, key, default), do: :follow, else: :stream)

  defp flag?(query, key, default) do
    case URI.decode_query(query) do
      %{^key => value} -> String.downcase(value) not in @false_values
      _ -> default
    end
  end
end
