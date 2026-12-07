defmodule Opsmaru.Containers.Native.NetworkRegistry do
  @moduledoc """
  Host-supplied Incus access to the shared `default` network project.

  Constructing a native target does not contact Incus. Registry operations
  confirm the workload project's restrictions before reading or mutating
  resources. Only resources owned by that workload project are exposed.
  """

  alias Opsmaru.Incus
  alias Opsmaru.Incus.{Connection, Context}

  @enforce_keys [:client, :project]
  defstruct [:client, :project, backend: Opsmaru.Containers.Native.NetworkIncus]

  @type t :: %__MODULE__{client: Incus.t(), project: String.t(), backend: module()}

  @doc false
  def new(nil, _workload), do: {:ok, nil}

  def new(client, %Incus{connection: %Connection{project: project}} = workload) do
    registry = %__MODULE__{client: client, project: project}

    if valid?(registry, workload),
      do: {:ok, registry},
      else: {:error, :invalid_native_network_registry}
  end

  def new(_, _), do: {:error, :invalid_native_network_registry}

  @doc false
  def valid?(nil, _workload), do: true

  def valid?(
        %__MODULE__{
          client: %Incus{
            connection: %Connection{
              project: "default",
              owner: owner,
              transport: transport,
              address: address
            },
            context: %Context{owner: owner, identity: identity}
          },
          project: project,
          backend: backend
        },
        %Incus{
          connection: %Connection{
            project: project,
            owner: owner,
            transport: transport,
            address: address
          },
          context: %Context{owner: owner}
        }
      ) do
    not is_nil(owner) and not is_nil(identity) and is_binary(project) and
      project not in ["", "default"] and is_atom(backend) and not is_nil(backend)
  end

  def valid?(_, _), do: false

  @doc false
  def workload(%__MODULE__{} = registry, deadline) do
    with {:ok, %{config: config}} <- project(registry, deadline) do
      {:ok, config}
    end
  end

  @doc false
  def project(%__MODULE__{} = registry, deadline) do
    with {:ok, %{"config" => config} = writable, etag} <-
           registry.backend.get_project(registry.client, registry.project, deadline),
         %{
           "features.networks" => "false",
           "restricted" => "true",
           "restricted.devices.nic" => "managed"
         } <- config,
         [_ | _] <- access(config) do
      {:ok, %{config: config, writable: writable, etag: etag}}
    else
      _ -> {:error, 503, "native engine: Incus workload network access is not ready"}
    end
  end

  @doc false
  def update_project(registry, decide, deadline, tries \\ 3) do
    with {:ok, project} <- project(registry, deadline),
         {:ok, new, result} <- decide.(project.config),
         [_ | _] <- access(new) do
      if new == project.config do
        {:ok, result}
      else
        registry.backend.update_project(
          registry.client,
          registry.project,
          Map.put(project.writable, "config", new),
          project.etag,
          deadline
        )
        |> project_updated(registry, decide, deadline, tries, result)
      end
    else
      [] -> {:error, 503, "native engine: Incus network access would become unrestricted"}
      error -> error
    end
  end

  defp project_updated(:ok, _, _, _, _, result), do: {:ok, result}

  defp project_updated(:precondition, registry, decide, deadline, tries, _)
       when tries > 1,
       do: update_project(registry, decide, deadline, tries - 1)

  defp project_updated(_, _, _, _, _, _),
    do: {:error, 503, "native engine: Incus network project update is unconfirmed"}

  @doc false
  def serialize(registry, deadline, fun) do
    with_lock(registry, :registry, deadline, fun)
  end

  @doc false
  def serialize_endpoints(registry, bridges, deadline, fun) do
    bridges
    |> Enum.uniq()
    |> Enum.sort()
    |> lock_bridges(registry, deadline, fun)
  end

  def serialize_membership(registry, instance_id, bridge, deadline, fun) do
    with_lock(registry, {:instance, instance_id}, deadline, fn ->
      serialize_endpoints(registry, [bridge], deadline, fun)
    end)
  end

  def serialize_dns(registry, instance_id, deadline, fun),
    do: with_lock(registry, {:dns, instance_id}, deadline, fun)

  defp lock_bridges([], _, _, fun), do: fun.()

  defp lock_bridges([bridge | rest], registry, deadline, fun) do
    with_lock(registry, {:bridge, bridge}, deadline, fn ->
      lock_bridges(rest, registry, deadline, fun)
    end)
  end

  defp with_lock(registry, scope, deadline, fun) do
    connection = registry.client.connection
    key = {__MODULE__, connection.transport, connection.address, registry.project, scope}
    id = {key, self()}
    nodes = [node() | Node.list()]

    cond do
      System.monotonic_time(:millisecond) >= deadline ->
        {:error, 503, "native engine: Incus network registry is busy"}

      :global.set_lock(id, nodes, 0) ->
        try do
          fun.()
        after
          :global.del_lock(id, nodes)
        end

      true ->
        Process.sleep(min(max(deadline - System.monotonic_time(:millisecond), 0), 20))
        with_lock(registry, scope, deadline, fun)
    end
  end

  @doc false
  def access(%{"restricted.networks.access" => encoded}) when is_binary(encoded) do
    encoded
    |> String.split(",")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  def access(_), do: []
