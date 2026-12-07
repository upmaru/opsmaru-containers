defmodule Opsmaru.Containers.Docker.EngineSelection do
  @moduledoc false

  alias Opsmaru.Containers.Host
  alias Opsmaru.Containers.Native.Volumes

  @create_paths ["/containers/create", "/networks/create", "/volumes/create"]

  @doc """
  Chooses `:nested` or `:native` for a container, network or volume create. Hosts without
  `select_engine/2` always get `:nested`, and the body is not decoded for them.
  """
  @spec select(module(), map(), map(), binary(), integer()) :: :nested | :native
  def select(host, request, %{route: %{"path" => path} = route, context: context}, body, deadline)
      when path in @create_paths do
    with true <- selects?(host) and available?(path, context),
         {:ok, %{} = decoded} <- Jason.decode(body),
         create_request = Map.merge(request, %{route: route, body: decoded}),
         {:ok, :native} <- Host.decide(host, :select_engine, [context, create_request], deadline) do
      :native
    else
      _ -> :nested
    end
  end

  def select(_, _, _, _, _), do: :nested

  defp available?("/volumes/create", context), do: Volumes.configured?(context)
  defp available?(_, _), do: true

  @doc false
  def selects?(host),
    do: Code.ensure_loaded?(host) and function_exported?(host, :select_engine, 2)
end
