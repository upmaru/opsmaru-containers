defmodule Opsmaru.Containers.Context do
  @moduledoc """
  Per-request context supplied by a trusted host.

  The Docker client identity is verified by the host. The target carries the
  separate host binding for Incus. An engine snapshot and a dialer are required
  for relayed engine requests.

  A host may supply `compose_placements` as a trusted map from Compose
  project names to their required engine. With the map present, unlisted
  Compose projects use the nested engine unless the host implements
  `c:Opsmaru.Containers.Host.place_compose/3`. The map does not affect
  requests without a Compose project label. Its default is `nil`, which
  leaves engine selection to the existing host callback.
  """

  alias Opsmaru.Containers.Docker.Capabilities
  alias Opsmaru.Containers.Nested.Target
  alias Opsmaru.Containers.Transport

  @derive {Inspect, only: []}
  @enforce_keys [:identity, :target, :dialer]
  defstruct [:identity, :target, :dialer, :capabilities, :compose_placements, ready?: false]

  @type t :: %__MODULE__{
          identity: term(),
          target: Target.t(),
          dialer: Transport.dialer(),
          capabilities: Capabilities.t() | nil,
          compose_placements: %{optional(String.t()) => :native | :nested} | nil,
          ready?: boolean()
        }

  @doc false
  def validate(%__MODULE__{
        identity: identity,
        target: target,
        dialer: {module, _},
        compose_placements: placements
      })
      when not is_nil(identity) and is_atom(module) and not is_nil(module) do
    if Target.valid?(target) and valid_placements?(placements),
      do: :ok,
      else: {:error, :invalid_context}
  end

  def validate(_), do: {:error, :invalid_context}

  defp valid_placements?(nil), do: true

  defp valid_placements?(placements) when is_map(placements) do
    Enum.all?(placements, fn {project, engine} ->
      is_binary(project) and project != "" and String.valid?(project) and
        engine in [:native, :nested]
    end)
  end

  defp valid_placements?(_), do: false

  @doc false
  def compose_placement?(%__MODULE__{compose_placements: %{}}), do: true
  def compose_placement?(_), do: false

  @doc false
  def range(%__MODULE__{ready?: true, capabilities: capabilities, target: target}),
    do: Capabilities.range(capabilities, target)

  def range(_), do: {:error, :engine_not_ready}
end