end

defmodule Opsmaru.Containers.Native.NetworkIncus do
  @moduledoc false

  alias Opsmaru.Incus
  alias Opsmaru.Incus.{Error, Model, RequestContext, Response}

  def get_project(client, name, deadline), do: get_writable(client, "GetProject", name, deadline)

  def get_profile(client, name, deadline), do: get_resource(client, "GetProfile", name, deadline)

  def get_network(client, name, deadline), do: get_resource(client, "GetNetwork", name, deadline)

  def get_network_acl(client, name, deadline),
    do: get_resource(client, "GetNetworkACL", name, deadline)

  def create_network(client, body, deadline),
    do: mutate(client, "CreateNetwork", %{}, [body: body], deadline)

  def create_network_acl(client, body, deadline),
    do: mutate(client, "CreateNetworkACL", %{}, [body: body], deadline)

  def delete_network(client, name, deadline),
    do: mutate(client, "DeleteNetwork", %{"name" => name}, [], deadline)

  def delete_network_acl(client, name, deadline),
    do: mutate(client, "DeleteNetworkACL", %{"name" => name}, [], deadline)

  def update_project(client, name, body, etag, deadline),
    do: conditional_update(client, "UpdateProject", name, body, etag, deadline)

  def update_network(client, name, body, etag, deadline),
    do: conditional_update(client, "UpdateNetwork", name, body, etag, deadline)

  defp get_writable(client, method, name, deadline) do
    with {:ok, %Response{metadata: %Model{} = model, etag: etag}} <-
           fetch(client, method, name, deadline),
         {:ok, %Model{data: writable}} <- Model.writable(model) do
      {:ok, writable, etag}
    end
  end

  defp get_resource(client, method, name, deadline) do
    with {:ok, %Response{metadata: %Model{data: data}, etag: etag}} <-
           fetch(client, method, name, deadline) do
      {:ok, data, etag}
    end
  end

  defp fetch(client, method, name, deadline) do
    with {:ok, client} <- scope(client, deadline) do
      case Incus.call(client, method, %{"name" => name}) do
        {:error, %Error{kind: :native, http_status: 404}} -> :missing
        reply -> reply
      end
    end
  end

  defp conditional_update(client, method, name, body, etag, deadline)
       when is_binary(etag) and byte_size(etag) > 0,
       do: mutate(client, method, %{"name" => name}, [body: body, etag: etag], deadline)

  defp conditional_update(_, _, _, _, _, _), do: :rejected

  defp mutate(client, method, arguments, options, deadline) do
    with {:ok, client} <- scope(client, deadline) do
      case Incus.call(client, method, arguments, options) do
        {:ok, %Response{type: "sync"}} ->
          :ok

        {:error, %Error{kind: :native, http_status: 412}} ->
          :precondition

        {:error, %Error{kind: :native, http_status: status}} when status in 400..499 ->
          :rejected

        _ ->
          :uncertain
      end
    end
  end

  def list_leases(client, bridge, deadline) do
    with {:ok, client} <- scope(client, deadline),
         {:ok, %Response{metadata: models}} <-
           Incus.call(client, "GetNetworkLeases", %{"name" => bridge}) do
      {:ok, Enum.map(models, fn %Model{data: data} -> data end)}
    end
  end

  def list_networks(client, deadline) do
    with {:ok, client} <- scope(client, deadline),
         {:ok, %Response{metadata: models}} <- Incus.call(client, "GetNetworks") do
      {:ok, Enum.map(models, fn %Model{data: data} -> data end)}
    end
  end

  defp scope(client, deadline) do
    case deadline - System.monotonic_time(:millisecond) do
      timeout when timeout > 0 ->
        {:ok, Incus.with_context(client, RequestContext.new!(timeout: min(timeout, 3_600_000)))}

      _ ->
        {:error, :deadline}
    end
  end
end
