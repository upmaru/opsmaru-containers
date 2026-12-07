defmodule Opsmaru.Containers.Docker.EngineSelection do
  @moduledoc false

  alias Opsmaru.Containers.{Context, Host, Native}
  alias Opsmaru.Containers.Docker.{BindPolicy, CreateReferences}
  alias Opsmaru.Containers.Native.{Networks, Target, Volumes}

  @create_paths ["/containers/create", "/networks/create", "/volumes/create"]

  @doc """
  Chooses the engine for a container, network or volume create. A trusted
  Compose placement constrains the result when the request carries its
  project label. Hosts without placement or a selector keep nested routing
  without decoding the body.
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
    case compose_placement(context, body) do
      :unplaced ->
        select_unplaced(host, request, admission, body, deadline)

      {:ok, {project, :native}} ->
        select_retained_native(host, request, admission, body, deadline, project)

      {:ok, {_project, :nested}} ->
        select_create(host, %{route: route}, admission, body, deadline, :nested)

      {:error, _, _} = error ->
        error
    end
  end

  def select(_, _, _, _, _), do: :nested

  defp select_unplaced(
         host,
         request,
         %{route: route, context: context} = admission,
         body,
         deadline
       ) do
    with true <- selects?(host) and available?(route["path"], context),
         {:ok, %{} = decoded} <- Jason.decode(body) do
      classified = Map.merge(request, %{route: route, body: decoded})
      select_create(host, classified, admission, body, deadline, :unplaced)
    else
      _ -> :nested
    end
  end

  defp select_retained_native(
         host,
         request,
         %{route: route, context: context} = admission,
         body,
         deadline,
         project
       ) do
    with true <- selects?(host) and native_available?(route["path"], context),
         :ok <- supported_platform(route, request),
         {:ok, decoded} <- Jason.decode(body) do
      classified = Map.merge(request, %{route: route, body: decoded, compose_project: project})
      select_create(host, classified, admission, body, deadline, {:native, project})
    else
      false -> native_unavailable(project)
      {:error, _, _} = error -> error
      _ -> invalid_placement()
    end
  end

  defp compose_placement(%Context{compose_placements: %{} = placements}, body) do
    with {:ok, object} <- BindPolicy.decode_object(body),
         {:ok, project} <- BindPolicy.compose_project(object) do
      {:ok, {project, Map.get(placements, project, :nested)}}
    else
      :unplaced -> :unplaced
      _ -> invalid_placement()
    end
  end

  defp compose_placement(_, _), do: :unplaced

  defp native_available?("/networks/create", context), do: Networks.configured?(context)
  defp native_available?("/volumes/create", context), do: Volumes.configured?(context)
  defp native_available?(_, %{target: %{native: %Target{}}}), do: true
  defp native_available?(_, _), do: false

  defp supported_platform(%{"path" => "/containers/create"}, request) do
    case URI.decode_query(Map.get(request, :query, "")) do
      %{"platform" => _} ->
        {:error, 400, "native Compose container create does not support an explicit platform"}

      _ ->
        :ok
    end
  rescue
    ArgumentError -> {:error, 400, "Invalid Docker query"}
  end

  defp supported_platform(_, _), do: :ok

  defp native_unavailable(project),
    do:
      {:error, 503,
       "native engine unavailable for Compose project #{inspect(project, printable_limit: 256)}"}

  defp invalid_placement, do: {:error, 400, "Invalid Compose create labels"}

  defp select_create(
         host,
         %{route: %{"path" => "/containers/create"}} = request,
         admission,
         body,
         deadline,
         placement
       ) do
    with {:ok, references} <- CreateReferences.resolve(body, admission, deadline),
         {:ok, required} <- Native.affinity(references) do
      engine =
        choose(
          host,
          admission.context,
          Map.put(request, :references, references),
          deadline,
          placement
        )

      engine
      |> validate_engine(required, references)
      |> with_nested_names(references, admission.context)
    end
  end

  defp select_create(host, request, admission, _, deadline, placement),
    do: choose(host, admission.context, request, deadline, placement)

  defp choose(_, _, _, _, :nested), do: :nested

  defp choose(host, context, request, deadline, {:native, project}) do
    case Host.call(host, :select_engine, [context, request], deadline) do
      {:ok, :native} ->
        :native

      {:ok, _} ->
        {:error, 400,
         "Compose project #{inspect(project, printable_limit: 256)} requires the native engine for this create"}

      _ ->
        native_unavailable(project)
    end
  end

  defp choose(host, context, request, deadline, :unplaced) do
    case Host.decide(host, :select_engine, [context, request], deadline) do
      {:ok, :native} -> :native
      _ -> :nested
    end
  end

  defp validate_engine({:error, _, _} = error, _, _), do: error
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
