defmodule Opsmaru.Containers.Native.EventsTest do
  use ExUnit.Case, async: true

  alias Elixir.Plug.{Conn, Test}
  alias Opsmaru.Containers.Docker.{Admission, EventsStream}
  alias Opsmaru.Containers.Docker.Plug, as: DockerPlug
  alias Opsmaru.Containers.Native.Incus, as: NativeIncus

  alias Opsmaru.Containers.Native.{
    Container,
    EventHistory,
    Events,
    ExitHistory,
    NetworkRegistry,
    Volume
  }

  alias Opsmaru.Containers.TestSupport.{EngineFixture, ScriptedIncus}
  alias Opsmaru.Incus

  @workload "workloads"
  @registry "default"
  @pool "test-pool"
  @utc_ns 1_800_000_000_000_000_000
  @stamp "2027-01-15T08:00:00.000000123Z"
  @date "Fri, 15 Jan 2027 08:00:00 GMT"
  @run_path "/.opsmaru/state/run.json"
  @exits "/.opsmaru/state/exits.log"
  @health "/.opsmaru/state/health.json"

  defmodule Backend do
    def subscribe(client, deadline) do
      project = client.connection.project
      send(observer(client), {:subscribed, project, self(), deadline})
      send(observer(client), {:event_socket_timeout, project, client.connection.stream_timeout})

      case get(client, :refused) do
        ^project ->
          {:error, :unavailable}

        _ ->
          reader = self()
          Agent.update(client.context.private_state, &put_in(&1.readers[project], reader))
          {:ok, {project, observer(client)}}
      end
    end

    def next_event(_, timeout) do
      receive do
        {:event, event} -> {:ok, event}
        :source_closed -> {:error, :closed}
        :source_expired -> {:error, %Incus.Error{kind: :deadline}}
      after
        timeout -> :timeout
      end
    end

    def close_events({project, observer}) do
      send(observer, {:closed, project, self()})
      :ok
    end

    def read_file(client, name, path, limit, deadline) do
      send(observer(client), {:sample_file, name, path, limit})

      with :ok <- delay_run_file(client, path, deadline) do
        case Map.fetch(get(client, :run_files), {name, path}) do
          {:ok, bytes} -> {:ok, bytes}
          :error -> legacy_file(client, name, path)
        end
      end
    end

    defp delay_run_file(client, "/.opsmaru/state/run.json", deadline) do
      case get(client, :run_file_delay) do
        0 ->
          :ok

        delay ->
          if System.monotonic_time(:millisecond) + delay < deadline do
            Process.sleep(delay)
            :ok
          else
            {:error, :deadline}
          end
      end
    end

    defp delay_run_file(_, _, _), do: :ok

    def instance_state(client, name, _) do
      case get(client, :instances)[name] do
        %{"status" => status, "runtime" => runtime} ->
          {:ok, Map.put(runtime, "status", status)}

        _ ->
          {:error, :not_found}
      end
    end

    defp legacy_file(client, name, "/.opsmaru/state/run.json") do
      case get(client, :instances)[name] do
        %{"status" => "Running"} ->
          {:ok, ~s({"version":1,"run":1,"pid":2,"started_at":"2027-01-15T08:00:00Z"})}

        _ ->
          {:error, :not_found}
      end
    end

    defp legacy_file(_, _, _), do: {:error, :not_found}

    def update_state(client, name, "start", false, _) do
      project = client.connection.project
      reader = Map.fetch!(get(client, :readers), project)
      Agent.update(client.context.private_state, &put_in(&1.instances[name]["status"], "Running"))

      send(
        reader,
        {:event,
         %{
           "type" => "lifecycle",
           "project" => project,
           "timestamp" => "2027-01-15T08:00:00.000000123Z",
           "metadata" => %{
             "action" => "instance-started",
             "source" => "/1.0/instances/#{name}?project=#{project}"
           }
         }}
      )

      :ok
    end

    def list_instances(client, _) do
      send(observer(client), {:instance_list_timeout, client.connection.stream_timeout})
      {:ok, get(client, :instances) |> Map.values()}
    end

    def get_instance(client, name, _) do
      send(observer(client), {:instance_read, name})
      delay_ownership(client)

      case Map.fetch(get(client, :instances), name) do
        {:ok, instance} -> {:ok, instance, "etag"}
        :error -> {:error, :not_found}
      end
    end

    defp delay_ownership(client) do
      case get(client, :ownership_gate) do
        nil ->
          :ok

        nonce ->
          send(observer(client), {:ownership_waiting, self(), nonce})

          receive do
            {:release_ownership, ^nonce} -> :ok
          after
            500 -> :ok
          end
      end
    end

    def list_networks(client, _), do: {:ok, get(client, :networks) |> Map.values()}

    def get_network(client, name, _) do
      send(observer(client), {:network_read, name})

      case Map.fetch(get(client, :networks), name) do
        {:ok, network} -> {:ok, network, "etag"}
        :error -> :missing
      end
    end

    def get_project(client, name, _) do
      with :ok <- verify_project(name) do
        config = %{
          "features.networks" => "false",
          "restricted" => "true",
          "restricted.devices.nic" => "managed",
          "restricted.networks.access" => Enum.join(get(client, :allowlist), ",")
        }

        {:ok, %{"config" => config}, "etag"}
      end
    end

    defp verify_project("workloads"), do: :ok
    defp verify_project(_), do: {:error, :wrong_project}

    def list_volumes(client, "test-pool", _), do: {:ok, get(client, :volumes) |> Map.values()}

    def get_volume(client, "test-pool", key, _) do
      send(observer(client), {:volume_read, key})

      case Map.fetch(get(client, :volumes), key) do
        {:ok, volume} -> {:ok, volume}
        :error -> {:error, :not_found}
      end
    end

    def volume_backed?(client, "test-pool", key, _), do: key in get(client, :backed)

    defp get(client, key), do: Agent.get(client.context.private_state, &Map.fetch!(&1, key))
    defp observer(client), do: get(client, :observer)
  end

  defmodule IdleEventsSocket do
    @behaviour :cowboy_websocket

    @impl true
    def init(%{path: "/1.0/events", qs: qs} = request, observer) do
      send(observer, {:idle_event_socket, URI.decode_query(qs)})
      {:cowboy_websocket, request, nil}
    end

    @impl true
    def websocket_handle(_, state), do: {:ok, state}

    @impl true
    def websocket_info(_, state), do: {:ok, state}
  end

  setup do
    observer = self()

    agent =
      start_supervised!(
        {Agent,
         fn ->
           %{
             observer: observer,
             refused: nil,
             ownership_gate: nil,
             readers: %{},
             instances: %{},
             run_files: %{},
             run_file_delay: 0,
             networks: %{},
             volumes: %{},
             allowlist: ["incusbr0"],
             backed: []
           }
         end}
      )

    engine = EngineFixture.start()
    nested = EngineFixture.context(engine)
    base = nested.target.client
    address = "/private/tmp/unused-events-" <> Base.encode16(:crypto.strong_rand_bytes(8))

    base = %{
      base
      | connection: %{base.connection | address: address},
        context: %{base.context | private_state: agent}
    }

    client = Incus.project(base, @workload)

    registry = %NetworkRegistry{
      client: Incus.project(base, @registry),
      project: @workload,
      backend: Backend
    }

    native = %{
      ScriptedIncus.target([])
      | client: client,
        events?: true,
        network_registry: registry,
        storage_pool: @pool,
        backend: Backend
    }

    target = %{nested.target | client: base, native: native}
    context = %{nested | target: target, capabilities: %{nested.capabilities | target: target}}

    %{context: context, agent: agent, engine: engine}
  end

  test "only a ready explicitly enabled target opens subscriptions", %{context: context} do
    disabled = with_native(context, fn native -> %{native | events?: false} end)
    assert :disabled == Events.ensure(disabled, deadline())
    assert :disabled == Events.ensure(with_native(context, fn _ -> nil end), deadline())

    assert {:error, :native_events_unavailable} ==
             Events.ensure(%{context | ready?: false}, deadline())

    request = %{method: "GET", path: "/events", query: "", host_peer: {context, self()}}
    assert {:error, 403, _} = Admission.admit(EngineFixture.DenyHost, request, deadline())
    refute_received {:subscribed, _, _, _}
  end

  test "coalesces explicit calls and keeps its scopes after the initiator exits", %{
    context: context
  } do
    request = %{method: "GET", path: "/events", query: "", host_peer: {context, self()}}

    tasks =
      for _ <- 1..6 do
        Task.async(fn ->
          assert {:ok, %{context: admitted}} =
                   Admission.admit(EngineFixture.AllowHost, request, deadline())

          Events.ensure(admitted, deadline())
        end)
      end

    results = Enum.map(tasks, &Task.await/1)
    assert [{:ok, collector}] = Enum.uniq(results)
    on_exit(fn -> stop(collector) end)

    assert_receive {:subscribed, @workload, reader, websocket_deadline}
    assert_receive {:subscribed, @registry, registry_reader, _}
    assert (websocket_deadline - System.monotonic_time(:millisecond)) in 86_390_000..86_400_000
    assert_receive {:event_socket_timeout, @workload, 86_400_000}
    assert_receive {:event_socket_timeout, @registry, 86_400_000}
    assert_receive {:instance_list_timeout, 60_000}
    assert Process.alive?(reader)
    assert Process.alive?(registry_reader)
    refute_received {:subscribed, _, _, _}
    refute_received {:closed, _, _}

    assert {:ok, cursor, :live_only, []} = Events.follow(collector, nil, nil, @utc_ns, deadline())

    assert {:error, :invalid_event_cursor} =
             Task.async(fn -> Events.next(collector, cursor, deadline()) end) |> Task.await()

    assert :ok = Events.leave(collector, cursor, deadline())
    idle(collector)
    assert_receive {:closed, @workload, ^reader}, 500
    assert_receive {:closed, @registry, ^registry_reader}, 500
  end

  test "replays only owned workload and registry events with nanosecond precision", fixture do
    {collector, workload, registry} = open(fixture.context)
    instance = instance("web", "Running")
    name = instance["name"]
    id = instance["config"]["user.opsmaru.containers.id"]
    owned = network(@workload, "shop", "b")
    foreign = network("another-project", "foreign", "c")
    bridge = owned["name"]
    other_bridge = foreign["name"]
    {:ok, volume} = Volume.prepare("data", %{"compose" => "shop"})
    key = volume.incus_name

    Agent.update(fixture.agent, fn state ->
      %{
        state
        | instances: %{name => instance},
          networks: %{bridge => owned, other_bridge => foreign},
          volumes: %{key => volume},
          allowlist: ["incusbr0", bridge],
          backed: [key]
      }
    end)

    send(workload, {:event, event("instance-created", "/1.0/instances/#{name}?project=foreign")})

    send(
      workload,
      {:event, event("instance-started", "/1.0/instances/#{name}?project=#{@workload}")}
    )

    send(workload, {:event, event("storage-volume-created", volume_path(key))})
    send(registry, {:event, event("network-updated", "/1.0/networks/#{other_bridge}")})
    send(registry, {:event, event("network-updated", "/1.0/networks/#{bridge}")})

    assert_receive {:instance_read, ^name}
    assert_receive {:volume_read, ^key}
    assert_receive {:network_read, ^other_bridge}
    assert_receive {:network_read, ^bridge}
    refute_received {:instance_read, ^name}

    assert {:ok, live, :live_only, []} = Events.follow(collector, nil, nil, @utc_ns, deadline())
    replay = :sys.get_state(collector).history
    assert replay.seq == 3
    started = :sys.get_state(collector).history.started
    elapsed = System.monotonic_time(:millisecond) - started
    appliance_now = @utc_ns + elapsed * 1_000_000

    assert {:ok, replayed, :replay, retained} =
             Events.follow(collector, @utc_ns, nil, appliance_now, deadline())

    assert Enum.sort(Enum.map(retained, & &1["Type"])) == ~w(container network volume)

    assert %{"Action" => "start", "Actor" => %{"ID" => ^id}, "timeNano" => value} =
             Enum.find(retained, &(&1["Type"] == "container"))

    assert value == @utc_ns + 123

    Agent.update(fixture.agent, &%{&1 | networks: %{other_bridge => foreign}})
    send(registry, {:event, event("network-deleted", "/1.0/networks/#{other_bridge}")})
    send(registry, {:event, event("network-deleted", "/1.0/networks/#{bridge}")})

    assert [%{"Type" => "network", "Action" => "destroy", "Actor" => %{"ID" => owned_id}}] =
             next_event(collector, live)

    assert owned_id == owned["config"]["user.opsmaru.containers.id"]
    assert {:ok, []} = Events.next(collector, live, deadline())
    assert :ok = Events.leave(collector, replayed, deadline())
  end

  test "network create requires a verified workload grant", fixture do
    {collector, workload, registry} = open(fixture.context)
    owned = network(@workload, "shop", "b")
    bridge = owned["name"]

    Agent.update(fixture.agent, &%{&1 | networks: %{bridge => owned}})
    assert {:ok, cursor, :live_only, []} = Events.follow(collector, nil, nil, @utc_ns, deadline())

    send(registry, {:event, event("network-created", "/1.0/networks/#{bridge}")})
    assert_receive {:network_read, ^bridge}
    assert {:ok, []} = Events.next(collector, cursor, deadline())

    Agent.update(fixture.agent, &%{&1 | allowlist: ["incusbr0", bridge]})
    update = event("project-updated", "/1.0/projects/#{@workload}")
    send(workload, {:event, Map.put(update, "project", @workload)})
    send(registry, {:event, event("network-updated", "/1.0/networks/#{bridge}")})

    assert [%{"Type" => "network", "Action" => "create", "Actor" => %{"Attributes" => attrs}}] =
             next_event(collector, cursor)

    assert attrs == %{"name" => "shop", "type" => "bridge"}
    assert_receive {:network_read, ^bridge}
    assert {:ok, []} = Events.next(collector, cursor, deadline())
  end

  test "source loss is visible to the cursor and a replacement subscription starts", %{
    context: context
  } do
    {collector, workload, registry} = open(context)
    assert {:ok, cursor, :live_only, []} = Events.follow(collector, nil, nil, @utc_ns, deadline())

    send(workload, :source_closed)
    assert_receive {:closed, @workload, ^workload}, 500
    assert_receive {:closed, @registry, ^registry}, 500
    assert {:error, :event_gap} = Events.next(collector, cursor, deadline())
    %{history: %{outage: lost_at, started: began}} = :sys.get_state(collector)

    assert_receive {:subscribed, @workload, new_workload, _}, 2_000
    assert_receive {:subscribed, @registry, new_registry, _}, 2_000
    assert new_workload != workload
    assert new_registry != registry
    assert {:ok, ^collector} = Events.ensure(context, deadline())
    assert {:error, :event_gap} = Events.next(collector, cursor, deadline())
    assert %{history: %{outage: nil}} = :sys.get_state(collector)

    middle_of_outage = @utc_ns + (lost_at - began + 1) * 1_000_000
    appliance_now = @utc_ns + (System.monotonic_time(:millisecond) - began) * 1_000_000

    assert {:error, :event_gap} =
             Events.follow(
               collector,
               middle_of_outage,
               middle_of_outage,
               appliance_now,
               deadline()
             )

    assert {:ok, fresh, :live_only, []} = Events.follow(collector, nil, nil, @utc_ns, deadline())
    assert {:ok, []} = Events.next(collector, fresh, deadline())
  end

  test "a subscription outlives the connection's stream timeout and ends at its deadline" do
    assert {:error, _} = expire_subscription(200, 1_500)
  end

  # Subscribes with the real client over a connection whose own limit passes
  # first, and expects a quiet but live subscription after it.
  defp expire_subscription(stream_timeout, lifetime) do
    client = idle_event_client(timeout: 2_000, stream_timeout: stream_timeout)
    deadline = System.monotonic_time(:millisecond) + lifetime
    assert {:ok, channel} = NativeIncus.subscribe(client, deadline)
    assert_receive {:idle_event_socket, _}
    Process.sleep(2 * stream_timeout)
    assert :timeout = NativeIncus.next_event(channel, 10)
    assert :timeout = NativeIncus.next_event(channel, 10)
    NativeIncus.next_event(channel, 2 * lifetime)
  end

  test "socket receive timeout and subscription expiry are distinct" do
    seconds = 1_000
    client = idle_event_client(timeout: 2 * seconds, stream_timeout: 2 * seconds)

    assert {:ok, channel} =
             NativeIncus.subscribe(client, System.monotonic_time(:millisecond) + seconds)

    assert_receive {:idle_event_socket, %{"project" => @workload, "type" => "lifecycle"}}
    assert :timeout = NativeIncus.next_event(channel, 10)
    assert {:error, %Incus.Error{kind: :deadline}} = NativeIncus.next_event(channel, 2 * seconds)
    assert :ok = NativeIncus.close_events(channel)
  end

  defp idle_event_client(limits) do
    socket = Path.join(System.tmp_dir!(), "es-#{System.unique_integer([:positive])}.sock")
    ref = {__MODULE__, make_ref()}
    dispatch = :cowboy_router.compile([{:_, [{:_, IdleEventsSocket, self()}]}])

    {:ok, _} =
      :cowboy.start_clear(
        ref,
        %{num_acceptors: 1, socket_opts: [ip: {:local, String.to_charlist(socket)}, port: 0]},
        %{env: %{dispatch: dispatch}}
      )

    on_exit(fn ->
      :cowboy.stop_listener(ref)
      File.rm(socket)
    end)

    connection =
      Incus.Connection.unix!(socket, [owner: :events_fixture, project: @workload] ++ limits)

    context = Incus.Context.new!(owner: :events_fixture, identity: :host, ready?: fn -> true end)
    %Incus{connection: connection, context: context, server: nil}
  end

  test "native mutations wait for expiry recovery without hiding the history gap", %{
    context: context
  } do
    {collector, workload, registry} = open(context)
    assert {:ok, cursor, :live_only, []} = Events.follow(collector, nil, nil, @utc_ns, deadline())
    :sys.replace_state(collector, &%{&1 | recovery: [500 | &1.recovery]})

    send(workload, :source_expired)
    assert_receive {:closed, @workload, ^workload}, 500
    assert_receive {:closed, @registry, ^registry}, 500
    assert {:error, :event_gap} = Events.next(collector, cursor, deadline())
    %{history: %{outage: lost_at, started: began}} = :sys.get_state(collector)

    observer = self()

    mutation = fn ->
      send(observer, :mutation_dispatched)
      :mutated
    end

    assert {:error, 503, _} =
             Events.with_activity(context, System.monotonic_time(:millisecond) + 60, mutation)

    refute_received :mutation_dispatched

    retry = Task.async(fn -> Events.with_activity(context, deadline(), mutation) end)
    assert_receive {:subscribed, @workload, new_workload, _}, 2_000
    assert_receive {:subscribed, @registry, new_registry, _}, 2_000
    assert new_workload != workload
    assert new_registry != registry
    assert :mutated = Task.await(retry)
    assert_receive :mutation_dispatched
    refute_received :mutation_dispatched

    assert {:ok, ^collector} = Events.ensure(context, deadline())
    appliance_now = @utc_ns + (System.monotonic_time(:millisecond) - began) * 1_000_000
    middle_of_outage = @utc_ns + (lost_at - began + 1) * 1_000_000

    assert {:error, :event_gap} = Events.next(collector, cursor, deadline())

    assert {:error, :event_gap} =
             Events.follow(
               collector,
               middle_of_outage,
               middle_of_outage,
               appliance_now,
               deadline()
             )
  end

  test "failed startup closes a partial subscription", fixture do
    Agent.update(fixture.agent, &%{&1 | refused: @registry})
    assert {:error, :native_events_unavailable} = Events.ensure(fixture.context, deadline())
    assert_receive {:subscribed, @workload, workload, _}
    assert_receive {:subscribed, @registry, _, _}
    down = Process.monitor(workload)
    assert_receive {:DOWN, ^down, :process, ^workload, _}
  end

  test "ordinary HTTP replay includes the first native start for Compose's earlier since",
       fixture do
    instance = instance("web", "Stopped")
    name = instance["name"]

    config =
      Map.update!(instance["config"], "user.opsmaru.containers.labels", fn _ ->
        Jason.encode!(%{
          "com.docker.compose.project" => "shop",
          "com.docker.compose.oneoff" => "False"
        })
      end)

    Agent.update(fixture.agent, &%{&1 | instances: %{name => %{instance | "config" => config}}})

    assert %{status: 204} =
             call_docker("POST", "/v1.51/containers/web/start", fixture.context, self())

    assert_receive {:subscribed, @workload, _, _}
    assert_receive {:subscribed, @registry, _, _}
    assert_receive {:instance_read, ^name}
    assert {:ok, collector} = Events.ensure(fixture.context, deadline())
    on_exit(fn -> stop(collector) end)

    filters = %{
      "type" => ["container"],
      "label" => [
        "com.docker.compose.project=shop",
        "com.docker.compose.oneoff=False"
      ]
    }

    query = URI.encode_query(%{"filters" => Jason.encode!(filters), "since" => "1799999998"})
    {task, socket, request} = docker_request(fixture, "/v1.51/events?" <> query)
    assert request =~ "GET /v1.51/events?" <> query

    nested = ~s({"Type":"container","Action":"other","timeNano":1799999999000000000}) <> "\n"
    send_events_head(socket, "application/json")
    send_event_chunk(socket, nested)
    finish_events(socket)

    assert %{status: 200, resp_body: response} = Task.await(task)
    [native_frame, ^nested] = frames(response)

    assert %{"Action" => "start", "status" => "start", "from" => "alpine:3.23"} =
             Jason.decode!(native_frame)

    assert {:ok, token, :partial, [_]} =
             Events.follow(collector, @utc_ns - 2_000_000_000, nil, @utc_ns, deadline())

    assert :ok = Events.leave(collector, token, deadline())
  end

  test "a live source loss after until does not truncate a disjoint finite HTTP replay",
       fixture do
    {collector, workload, registry} = open(fixture.context)
    data = instance("web", "Running")
    name = data["name"]
    Agent.update(fixture.agent, &%{&1 | instances: %{name => data}})
    send(workload, {:event, event("instance-started", "/1.0/instances/#{name}")})
    assert_receive {:instance_read, ^name}

    {task, socket, _} = docker_request(fixture, "/events?since=1799999998&until=1800000001")
    send_events_head(socket, "application/jsonl", "Fri, 15 Jan 2027 08:00:04 GMT")
    assert wait_for(collector, &(map_size(&1.followers) == 1))

    send(workload, :source_closed)
    assert_receive {:closed, @registry, ^registry}, 500

    nested = ~s({"Type":"container","Action":"nested","timeNano":1800000000000000000}) <> "\n"
    send_event_chunk(socket, nested)
    finish_events(socket)

    assert %{status: 200, resp_body: response} = conn = Task.await(task)
    assert Conn.get_resp_header(conn, "x-opsmaru-native-event-history") == ["partial"]
    assert [native, ^nested] = frames(response)
    assert %{"Action" => "start"} = Jason.decode!(native)
  end

  test "finite HTTP includes delayed native ownership before nested EOF and labels partial coverage",
       fixture do
    {collector, workload, _} = open(fixture.context)
    data = instance("web", "Running")
    name = data["name"]
    nonce = make_ref()
    Agent.update(fixture.agent, &%{&1 | instances: %{name => data}, ownership_gate: nonce})

    path = "/events?since=1799999998&until=1800000001"
    {task, socket, _} = docker_request(fixture, path)
    send_events_head(socket, "application/jsonl", "Fri, 15 Jan 2027 08:00:04 GMT")
    assert wait_for(collector, &(map_size(&1.followers) == 1))

    send(workload, {:event, event("instance-started", "/1.0/instances/#{name}")})
    assert_receive {:ownership_waiting, ^collector, ^nonce}

    nested = ~s({"Type":"container","Action":"nested","timeNano":1800000000000000000}) <> "\n"
    send_event_chunk(socket, nested)
    finish_events(socket)
    send(collector, {:release_ownership, nonce})

    assert %{status: 200, resp_body: response} = conn = Task.await(task)
    assert Conn.get_resp_header(conn, "x-opsmaru-native-event-history") == ["partial"]

    start_time = @utc_ns + 123

    assert Enum.any?(frames(response), fn frame ->
             match?(%{"Action" => "start", "timeNano" => ^start_time}, Jason.decode!(frame))
           end)

    passive = %{fixture | context: with_native(fixture.context, &%{&1 | events?: false})}
    {task, socket, _} = docker_request(passive, path)
    send_events_head(socket, "application/jsonl", "Fri, 15 Jan 2027 08:00:04 GMT")
    send_event_chunk(socket, nested)
    finish_events(socket)

    assert %{status: 200, resp_body: ^nested} = passive_response = Task.await(task)
    assert Conn.get_resp_header(passive_response, "x-opsmaru-native-event-history") == []
  end

  test "a delayed start for a vanished owned instance records a gap and keeps its delete actor",
       fixture do
    data = instance("web", "Running")
    name = data["name"]
    id = data["config"]["user.opsmaru.containers.id"]
    Agent.update(fixture.agent, &%{&1 | instances: %{name => data}})
    {collector, workload, _} = open(fixture.context)
    assert {:ok, live, :live_only, []} = Events.follow(collector, nil, nil, 0, deadline())

    Agent.update(fixture.agent, &%{&1 | instances: %{}})
    path = "/1.0/instances/#{name}"
    send(workload, {:event, event("instance-started", path)})

    send(
      workload,
      {:event,
       Map.put(event("instance-deleted", path), "timestamp", "2027-01-15T08:00:00.000000124Z")}
    )

    assert wait_for(collector, &(&1.history.seq == 2))

    assert {:error, :event_gap} = Events.next(collector, live, deadline())

    history = :sys.get_state(collector).history
    utc_start = @utc_ns + 123
    utc_delete = @utc_ns + 124
    now = System.monotonic_time(:millisecond)
    clock = @utc_ns + (now - history.started) * 1_000_000

    assert {:error, :event_gap} = EventHistory.replay(history, utc_start, utc_start, clock, now)

    assert {:ok, :replay, [%{"Action" => "destroy", "Actor" => %{"ID" => ^id}}]} =
             EventHistory.replay(history, utc_delete, utc_delete, clock, now)
  end

  test "ordinary HTTP live output keeps JSON-sequence records whole across HTTP chunks",
       fixture do
    {collector, workload, _} = open(fixture.context)
    {task, socket, request} = docker_request(fixture, "/v1.57/events")
    assert request =~ "GET /v1.57/events "
    send_events_head(socket, "application/json-seq")
    prefix = <<0x1E>> <> ~s({"Type":)
    send_event_chunk(socket, prefix)
    assert wait_for(collector, &(map_size(&1.followers) == 1))

    data = instance("web", "Running")
    name = data["name"]
    Agent.update(fixture.agent, &%{&1 | instances: %{name => data}})
    send(workload, {:event, event("instance-started", "/1.0/instances/#{name}")})

    assert wait_for(collector, fn state ->
             Enum.any?(state.followers, fn {_, {_, sequence, _}} -> sequence == 1 end)
           end)

    suffix = ~s("container","Action":"nested"}) <> "\n"
    send_event_chunk(socket, suffix)
    finish_events(socket)

    assert %{status: 200, resp_body: response} = Task.await(task)
    assert [<<0x1E, native::binary>>, nested] = frames(response)
    assert nested == prefix <> suffix
    assert %{"Action" => "start"} = decoded = Jason.decode!(native)
    refute Map.has_key?(decoded, "status")
  end

  test "nested response errors precede native validation and an owned target refuses unknown filters",
       fixture do
    data = instance("web", "Stopped")
    Agent.update(fixture.agent, &%{&1 | instances: %{data["name"] => data}})
    query = URI.encode_query(%{"filters" => Jason.encode!(%{"scope" => ["local"]})})
    path = "/events?" <> query
    {denied, socket, _} = docker_request(fixture, path)
    error = ~s({"message":"denied by nested"})

    :ok =
      :gen_tcp.send(socket, [
        "HTTP/1.1 403 Forbidden\r\nContent-Type: application/json\r\n",
        "Content-Length: #{byte_size(error)}\r\n\r\n",
        error
      ])

    :ok = :gen_tcp.close(socket)
    assert %{status: 403, resp_body: ^error} = Task.await(denied)
    refute_received {:subscribed, _, _, _}

    {collector, _, _} = open(fixture.context)
    assert {:ok, true} = Events.has_objects?(collector, deadline())
    {refused, socket, _} = docker_request(fixture, path)
    send_events_head(socket, "application/jsonl")
    assert %{status: 400, resp_body: body} = Task.await(refused)

    assert %{"message" => ~s(native engine: unsupported event filter "scope")} =
             Jason.decode!(body)

    :ok = :gen_tcp.close(socket)
  end

  test "the opted-in query matches Docker's event, image, scope-specific and label filters" do
    event = %{
      "Type" => "container",
      "Action" => "health_status: healthy",
      "timeNano" => @utc_ns,
      "Actor" => %{
        "ID" => "ab12",
        "Attributes" => %{
          "name" => "web-1",
          "image" => "docker.io/library/alpine:3.23",
          "project" => "shop",
          "oneoff" => "False"
        }
      }
    }

    filters = %{
      "type" => ["container"],
      "container" => %{"web" => true},
      "event" => ["health_status"],
      "image" => ["alpine"],
      "label" => ["project=shop", "oneoff=False"]
    }

    assert native_matches?(filters, event)
    assert native_matches?(Map.put(filters, "image", ["docker.io/library/alpine:3.23"]), event)
    refute native_matches?(Map.put(filters, "image", ["alpine:3.23"]), event)
    refute native_matches?(Map.put(filters, "label", ["project=shop", "oneoff=True"]), event)
    refute native_matches?(Map.put(filters, "event", ["health_status: unhealthy"]), event)
  end

  test "history bounds by age, count, bytes and reports missing cursor positions" do
    history = EventHistory.new(0)
    one = %{"timeNano" => @utc_ns + 100}
    history = EventHistory.append(history, one, 1)

    assert {:ok, :outside_window, []} =
             EventHistory.replay(history, @utc_ns - 1, nil, @utc_ns + 60_000_000_000, 60_001)

    assert {:ok, :replay, [^one]} =
             EventHistory.replay(history, @utc_ns, nil, @utc_ns + 1_000_000, 1)

    assert {:error, :event_gap} = EventHistory.after_cursor(history, 0, 60_002)

    counted =
      Enum.reduce(1..513, EventHistory.new(0), fn seq, log ->
        EventHistory.append(log, one, seq)
      end)

    assert counted.count == 512
    assert {:error, :event_gap} = EventHistory.after_cursor(counted, 0, 513)

    large = Map.put(one, "payload", String.duplicate("x", 65_000))

    budgeted =
      Enum.reduce(1..35, EventHistory.new(0), fn seq, log ->
        EventHistory.append(log, large, seq)
      end)

    assert budgeted.count < 35
    assert budgeted.bytes <= 2_097_152
    assert {:error, :event_gap} = EventHistory.after_cursor(budgeted, 0, 35)

    oversized =
      EventHistory.append(history, Map.put(one, "payload", String.duplicate("y", 66_000)), 5)

    assert oversized.count == 1
    assert {:error, :event_gap} = EventHistory.after_cursor(oversized, 1, 5)
  end

  test "finite replay rejects only intersecting recorded loss intervals" do
    complete = %{"timeNano" => @utc_ns + 19_000_000_000}
    later = %{"timeNano" => @utc_ns + 23_000_000_000}

    history =
      EventHistory.new(0)
      |> EventHistory.append(complete, 19_000)
      |> EventHistory.gap(20_500, 21_500)
      |> EventHistory.append(later, 23_000)
      |> EventHistory.gap(25_000)

    clock = @utc_ns + 30_000_000_000

    assert {:ok, :replay, [^complete]} =
             EventHistory.replay(
               history,
               @utc_ns + 10_000_000_000,
               @utc_ns + 20_000_000_000,
               clock,
               30_000
             )

    assert {:error, :event_gap} =
             EventHistory.replay(
               history,
               @utc_ns + 21_000_000_000,
               @utc_ns + 22_000_000_000,
               clock,
               30_000
             )

    assert {:ok, :replay, [^later]} =
             EventHistory.replay(
               history,
               @utc_ns + 22_000_000_000,
               @utc_ns + 24_000_000_000,
               clock,
               30_000
             )
  end

  test "an older-than-window finite cursor does not emit delayed records from that range" do
    time = @utc_ns + 2_000_000_000
    offsets = {@utc_ns, @utc_ns}
    now = 64_000
    first = EventHistory.window_start(nil, offsets, now)
    history = EventHistory.new(0) |> EventHistory.append(%{"timeNano" => time}, now)
    assert first > time
    assert {:ok, 1, []} = EventHistory.after_cursor(history, 0, now, {first, time, offsets})
  end

  test "fractional Date and the measured HTTP horizon keep possibly intersecting losses visible" do
    query = %{since: @utc_ns + 500_000_000, until: nil}
    headers = [{"date", @date}]

    assert {:ok, clock} =
             EventsStream.appliance_time(query, headers, {800_000_000, 900_000_000})

    loss = EventHistory.new(-5_000) |> EventHistory.gap(600)

    assert {:error, :event_gap} = EventHistory.replay(loss, query.since, nil, clock, 900)

    assert {:error, :event_gap} =
             EventHistory.replay(loss, @utc_ns + 750_000_000, nil, clock, 900)

    assert {:ok, :replay, []} =
             EventHistory.replay(loss, @utc_ns - 800_000_000, @utc_ns - 400_000_000, clock, 900)

    assert {:ok, :replay, []} =
             EventHistory.replay(loss, @utc_ns + 900_000_000, nil, clock, 900)

    assert {:error, 502, _} =
             EventsStream.appliance_time(query, headers, {900_000_000, 800_000_000})
  end

  test "a natural legacy exit waits for Incus to stop and emits one die across both hints",
       fixture do
    data = terminal_instance("short-child", "Stopping")
    name = data["name"]
    Agent.update(fixture.agent, &put_in(&1.instances[name], data))
    {collector, workload, _} = open(fixture.context)
    assert {:ok, live, :live_only, []} = Events.follow(collector, nil, nil, 0, deadline())

    record = finished_run(1, stamp(0), "2027-01-15T08:00:01.012345678Z", 17, %{"version" => 1})
    put_run_files(fixture.agent, name, %{@run_path => record})
    terminal_hint(collector, workload, name, "instance-shutdown", stamp(2))

    send(collector, :tick)

    assert wait_for(collector, fn state ->
             get_in(state.objects, [{:container, name}, :terminal, :retries]) == 1
           end)

    refute_received {:sample_file, ^name, @run_path, _}
    assert {:ok, []} = Events.next(collector, live, deadline())

    Agent.update(fixture.agent, &put_in(&1.instances[name]["status"], "Stopped"))
    sample_terminal(collector, name)

    assert [
             %{
               "Action" => "die",
               "timeNano" => finished_at,
               "Actor" => %{"Attributes" => %{"exitCode" => "17", "execDuration" => "1"} = attrs}
             }
           ] = next_event(collector, live)

    assert finished_at == @utc_ns + 1_012_345_678
    refute Map.has_key?(attrs, "restarting")
    terminal_hint(collector, workload, name, "instance-stopped", stamp(3))
    sample_terminal(collector, name)
    assert {:ok, []} = Events.next(collector, live, deadline())
  end

  test "a stale previous run cannot become a die for a new Incus start cycle", fixture do
    data = terminal_instance("stale-exit", "Stopped", stamp(2))
    name = data["name"]
    Agent.update(fixture.agent, &put_in(&1.instances[name], data))
    {collector, workload, _} = open(fixture.context)
    assert {:ok, live, :live_only, []} = Events.follow(collector, nil, nil, 0, deadline())
    put_run_files(fixture.agent, name, %{@run_path => finished_run(1, stamp(0), stamp(1), 9)})

    terminal_hint(collector, workload, name, "instance-stopped", stamp(3))
    sample_terminal(collector, name)
    assert {:error, :event_gap} = Events.next(collector, live, deadline())
    assert {:error, :event_gap} = replay(collector, 2, 2)
  end

  test "a terminal read rejects the record if Incus starts another cycle during the read",
       fixture do
    data = terminal_instance("raced-exit", "Stopped")
    name = data["name"]
    Agent.update(fixture.agent, &put_in(&1.instances[name], data))
    {collector, workload, _} = open(fixture.context)
    assert {:ok, live, :live_only, []} = Events.follow(collector, nil, nil, 0, deadline())
    put_run_files(fixture.agent, name, %{@run_path => finished_run(1, stamp(0), stamp(1), 9)})
    Agent.update(fixture.agent, &%{&1 | run_file_delay: 150})

    terminal_hint(collector, workload, name, "instance-shutdown", stamp(2))
    send(collector, :tick)
    assert_receive {:sample_file, ^name, @run_path, 65_536}, 1_000
    Agent.update(fixture.agent, &put_in(&1.instances[name]["last_used_at"], stamp(3)))

    assert wait_for(collector, fn state -> state.sampler == nil end)
    assert {:error, :event_gap} = Events.next(collector, live, deadline())
  end

  test "deleting a queued terminal candidate marks a gap and retains the destroy", fixture do
    data = terminal_instance("deleted-before-read", "Stopped")
    name = data["name"]
    key = {:container, name}
    Agent.update(fixture.agent, &put_in(&1.instances[name], data))
    {collector, workload, _} = open(fixture.context)
    assert {:ok, live, :live_only, []} = Events.follow(collector, nil, nil, 0, deadline())

    terminal_hint(collector, workload, name, "instance-shutdown", stamp(2))
    Agent.update(fixture.agent, &update_in(&1.instances, fn rows -> Map.delete(rows, name) end))
    deleted = event("instance-deleted", "/1.0/instances/#{name}?project=#{@workload}")
    send(workload, {:event, %{deleted | "timestamp" => stamp(3)}})

    assert wait_for(collector, fn state -> not Map.has_key?(state.objects, key) end)
    assert {:error, :event_gap} = Events.next(collector, live, deadline())
    refute_received {:sample_file, ^name, @run_path, _}
    assert {:error, :event_gap} = replay(collector, 0, 1)

    history = :sys.get_state(collector).history
    now = System.monotonic_time(:millisecond)

    assert {:ok, _, [%{"Action" => "destroy"}]} =
             EventHistory.replay(
               history,
               @utc_ns + 2_500_000_000,
               @utc_ns + 3_500_000_000,
               @utc_ns + 4_000_000_000,
               now
             )
  end

  test "an uncertain terminal exit marks the interval after the last proven sample", fixture do
    {collector, name} = watched(fixture, restart_config())
    put_run_files(fixture.agent, name, %{@run_path => "incomplete record"})
    stop_and_sample(fixture, collector, name, stamp(3))

    assert {:ok, _, []} = replay(collector, -1, -1)
    assert {:error, :event_gap} = replay(collector, 1, 2)
    assert {:ok, _, []} = replay(collector, 4, 5)
  end

  test "the terminal hint does not duplicate an exit already emitted by the sampler", fixture do
    {collector, name} = watched(fixture, restart_config())
    assert {:ok, live, :live_only, []} = Events.follow(collector, nil, nil, 0, deadline())
    stamp = "2027-01-15T08:00:01.000000789Z"
    put_run_files(fixture.agent, name, %{@run_path => finished_run(1, stamp(0), stamp, 9)})
    sample(collector, name, fn current -> current.died? end)
    assert [%{"Action" => "die", "timeNano" => finished_at}] = next_event(collector, live)
    assert finished_at == @utc_ns + 1_000_000_789

    Agent.update(fixture.agent, &put_in(&1.instances[name]["status"], "Stopped"))
    workload = Agent.get(fixture.agent, & &1.readers[@workload])
    terminal_hint(collector, workload, name, "instance-shutdown", stamp(2))
    sample_terminal(collector, name)
    assert {:ok, []} = Events.next(collector, live, deadline())
  end

  test "a terminal sample replays completed retries before the final child exit", fixture do
    {collector, name} = watched(fixture, restart_config())
    assert_received {:sample_file, ^name, @exits, 524_288}
    assert {:ok, live, :live_only, []} = Events.follow(collector, nil, nil, 0, deadline())

    put_run_files(fixture.agent, name, %{
      @run_path => finished_run(3, stamp(4), stamp(5), 11),
      @exits => exit_line(1, 0, 1, 7) <> exit_line(2, 2, 3, 9) <> exit_line(3, 4, 5, 11)
    })

    stop_and_sample(fixture, collector, name, stamp(6))
    assert_receive {:sample_file, ^name, @exits, 524_288}

    assert {:ok, events} = Events.next(collector, live, deadline())
    assert Enum.map(events, & &1["Action"]) == ~w(die start die start die)

    assert Enum.map(events, & &1["timeNano"]) ==
             for(sec <- 1..5, do: @utc_ns + sec * 1_000_000_000)

    assert [{"7", "true"}, {"9", "true"}, {"11", nil}] =
             for(
               %{"Action" => "die", "Actor" => %{"Attributes" => attrs}} <- events,
               do: {attrs["exitCode"], attrs["restarting"]}
             )

    stop_and_sample(fixture, collector, name, stamp(7))
    assert {:ok, []} = Events.next(collector, live, deadline())
  end

  test "a missing terminal retry journal leaves a gap while the proven exit is retained",
       fixture do
    {collector, name} = watched(fixture, restart_config())
    assert {:ok, live, :live_only, []} = Events.follow(collector, nil, nil, 0, deadline())

    put_run_files(fixture.agent, name, %{
      @run_path => finished_run(3, stamp(4), stamp(5), 11),
      @exits => exit_line(1, 0, 1, 7)
    })

    stop_and_sample(fixture, collector, name, stamp(6))
    assert {:error, :event_gap} = Events.next(collector, live, deadline())
    assert {:error, :event_gap} = replay(collector, 2, 3)
    assert {:ok, _, [%{"Action" => "start"}, %{"Action" => "die"}]} = replay(collector, 4, 5)
  end

  test "a terminal exit stays replayable when its earlier retries were never sampled", fixture do
    data = terminal_instance("no-cursor", "Stopped")
    name = data["name"]
    Agent.update(fixture.agent, &put_in(&1.instances[name], data))
    {collector, _, _} = open(fixture.context)

    put_run_files(fixture.agent, name, %{
      @run_path => finished_run(3, stamp(4), stamp(5), 11, %{"restart_count" => 2})
    })

    stop_and_sample(fixture, collector, name, stamp(6))
    assert {:error, :event_gap} = replay(collector, 0, 3)
    assert {:ok, _, [%{"Action" => "die"}]} = replay(collector, 5, 5)
  end

  test "a finished baseline does not suppress the later terminal die", fixture do
    record = finished_run(1, stamp(0), stamp(1), 17)
    {collector, name} = watched(fixture, restart_config(), %{@run_path => record})
    assert {:ok, live, :live_only, []} = Events.follow(collector, nil, nil, 0, deadline())
    assert {:ok, []} = Events.next(collector, live, deadline())

    stop_and_sample(fixture, collector, name, stamp(2))

    assert [%{"Action" => "die", "Actor" => %{"Attributes" => %{"exitCode" => "17"}}}] =
             next_event(collector, live)

    stop_and_sample(fixture, collector, name, stamp(3))
    assert {:ok, []} = Events.next(collector, live, deadline())
  end

  test "one sample retains every completed restart between reads and emits no duplicate starts",
       fixture do
    {collector, name} = watched(fixture, restart_config())
    assert {:ok, live, :live_only, []} = Events.follow(collector, nil, nil, 0, deadline())
    assert {:ok, []} = Events.next(collector, live, deadline())

    put_run_files(fixture.agent, name, %{
      @run_path => active_run(4, 6),
      @exits => exit_line(1, 0, 1, 7) <> exit_line(2, 2, 3, 9) <> exit_line(3, 4, 5, 11)
    })

    sample(collector, name, fn sample -> sample.run == 4 end)

    assert {:ok, records} = Events.next(collector, live, deadline())
    assert Enum.map(records, & &1["Action"]) == ~w(die start die start die start)

    assert Enum.map(records, & &1["timeNano"]) ==
             for(sec <- 1..6, do: @utc_ns + sec * 1_000_000_000)

    assert [{"7", "true"}, {"9", "true"}, {"11", "true"}] =
             for(
               %{"Action" => "die", "Actor" => %{"Attributes" => attrs}} <- records,
               do: {attrs["exitCode"], attrs["restarting"]}
             )

    sample(collector, name, fn sample -> sample.run == 4 end)
    assert {:ok, []} = Events.next(collector, live, deadline())
  end

  test "a journal gap stays visible while later proven runs remain replayable", fixture do
    {collector, name} = watched(fixture, restart_config())
    assert {:ok, live, :live_only, []} = Events.follow(collector, nil, nil, 0, deadline())

    put_run_files(fixture.agent, name, %{
      @run_path => active_run(4, 6),
      @exits => exit_line(1, 0, 1, 7) <> exit_line(3, 4, 5, 11)
    })

    sample(collector, name, fn sample -> sample.run == 4 end)
    assert {:error, :event_gap} = Events.next(collector, live, deadline())

    history = :sys.get_state(collector).history
    now = System.monotonic_time(:millisecond)
    clock = @utc_ns + 10_000_000_000

    assert {:error, :event_gap} =
             EventHistory.replay(
               history,
               @utc_ns + 2_000_000_000,
               @utc_ns + 3_000_000_000,
               clock,
               now
             )

    assert {:ok, _, later} =
             EventHistory.replay(
               history,
               @utc_ns + 4_000_000_000,
               @utc_ns + 6_000_000_000,
               clock,
               now
             )

    assert Enum.map(later, & &1["Action"]) == ~w(start die start)
  end

  test "a backward appliance timestamp leaves a replay gap despite contiguous run numbers",
       fixture do
    {collector, name} = watched(fixture, restart_config())
    assert {:ok, live, :live_only, []} = Events.follow(collector, nil, nil, 0, deadline())

    put_run_files(fixture.agent, name, %{
      @run_path => active_run(3, 7),
      @exits => exit_line(1, 0, 5, 7) <> exit_line(2, 4, 6, 9)
    })

    sample(collector, name, fn sample -> sample.run == 3 end)
    assert {:error, :event_gap} = Events.next(collector, live, deadline())
  end

  test "only transitions in current run health are emitted, with the probe timestamp", fixture do
    configured = %{"Config" => %{"Healthcheck" => %{"Test" => ["CMD", "true"]}}}
    {collector, name} = watched(fixture, configured, %{@health => probe("starting", 1)})
    assert {:ok, live, :live_only, []} = Events.follow(collector, nil, nil, 0, deadline())

    put_run_files(fixture.agent, name, %{@health => probe("healthy", 1)})
    sample(collector, name, fn sample -> sample.health == "healthy" end)

    assert {:ok, [%{"Action" => "health_status: healthy", "timeNano" => first}]} =
             Events.next(collector, live, deadline())

    assert first == @utc_ns + 1_000_000_129

    put_run_files(fixture.agent, name, %{@health => probe("unhealthy", 2)})
    sample(collector, name, fn sample -> sample.health == "healthy" end)
    assert {:ok, []} = Events.next(collector, live, deadline())

    put_run_files(fixture.agent, name, %{@health => probe("unhealthy", 1)})
    sample(collector, name, fn sample -> sample.health == "unhealthy" end)

    assert {:ok, [%{"Action" => "health_status: unhealthy", "timeNano" => second}]} =
             Events.next(collector, live, deadline())

    assert second == @utc_ns + 2_000_000_129
  end

  test "a stale watched key never reads files from a replaced owner identity", fixture do
    {collector, name} = watched(fixture, restart_config())
    assert {:ok, live, :live_only, []} = Events.follow(collector, nil, nil, 0, deadline())

    Agent.update(fixture.agent, fn state ->
      put_in(
        state.instances[name]["config"]["user.opsmaru.containers.id"],
        String.duplicate("a", 12) <> String.duplicate("b", 52)
      )
    end)

    send(collector, :tick)
    assert wait_for(collector, &(&1.history.seq == 1))
    assert {:error, :event_gap} = Events.next(collector, live, deadline())
    refute_received {:sample_file, ^name, @run_path, _}
  end

  test "passive targets and enabled targets without watched running workloads do not poll",
       fixture do
    data = instance("without-checks", "Running")
    Agent.update(fixture.agent, &%{&1 | instances: %{data["name"] => data}})

    disabled = with_native(fixture.context, &%{&1 | events?: false})
    assert :disabled = Events.ensure(disabled, deadline())
    refute_received {:subscribed, _, _, _}

    {collector, _, _} = open(fixture.context)
    send(collector, :tick)
    assert %{sampler: nil, run_samples: %{}} = :sys.get_state(collector)
    refute_received {:sample_file, _, _, _}
  end

  test "two ticks give adjacent groups of slow workloads their own full sampling budget",
       fixture do
    names =
      for letter <- ~w(1 2 a b c d e f) do
        data = instance("slow-" <> letter, "Running", String.duplicate(letter, 64))
        name = data["name"]

        data =
          put_in(
            data["config"]["user.opsmaru.containers.config"],
            Jason.encode!(restart_config())
          )

        data = Map.put(data, "runtime", %{"pid" => 96, "started_at" => stamp(-1)})
        Agent.update(fixture.agent, &put_in(&1.instances[name], data))
        put_run_files(fixture.agent, name, %{@run_path => active_run(1, 0)})
        name
      end

    Agent.update(fixture.agent, &%{&1 | run_file_delay: 500})
    {collector, _, _} = open(fixture.context)
    keys = Enum.map(names, &{:container, &1})
    {first, second} = Enum.split(keys, 4)

    send(collector, :tick)
    assert %{sampler: worker, sample_after: after_first} = :sys.get_state(collector)
    assert is_pid(worker)
    assert after_first == List.last(first)
    assert wait_for(collector, &sampled_group?(&1, first), 170)

    assert wait_for(collector, &sampled_group?(&1, first ++ second), 280)
    assert :sys.get_state(collector).sample_after == List.last(second)
  end

  defp sampled_group?(%{sampler: nil, run_samples: samples}, keys) do
    Enum.sort(Map.keys(samples)) == keys and
      Enum.all?(samples, &match?({_, {_, %{run: 1}}}, &1))
  end

  defp sampled_group?(_, _), do: false

  test "exit records have strict byte, sequence and committed line boundaries" do
    committed = exit_line(1, 0, 1, 7)
    assert {:ok, [%{run: 1, code: 7}]} = ExitHistory.parse(committed <> ~s({"run":2))
    assert {:error, :exit_history} = ExitHistory.parse(committed <> committed)
    assert {:error, :exit_history} = ExitHistory.parse(exit_line(1, 1, 0, 7))
    assert {:error, :exit_history} = ExitHistory.parse(String.duplicate("a", 1_024))
  end

  defp watched(fixture, config, extra \\ %{}) do
    data = terminal_instance("watched", "Running")
    name = data["name"]
    data = put_in(data["config"]["user.opsmaru.containers.config"], Jason.encode!(config))
    data = Map.put(data, "runtime", %{"pid" => 96, "started_at" => stamp(-1)})
    Agent.update(fixture.agent, &%{&1 | instances: %{name => data}})
    put_run_files(fixture.agent, name, Map.put_new(extra, @run_path, active_run(1, 0)))
    {collector, _, _} = open(fixture.context)
    sample(collector, name, fn sample -> sample.run == 1 end)
    {collector, name}
  end

  defp terminal_instance(name, status, epoch \\ stamp(-1)) do
    name
    |> instance(status)
    |> Map.merge(%{"type" => "container", "last_used_at" => epoch})
    |> put_in(["config", "oci.entrypoint"], "/.opsmaru/init")
  end

  defp terminal_hint(collector, reader, name, action, timestamp) do
    event = event(action, "/1.0/instances/#{name}?project=#{@workload}")
    send(reader, {:event, %{event | "timestamp" => timestamp}})

    assert wait_for(collector, fn state ->
             match?(%{terminal: %{}}, state.objects[{:container, name}])
           end)
  end

  defp stop_and_sample(fixture, collector, name, timestamp) do
    Agent.update(fixture.agent, &put_in(&1.instances[name]["status"], "Stopped"))
    workload = Agent.get(fixture.agent, & &1.readers[@workload])
    terminal_hint(collector, workload, name, "instance-stopped", timestamp)
    sample_terminal(collector, name)
  end

  defp replay(collector, first, last) do
    history = :sys.get_state(collector).history
    now = System.monotonic_time(:millisecond)

    EventHistory.replay(
      history,
      @utc_ns + first * 1_000_000_000,
      @utc_ns + last * 1_000_000_000,
      @utc_ns + 10_000_000_000,
      now
    )
  end

  defp sample_terminal(collector, name) do
    send(collector, :tick)
    assert_receive {:sample_file, ^name, @run_path, 65_536}, 1_000

    assert wait_for(collector, fn state ->
             state.sampler == nil and
               not Map.has_key?(state.objects[{:container, name}], :terminal)
           end)
  end

  defp finished_run(run, started, finished, code, extra \\ %{}) do
    %{
      "version" => 2,
      "run" => run,
      "started_at" => started,
      "finished_at" => finished,
      "pid" => run + 10,
      "exit_code" => code
    }
    |> Map.merge(extra)
    |> Jason.encode!()
  end

  defp sample(collector, name, predicate) do
    send(collector, :tick)
    assert_receive {:sample_file, ^name, @run_path, 65_536}, 1_000

    assert wait_for(collector, fn state ->
             case {state.sampler, state.run_samples[{:container, name}]} do
               {nil, {_, current}} when is_map(current) -> predicate.(current)
               _ -> false
             end
           end)
  end

  defp put_run_files(agent, name, files) do
    Agent.update(agent, fn state ->
      records = Map.new(files, fn {path, bytes} -> {{name, path}, bytes} end)
      %{state | run_files: Map.merge(state.run_files, records)}
    end)
  end

  defp restart_config, do: %{"HostConfig" => %{"RestartPolicy" => %{"Name" => "always"}}}

  defp active_run(run, second),
    do:
      Jason.encode!(%{
        "version" => 2,
        "run" => run,
        "pid" => run + 10,
        "started_at" => stamp(second)
      })

  defp exit_line(run, started, finished, code) do
    Jason.encode!(%{
      "version" => 2,
      "run" => run,
      "started_at" => stamp(started),
      "finished_at" => stamp(finished),
      "exit_code" => code,
      "signal" => nil,
      "oom_killed" => false
    }) <> "\n"
  end

  defp probe("starting", run) do
    Jason.encode!(%{
      "version" => 2,
      "run" => run,
      "status" => "starting",
      "failing_streak" => 0,
      "log" => []
    })
  end

  defp probe(status, run) do
    healthy? = status == "healthy"
    seconds = if healthy?, do: 1, else: 2
    code = if healthy?, do: 0, else: 1
    end_stamp = String.replace_suffix(stamp(seconds), "Z", ".000000129Z")

    Jason.encode!(%{
      "version" => 2,
      "run" => run,
      "status" => status,
      "failing_streak" => code,
      "log" => [
        %{"start" => stamp(seconds), "end" => end_stamp, "exit_code" => code, "output" => ""}
      ]
    })
  end

  defp stamp(second),
    do: DateTime.to_iso8601(DateTime.from_unix!(div(@utc_ns, 1_000_000_000) + second))

  defp docker_request(fixture, path) do
    observer = self()

    task = Task.async(fn -> call_docker("GET", path, fixture.context, observer) end)

    socket = EngineFixture.accept(fixture.engine)
    {head, "", _} = EngineFixture.read_request(socket)
    {task, socket, head}
  end

  defp call_docker(method, path, context, observer) do
    method
    |> Test.conn(path)
    |> Conn.put_private(:opsmaru_containers_peer, {context, observer})
    |> DockerPlug.call(DockerPlug.init(host: EngineFixture.AllowHost, stream_timeout: 2_500))
  end

  defp send_events_head(socket, content_type, date \\ @date) do
    :ok =
      :gen_tcp.send(
        socket,
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nContent-Type: #{content_type}\r\nDate: #{date}\r\n\r\n"
      )
  end

  defp send_event_chunk(socket, bytes),
    do:
      :ok =
        :gen_tcp.send(socket, [Integer.to_string(byte_size(bytes), 16), "\r\n", bytes, "\r\n"])

  defp finish_events(socket) do
    :ok = :gen_tcp.send(socket, "0\r\n\r\n")
    :ok = :gen_tcp.close(socket)
  end

  defp frames(bytes), do: Regex.scan(~r/[^\n]+\n/, bytes) |> List.flatten()

  defp wait_for(collector, predicate, attempts \\ 100)
  defp wait_for(_, _, 0), do: false

  defp wait_for(collector, predicate, attempts) do
    if predicate.(:sys.get_state(collector)) do
      true
    else
      Process.sleep(5)
      wait_for(collector, predicate, attempts - 1)
    end
  end

  defp native_matches?(filters, event) do
    query = URI.encode_query(%{"filters" => Jason.encode!(filters)})
    assert {:ok, parsed} = EventsStream.query(query)
    EventsStream.matches?(event, parsed)
  end

  defp open(context) do
    assert {:ok, collector} = Events.ensure(context, deadline())
    on_exit(fn -> stop(collector) end)
    assert_receive {:subscribed, @workload, workload, _}
    assert_receive {:subscribed, @registry, registry, _}
    {collector, workload, registry}
  end

  defp stop(collector) do
    if Process.alive?(collector), do: GenServer.stop(collector)
  end

  defp idle(collector) do
    :sys.replace_state(collector, fn state ->
      %{state | idle_since: System.monotonic_time(:millisecond) - 60_001}
    end)

    send(collector, :tick)
  end

  defp with_native(context, fun) do
    target = %{context.target | native: fun.(context.target.native)}
    %{context | target: target, capabilities: %{context.capabilities | target: target}}
  end

  defp instance(name, status, id \\ String.duplicate("a", 64)) do
    config =
      Container.keys(%{
        id: id,
        name: name,
        created: ~U[2027-01-15 08:00:00Z],
        image_id: "sha256:image-id",
        image_ref: "alpine:3.23",
        labels: %{"compose" => "shop"},
        config: %{},
        init: "fixture",
        autoremove: false
      })

    %{"name" => Container.instance_name(id), "status" => status, "config" => config}
  end

  defp network(owner, name, letter) do
    id = String.duplicate(letter, 64)

    %{
      "name" => "ocn-" <> binary_part(id, 0, 10),
      "type" => "bridge",
      "managed" => true,
      "config" => %{
        "user.opsmaru.containers.role" => "network",
        "user.opsmaru.containers.owner" => owner,
        "user.opsmaru.containers.phase" => "ready",
        "user.opsmaru.containers.id" => id,
        "user.opsmaru.containers.name" => name,
        "user.opsmaru.containers.created" => @stamp,
        "user.opsmaru.containers.ipam" => ~s({"Driver":"default","Config":[]})
      }
    }
  end

  defp event(action, path) do
    %{
      "type" => "lifecycle",
      "timestamp" => @stamp,
      "metadata" => %{"action" => action, "source" => path}
    }
  end

  defp volume_path(key),
    do: "/1.0/storage-pools/#{@pool}/volumes/custom/#{key}?project=#{@workload}"

  defp next_event(collector, cursor, attempts \\ 20)
  defp next_event(_, _, 0), do: flunk("collector did not emit an event")

  defp next_event(collector, cursor, attempts) do
    case Events.next(collector, cursor, deadline()) do
      {:ok, []} ->
        Process.sleep(5)
        next_event(collector, cursor, attempts - 1)

      {:ok, events} ->
        events
    end
  end

  defp deadline, do: System.monotonic_time(:millisecond) + 2_000
end
