defmodule Opsmaru.Containers.Docker.Routing do
  @moduledoc false
  # Engine routing after admission. A missing native target, a missing route
  # classification, or a reserved native route keeps the nested relay.

  alias Opsmaru.Containers.Docker.{Query, Route}

  alias Opsmaru.Containers.Native.{
    Names,
    NetworkCreate,
    NetworkRemove,
    Networks,
    Resolver,
    Target,
    Volumes
  }

  @type t ::
          :nested
          | {:list, [map()]}
          | {:prune, [map()]}
          | {:network_list, [map()]}
          | {:network_prune, [map()]}
          | {:network_remove, map()}
          | {:network, map()}
          | {:network_membership, :connect | :disconnect, :nested | map()}
          | {:volume, atom(), map()}
          | {:volume_list, [map()]}
          | {:volume_prune, [map()]}
          | {:native, Opsmaru.Containers.Native.Container.t()}
          | {:native_exec, Opsmaru.Containers.Native.Container.t(), String.t()}
          | {:error, pos_integer(), String.t()}

  @spec route(map(), String.t(), integer()) :: t()
  def route(%{context: %{target: %{native: nil}}}, _, _), do: :nested
  def route(%{route: route}, _, _) when not is_map_key(route, "native"), do: :nested
  def route(%{route: %{"native" => %{"class" => "reserved"}}}, _, _), do: :nested

  # Dockerd must validate the original event request before Plug can merge.
  def route(%{route: %{"path" => "/events"}}, _, _), do: :nested

  def route(%{route: %{"path" => "/networks/create"}}, _, _), do: :nested

  def route(%{route: %{"path" => "/networks/prune"}} = admission, _, deadline) do
    case NetworkRemove.candidates(admission.context, deadline) do
      {:ok, []} -> :nested
      {:ok, networks} -> {:network_prune, networks}
      error -> error
    end
  end

  def route(
        %{route: %{"method" => "DELETE", "path" => "/networks/{id:.*}"}} = admission,
        _,
        deadline
      ) do
    reference = Route.reference(admission.route, admission.decoded_path)

    with {:ok, networks} <- NetworkRemove.candidates(admission.context, deadline) do
      case Networks.resolve(networks, admission.context, reference, admission.maximum, deadline) do
        {:network, network} -> {:network_remove, network}
        :nested -> pending_network(admission.context, reference, deadline)
        error -> error
      end
    end
  end

  def route(%{route: %{"path" => path} = route} = admission, _, deadline)
      when path in ["/networks/{id:.*}/connect", "/networks/{id:.*}/disconnect"] do
    if Networks.configured?(admission.context) do
      action = if String.ends_with?(path, "/connect"), do: :connect, else: :disconnect
      reference = Route.reference(route, admission.decoded_path)
      membership_route(admission, action, reference, deadline)
    else
      :nested
    end
  end

  def route(%{route: %{"path" => "/networks" <> _} = route} = admission, _, deadline) do
    with {:ok, networks} <- Networks.list(admission.context, deadline) do
      route_network_read_or_refusal(route, networks, admission, deadline)
    end
  end

  def route(%{route: %{"path" => "/volumes/create"}}, _, _), do: :nested

  def route(%{route: %{"path" => path}} = admission, _, deadline)
      when path in ["/volumes", "/volumes/prune"] do
    if Volumes.configured?(admission.context),
      do: route_volume_collection(path, admission.context, deadline),
      else: :nested
  end

  def route(%{route: %{"path" => "/volumes/{name:.*}"} = route} = admission, _, deadline) do
    reference = Route.reference(route, admission.decoded_path)

    with {:ok, volume} <- Volumes.lookup(admission.context, reference, deadline) do
      route_volume(volume, route)
    end
  end

  def route(%{route: %{"path" => path}} = admission, raw_query, deadline) do
    with {:ok, containers} <- Resolver.containers(admission.context, deadline) do
      route(path, containers, admission, raw_query, deadline)
    end
  end

  defp route_volume_collection(path, context, deadline) do
    case {path, Volumes.list(context, deadline)} do
      {_, {:ok, []}} -> :nested
      {"/volumes", {:ok, volumes}} -> {:volume_list, volumes}
      {"/volumes/prune", {:ok, volumes}} -> {:volume_prune, volumes}
      {_, error} -> error
    end
  end

  defp route_volume(nil, _), do: :nested
  defp route_volume(volume, %{"method" => "GET"}), do: {:volume, :inspect, volume}
  defp route_volume(volume, %{"method" => "DELETE"}), do: {:volume, :remove, volume}

  defp route_volume(_, %{"native" => %{"class" => "refused", "reason" => reason}}),
    do: {:error, 501, "native engine: #{reason}"}

  defp route_network_read_or_refusal(%{"path" => path}, networks, _, _)
       when path in ["/networks", "/networks/"] do
    if networks == [], do: :nested, else: {:network_list, networks}
  end

  defp route_network_read_or_refusal(route, networks, admission, deadline) do
    reference = Route.reference(route, admission.decoded_path)

    case Networks.resolve(networks, admission.context, reference, admission.maximum, deadline) do
      {:network, _} = resolution ->
        case route["native"] do
          %{"class" => "refused", "reason" => reason} -> {:error, 501, "native engine: #{reason}"}
          _ -> resolution
        end

      :nested ->
        if route["native"]["class"] == "refused",
          do: pending_network(admission.context, reference, deadline),
          else: :nested

      error ->
        error
    end
  end

  defp membership_route(admission, action, reference, deadline) do
    context = admission.context

    with {:ok, networks} <- Networks.list(context, deadline) do
      case Networks.resolve(networks, context, reference, admission.maximum, deadline) do
        {:network, network} -> {:network_membership, action, network}
        :nested -> membership_nested(context, action, reference, deadline)
        error -> error
      end
    end
  end

  defp membership_nested(context, action, reference, deadline) do
    case pending_network(context, reference, deadline) do
      :nested -> {:network_membership, action, :nested}
      error -> error
    end
  end

  defp pending_network(context, reference, deadline) do
    case NetworkCreate.reserved?(context, reference, deadline) do
      {:ok, true} -> {:error, 503, "native engine: the network is still being provisioned"}
      {:ok, false} -> :nested
      error -> error
    end
  end

  defp route(path, [], _, _, _) when path in ["/containers/json", "/containers/prune"],
    do: :nested

  defp route("/containers/json", containers, _, _, _), do: {:list, containers}
  defp route("/containers/prune", containers, _, _, _), do: {:prune, containers}

  defp route("/containers/create", containers, _, raw_query, _),
    do: Names.check_native(containers, Query.decode(raw_query)["name"], :create)

  defp route("/exec/" <> _, containers, admission, _, _) do
    exec_id = Route.reference(admission.route, admission.decoded_path)

    case Enum.find(containers, &Map.has_key?(&1.execs, exec_id)) do
      nil -> :nested
      container -> {:native_exec, container, exec_id}
    end
  end

  defp route(path, containers, admission, raw_query, deadline) do
    reference = Route.reference(admission.route, admission.decoded_path)

    case Resolver.resolve_in(
           containers,
           admission.context,
           reference,
           admission.maximum,
           deadline
         ) do
      :nested when path == "/containers/{name:.*}/rename" ->
        Names.check_native(containers, Query.decode(raw_query)["name"], :rename)

      :nested ->
        :nested

      {:native, container} ->
        native(admission.route, container)

      {:error, _, _} = error ->
        error
    end
  end

  defp native(
         %{"path" => "/containers/{name:.*}/resize", "native" => %{"reason" => reason}},
         container
       ) do
    if Target.attach_supported?(container.init),
      do: {:native, container},
      else: {:error, 501, "native engine: #{reason}"}
  end

  defp native(%{"native" => %{"class" => "refused", "reason" => reason}}, _),
    do: {:error, 501, "native engine: #{reason}"}

  defp native(%{"native" => %{"class" => "translated"}}, container), do: {:native, container}

  @doc "The answer for a translated route this release does not serve yet."
  def unavailable(%{"path" => path}),
    do: {:error, 501, "native engine: #{path} is not available in this release"}
end
