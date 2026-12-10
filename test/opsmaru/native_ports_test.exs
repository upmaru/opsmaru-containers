defmodule Opsmaru.Containers.Native.PortsTest do
  use ExUnit.Case, async: false

  alias Elixir.Plug.{Conn, Test}
  alias Opsmaru.Containers.Docker.Plug
  alias Opsmaru.Containers.Host, as: HostPolicy
  alias Opsmaru.Containers.Native

  alias Opsmaru.Containers.Native.{
    Container,
    Images,
    Lifecycle,
    NetworkRegistry,
    Ports,
    Resolver,
    Target,
    Translate
  }

  alias Opsmaru.Containers.TestSupport.{EngineFixture, ScriptedIncus, TelemetryCapture}
  alias Opsmaru.Incus
  alias Opsmaru.Incus.{Error, Response}

  @moduletag :tmp_dir
  @image "sha256:" <> String.duplicate("9", 64)

  defmodule Registry do
    def get_project(client, "native", _deadline) do
      config = Agent.get(client.context.private_state, & &1)
      {:ok, %{"config" => config}, "fixture"}
    end
  end

  defmodule Host do
    @behaviour Opsmaru.Containers.Host

    @impl true
    def context(%{host_peer: {context, observer}}) do
      {:ok, %{context | identity: observer}}
    end

    @impl true
    def authorize(_, _), do: :allow

    @impl true
    def ports_changed(%{identity: {observer, callback}}, id, ports) do
      send(observer, {:ports_changed, id, ports})
      callback.(ports)
    end

    def ports_changed(context, id, ports) do
      send(context.identity, {:ports_changed, id, ports})
      {:error, :fixture_observer_failure}
    end
  end

  setup %{tmp_dir: tmp_dir} do
    engine = EngineFixture.start()
    shim_path = Path.join(tmp_dir, "shim")
    bytes = "fixture shim"
    File.write!(shim_path, bytes)
    digest = :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)

    config = %{
      "features.networks" => "false",
      "restricted" => "true",
      "restricted.devices.nic" => "managed",
      "restricted.devices.proxy" => "allow",
      "restricted.networks.access" => "incusbr0"
    }

    agent = start_supervised!({Agent, fn -> config end})

    native =
      ScriptedIncus.target(
        images: [
          %{"fingerprint" => "fixture-image", "properties" => Images.handoff_properties(@image)}
        ],
        on_state: &run_record/3
      )

    client = native.client
    client = put_in(client.context.private_state, agent)
    {:ok, registry} = NetworkRegistry.new(Incus.project(client, "default"), client)

    native = %{
      native
      | client: client,
        init: %{"aarch64" => %{path: shim_path, sha256: digest}},
        network_registry: %{registry | backend: Registry},
        ports: 52_001..52_006
    }

    base = EngineFixture.context(engine)
    context = put_native(base, native)
    %{context: context, native: native, engine: engine, agent: agent}
  end

  test "fixed and published-all ports use guest proxy devices and show requested and live states",
       %{context: context, engine: engine} do
    body =
      ~s({"Image":"fixture","Cmd":["/fixture"],"ExposedPorts":{"81/tcp":{}},"HostConfig":{"PortBindings":{"80/tcp":[{"HostIp":"127.0.0.1","HostPort":"8280"}],"80/udp":[{"HostPort":"8280"}]},"PublishAllPorts":true}})

    event = [:opsmaru_containers, :native, :ports_changed]
    handler = {__MODULE__, make_ref()}
    :ok = :telemetry.attach(handler, event, &TelemetryCapture.handle/4, self())
    on_exit(fn -> :telemetry.detach(handler) end)

    id =
      fixture_create(context, engine, body, %{"80/tcp" => %{}, "80/udp" => %{}, "82/udp" => %{}})

    assert_received {:incus, {:create_instance, request}}
    devices = request["devices"]
    assert map_size(devices) == 2

    assert devices["port-tcp-80-0"] == %{
             "type" => "proxy",
             "bind" => "host",
             "nat" => "false",
             "listen" => "tcp:127.0.0.1:8280",
             "connect" => "tcp:127.0.0.1:80"
           }

    assert devices["port-udp-80-1"]["listen"] == "udp:0.0.0.0:8280"
    assert {200, prestart} = request(context, "GET", "/containers/#{id}/json")
    assert prestart["NetworkSettings"]["Ports"] == %{}

    assert prestart["HostConfig"]["PortBindings"]["80/tcp"] == [
             %{"HostIp" => "127.0.0.1", "HostPort" => "8280"}
           ]

    assert {204, ""} = request(context, "POST", "/containers/#{id}/start")
    assert_received {:incus, {:patch_instance_devices, _, patch, _}}

    assert Enum.map(patch["devices"], fn {_, device} -> device["listen"] end) |> Enum.sort() ==
             ["tcp:0.0.0.0:52001", "udp:0.0.0.0:52001"]

    assert_received {:ports_changed, ^id, ports}
    assert_received {:docker_event, ^event, %{duration: _}, %{reason: :refused}}
    assert Enum.any?(ports, &(&1["PublicPort"] == 52_001 and &1["Type"] == "tcp"))

    assert {200, running} = request(context, "GET", "/containers/#{id}/json")

    assert running["NetworkSettings"]["Ports"]["81/tcp"] == [
             %{"HostIp" => "0.0.0.0", "HostPort" => "52001"}
           ]

    assert running["NetworkSettings"]["Ports"]["82/udp"] == [
             %{"HostIp" => "0.0.0.0", "HostPort" => "52001"}
           ]

    assert running["HostConfig"] == prestart["HostConfig"]

    listing = Task.async(fn -> request(context, "GET", "/containers/json") end)
    respond(engine, "GET /containers/json HTTP/1.1", "[]")
    assert {200, [%{"Id" => ^id, "Ports" => ^ports}]} = Task.await(listing)

    assert {204, ""} = request(context, "DELETE", "/containers/#{id}?force=true")
    assert_received {:ports_changed, ^id, []}
  end

  test "signal delivery keeps live binds, while stopping clears reporting and removal frees a reservation",
       %{context: context, engine: engine, native: native} do
    stop = fn instance, command ->
      case command do
        ["/.opsmaru/init", "stop" | _] ->
          ScriptedIncus.update(native, &ScriptedIncus.put_status(&1, instance, "Stopped"))

        ["/.opsmaru/init", "kill", "SIGTERM"] ->
          :ok
      end

      {:ok, %{status: 0, stdout: "", stderr: ""}}
    end

    ScriptedIncus.update(native, &%{&1 | exec: stop})

    first = fixture_create(context, engine, body("tcp", "", ""))
    assert {204, ""} = request(context, "POST", "/containers/#{first}/start")
    assert_received {:ports_changed, ^first, [%{"PublicPort" => 52_001}]}

    assert {204, ""} = request(context, "POST", "/containers/#{first}/kill?signal=SIGTERM")
    assert_received {:ports_changed, ^first, [%{"PublicPort" => 52_001}]}

    assert {204, ""} = request(context, "POST", "/containers/#{first}/stop")
    assert_received {:ports_changed, ^first, []}

    assert {200, %{"NetworkSettings" => %{"Ports" => %{}}}} =
             request(context, "GET", "/containers/#{first}/json")

    second = fixture_create(context, engine, body("tcp", "", ""))
    assert {204, ""} = request(context, "POST", "/containers/#{second}/start")
    assert_received {:ports_changed, ^second, [%{"PublicPort" => 52_002}]}

    assert {204, ""} = request(context, "DELETE", "/containers/#{first}")
    assert_received {:ports_changed, ^first, []}

    third = fixture_create(context, engine, body("tcp", "", ""))
    assert {204, ""} = request(context, "POST", "/containers/#{third}/start")
    assert_received {:ports_changed, ^third, [%{"PublicPort" => 52_001}]}
  end

  test "a slow stopped notification cannot consume the restart start budget",
       %{context: context, engine: engine, native: native} do
    id = fixture_create(context, engine, body("tcp", "", ""))
    assert {204, ""} = request(context, "POST", "/containers/#{id}/start")
    assert_received {:ports_changed, ^id, [_]}

    {:native, container} = Resolver.resolve(context, id, "1.57", deadline())
    tight = System.monotonic_time(:millisecond) + 600

    stop = fn instance, ["/.opsmaru/init", "stop" | _] ->
      Process.sleep(max(tight - System.monotonic_time(:millisecond) - 175, 0))
      ScriptedIncus.update(native, &ScriptedIncus.put_status(&1, instance, "Stopped"))
      {:ok, %{status: 0, stdout: "", stderr: ""}}
    end

    ScriptedIncus.update(native, &%{&1 | exec: stop})

    callback = fn
      [] -> Process.sleep(400)
      [_] -> :ok
    end

    context = %{context | identity: {self(), callback}}
    assert {:ok, 204} = Lifecycle.restart(context, container, %{}, tight, Host)
    refute_received {:ports_changed, ^id, []}
    assert_received {:ports_changed, ^id, [%{"PublicPort" => 52_001}]}
  end

  test "a failed restart reports the final verified stopped state",
       %{context: context, engine: engine, native: native} do
    id = fixture_create(context, engine, body("tcp", "127.0.0.1", "8280"))
    assert {204, ""} = request(context, "POST", "/containers/#{id}/start")
    assert_received {:ports_changed, ^id, [_]}

    stop = fn instance, ["/.opsmaru/init", "stop" | _] ->
      ScriptedIncus.update(native, &ScriptedIncus.put_status(&1, instance, "Stopped"))
      {:ok, %{status: 0, stdout: "", stderr: ""}}
    end

    ScriptedIncus.update(native, &%{&1 | exec: stop, start_error: {:error, :rejected}})

    assert {500, %{"message" => message}} = request(context, "POST", "/containers/#{id}/restart")
    assert message =~ "Incus could not start"
    assert_received {:ports_changed, ^id, []}
    refute_received {:ports_changed, ^id, _}
  end

  test "raised and thrown port callbacks are unconfirmed while ordinary return values are valid",
       %{context: context, engine: engine} do
    id = fixture_create(context, engine, body("tcp", "", "8280"))
    {:native, container} = Resolver.resolve(context, id, "1.57", deadline())
    event = [:opsmaru_containers, :native, :ports_changed]
    handler = {__MODULE__, make_ref()}
    :ok = :telemetry.attach(handler, event, &TelemetryCapture.handle/4, self())
    on_exit(fn -> :telemetry.detach(handler) end)

    for callback <- [fn _ -> raise "fixture callback failure" end, fn _ -> throw(:deny) end] do
      context = %{context | identity: {self(), callback}}
      Ports.notify(Host, context, container, [], deadline())
      assert_received {:ports_changed, ^id, []}
      assert_received {:docker_event, ^event, %{duration: _}, %{reason: :unconfirmed}}

      assert {:ok, :deny} =
               HostPolicy.decide(Host, :ports_changed, [context, id, []], deadline())

      assert_received {:ports_changed, ^id, []}
      refute_received {:docker_event, ^event, _, _}
    end

    for value <- [:deny, :callback_failed] do
      context = %{context | identity: {self(), fn _ -> value end}}
      Ports.notify(Host, context, container, [], deadline())
      assert_received {:ports_changed, ^id, []}
      refute_received {:docker_event, ^event, _, _}
    end
  end

  test "two concurrent starts choose different TCP listeners within the range",
       %{context: context, engine: engine, native: native} do
    ScriptedIncus.update(native, fn state ->
      row = %{
        "name" => "unrelated",
        "config" => %{},
        "devices" => %{
          "proxy" => %{"type" => "proxy", "listen" => "tcp:0.0.0.0:52001", "bind" => "host"}
        }
      }

      %{state | instances: [row | state.instances]}
    end)

    first = fixture_create(context, engine, body("tcp", "", "0"))
    second = fixture_create(context, engine, body("tcp", "0.0.0.0", "52001-52006"))

    tasks =
      for id <- [first, second],
          do: Task.async(fn -> request(context, "POST", "/containers/#{id}/start") end)

    assert Enum.map(tasks, &Task.await/1) == [{204, ""}, {204, ""}]
    assert_received {:ports_changed, _, [%{"PublicPort" => p1}]}
    assert_received {:ports_changed, _, [%{"PublicPort" => p2}]}
    assert Enum.sort([p1, p2]) == [52_002, 52_003]
  end

  test "412 retries after a fresh read; a lost write only proceeds after observation",
       %{context: context, engine: engine, native: native} do
    id = fixture_create(context, engine, body("tcp", "", ""))
    instance = Container.instance_name(id)
    ScriptedIncus.update(native, &%{&1 | port_updates: [:precondition, :lost_after_write]})

    assert {204, ""} = request(context, "POST", "/containers/#{id}/start")
    assert_received {:incus, {:patch_instance_devices, ^instance, _, _}}
    assert_received {:incus, {:patch_instance_devices, ^instance, _, _}}
    refute_received {:incus, {:patch_instance_devices, ^instance, _, _}}

    id = fixture_create(context, engine, body("tcp", "", ""))
    instance = Container.instance_name(id)
    ScriptedIncus.update(native, &%{&1 | port_updates: [:lost]})

    assert {503, %{"message" => "native engine: Incus port reservation is unconfirmed"}} =
             request(context, "POST", "/containers/#{id}/start")

    assert_received {:incus, {:patch_instance_devices, ^instance, _, _}}
    refute_received {:incus, {:patch_instance_devices, ^instance, _, _}}
    refute_received {:incus, {:update_state, ^instance, "start", _}}
    refute_received {:ports_changed, ^id, _}
  end

  test "a definite matching Incus bind failure preserves the created container",
       %{context: context, engine: engine, native: native} do
    id = fixture_create(context, engine, body("tcp", "127.0.0.1", "55432"))

    message =
      "Error occurred when starting proxy device: Error: Failed to listen on 127.0.0.1:55432: listen tcp 127.0.0.1:55432: bind: address already in use"

    response = %Response{metadata: %{"status_code" => 400, "err" => message}}
    failure = {:error, %Error{kind: :operation_failed, response: response}}
    ScriptedIncus.update(native, &%{&1 | start_error: failure})

    assert {500, %{"message" => "Bind for 127.0.0.1:55432 failed: port is already allocated"}} =
             request(context, "POST", "/containers/#{id}/start")

    assert {200, %{"State" => %{"Status" => "created"}, "NetworkSettings" => %{"Ports" => %{}}}} =
             request(context, "GET", "/containers/#{id}/json")

    refute_received {:ports_changed, ^id, _}
  end

  test "proxy allowance is required and passive eligibility is unchanged",
       %{context: context, agent: agent} do
    requested = body("tcp", "127.0.0.1", "55432")

    assert {:error, ["HostConfig.PortBindings"]} =
             requested |> Jason.decode!() |> Translate.eligibility()

    Agent.update(agent, &Map.put(&1, "restricted.devices.proxy", "block"))

    assert {:error, 503, "native engine: Incus workload host proxies are not enabled"} =
             Lifecycle.create(context, Host, %{}, requested, "1.57", deadline())

    assert {:error, 400, _} =
             Lifecycle.create(context, Host, %{}, body("sctp", "", "80"), "1.57", deadline())

    assert {:error, 400, _} =
             Lifecycle.create(context, Host, %{}, body("udp", "::1", "80"), "1.57", deadline())

    assert {:error, 400, _} =
             Lifecycle.create(context, Host, %{}, body("udp", "", "81-80"), "1.57", deadline())

    refute_received {:incus, {:create_instance, _}}
  end

  test "standalone placement requires a same-owner proxy registry and keeps other requests unchanged",
       %{native: native} do
    shim = native.init["aarch64"]
    paths = %{"aarch64" => shim.path}
    digests = %{"aarch64" => shim.sha256}
    registry = Incus.project(native.client, "default")

    assert {:ok, target} = Target.build(native.client, paths, digests, proxy_registry: registry)
    assert target.network_registry == nil
    assert Target.published_ports?(target)

    wrong_actor = put_in(registry.context.identity, :different)

    assert {:error, :invalid_native_proxy_registry} =
             Target.build(native.client, paths, digests, proxy_registry: wrong_actor)

    wrong_member = Incus.member(registry, "unrelated")

    assert {:error, :invalid_native_proxy_registry} =
             Target.build(native.client, paths, digests, proxy_registry: wrong_member)

    requested = body("tcp", "127.0.0.1", "55432") |> Jason.decode!()
    assert :ok = Native.eligibility(requested, target)
    assert {:error, ["HostConfig.PortBindings"]} = Native.eligibility(requested)
    assert {:error, ["HostConfig.PortBindings"]} = Native.eligibility(requested, nil)

    for {protocol, address, port} <- [
          {"udp", "127.0.0.1", "55432"},
          {"tcp", "::1", "55432"},
          {"tcp", "192.0.2.1", "55432"},
          {"tcp", "", "invalid"}
        ] do
      invalid = body(protocol, address, port) |> Jason.decode!()
      assert {:error, ["HostConfig.PortBindings"]} = Native.eligibility(invalid, target)
    end

    publish_all = put_in(requested["HostConfig"]["PublishAllPorts"], true)
    assert {:error, ["HostConfig.PublishAllPorts"]} = Native.eligibility(publish_all, target)

    privileged = put_in(requested["HostConfig"]["Privileged"], true)
    assert {:error, ["HostConfig.Privileged"]} = Native.eligibility(privileged, target)
  end

  test "standalone native lifecycle exposes only current owned and verified proxy bindings",
       %{context: initial, engine: engine, native: native, agent: agent} do
    proxy = %{native | proxy_registry: native.network_registry, network_registry: nil}
    context = put_native(initial, proxy)

    assert {:error, 400, "native engine cannot honour: standalone IPv4 TCP port publications"} =
             Lifecycle.create(context, Host, %{}, body("udp", "", "55432"), "1.57", deadline())

    requested =
      body("tcp", "127.0.0.1", "55432")
      |> Jason.decode!()
      |> put_in(["HostConfig", "PortBindings", "81/tcp"], [%{"HostPort" => ""}])
      |> Jason.encode!()

    id = fixture_create(context, engine, requested)
    instance = Container.instance_name(id)

    assert_received {:incus, {:create_instance, %{"devices" => devices}}}
    assert devices["port-tcp-80-0"]["listen"] == "tcp:127.0.0.1:55432"
    refute Map.has_key?(devices, "eth1")

    change_row = fn fun ->
      ScriptedIncus.update(proxy, &ScriptedIncus.put_instance(&1, instance, fun))
    end

    change_row.(fn row ->
      row
      |> put_in(["config", "volatile.uuid"], "incus-uuid")
      |> put_in(["config", "volatile.uuid.generation"], "incus-generation")
    end)

    target = pinned_context(context).target
    assert {:ok, []} = Native.published_ports(target)
    assert {204, ""} = request(context, "POST", "/containers/#{id}/start")
    assert_received {:ports_changed, ^id, ports}

    # The scripted device patch updates local devices. Observe Incus's
    # recomputed expanded view explicitly for the publication reads.
    change_row.(&Map.put(&1, "expanded_devices", &1["devices"]))

    ScriptedIncus.update(proxy, fn state ->
      foreign = %{
        "name" => "unowned-oci",
        "status" => "Running",
        "config" => %{"user.opsmaru.containers.ports" => "foreign"}
      }

      %{state | instances: [foreign | state.instances]}
    end)

    assert ports == [
             %{"IP" => "127.0.0.1", "PrivatePort" => 80, "PublicPort" => 55_432, "Type" => "tcp"},
             %{"IP" => "0.0.0.0", "PrivatePort" => 81, "PublicPort" => 52_001, "Type" => "tcp"}
           ]

    assert {:ok,
            [
              %{
                container_id: ^id,
                instance: ^instance,
                instance_uuid: "incus-uuid",
                instance_generation: "incus-generation",
                ports: ^ports
              }
            ]} = Native.published_ports(target)

    ScriptedIncus.update(proxy, &ScriptedIncus.put_status(&1, instance, "Frozen"))
    assert {:ok, [%{container_id: ^id, ports: ^ports}]} = Native.published_ports(target)
    ScriptedIncus.update(proxy, &ScriptedIncus.put_status(&1, instance, "Running"))

    change_row.(fn row ->
      put_in(row["expanded_devices"]["port-tcp-80-0"]["listen"], "tcp:127.0.0.1:5432")
    end)

    assert {:error, :unverified_publications} = Native.published_ports(target)

    change_row.(fn row ->
      row
      |> Map.put("expanded_devices", row["devices"])
      |> update_in(["config"], &Map.delete(&1, "volatile.uuid.generation"))
    end)

    assert {:error, :unverified_publications} = Native.published_ports(target)

    change_row.(&put_in(&1["config"]["volatile.uuid.generation"], "incus-generation"))
    Agent.update(agent, &Map.put(&1, "restricted.devices.proxy", "block"))
    assert {:error, :native_ports_unavailable} = Native.published_ports(target)

    assert {:error, 503, "native engine: Incus workload host proxies are not enabled"} =
             Lifecycle.create(context, Host, %{}, requested, "1.57", deadline())

    Agent.update(agent, &Map.put(&1, "restricted.devices.proxy", "allow"))

    ScriptedIncus.update(proxy, &ScriptedIncus.put_status(&1, instance, "Stopped"))
    assert {:ok, []} = Native.published_ports(target)
    assert {204, ""} = request(context, "DELETE", "/containers/#{id}")
    assert {:ok, []} = Native.published_ports(target)
  end

  defp fixture_create(context, engine, body, exposed \\ %{}) do
    image = %{"Id" => @image, "Architecture" => "arm64", "Config" => %{"ExposedPorts" => exposed}}
    task = Task.async(fn -> Lifecycle.create(context, Host, %{}, body, "1.57", deadline()) end)
    respond(engine, "GET /v1.57/images/fixture/json HTTP/1.1", Jason.encode!(image))
    assert {:ok, 201, %{"Id" => id}} = Task.await(task)
    id
  end

  defp pinned_context(context) do
    native = context.target.native
    native = put_in(native.init["aarch64"].sha256, Target.digests()["aarch64"])
    put_native(context, native)
  end

  defp request(context, method, path) do
    context = pinned_context(context)

    conn =
      method
      |> Test.conn(path, "")
      |> Conn.put_private(:opsmaru_containers_peer, {context, observer(context)})
      |> Plug.call(Plug.init(host: Host, stream_timeout: 4_000))

    {conn.status, if(conn.resp_body == "", do: "", else: Jason.decode!(conn.resp_body))}
  end

  defp observer(%{dialer: {_, %{observer: pid}}}), do: pid

  defp put_native(context, native) do
    target = %{context.target | native: native}
    %{context | target: target, capabilities: %{context.capabilities | target: target}}
  end

  defp respond(engine, expected, body) do
    socket = EngineFixture.accept(engine)
    {head, "", _} = EngineFixture.read_request(socket)
    assert head =~ expected

    :ok =
      :gen_tcp.send(
        socket,
        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: #{byte_size(body)}\r\n\r\n" <>
          body
      )

    :ok = :gen_tcp.close(socket)
  end

  defp run_record(instance, "start", state) do
    key = {instance, "/.opsmaru/state/run.json"}
    previous = Map.get(state.files, key, "{}") |> Jason.decode!() |> Map.get("run", 0)

    record = %{
      "version" => 1,
      "run" => previous + 1,
      "pid" => 12,
      "started_at" => DateTime.utc_now() |> DateTime.to_iso8601()
    }

    put_in(state.files[key], Jason.encode!(record))
  end

  defp run_record(_, _, state), do: state

  defp body(protocol, address, port) do
    Jason.encode!(%{
      "Image" => "fixture",
      "Cmd" => ["/fixture"],
      "HostConfig" => %{
        "PortBindings" => %{"80/#{protocol}" => [%{"HostIp" => address, "HostPort" => port}]}
      }
    })
  end

  defp deadline, do: System.monotonic_time(:millisecond) + 4_000
end
