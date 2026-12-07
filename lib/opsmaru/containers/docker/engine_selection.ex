defmodule Opsmaru.Containers.Docker.EngineSelection do
  @moduledoc false

  alias Opsmaru.Containers.Docker.CreateReferences
  alias Opsmaru.Containers.{Host, Native}
  alias Opsmaru.Containers.Native.Volumes

  @create_paths ["/containers/create", "/networks/create", "/volumes/create"]

  @doc """
  Chooses `:nested` or `:native` for a container, network or volume create. Hosts without
  `select_engine/2` always get `:nested`, and the body is not decoded for them.
  """
  @spec select(module(), map(), map(), binary(), integer()) ::
          :nested | :native | {:nested, [String.t()]} | {:error, pos_integer(), String.t()}
  def select(
        host,
        request,
        %{route: %{"path" => path} = route, context: context} = admission,
        body,
        deadline
      )
      when path in @create_paths do
    with true <- selects?(host) and available?(path, context),
         {:ok, %{} = decoded} <- Jason.decode(body) do
      classified = Map.merge(request, %{route: route, body: decoded})
      select_create(host, classified, admission, body, deadline)
    else
      _ -> :nested
    end
  end

  def select(_, _, _, _, _), do: :nested

  defp select_create(
         host,
         %{route: %{"path" => "/containers/create"}} = request,
         admission,
         body,
         deadline
       ) do
    with {:ok, references} <- CreateReferences.resolve(body, admission, deadline),
         {:ok, required} <- Native.affinity(references) do
      engine =
        choose(host, admission.context, Map.put(request, :references, references), deadline)

      engine
      |> validate_engine(required, references)
      |> with_nested_names(references, admission.context)
    end
  end

  defp select_create(host, request, admission, _, deadline),
    do: choose(host, admission.context, request, deadline)

  defp choose(host, context, request, deadline) do
    case Host.decide(host, :select_engine, [context, request], deadline) do
      {:ok, :native} -> :native
      _ -> :nested
    end
  end

  defp validate_engine(engine, required, _) when required in [nil, engine], do: engine

  defp validate_engine(engine, required, references) do
    reference = Enum.find(references, &(&1.engine == required))

    {:error, 400,
     "#{reference.kind} #{inspect(reference.reference, printable_limit: 256)} belongs to the #{required} engine and cannot be used by a #{engine} container"}
  end

  defp with_nested_names(:nested, references, context) do
    with true <- Volumes.configured?(context),
         [_ | _] = names <- volume_names(references) do
      {:nested, names}
    else
      _ -> :nested
    end
  end

  defp with_nested_names(result, _, _), do: result

  defp volume_names(references),
    do: for(%{kind: :volume, reference: name} <- references, do: name)

  defp available?("/volumes/create", context), do: Volumes.configured?(context)
  defp available?(_, _), do: true

  @doc false
  def selects?(host),
    do: Code.ensure_loaded?(host) and function_exported?(host, :select_engine, 2)
end
