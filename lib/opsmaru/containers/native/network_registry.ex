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
    with {:ok, %{"config" => config}} <-
           registry.backend.get_project(registry.client, registry.project, deadline),
         %{
           "features.networks" => "false",
           "restricted" => "true",
           "restricted.devices.nic" => "managed"
         } <- config,
         [_ | _] <- access(config) do
      {:ok, config}
    else
      _ -> {:error, 503, "native engine: Incus workload network access is not ready"}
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
  alias Opsmaru.Incus.{Model, RequestContext, Response}

  def get_project(client, name, deadline) do
    with {:ok, client} <- scope(client, deadline),
         {:ok, %Response{metadata: %Model{data: data}}} <-
           Incus.call(client, "GetProject", %{"name" => name}) do
      {:ok, data}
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
