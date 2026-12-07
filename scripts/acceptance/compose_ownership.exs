defmodule Opsmaru.Containers.Acceptance.ComposeOwnership do
  @moduledoc false

  alias Opsmaru.Containers.Native.{Container, NetworkRegistry, Networks, Volume}

  @full_id ~r/\A[0-9a-f]{64}\z/
  @label_prefix "com.docker.compose."
  @max_response 65_536

  # Observe Incus before the reply makes a one-off container available to
  # Compose. Querying only after the workflow would miss its auto-removal.
  def register(%Plug.Conn{method: "POST", request_path: path} = conn, native, out) do
    case Regex.run(~r{\A(?:/v[0-9]+\.[0-9]+)?/(containers|networks|volumes)/create\z}, path) do
      [_, resource] ->
        Plug.Conn.register_before_send(conn, fn conn ->
          if conn.status == 201, do: record(native, resource, conn.resp_body, out)
          conn
        end)

      _ ->
        conn
    end
  end

  def register(conn, _, _), do: conn

  defp record(native, resource, response, out) do
    project = native.client.connection.project
    id = identity(resource, response)
    deadline = System.monotonic_time(:millisecond) + 5_000
    observed = read_ownership(native, resource, id, deadline)

    row =
      %{kind: resource, id: id, project: project, verified: is_map(observed)}
      |> Map.merge(observed || %{})

    case File.write(out, [Jason.encode!(row), ?\n], [:append]) do
      :ok -> :ok
      {:error, _} -> IO.warn("could not write the native Compose ownership fixture")
    end
  end

  defp identity(resource, response) when is_binary(response) or is_list(response) do
    field = if resource == "volumes", do: "Name", else: "Id"

    with true <- IO.iodata_length(response) <= @max_response,
         {:ok, %{} = body} <- Jason.decode(IO.iodata_to_binary(response)),
         id when is_binary(id) and byte_size(id) <= 255 <- body[field] do
      id
    else
      _ -> nil
    end
  end

  defp identity(_, _), do: nil

  # An evidence collection failure remains visible in the ledger and never
  # changes the successful Docker response of an already accepted create.
  defp read_ownership(native, resource, id, deadline) do
    observe(native, resource, id, deadline)
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp observe(native, "containers", id, deadline) when is_binary(id) do
    with true <- Regex.match?(@full_id, id),
         name = Container.instance_name(id),
         {:ok,
          %{"type" => "container", "config" => %{"oci.entrypoint" => "/.opsmaru/init"}} = raw, _} <-
           native.backend.get_instance(native.client, name, deadline),
         {:ok, %Container{id: ^id, init: digest, image_id: image} = container} <-
           Container.from_instance(raw),
         true <- Enum.any?(native.init, fn {_, shim} -> shim.sha256 == digest end),
         {:ok, mounts} <- disk_volumes(native, raw, name, deadline) do
      %{
        incus_name: name,
        name: container.name,
        labels: labels(container.labels),
        shim: digest,
        image: image,
        mounts: mounts
      }
    else
      _ -> nil
    end
  end

  defp observe(native, "networks", id, deadline) when is_binary(id) do
    registry = native.network_registry

    with true <- Regex.match?(@full_id, id),
         bridge = "ocn-" <> binary_part(id, 0, 10),
         {:ok, raw, _} <- registry.backend.get_network(registry.client, bridge, deadline),
         %{id: ^id} = network <- Networks.owned(raw, registry.project),
         {:ok, project} <- NetworkRegistry.workload(registry, deadline),
         true <- bridge in NetworkRegistry.access(project) do
      %{
        incus_name: bridge,
        name: network.name,
        labels: labels(network.labels),
        internal: network.internal
      }
    else
      _ -> nil
    end
  end

  defp observe(native, "volumes", id, deadline) when is_binary(id) do
    with true <- Volume.name?(id),
         {:ok, %Volume{name: ^id} = volume} <- volume(native, Volume.key(id), deadline) do
      describe(volume)
    else
      _ -> nil
    end
  end

  defp observe(_, _, _, _), do: nil

  defp disk_volumes(native, raw, instance, deadline) do
    project = native.client.connection.project
    devices = Map.get(raw, "devices", %{})

    devices
    |> Enum.sort()
    |> Enum.reduce_while({:ok, []}, fn
      {_, %{"type" => "disk", "pool" => pool, "source" => key, "path" => path}}, {:ok, mounts}
      when pool == native.storage_pool ->
        if Volume.incus_name?(key) do
          with {:ok, volume} <- volume(native, key, deadline),
               true <- Enum.any?(volume.used_by, &attachment?(&1, instance, project)) do
            {:cont, {:ok, [Map.put(describe(volume), :stage, path) | mounts]}}
          else
            _ -> {:halt, :error}
          end
        else
          {:cont, {:ok, mounts}}
        end

      _, acc ->
        {:cont, acc}
    end)
  end

  defp volume(native, key, deadline) do
    with {:ok, %Volume{incus_name: ^key, name: name} = volume} <-
           native.backend.get_volume(native.client, native.storage_pool, key, deadline),
         true <- Volume.key(name) == key,
         true <- native.backend.volume_backed?(native.client, native.storage_pool, key, deadline) do
      {:ok, volume}
    else
      _ -> :error
    end
  end

  defp attachment?(url, instance, project) do
    case URI.parse(url) do
      %URI{host: nil, scheme: nil, path: "/1.0/instances/" <> ^instance, query: query}
      when is_binary(query) ->
        URI.decode_query(query)["project"] == project

      _ ->
        false
    end
  end

  defp describe(volume) do
    %{
      incus_name: volume.incus_name,
      name: volume.name,
      created: volume.created,
      anonymous: volume.anonymous,
      labels: labels(volume.labels)
    }
  end

  defp labels(labels),
    do: Map.filter(labels, fn {key, _} -> String.starts_with?(key, @label_prefix) end)
end
