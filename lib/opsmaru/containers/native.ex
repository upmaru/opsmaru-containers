defmodule Opsmaru.Containers.Native do
  @moduledoc """
  Host-invoked maintenance for the native engine.

  The library starts no processes, so nothing runs in the background. A host
  that routes containers to the native engine calls these on its own
  schedule, serialized per target as it serializes engine lifecycle work.
  """

  alias Opsmaru.Containers.Native.{Container, Images, Ports, Translate, VolumeMounts, Wait}
  alias Opsmaru.Containers.Native.Target, as: NativeTarget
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

  @doc """
  Whether a standalone create can run natively on this target. Extends
  body-only eligibility to explicit loopback and wildcard IPv4 TCP
  publications on targets that declare an Incus proxy capability.
  """
  @spec eligibility(map(), NativeTarget.t() | nil) :: :ok | {:error, [String.t()]}
  def eligibility(body, target) do
    if NativeTarget.published_ports?(target),
      do: Translate.eligibility(body, :standalone),
      else: eligibility(body)
  end

  @typedoc "One active native instance with verified effective guest bindings."
  @type publication :: %{
          container_id: String.t(),
          instance: String.t(),
          instance_uuid: String.t(),
          instance_generation: String.t(),
          ports: [map()]
        }

  @doc """
  Reads currently active Incus-backed publications on this target. Each
  port has Docker's list keys `IP`, `PrivatePort`, `PublicPort` and `Type`.
  The target's live project policy, ownership, instance UUID fields and
  exact device metadata must be confirmed. Hosts may call this after a
  lifecycle notification or during periodic listener reconciliation.

  The optional `:timeout` is in milliseconds and defaults to 5,000.
  """
  @spec published_ports(Target.t(), keyword()) :: {:ok, [publication()]} | {:error, term()}
  def published_ports(target, options \\ [])

  def published_ports(%Target{native: %NativeTarget{} = native} = target, options)
      when is_list(options) do
    timeout = Keyword.get(options, :timeout, 5_000)

    with true <- Target.valid?(target) and is_integer(timeout) and timeout in 1..3_600_000,
         true <- NativeTarget.published_ports?(native) do
      Ports.publications(native, System.monotonic_time(:millisecond) + timeout)
    else
      false -> {:error, :invalid_native_target}
    end
  end

  def published_ports(_, _), do: {:error, :invalid_native_target}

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
