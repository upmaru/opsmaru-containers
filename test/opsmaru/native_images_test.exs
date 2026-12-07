defmodule Opsmaru.Containers.Native.ImagesTest do
  use ExUnit.Case, async: true

  alias Opsmaru.Containers.Native
  alias Opsmaru.Containers.Native.Images
  alias Opsmaru.Containers.TestSupport.{EngineFixture, ScriptedIncus}

  @digest String.duplicate("d", 64)
  @image_id "sha256:" <> @digest
  @image_property "opsmaru.containers.image_id"
  @handoff_property "opsmaru.containers.image_handoff_version"
  @work "/var/lib/opsmaru-containers/handoff"
  @workspace_prefix @work <> "/" <> @digest <> "."
  @workspace_template @workspace_prefix <> "XXXXXXXXXXXX"
  @rootfs :binary.copy("r", 10_000)

  setup do
    engine = EngineFixture.start()
    test = self()

    native =
      ScriptedIncus.target(
        import: fn _properties, _metadata, _rootfs ->
          send(test, :imported)
          {:ok, "fp-new"}
        end
      )

    engine_client = ScriptedIncus.client("fixtures", [])
    script_engine_files(engine_client, @rootfs)

    context = EngineFixture.context(engine)
    target = %{context.target | client: engine_client, native: native}
    context = %{context | target: target, capabilities: %{context.capabilities | target: target}}
    %{engine: engine, context: context, native: native, engine_client: engine_client}
  end

  test "the first use of an image converts it in the engine and streams a split upload", %{
    engine: engine,
    context: context
  } do
    task = Task.async(fn -> Images.ensure(context, "nginx:1.29", "1.57", deadline()) end)

    docker_image = %{
      "Id" => @image_id,
      "Architecture" => "arm64",
      "Config" => %{"Volumes" => %{"/srv/data" => %{}}}
    }

    {head, _} = serve(engine, 200, Jason.encode!(docker_image))
    assert head =~ "GET /v1.57/images/nginx%3A1.29/json HTTP/1.1"

    assert {:ok, %{fingerprint: "fp-new", image: ^docker_image}} = Task.await(task)

    assert_received {:incus, :list_images}
    assert_received {:incus, :list_images}
    assert_received {:incus, {:exec, "engine", ["sh", "-c", tools]}}
    assert tools =~ "skopeo umoci"

    assert_received {:incus,
                     {:exec, "engine",
                      ["sh", "-c", reserve, "handoff-workspace", @work, @workspace_template]}}

    assert reserve =~ "umask 077"
    assert reserve =~ ~s(mktemp -d "$2")

    assert_received {:incus,
                     {:exec, "engine",
                      ["sh", "-c", convert, "handoff", @image_id, "aarch64", dir, metadata]}}

    assert String.starts_with?(dir, @workspace_prefix)
    assert convert =~ ~s(skopeo copy -q "docker-daemon:$id")

    assert convert =~
             ~s(umoci config --image "$dir/oci:img" --no-history --clear=config.volume\n) <>
               "umoci unpack"

    assert convert =~ "tar --xattrs --xattrs-include='user.*'"
    refute convert =~ @image_id
    refute convert =~ "/srv/data"
    refute convert =~ "rm -rf"
    metadata_path = dir <> "/metadata.tar"
    rootfs_path = dir <> "/rootfs.tar.gz"
    assert_received {:incus, {:read_file, "engine", ^metadata_path}}
    assert_received {:incus, {:stream_file, "engine", ^rootfs_path}}

    assert_received {:incus, {:import_image, properties, "metadata-tar", @rootfs}}

    assert properties == %{
             "type" => "oci",
             @image_property => @image_id,
             @handoff_property => "2"
           }

    assert Jason.decode!(metadata) == properties
    assert_received {:incus, {:exec, "engine", ["rm", "-rf", ^dir]}}
  end

  test "an image already handed off is reused without conversion", %{
    context: context,
    native: native
  } do
    ScriptedIncus.update(native, &%{&1 | images: [image("fp-current", @image_id)]})

    assert {:ok, "fp-current"} = Images.ensure_image(context, @image_id, "arm64", deadline())
    refute_received {:incus, {:exec, _, _}}
    refute_received :imported
  end

  test "old cache entries are replaced for new container creates only", %{
    context: context,
    native: native
  } do
    legacy = legacy_image("fp-legacy", @image_id)
    newer = put_in(image("fp-other-format", @image_id), ["properties", @handoff_property], "3")
    ScriptedIncus.update(native, &%{&1 | images: [legacy, newer]})

    assert {:ok, "fp-new"} = Images.ensure_image(context, @image_id, "arm64", deadline())
    assert_received :imported
    assert_received {:incus, {:import_image, _, _, _}}
    refute_received {:incus, {:delete_image, _}}
  end

  test "an image missing from the nested engine gets dockerd's own error", %{
    engine: engine,
    context: context
  } do
    task = Task.async(fn -> Images.ensure(context, "missing", "1.57", deadline()) end)
    serve(engine, 404, ~s({"message":"No such image: missing:latest"}))

    assert {:error, 404, "No such image: missing:latest"} = Task.await(task)
    refute_received {:incus, _}
  end

  test "missing conversion tools are named before any conversion", %{
    context: context,
    engine_client: engine_client
  } do
    ScriptedIncus.update(engine_client, fn state ->
      %{state | exec: fn _, _ -> {:ok, %{status: 0, stdout: "umoci\n", stderr: ""}} end}
    end)

    assert {:error, 500, "native engine: umoci is not installed in the engine instance"} =
             Images.ensure_image(context, @image_id, "arm64", deadline())

    assert_received {:incus, {:exec, "engine", ["sh", "-c", _]}}
    refute_received {:incus, {:exec, "engine", ["sh", "-c", _, "handoff" | _]}}
    refute_received :imported
  end

  test "an uncertain upload is reconciled by reading Incus and never replayed", %{
    context: context,
    native: native
  } do
    ScriptedIncus.update(native, fn state ->
      %{
        state
        | import: fn _, _, _ ->
            ScriptedIncus.update(native, &%{&1 | images: [image("fp-landed", @image_id)]})
            {:error, :uncertain}
          end
      }
    end)

    assert {:ok, "fp-landed"} = Images.ensure_image(context, @image_id, "arm64", deadline())

    ScriptedIncus.update(
      native,
      &%{
        &1
        | images: [legacy_image("fp-legacy", @image_id)],
          import: fn _, _, _ -> {:error, :uncertain} end
      }
    )

    assert {:error, 500, message} = Images.ensure_image(context, @image_id, "arm64", deadline())
    assert message =~ "was not retried"
    assert_received {:incus, {:import_image, _, _, _}}
    assert_received {:incus, {:import_image, _, _, _}}
    refute_received {:incus, {:import_image, _, _, _}}
  end

  test "a failed rootfs download fails the upload instead of truncating it", %{
    context: context,
    engine_client: engine_client
  } do
    script_engine_files(engine_client, {:error, :not_found})

    assert {:error, 500, _} = Images.ensure_image(context, @image_id, "arm64", deadline())
    refute_received :imported
    assert_received {:incus, {:exec, "engine", ["sh", "-c", _, "handoff", _, _, dir, _]}}
    assert_received {:incus, {:exec, "engine", ["rm", "-rf", ^dir]}}
  end

  test "an invalid workspace response cannot be converted into or removed", %{
    context: context,
    engine_client: engine_client
  } do
    ScriptedIncus.update(engine_client, fn state ->
      exec = fn
        _, ["sh", "-c", _, "handoff-workspace" | _] ->
          exec_success(@work <> "/unrelated\n")

        instance, command ->
          state.exec.(instance, command)
      end

      %{state | exec: exec}
    end)

    assert {:error, 500, "native engine: invalid conversion workspace"} =
             Images.ensure_image(context, @image_id, "arm64", deadline())

    refute_received {:incus, {:exec, "engine", ["sh", "-c", _, "handoff" | _]}}
    refute_received {:incus, {:exec, "engine", ["rm" | _]}}
  end

  test "a handoff that used up its deadline still removes its files", %{
    context: context,
    engine_client: engine_client
  } do
    test = self()

    ScriptedIncus.update(engine_client, fn state ->
      exec = fn
        _, ["sh", "-c", _, "handoff" | _] ->
          Process.sleep(300)
          {:ok, %{status: 1, stdout: "", stderr: "context deadline exceeded"}}

        _, ["rm", "-rf", dir] ->
          send(test, {:removed, dir})
          exec_success()

        instance, command ->
          state.exec.(instance, command)
      end

      %{state | exec: exec}
    end)

    deadline = System.monotonic_time(:millisecond) + 200
    assert {:error, 500, _} = Images.ensure_image(context, @image_id, "arm64", deadline)
    assert_received {:incus, {:exec, "engine", ["sh", "-c", _, "handoff", _, _, dir, _]}}
    assert_received {:removed, ^dir}
  end

  test "concurrent handoffs of one image upload it once", %{
    context: context,
    native: native,
    engine_client: engine_client
  } do
    pause_conversion(engine_client)

    ScriptedIncus.update(native, fn state ->
      %{
        state
        | import: fn _, _, _ ->
            ScriptedIncus.update(native, &%{&1 | images: [image("fp-once", @image_id)]})
            {:ok, "fp-once"}
          end
      }
    end)

    first = Task.async(fn -> Images.ensure_image(context, @image_id, "arm64", deadline()) end)
    assert_receive {:converting, converter, _}, 1_000
    second = Task.async(fn -> Images.ensure_image(context, @image_id, "arm64", deadline()) end)
    Process.sleep(150)
    send(converter, :go)

    assert {:ok, "fp-once"} = Task.await(first)
    assert {:ok, "fp-once"} = Task.await(second)
    assert_received {:incus, {:import_image, _, _, _}}
    refute_received {:incus, {:import_image, _, _, _}}
    refute_received {:converting, _, _}
  end

  test "two native projects sharing one engine use separate conversion workspaces", %{
    context: context,
    native: native,
    engine_client: engine_client
  } do
    pause_conversion(engine_client)

    other_client =
      ScriptedIncus.client("other-native", import: fn _, _, _ -> {:ok, "fp-other"} end)

    other_context = put_in(context.target.native, %{native | client: other_client})

    first = Task.async(fn -> Images.ensure_image(context, @image_id, "arm64", deadline()) end)
    assert_receive {:converting, first_converter, first_dir}, 1_000

    second =
      Task.async(fn -> Images.ensure_image(other_context, @image_id, "arm64", deadline()) end)

    assert_receive {:converting, second_converter, second_dir}, 1_000
    refute first_dir == second_dir

    send(first_converter, :go)
    assert {:ok, "fp-new"} = Task.await(first)
    assert_received {:incus, {:exec, "engine", ["rm", "-rf", ^first_dir]}}
    refute_received {:incus, {:exec, "engine", ["rm", "-rf", ^second_dir]}}

    send(second_converter, :go)
    assert {:ok, "fp-other"} = Task.await(second)
    assert_received {:incus, {:exec, "engine", ["rm", "-rf", ^second_dir]}}
  end

  test "unsupported architectures and malformed IDs are refused", %{context: context} do
    assert {:error, 400, _} = Images.ensure_image(context, @image_id, "riscv64", deadline())
    assert {:error, 500, _} = Images.ensure_image(context, "sha256:short", "arm64", deadline())
  end

  test "prune_images deletes only unused handed-off images", %{context: context, native: native} do
    ScriptedIncus.update(native, fn state ->
      %{
        state
        | images: [
            legacy_image("fp-used", @image_id),
            image("fp-unused", "sha256:" <> String.duplicate("e", 64)),
            %{"fingerprint" => "fp-foreign", "properties" => %{"os" => "debian"}}
          ],
          instances: [%{"name" => "oc-1", "config" => %{"volatile.base_image" => "fp-used"}}]
      }
    end)

    assert {:ok, ["fp-unused"]} = Native.prune_images(context.target, timeout: 1_000)
    assert_received {:incus, {:delete_image, "fp-unused"}}
    refute_received {:incus, {:delete_image, _}}
  end

  defp image(fingerprint, image_id),
    do: %{"fingerprint" => fingerprint, "properties" => Images.handoff_properties(image_id)}

  defp legacy_image(fingerprint, image_id),
    do: %{"fingerprint" => fingerprint, "properties" => %{@image_property => image_id}}

  defp script_engine_files(engine_client, rootfs) do
    ScriptedIncus.update(engine_client, fn state ->
      exec = fn
        "engine", ["sh", "-c", _, "handoff-workspace", @work, @workspace_template] ->
          suffix =
            System.unique_integer([:positive])
            |> Integer.to_string(36)
            |> String.pad_leading(12, "0")

          exec_success(@workspace_prefix <> suffix <> "\n")

        instance, ["sh", "-c", _, "handoff", @image_id, "aarch64", dir, _properties] ->
          files = %{
            {instance, dir <> "/metadata.tar"} => "metadata-tar",
            {instance, dir <> "/rootfs.tar.gz"} => rootfs
          }

          ScriptedIncus.update(engine_client, &%{&1 | files: Map.merge(&1.files, files)})
          exec_success()

        instance, ["rm", "-rf", dir] ->
          files = [{instance, dir <> "/metadata.tar"}, {instance, dir <> "/rootfs.tar.gz"}]
          ScriptedIncus.update(engine_client, &%{&1 | files: Map.drop(&1.files, files)})
          exec_success()

        "engine", ["sh", "-c", _tools] ->
          exec_success()
      end

      %{state | exec: exec}
    end)
  end

  defp pause_conversion(engine_client) do
    test = self()

    ScriptedIncus.update(engine_client, fn state ->
      exec = fn
        instance, ["sh", "-c", _, "handoff", _, _, dir, _] = command ->
          result = state.exec.(instance, command)
          send(test, {:converting, self(), dir})
          receive do: (:go -> result)

        instance, command ->
          state.exec.(instance, command)
      end

      %{state | exec: exec}
    end)
  end

  defp exec_success(stdout \\ ""), do: {:ok, %{status: 0, stdout: stdout, stderr: ""}}

  defp serve(engine, status, body) do
    socket = EngineFixture.accept(engine)
    {head, request_body, _} = EngineFixture.read_request(socket)

    :ok =
      :gen_tcp.send(
        socket,
        "HTTP/1.1 #{status} X\r\nContent-Type: application/json\r\n" <>
          "Content-Length: #{byte_size(body)}\r\n\r\n" <> body
      )

    :gen_tcp.close(socket)
    {head, request_body}
  end

  defp deadline, do: System.monotonic_time(:millisecond) + 3_000
end
