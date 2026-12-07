defmodule Opsmaru.Containers.Native.VolumeTest do
  use ExUnit.Case, async: true

  alias Elixir.Plug.{Conn, Test}
  alias Opsmaru.Containers.Docker.Plug
  alias Opsmaru.Containers.Native.{Incus, Target, Volume}
  alias Opsmaru.Containers.TestSupport.EngineFixture
  alias Opsmaru.Incus, as: Client

  @project "native-project"
  @pool "default"
  @pool_path "/1.0/storage-pools/#{@pool}/volumes"
  @prefix "user.opsmaru.containers."
  @layout @prefix <> "volume_layout"

  defmodule SelectHost do
    @moduledoc false
    @behaviour Opsmaru.Containers.Host

    @impl true
    defdelegate context(request), to: EngineFixture.AllowHost
    @impl true
    defdelegate authorize(context, request), to: EngineFixture.AllowHost

    @impl true
    def select_engine(_, %{route: %{"path" => "/volumes/create"}, body: %{"Driver" => "other"}}),
      do: :nested

    def select_engine(_, %{route: %{"path" => "/volumes/create"}}), do: :native
  end

  setup do
    backend = EngineFixture.start()
    nested = EngineFixture.start()

    client = %Client{
      connection: Client.Connection.unix!(backend.path, owner: :fixture, project: @project),
      context: Client.Context.new!(owner: :fixture, identity: :host, ready?: fn -> true end),
      server: %Client.Server{api_extensions: ~w(projects storage storage_volume_state)}
    }

    {:ok, volume} = Volume.prepare("App.Data_1", %{"app" => "test"})
    context = EngineFixture.context(nested)

    native = %Target{
      client: client,
      storage_pool: @pool,
      init: %{"aarch64" => %{path: "/fixture", sha256: Target.digests()["aarch64"]}}
    }

    target = %{context.target | native: native}
    context = %{context | target: target, capabilities: %{context.capabilities | target: target}}

    %{
      backend: backend,
      nested: nested,
      context: context,
      client: client,
      volume: volume,
      deadline: System.monotonic_time(:millisecond) + 2_000
    }
  end

  test "native local identity preserves Docker names and creates only shifted custom filesystems",
       %{volume: volume} do
    assert volume.name == "App.Data_1"
    assert Volume.incus_name?(volume.incus_name)
    assert Volume.key(volume.name) == volume.incus_name
    assert Volume.key(String.downcase(volume.name)) != volume.incus_name
    assert {:ok, %Volume{anonymous: true, name: name}} = Volume.prepare(nil, %{})
    assert name =~ ~r/\A[0-9a-f]{64}\z/
    assert {:error, :invalid_volume_identity} = Volume.prepare("..", %{})
    assert {:error, :invalid_volume_identity} = Volume.prepare("a", %{})
    assert {:error, :invalid_volume_identity} = Volume.prepare("shop-data", %{"bad" => 1})

    body = Volume.create_body(volume)
    assert body["content_type"] == "filesystem"
    assert body["type"] == "custom"
    assert body["config"]["security.shifted"] == "true"
    assert body["config"][@prefix <> "anonymous"] == "false"
    assert body["config"][@layout] == "split"

    assert {:ok, observed} = Volume.observe(actual(volume, nil), @project)
    assert Volume.same_identity?(volume, observed)

    assert Volume.response(observed, @pool, @project) == %{
             "Name" => "App.Data_1",
             "Driver" => "local",
             "Mountpoint" => "default/custom/#{@project}_#{volume.incus_name}/data",
             "CreatedAt" => volume.created,
             "Options" => %{},
             "Labels" => %{"app" => "test"},
             "Scope" => "local"
           }
  end

  test "observes old volume roots and refuses an unrecognized layout", %{volume: volume} do
    candidate = actual(volume, nil)
    legacy = update_in(candidate["config"], &Map.delete(&1, @layout))
    assert {:ok, old} = Volume.observe(legacy, @project)
    assert old.layout == nil
    refute Volume.same_identity?(volume, old)

    assert Volume.response(old, @pool, @project)["Mountpoint"] ==
             "default/custom/#{@project}_#{volume.incus_name}"

    for value <- ["", "legacy", "unknown", nil] do
      updated = put_in(candidate["config"][@layout], value)
      assert {:error, :invalid_volume_identity} = Volume.observe(updated, @project)
    end
  end

  test "uses the verified project and configured pool for one create and scoped list/inspect",
       state do
    %{backend: backend, client: client, volume: volume, deadline: deadline} = state
    create = Task.async(fn -> Incus.create_volume(client, @pool, volume, deadline) end)
    accept_project(backend)

    assert request(backend, 200, nil) ==
             {"POST", "#{@pool_path}/custom", %{"project" => @project},
              Volume.create_body(volume)}

    assert :ok = Task.await(create)

    foreign = put_in(actual(volume)["config"], %{})
    list = Task.async(fn -> Incus.list_volumes(client, @pool, deadline) end)
    accept_project(backend)

    assert request(backend, 200, [foreign, actual(volume)]) ==
             {"GET", @pool_path, %{"project" => @project, "recursion" => "1"}, nil}

    assert {:ok, [^volume]} = Task.await(list)

    inspect = Task.async(fn -> Incus.get_volume(client, @pool, volume.incus_name, deadline) end)
    accept_project(backend)

    assert request(backend, 200, actual(volume)) ==
             {"GET", volume_path(volume), %{"project" => @project}, nil}

    assert {:ok, ^volume} = Task.await(inspect)
  end

  test "declines default fallback and unowned or cross-project storage records", state do
    %{backend: backend, client: client, volume: volume, deadline: deadline} = state

    assert {:error, :isolated_volume_project_required} =
             Incus.create_volume(Client.project(client, "default"), @pool, volume, deadline)

    assert {:error, :isolated_volume_project_required} = Incus.list_volumes(client, nil, deadline)

    assert {:error, :invalid_volume_identity} =
             Incus.create_volume(client, @pool, %{volume | incus_name: "foreign"}, deadline)

    assert {:error, :deadline} = Incus.create_volume(client, @pool, volume, deadline - 3_000)
    assert {:error, :timeout} = :gen_tcp.accept(backend.listener, 20)

    create = Task.async(fn -> Incus.create_volume(client, @pool, volume, deadline) end)
    accept_project(backend, "false")
    assert {:error, :isolated_volume_project_required} = Task.await(create)
    assert {:error, :timeout} = :gen_tcp.accept(backend.listener, 20)

    delete = Task.async(fn -> Incus.delete_volume(client, @pool, volume, deadline) end)
    accept_project(backend)
    request(backend, 200, Map.put(actual(volume), "project", "default"))
    assert {:error, :invalid_volume_identity} = Task.await(delete)
    assert {:error, :timeout} = :gen_tcp.accept(backend.listener, 20)
  end

  test "retains active attachment errors before and during the exact delete", state do
    %{backend: backend, client: client, volume: volume, deadline: deadline} = state
    delete = Task.async(fn -> Incus.delete_volume(client, @pool, volume, deadline) end)
    accept_project(backend)
    request(backend, 200, actual(volume, ["/1.0/instances/stopped?project=#{@project}"]))
    assert {:error, :in_use} = Task.await(delete)
    assert {:error, :timeout} = :gen_tcp.accept(backend.listener, 20)

    delete = Task.async(fn -> Incus.delete_volume(client, @pool, volume, deadline) end)
    accept_project(backend)
    request(backend, 200, actual(volume))

    assert request(backend, 400, "The storage volume is still in use") ==
             {"DELETE", volume_path(volume), %{"project" => @project}, nil}

    assert {:error, :in_use} = Task.await(delete)

    delete = Task.async(fn -> Incus.delete_volume(client, @pool, volume, deadline) end)
    accept_project(backend)
    request(backend, 200, actual(%{volume | name: "replacement"}))
    assert {:error, :invalid_volume_identity} = Task.await(delete)
    assert {:error, :timeout} = :gen_tcp.accept(backend.listener, 20)
  end

  test "preserves exact create conflicts and can remove an unused owned volume", state do
    %{backend: backend, client: client, volume: volume, deadline: deadline} = state
    create = Task.async(fn -> Incus.create_volume(client, @pool, volume, deadline) end)
    accept_project(backend)
    request(backend, 409, "A storage volume with the same name already exists")
    assert {:error, :conflict} = Task.await(create)
    assert {:error, :timeout} = :gen_tcp.accept(backend.listener, 20)

    delete = Task.async(fn -> Incus.delete_volume(client, @pool, volume, deadline) end)
    accept_project(backend)
    request(backend, 200, actual(volume))

    assert request(backend, 200, nil) ==
             {"DELETE", volume_path(volume), %{"project" => @project}, nil}

    assert :ok = Task.await(delete)
  end

  test "a lost create reply never retries and leaves the same prepared key for observation",
       state do
    %{backend: backend, client: client, volume: volume, deadline: deadline} = state
    create = Task.async(fn -> Incus.create_volume(client, @pool, volume, deadline) end)
    accept_project(backend)
    socket = EngineFixture.accept(backend)
    {head, body, _} = EngineFixture.read_request(socket)
    assert head =~ "POST #{@pool_path}/custom?project=#{@project} "
    assert Jason.decode!(body)["name"] == volume.incus_name
    :gen_tcp.close(socket)
    assert {:error, :uncertain} = Task.await(create)
    assert {:error, :timeout} = :gen_tcp.accept(backend.listener, 20)

    inspect = Task.async(fn -> Incus.get_volume(client, @pool, volume.incus_name, deadline) end)
    accept_project(backend)

    assert request(backend, 200, actual(volume)) ==
             {"GET", volume_path(volume), %{"project" => @project}, nil}

    assert {:ok, ^volume} = Task.await(inspect)
  end

  test "normal Docker create returns a scoped volume and reuses the existing labels", state do
    create =
      docker(state, "POST", "/volumes/create", %{
        "Name" => state.volume.name,
        "Labels" => state.volume.labels
      })

    assert {"GET", lookup_path, _, nil} = observe(state, 404, "missing")
    assert lookup_path == volume_path(state.volume)
    assert {"GET /v1.57/volumes/App.Data_1 HTTP/1.1" <> _, ""} = nested_reply(state, 404, %{})
    accept_project(state.backend)
    assert {"POST", @pool_path <> "/custom", _, submitted} = request(state.backend, 200, nil)
    assert submitted["name"] == state.volume.incus_name
    assert submitted["config"]["security.shifted"] == "true"

    assert {201, %{"Name" => "App.Data_1", "Driver" => "local", "Labels" => %{"app" => "test"}}} =
             await(create)

    inspect = docker(state, "GET", "/volumes/App%2EData_1")
    assert {"GET", ^lookup_path, _, nil} = observe(state, 200, actual(state.volume))
    assert {200, volume} = await(inspect)
    assert volume == Volume.response(state.volume, @pool, @project)

    repeated =
      docker(state, "POST", "/volumes/create", %{"Name" => state.volume.name, "Labels" => %{}})

    observe(state, 200, actual(state.volume))
    nested_reply(state, 404, %{})
    assert {"GET", _, _, nil} = observe(state, 200, %{"usage" => %{"used" => 24_576}})
    assert {201, ^volume} = await(repeated)
    no_more_requests(state)
  end

  test "cross-engine and Incus-key conflicts fail before any mutation", state do
    name = state.volume.name
    create = docker(state, "POST", "/volumes/create", %{"Name" => name})
    observe(state, 404, "missing")
    nested_reply(state, 200, %{"Name" => name})

    assert {409, %{"message" => "volume App.Data_1: belongs to the nested engine"}} =
             await(create)

    no_more_requests(state)

    create = docker(state, "POST", "/volumes/create", %{"Name" => name, "Driver" => "other"})
    observe(state, 200, actual(state.volume))

    assert {409, %{"message" => "volume App.Data_1: belongs to the native engine"}} =
             await(create)

    no_more_requests(state)

    for collision <- [
          put_in(actual(state.volume)["config"], %{}),
          actual(%{state.volume | name: "other-name"})
        ] do
      create = docker(state, "POST", "/volumes/create", %{"Name" => name})
      observe(state, 200, collision)
      assert {409, %{"message" => "volume App.Data_1: its Incus key" <> _}} = await(create)
      no_more_requests(state)
    end
  end

  test "configured nested creates and volume operations on missing native names relay unchanged",
       state do
    original = ~s( { "nAmE" : "App.Data_1", "Driver":"other" } )
    task = docker(state, "POST", "/volumes/create", original, EngineFixture.AllowHost)
    observe(state, 404, "missing")
    assert {"POST /volumes/create HTTP/1.1" <> _, ^original} = nested_reply(state, 201, %{})
    assert {201, %{}} = await(task)

    task = docker(state, "GET", "/volumes/App.Data_1")
    observe(state, 404, "missing")

    assert {"GET /volumes/App.Data_1 HTTP/1.1" <> _, ""} =
             nested_reply(state, 200, %{"Name" => "App.Data_1"})

    assert {200, %{"Name" => "App.Data_1"}} = await(task)

    task = docker(state, "PUT", "/volumes/App.Data_1?version=12", %{"Spec" => %{}})
    observe(state, 200, actual(state.volume))
    assert {501, %{"message" => "native engine: volume updates" <> _}} = await(task)
    no_more_requests(state)
  end

  test "a configured native choice refuses unqualified storage, unsupported drivers and cluster specs",
       state do
    create = docker(state, "POST", "/volumes/create", %{"Name" => "data"})
    accept_project(state.backend, "false")
    assert {503, %{"message" => "native engine: Incus storage is not available"}} = await(create)

    for {field, value, message} <- [
          {"Driver", "nfs", "Unsupported volume driver"},
          {"DriverOpts", %{"o" => "bind"}, "Custom volume driver options"},
          {"ClusterVolumeSpec", %{}, "ClusterVolumeSpec is unsupported"},
          {"Labels", false, "Invalid Docker volume name or labels"}
        ] do
      create = docker(state, "POST", "/volumes/create", %{"Name" => "data", field => value})
      assert {400, %{"message" => actual}} = await(create)
      assert String.starts_with?(actual, message)
    end

    no_more_requests(state)
  end

  test "lost POST reconciles its exact prepared identity once without nested fallback", state do
    for outcome <- [:backed, :missing, :metadata_only] do
      create = docker(state, "POST", "/volumes/create", %{"Name" => "example"})
      assert {"GET", path, _, _} = observe(state, 404, "missing")
      nested_reply(state, 404, %{})
      accept_project(state.backend)

      socket = EngineFixture.accept(state.backend)
      {head, request_body, _} = EngineFixture.read_request(socket)
      assert head =~ "POST #{@pool_path}/custom?project=#{@project} "
      body = Jason.decode!(request_body)
      assert body["name"] == Volume.key("example")
      :gen_tcp.close(socket)

      observed = Map.merge(body, %{"project" => @project, "used_by" => []})

      case outcome do
        :backed ->
          assert {"GET", ^path, _, nil} = observe(state, 200, observed)

          assert {"GET", state_path, _, nil} =
                   observe(state, 200, %{"usage" => %{"used" => 24_576}})

          assert state_path == path <> "/state"
          assert {201, %{"Name" => "example"}} = await(create)

        :missing ->
          assert {"GET", ^path, _, nil} = observe(state, 404, "missing")

          assert {503, %{"message" => "native engine: volume creation is unconfirmed"}} =
                   await(create)

        :metadata_only ->
          assert {"GET", ^path, _, nil} = observe(state, 200, observed)
          assert {"GET", state_path, _, nil} = observe(state, 404, "dataset missing")
          assert state_path == path <> "/state"

          assert {503, %{"message" => "native engine: volume creation is unconfirmed"}} =
                   await(create)
      end

      no_more_requests(state)
    end
  end

  test "simultaneous native and nested creates arbitrate the same exact name", state do
    create = docker(state, "POST", "/volumes/create", %{"Name" => state.volume.name})
    observe(state, 404, "missing")
    nested_reply(state, 404, %{})
    accept_project(state.backend)
    socket = EngineFixture.accept(state.backend)
    {head, bytes, _} = EngineFixture.read_request(socket)
    assert head =~ "POST #{@pool_path}/custom?project=#{@project} "

    contender =
      docker(state, "POST", "/volumes/create", %{"Name" => state.volume.name, "Driver" => "other"})

    assert {:error, :timeout} = :gen_tcp.accept(state.backend.listener, 30)
    assert {:error, :timeout} = :gen_tcp.accept(state.nested.listener, 30)
    respond(socket, 200, nil)
    assert {201, %{"Name" => "App.Data_1"}} = await(create)

    created = Jason.decode!(bytes) |> Map.merge(%{"project" => @project, "used_by" => []})
    observe(state, 200, created)

    assert {409, %{"message" => "volume App.Data_1: belongs to the native engine"}} =
             await(contender)

    no_more_requests(state)
  end

  test "native remove cannot force removal from a stopped or newly attached container", state do
    delete = docker(state, "DELETE", "/volumes/App.Data_1?force=1")
    observe(state, 200, actual(state.volume))
    observe(state, 200, actual(state.volume, ["/1.0/instances/stopped?project=#{@project}"]))
    assert {409, %{"message" => "remove App.Data_1: volume is in use"}} = await(delete)
    no_more_requests(state)

    delete = docker(state, "DELETE", "/volumes/App.Data_1")
    observe(state, 200, actual(state.volume))
    observe(state, 200, actual(state.volume))
    assert {"DELETE", _, %{"project" => @project}, nil} = request(state.backend, 200, nil)
    assert {204, nil} = await(delete)
    no_more_requests(state)
  end

  test "merges filtered volumes, rejects duplicate names and keeps nested warnings", state do
    {:ok, another} = Volume.prepare("attached", %{"app" => "test"})
    records = [actual(state.volume), actual(another, ["/1.0/instances/stopped"])]

    query =
      filters(%{
        "name" => ["App"],
        "label" => %{"app=test" => true},
        "dangling" => ["1"],
        "driver" => ["local"]
      })

    task = docker(state, "GET", "/volumes" <> query)
    assert {"GET", @pool_path, _, nil} = observe(state, 200, records)
    nested = %{"Name" => "another App", "Driver" => "local"}

    assert {"GET /volumes?" <> _, ""} =
             nested_reply(state, 200, %{"Volumes" => [nested], "Warnings" => ["nested"]})

    assert {200, %{"Volumes" => [^nested, %{"Name" => "App.Data_1"}], "Warnings" => ["nested"]}} =
             await(task)

    task = docker(state, "GET", "/volumes")
    observe(state, 200, records)
    nested_reply(state, 200, %{"Volumes" => [%{"Name" => "App.Data_1"}]})
    assert {409, %{"message" => "volume App.Data_1: exists in both engines"}} = await(task)

    task = docker(state, "GET", "/volumes" <> filters(%{"unknown" => ["true"]}))
    observe(state, 200, records)
    assert {400, %{"message" => "Invalid volume filter" <> _}} = await(task)
    no_more_requests(state)
  end

  test "prune merges confirmed deletes with the nested report, using anonymous/all and label filters",
       state do
    {:ok, anon} = Volume.prepare(nil, %{"app" => "test"})
    {:ok, other} = Volume.prepare(nil, %{"app" => "other"})
    attached = actual(%{other | labels: %{"app" => "test"}}, ["/1.0/instances/stopped"])
    records = [actual(anon), actual(state.volume), attached]
    report = %{"VolumesDeleted" => ["nested"], "SpaceReclaimed" => 9}
    labels = %{"label" => ["app=test"]}

    for {version, query, expected} <- [
          {"", labels, [anon]},
          {"", Map.put(labels, "all", ["true"]), [anon, state.volume]},
          {"/v1.41", labels, [anon, state.volume]}
        ] do
      task = docker(state, "POST", version <> "/volumes/prune" <> filters(query))
      observe(state, 200, records)
      assert {"POST " <> target, ""} = nested_reply(state, 200, report)
      assert String.starts_with?(target, version <> "/volumes/prune?")

      for volume <- expected do
        observe(state, 200, actual(volume))
        assert {"DELETE", path, _, _} = request(state.backend, 200, nil)
        assert path == volume_path(volume)
      end

      names = ["nested" | Enum.map(expected, & &1.name)]
      assert {200, %{"VolumesDeleted" => ^names, "SpaceReclaimed" => 9}} = await(task)
      no_more_requests(state)
    end

    task = docker(state, "POST", "/volumes/prune" <> filters(labels))
    observe(state, 200, records)
    nested_reply(state, 200, %{"VolumesDeleted" => "malformed"})
    assert {502, %{"message" => "Invalid Docker volume prune response"}} = await(task)
    no_more_requests(state)
  end

  test "multiple excluded labels preserve only volumes matching the combined constraint", state do
    {:ok, both} = Volume.prepare("both", %{"keep" => "true", "backup" => "true"})
    {:ok, keep} = Volume.prepare("keep-only", %{"keep" => "true"})
    {:ok, backup} = Volume.prepare("backup-only", %{"backup" => "true"})
    {:ok, neither} = Volume.prepare("neither", %{})
    removable = [keep, backup, neither]
    report = %{"VolumesDeleted" => ["nested"], "SpaceReclaimed" => 9}
    query = filters(%{"all" => ["true"], "label!" => ["keep=true", "backup=true"]})
    task = docker(state, "POST", "/volumes/prune" <> query)

    observe(state, 200, Enum.map([both | removable], &actual/1))
    assert {"POST /volumes/prune?" <> _, ""} = nested_reply(state, 200, report)

    for volume <- removable do
      path = volume_path(volume)
      assert {"GET", ^path, _, nil} = observe(state, 200, actual(volume))
      assert {"DELETE", ^path, _, nil} = request(state.backend, 200, nil)
    end

    assert {200, %{"VolumesDeleted" => ["nested", "keep-only", "backup-only", "neither"]}} =
             await(task)

    no_more_requests(state)
  end

  defp docker(state, method, path, body \\ "", host \\ SelectHost) do
    body = if is_map(body), do: Jason.encode!(body), else: body
    observer = self()

    Task.async(fn ->
      conn =
        method
        |> Test.conn(path, body)
        |> Conn.put_private(:opsmaru_containers_peer, {state.context, observer})

      conn =
        if body != "",
          do: Conn.put_req_header(conn, "content-length", to_string(byte_size(body))),
          else: conn

      reply = Plug.call(conn, Plug.init(host: host, stream_timeout: 2_000))
      {reply.status, if(reply.resp_body != "", do: Jason.decode!(reply.resp_body))}
    end)
  end

  defp await(task), do: Task.await(task, 5_000)

  defp observe(state, status, body) do
    accept_project(state.backend)
    request(state.backend, status, body)
  end

  defp nested_reply(state, status, body) do
    socket = EngineFixture.accept(state.nested)
    {head, request, _} = EngineFixture.read_request(socket)
    send_reply(socket, status, Jason.encode!(body))
    {head, request}
  end

  defp no_more_requests(state) do
    assert {:error, :timeout} = :gen_tcp.accept(state.backend.listener, 20)
    assert {:error, :timeout} = :gen_tcp.accept(state.nested.listener, 20)
  end

  defp filters(fields), do: "?filters=" <> URI.encode_www_form(Jason.encode!(fields))

  defp actual(volume, refs \\ []) do
    volume
    |> Volume.create_body()
    |> Map.merge(%{"project" => @project, "used_by" => refs})
  end

  defp volume_path(volume), do: "#{@pool_path}/custom/#{volume.incus_name}"

  defp accept_project(backend, enabled \\ "true") do
    assert {"GET", "/1.0/projects/#{@project}", _, nil} =
             request(backend, 200, %{
               "name" => @project,
               "config" => %{"features.storage.volumes" => enabled}
             })
  end

  defp request(backend, status, reply) do
    socket = EngineFixture.accept(backend)
    {head, body, _} = EngineFixture.read_request(socket)
    [method, uri, _] = head |> String.split("\r\n", parts: 2) |> hd() |> String.split(" ")
    uri = URI.parse(uri)

    respond(socket, status, reply)

    {method, uri.path, URI.decode_query(uri.query || ""),
     if(body == "", do: nil, else: Jason.decode!(body))}
  end

  defp respond(socket, status, body) do
    envelope =
      if status < 400 do
        %{"type" => "sync", "status" => "Success", "status_code" => status, "metadata" => body}
      else
        %{"type" => "error", "error" => body, "error_code" => status}
      end

    send_reply(socket, status, Jason.encode!(envelope))
  end

  defp send_reply(socket, status, body) do
    :ok =
      :gen_tcp.send(
        socket,
        "HTTP/1.1 #{status} X\r\nContent-Type: application/json\r\nContent-Length: #{byte_size(body)}\r\n\r\n" <>
          body
      )

    :gen_tcp.close(socket)
  end
end
