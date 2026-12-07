defmodule Opsmaru.Containers.Native do
  @moduledoc """
  Host-invoked maintenance for the native engine.

  The library starts no processes, so nothing runs in the background. A host
  that routes containers to the native engine calls these on its own
  schedule, serialized per target as it serializes engine lifecycle work.
  """

  alias Opsmaru.Containers.Native.{Container, Images, Translate, VolumeMounts, Wait}
  alias Opsmaru.Containers.Nested.Target

  @doc """
  Deletes the Incus copies of handed-off images that no instance in the
  native project was created from. Removing an image from dockerd does not
  remove its Incus copy, so this bounds the second copy of each image.

  Options: `:timeout` in milliseconds (default 60 000). Returns
  `{:ok, deleted_fingerprints}`.
  """
  @spec prune_images(Target.t(), keyword()) :: {:ok, [String.t()]} | {:error, term()}
  def prune_images(%Target{native: native} = target, options \\ []) when not is_nil(native) do
    timeout = Keyword.get(options, :timeout, 60_000)

    if Target.valid?(target) and is_integer(timeout) and timeout in 1..3_600_000,
      do: Images.prune(native, System.monotonic_time(:millisecond) + timeout),
      else: {:error, :invalid_native_target}
  end

  @doc """
  Deletes stopped `AutoRemove` containers that no `wait` removed, for
  example after the client disconnected. A container that was never started
  is kept for its first start. Also finishes recorded anonymous volume
  cleanup after the owning instance is confirmed absent.

  Options: `:timeout` in milliseconds (default 60 000). Returns
  `{:ok, deleted_container_ids}`.
  """
  @spec reap(Target.t(), keyword()) :: {:ok, [String.t()]} | {:error, term()}
  def reap(%Target{native: native} = target, options \\ []) when not is_nil(native) do
    timeout = Keyword.get(options, :timeout, 60_000)

    with true <- Target.valid?(target) and is_integer(timeout) and timeout in 1..3_600_000,
         deadline = System.monotonic_time(:millisecond) + timeout,
         {:ok, instances} <- native.backend.list_instances(native.client, deadline) do
      volumes = VolumeMounts.reap(native, deadline)
      containers = Wait.reap(native, Container.from_instances(instances), deadline)
      reap_result(volumes, containers)
    else
      false -> {:error, :invalid_native_target}
      {:error, reason} -> {:error, reason}
    end
  end

  defp reap_result(:ok, containers), do: containers
  defp reap_result({:error, _, message}, _), do: {:error, message}

  @doc """
  Whether a decoded container create body could run natively, judged from
  the body alone: `:ok`, or `{:error, fields}` naming each field the native
  engine cannot honour. A host's `select_engine/2` can use it to route only
  eligible creates to native. The image, the host's bind mapping and names
  are checked later, at create.
  """
  @spec eligibility(map()) :: :ok | {:error, [String.t()]}
  def eligibility(body), do: Translate.eligibility(body)

  @typedoc "A workload resource named in a Docker container create."
  @type create_reference :: %{
          kind: :network | :volume,
          reference: String.t(),
          engine: :native | :nested | :missing,
          name: String.t() | nil,
          id: String.t() | nil
        }

  @doc """
  Returns the engine required by the resolved references. A missing resource
  imposes no engine affinity. A mix of native and nested references is a
  Docker-shaped refusal.
  """
  @spec affinity([create_reference()]) ::
          {:ok, :native | :nested | nil} | {:error, 400, String.t()}
  def affinity(references) do
    native = Enum.find(references, &(&1.engine == :native))
    nested = Enum.find(references, &(&1.engine == :nested))

    case {native, nested} do
      {nil, nil} -> {:ok, nil}
      {_, nil} -> {:ok, :native}
      {nil, _} -> {:ok, :nested}
      {native, nested} -> mixed_engines(native, nested)
    end
  end

  defp mixed_engines(native, nested) do
    {:error, 400,
     "#{native.kind} #{inspect(native.reference, printable_limit: 256)} belongs to the native engine and " <>
       "#{nested.kind} #{inspect(nested.reference, printable_limit: 256)} belongs to the nested engine"}
  end
end
