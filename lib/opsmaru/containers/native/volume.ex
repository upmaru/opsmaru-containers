defmodule Opsmaru.Containers.Native.Volume do
  @moduledoc false

  alias Opsmaru.Containers.Native.Container

  @prefix "user.opsmaru.containers."
  @role @prefix <> "role"
  @name @prefix <> "name"
  @created @prefix <> "created"
  @labels @prefix <> "labels"
  @anonymous @prefix <> "anonymous"
  @cleanup_owner @prefix <> "cleanup_owner"
  @container_id ~r/\A[0-9a-f]{64}\z/

  @enforce_keys [:name, :incus_name, :created, :labels, :anonymous]
  defstruct [:name, :incus_name, :created, :labels, :anonymous, :cleanup_owner, used_by: []]

  @type t :: %__MODULE__{
          name: String.t(),
          incus_name: String.t(),
          created: String.t(),
          labels: %{String.t() => String.t()},
          anonymous: boolean(),
          cleanup_owner: String.t() | nil,
          used_by: [String.t()]
        }

  # Prepare once so callers can inspect the same key if a create is uncertain.
  def prepare(name, labels) do
    anonymous = name in [nil, ""]
    name = if anonymous, do: random_hex(32), else: name

    if name?(name) and labels?(labels) do
      {:ok,
       %__MODULE__{
         name: name,
         incus_name: key(name),
         created: DateTime.utc_now(:microsecond) |> DateTime.to_iso8601(),
         labels: labels,
         anonymous: anonymous
       }}
    else
      {:error, :invalid_volume_identity}
    end
  end

  def create_body(%__MODULE__{} = volume) do
    %{
      "name" => volume.incus_name,
      "type" => "custom",
      "content_type" => "filesystem",
      "config" => %{
        "security.shifted" => "true",
        @role => "volume",
        @name => volume.name,
        @created => volume.created,
        @labels => Jason.encode!(volume.labels),
        @anonymous => to_string(volume.anonymous)
      }
    }
  end

  def observe(%{"config" => %{@role => "volume"}} = data, project) do
    with %{
           "name" => incus_name,
           "type" => "custom",
           "content_type" => "filesystem",
           "project" => ^project,
           "used_by" => used_by,
           "config" => %{
             "security.shifted" => "true",
             @name => name,
             @created => created,
             @labels => labels,
             @anonymous => flag
           }
         } <- data,
         true <- incus_name?(incus_name) and name?(name),
         true <- flag in ["true", "false"],
         cleanup_owner = data["config"][@cleanup_owner],
         true <- is_nil(cleanup_owner) or (flag == "true" and container_id?(cleanup_owner)),
         true <- is_binary(created) and is_binary(labels),
         {:ok, _, _} <- DateTime.from_iso8601(created),
         {:ok, labels} <- Jason.decode(labels),
         true <- labels?(labels),
         true <- is_nil(used_by) or (is_list(used_by) and Enum.all?(used_by, &is_binary/1)) do
      {:ok,
       %__MODULE__{
         incus_name: incus_name,
         name: name,
         created: created,
         labels: labels,
         anonymous: flag == "true",
         cleanup_owner: cleanup_owner,
         used_by: used_by || []
       }}
    else
      _ -> {:error, :invalid_volume_identity}
    end
  end

  def observe(_, _), do: :foreign

  def same_identity?(%__MODULE__{} = expected, %__MODULE__{} = observed),
    do: %{expected | used_by: []} == %{observed | used_by: []}

  def cleanup_config(config, nil), do: Map.delete(config, @cleanup_owner)
  def cleanup_config(config, id), do: Map.put(config, @cleanup_owner, id)

  def cleanup_change?(expected, %__MODULE__{anonymous: true} = observed, owner, project) do
    same_identity?(expected, observed) and cleanup_transition?(observed, owner, project)
  end

  def cleanup_change?(_, _, _, _), do: false

  defp cleanup_transition?(%{cleanup_owner: owner}, nil, _) when is_binary(owner), do: true

  defp cleanup_transition?(%{cleanup_owner: nil, used_by: [reference]}, owner, project),
    do: container_id?(owner) and reference == owner_ref(owner, project)

  defp cleanup_transition?(_, _, _), do: false

  def owner_ref(owner, project) do
    instance = Container.instance_name(owner)
    "/1.0/instances/" <> instance <> "?" <> URI.encode_query(%{"project" => project})
  end

  defp container_id?(id), do: is_binary(id) and Regex.match?(@container_id, id)

  def response(%__MODULE__{} = volume, pool, project) do
    %{
      "Name" => volume.name,
      "Driver" => "local",
      "Mountpoint" => Path.join([pool, "custom", "#{project}_#{volume.incus_name}"]),
      "CreatedAt" => volume.created,
      "Labels" => volume.labels,
      "Options" => %{},
      "Scope" => "local"
    }
  end

  def key(name) do
    <<prefix::binary-size(6), _::binary>> = :crypto.hash(:sha256, name)
    "ocv-" <> Base.encode16(prefix, case: :lower)
  end

  def incus_name?(name), do: is_binary(name) and Regex.match?(~r/\Aocv-[0-9a-f]{12}\z/, name)

  def name?(name),
    do: is_binary(name) and Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9_.-]+\z/, name)

  defp labels?(labels),
    do: is_map(labels) and Enum.all?(labels, fn {k, v} -> is_binary(k) and is_binary(v) end)

  defp random_hex(bytes), do: bytes |> :crypto.strong_rand_bytes() |> Base.encode16(case: :lower)
end
