defmodule Opsmaru.Containers.Native.EndpointsTest do
  use ExUnit.Case, async: false

  alias Elixir.Plug.{Conn, Test}
  alias Opsmaru.Containers.Docker.Plug
  alias Opsmaru.Containers.Native

  alias Opsmaru.Containers.Native.{
    Container,
    DNS,
    DNSRecords,
    EndpointRecords,
    Endpoints,
    Images,
    Lifecycle,
    NetworkRegistry,
    Target,
    Translate
  }

  alias Opsmaru.Containers.TestSupport.{EngineFixture, ScriptedIncus}
  alias Opsmaru.Incus
  alias Opsmaru.Incus.{Error, Response}

  @moduletag :tmp_dir
  @prefix "user.opsmaru.containers."
  @image_id "sha256:" <> String.duplicate("b", 64)
  @primary_id String.duplicate("a", 64)
  @side_id String.duplicate("b", 64)
  @third_id String.duplicate("c", 64)

  defmodule Registry do
    def get_project(client, "native", _deadline),
      do: {:ok, %{"config" => read(client, & &1.project)}, "project-etag"}

    def list_networks(client, _deadline), do: {:ok, read(client, &Map.values(&1.bridges))}

    def get_network(client, name, _deadline),
      do: {:ok, read(client, &Map.fetch!(&1.bridges, name)), "bridge-etag"}

    def get_network_acl(client, name, _deadline),
      do: {:ok, read(client, &Map.fetch!(&1.acls, name)), "acl-etag"}

    def get_profile(%{connection: %{project: "native"}} = client, "default", _deadline),
      do: {:ok, %{"devices" => read(client, & &1.profile)}, "profile-etag"}

    def list_leases(%{connection: %{project: "native"}} = client, name, _deadline),
      do: {:ok, read(client, &Map.get(&1.leases, name, []))}

    defp read(client, fun), do: Agent.get(client.context.private_state, fun)
  end

  defmodule ComposeHost do
    @behaviour Opsmaru.Containers.Host

    @impl true
    defdelegate context(request), to: EngineFixture.AllowHost

    @impl true
    defdelegate authorize(context, request), to: EngineFixture.AllowHost

    @impl true
    def place_compose(_, "postgres", _), do: {:ok, :native}

    @impl true
    def select_engine(context, %{compose_project: project}),
      do: Map.fetch!(context.compose_placements, project)

    @impl true
    def ports_changed(%{dialer: {_, %{observer: observer}}}, id, ports) do
      send(observer, {:ports_changed, id, ports})
      :ok
    end
  end

  setup %{tmp_dir: tmp_dir} do
    engine = EngineFixture.start()
    shim_path = Path.join(tmp_dir, "init-arm64")
    bytes = "fixture shim"
    File.write!(shim_path, bytes)
    digest = :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)

    native =
      ScriptedIncus.target(
        instances: [stopped_static()],
        images: [
          %{
            "fingerprint" => "fixture-image",
            "properties" => Images.handoff_properties(@image_id)
          }
        ]
      )

    primary_ipam = %{
      "Subnet" => "10.81.0.0/24",
      "Gateway" => "10.81.0.5",
      "IPRange" => "10.81.0.0/28",
      "AuxiliaryAddresses" => %{"reserved" => "10.81.0.2"}
    }

    {bridges, acls} =
      [
        policy("primary", @primary_id, primary_ipam, false),
        policy("side", @side_id, %{"Subnet" => "10.82.0.0/24", "Gateway" => "10.82.0.1"}, true),
        policy("third", @third_id, %{"Subnet" => "10.83.0.0/24", "Gateway" => "10.83.0.1"}, false)
      ]
      |> Enum.unzip()

    agent =
      start_supervised!(
        {Agent,
         fn ->
           %{
             bridges: Map.new(bridges),
             acls: Map.new(acls),
             profile: %{
               "root" => %{"type" => "disk", "path" => "/", "pool" => "default"},
               "eth0" => %{"type" => "nic", "network" => "incusbr0", "name" => "eth0"}
             },
             leases: %{
               bridge(@primary_id) => [
                 %{"address" => "10.81.0.1", "type" => "dynamic"},
                 %{"address" => "fd42::2", "type" => "dynamic"}
               ]
             },
             project: %{
               "features.networks" => "false",
               "restricted" => "true",
               "restricted.devices.nic" => "managed",
               "restricted.networks.access" =>
                 Enum.join(["incusbr0" | Enum.map(bridges, &elem(&1, 0))], ",")
             }
           }
         end}
      )

    native_client = native.client
    native_client = put_in(native_client.context.private_state, agent)
    {:ok, registry} = NetworkRegistry.new(Incus.project(native_client, "default"), native_client)

    native = %{
      native
      | client: native_client,
        init: %{"aarch64" => %{path: shim_path, sha256: digest}},
        network_registry: %{registry | backend: Registry}
    }

    base = EngineFixture.context(engine)
    context = put_in(base.target.native, native)
    %{context: context, native: native, engine: engine, agent: agent}
  end

  test "create uses the explicit primary, preserves the remaining wire order and persists exact NICs",
       %{context: context, engine: engine} do
    body =
      body(
        ~s({"third":{},"side":{"Aliases":["db","mirror"]},"primary":{"IPAMConfig":{"IPv4Address":"10.81.0.44"},"MacAddress":"02:42:00:00:00:01"}})
      )

    task = Task.async(fn -> create(context, body) end)
    serve_image(engine)
    assert {:ok, 201, %{"Id" => id}} = Task.await(task)

    assert_received {:incus, {:create_instance, %{"start" => false} = request}}
    devices = request["devices"]

    assert devices["eth0"] == %{
             "type" => "nic",
             "network" => bridge(@primary_id),
             "name" => "eth0",
             "ipv4.address" => "10.81.0.44",
             "security.ipv4_filtering" => "true",
             "hwaddr" => "02:42:00:00:00:01"
           }

    assert devices["eth1"]["network"] == bridge(@third_id)
    assert devices["eth2"]["network"] == bridge(@side_id)
    assert devices["eth1"]["ipv4.gateway"] == "none"
    assert devices["eth2"]["ipv4.gateway"] == "none"
    assert devices["eth2"]["ipv4.address"] == "10.82.0.2"

    [first, second, third] = Jason.decode!(request["config"][@prefix <> "endpoints"])
    assert first["network_id"] == @primary_id
    assert first["ipv4"] == "10.81.0.44"
    assert first["prefix"] == 24
    assert second["network_id"] == @third_id
    assert third["network_id"] == @side_id
    assert third["aliases"] == ["db", "mirror"]
    assert Enum.uniq(Enum.map([first, second, third], & &1["id"])) |> length() == 3
    assert {:error, fields} = body |> Jason.decode!() |> Translate.eligibility()
    assert "HostConfig.NetworkMode" in fields

    assert {200, %{"State" => %{"Status" => "created"}, "NetworkSettings" => report}} =
             request(context, "/containers/#{id}/json")

    assert %{
             "primary" => %{
               "IPAddress" => "10.81.0.44",
               "IPPrefixLen" => 24,
               "Gateway" => "10.81.0.5",
               "MacAddress" => "02:42:00:00:00:01",
               "NetworkID" => @primary_id,
               "EndpointID" => endpoint_id,
               "DNSNames" => nil
             },
             "side" => %{"IPAddress" => "10.82.0.2", "Aliases" => ["db", "mirror"]},
             "third" => %{"IPAddress" => "10.83.0.2"}
           } = report["Networks"]

    assert endpoint_id == first["id"]

    listing = Task.async(fn -> request(context, "/containers/json?all=1") end)
    serve(engine, "GET /containers/json?all=1 HTTP/1.1", "[]")

    assert {200, [%{"Id" => ^id, "NetworkSettings" => %{"Networks" => networks}}]} =
             Task.await(listing)

    assert networks == report["Networks"]
  end

  test "a stock Compose create exposes its confirmed native IPv4 proxy through the host inventory",
       %{context: context, engine: engine, native: native, agent: agent, tmp_dir: tmp_dir} do
    network = "postgres_default"
    bridge = bridge(@primary_id)

    Agent.update(agent, fn state ->
      state
      |> put_in([:project, "restricted.devices.proxy"], "allow")
      |> put_in([:bridges, bridge, "config", @prefix <> "name"], network)
    end)

    qualify_fixture_shim(tmp_dir, native.init["aarch64"].sha256)
    target = %{context.target | native: native}

    context = %{
      context
      | target: target,
        capabilities: %{context.capabilities | target: target},
        compose_placements: %{}
    }

    assert native.proxy_registry == nil

    labels = %{"com.docker.compose.project" => "postgres", "com.docker.compose.service" => "db"}

    document =
      Jason.encode!(%{
        "Image" => "fixture",
        "Cmd" => ["/fixture"],
        "Labels" => labels,
        "ExposedPorts" => %{"5432/tcp" => %{}},
        "HostConfig" => %{
          "NetworkMode" => network,
          "PortBindings" => %{
            "5432/tcp" => [%{"HostIp" => "127.0.0.1", "HostPort" => "55432"}]
          }
        },
        "NetworkingConfig" => %{
          "EndpointsConfig" => %{network => %{"Aliases" => ["postgres-db-1", "db"]}}
        }
      })

    create =
      Task.async(fn ->
        request(
          context,
          "POST",
          "/v1.57/containers/create?name=postgres-db-1",
          document,
          ComposeHost
        )
      end)

    serve(engine, "GET /v1.57/networks/postgres_default", "{}", 404)
    serve(engine, "GET /v1.57/containers/postgres-db-1/json HTTP/1.1", "{}", 404)
    serve_image(engine)
    assert {201, %{"Id" => id}} = Task.await(create)
    instance = Container.instance_name(id)

    assert_received {:incus, {:create_instance, %{"name" => ^instance, "devices" => devices}}}
    assert devices["eth0"]["network"] == bridge

    assert %{
             "type" => "proxy",
             "bind" => "host",
             "listen" => "tcp:127.0.0.1:55432",
             "connect" => "tcp:127.0.0.1:5432"
           } = devices["port-tcp-5432-0"]

    assert {:ok, []} = Native.published_ports(target)

    ScriptedIncus.update(native, fn state ->
      %{
        state
        | on_state: fn
            instance, "start", state -> put_current_run(state, instance, "Running")
            _, _, state -> state
          end,
          exec: fn ^instance, ["/.opsmaru/init", "stop" | _] ->
            ScriptedIncus.update(native, &ScriptedIncus.put_status(&1, instance, "Stopped"))
            {:ok, %{status: 0, stdout: "", stderr: ""}}
          end
      }
      |> ScriptedIncus.put_instance(instance, fn row ->
        row
        |> Map.put("expanded_devices", row["devices"])
        |> put_in(["config", "volatile.uuid"], "compose-postgres-uuid")
        |> put_in(["config", "volatile.uuid.generation"], "compose-postgres-generation")
      end)
    end)

    assert {204, ""} = request(context, "POST", "/v1.57/containers/#{id}/start", "", ComposeHost)

    ports = [
      %{"IP" => "127.0.0.1", "PrivatePort" => 5432, "PublicPort" => 55_432, "Type" => "tcp"}
    ]

    assert_received {:ports_changed, ^id, ^ports}

    assert {:ok,
            [
              %{
                container_id: ^id,
                instance: ^instance,
                instance_uuid: "compose-postgres-uuid",
                instance_generation: "compose-postgres-generation",
                ports: ^ports
              }
            ]} = Native.published_ports(target)

    assert {204, ""} = request(context, "POST", "/v1.57/containers/#{id}/stop", "", ComposeHost)
    assert_received {:ports_changed, ^id, []}
    assert {:ok, []} = Native.published_ports(target)
  end

  test "inspect falls back when endpoint records are malformed or do not match the effective device",
       %{context: context, engine: engine, native: native} do
    task = Task.async(fn -> create(context, body("{}")) end)
    serve_image(engine)
    assert {:ok, 201, %{"Id" => id}} = Task.await(task)
    instance = Container.instance_name(id)

    assert {200,
            %{"NetworkSettings" => %{"Networks" => %{"primary" => %{"IPAddress" => "10.81.0.4"}}}}} =
             request(context, "/containers/#{id}/json")

    ScriptedIncus.update(native, fn state ->
      ScriptedIncus.put_instance(state, instance, fn data ->
        expanded = put_in(data["devices"]["eth0"]["ipv4.address"], "10.81.0.99")
        Map.put(data, "expanded_devices", expanded["devices"])
      end)
    end)

    assert {200,
            %{
              "NetworkSettings" => %{
                "Networks" => %{
                  "primary" => %{"IPAddress" => "", "NetworkID" => "", "EndpointID" => ""}
                }
              }
            }} =
             request(context, "/containers/#{id}/json")

    ScriptedIncus.update(native, fn state ->
      ScriptedIncus.put_instance(state, instance, fn data ->
        data = Map.delete(data, "expanded_devices")
        put_in(data["config"][@prefix <> "endpoints"], ~s([{"network_id":"incomplete"}]))
      end)
    end)

    assert {200,
            %{
              "NetworkSettings" => %{
                "Networks" => %{
                  "primary" => %{"IPAddress" => "", "NetworkID" => "", "EndpointID" => ""}
                }
              }
            }} =
             request(context, "/containers/#{id}/json")
  end

  test "concurrent claims serialize and exclude leases, stopped NICs, gateway and auxiliary addresses",
       %{context: context, native: native} do
    endpoints = prepare(context)
    parent = self()

    first =
      Task.async(fn ->
        Endpoints.claim(endpoints, native, "first", deadline(), fn devices, _ ->
          send(parent, {:claimed, :first, devices["eth0"]["ipv4.address"]})
          assert_receive :release, 2_000

          ScriptedIncus.create_instance(
            native.client,
            %{"name" => "first", "devices" => devices, "config" => %{}, "source" => %{}},
            deadline()
          )
        end)
      end)

    assert_receive {:claimed, :first, "10.81.0.4"}

    second =
      Task.async(fn ->
        send(parent, :waiting_for_second_claim)

        Endpoints.claim(endpoints, native, "second", deadline(), fn devices, _ ->
          send(parent, {:claimed, :second, devices["eth0"]["ipv4.address"]})
          :ok
        end)
      end)

    assert_receive :waiting_for_second_claim
    refute_receive {:claimed, :second, _}, 75
    send(first.pid, :release)
    assert :ok == Task.await(first)
    assert :ok == Task.await(second)
    assert_receive {:claimed, :second, "10.81.0.6"}
  end

  test "only a terminal duplicate for an automatic address retries with a new address",
       %{context: context, native: native} do
    endpoints = prepare(context)

    assert :ok ==
             Endpoints.claim(endpoints, native, "candidate", deadline(), fn devices, _ ->
               case devices["eth0"]["ipv4.address"] do
                 "10.81.0.4" -> duplicate("10.81.0.4")
                 "10.81.0.6" -> :ok
               end
             end)

    assert_received {:incus, {:instance_state, "candidate"}}

    requested =
      prepare(context, body(~s({"primary":{"IPAMConfig":{"IPv4Address":"10.81.0.44"}}})))

    assert {:error, 409, _} =
             Endpoints.claim(requested, native, "requested", deadline(), fn devices, _ ->
               assert devices["eth0"]["ipv4.address"] == "10.81.0.44"
               duplicate("10.81.0.44")
             end)

    assert_received {:incus, {:instance_state, "requested"}}
  end

  test "a requested or exhausted duplicate with an owned record has an uncertain outcome",
       %{context: context, native: native} do
    requested =
      prepare(context, body(~s({"primary":{"IPAMConfig":{"IPv4Address":"10.81.0.44"}}})))

    requested_id = String.duplicate("1", 64)
    requested_instance = Container.instance_name(requested_id)

    assert {:error, :uncertain} =
             Endpoints.claim(requested, native, requested_instance, deadline(), fn devices, _ ->
               send(self(), {:requested_attempt, devices["eth0"]["ipv4.address"]})
               leave_own_record(native, requested_id, devices)
               duplicate("10.81.0.44")
             end)

    assert_received {:requested_attempt, "10.81.0.44"}
    refute_received {:requested_attempt, _}

    automatic = prepare(context)
    automatic_id = String.duplicate("2", 64)
    automatic_instance = Container.instance_name(automatic_id)

    assert {:error, :uncertain} =
             Endpoints.claim(automatic, native, automatic_instance, deadline(), fn devices, _ ->
               address = devices["eth0"]["ipv4.address"]
               send(self(), {:automatic_attempt, address})
               if address == "10.81.0.7", do: leave_own_record(native, automatic_id, devices)
               duplicate(address)
             end)

    assert_received {:automatic_attempt, "10.81.0.4"}
    assert_received {:automatic_attempt, "10.81.0.6"}
    assert_received {:automatic_attempt, "10.81.0.7"}
    refute_received {:automatic_attempt, _}
  end

  test "an ambiguous create and an occupied candidate instance are never retried",
       %{context: context, native: native} do
    endpoints = prepare(context)
    ref = make_ref()

    assert {:error, :uncertain} =
             Endpoints.claim(endpoints, native, "lost", deadline(), fn _, _ ->
               send(self(), ref)
               {:error, :uncertain}
             end)

    assert_received ^ref
    refute_received ^ref

    assert {:error, :uncertain} =
             Endpoints.claim(endpoints, native, "existing", deadline(), fn devices, _ ->
               send(self(), ref)
               duplicate(devices["eth0"]["ipv4.address"])
             end)

    assert_received ^ref
    refute_received ^ref
  end

  test "policy drift, invalid addresses and unqualified inherited NICs refuse before the instance write",
       %{context: context, native: native, agent: agent} do
    requests = body(~s({"primary":{"IPAMConfig":{"IPv4Address":"10.81.0.0"}}}))
    reject = fn _, _ -> flunk("unqualified request reached CreateInstance") end
    assert {:error, 400, _} = create(context, requests)

    endpoints = prepare(context)
    name = bridge(@primary_id)
    Agent.update(agent, &put_in(&1.bridges[name]["config"]["security.acls"], "foreign"))
    assert {:error, 503, _} = Endpoints.claim(endpoints, native, "drift", deadline(), reject)
    Agent.update(agent, &put_in(&1.bridges[name]["config"]["security.acls"], name <> "-acl"))

    Agent.update(
      agent,
      &put_in(&1.profile["nic-extra"], %{"type" => "nic", "network" => "incusbr0"})
    )

    assert {:error, 503, _} = Endpoints.claim(endpoints, native, "profile", deadline(), reject)
  end

  test "cross-engine membership and links fail before image or instance mutation",
       %{context: context, engine: engine} do
    task = Task.async(fn -> create(context, body(~s({"primary":{},"nested":{}}))) end)
    serve(engine, "GET /v1.57/networks/nested HTTP/1.1", ~s({"Id":"dockerd","Name":"nested"}))

    assert {:error, 400, "native engine: network nested belongs to the nested engine"} =
             Task.await(task)

    assert {:error, 400, _} =
             create(context, body(~s({"primary":{"Links":["another:alias"]}})))

    refute_received {:incus, {:create_instance, _}}
  end

  describe "native DNS staging" do
    test "builds generated host files from verified memberships and trusted gateway",
         %{context: context, engine: engine, native: native} do
      body = body(~s({"primary":{},"side":{}}))
      endpoints = prepare(context, body)
      gateway = "10.180.0.1"

      host = %{
        "ExtraHosts" => [
          "upstream.reference.test:192.0.2.10",
          "host.docker.internal:host-gateway",
          "ipv6.example:[2001:db8::1]"
        ],
        "DnsOptions" => ["ndots:3", "timeout:1", "rotate"]
      }

      assert {:error, 400, "native engine: " <> _} = DNS.inputs("viewer", host, endpoints)

      assert {:error, 400, "native engine: a bind mount overlaps generated native host files"} =
               DNS.inputs("viewer", host, endpoints, gateway, [%{"Destination" => "/etc"}])

      assert {:ok, plan} = DNS.inputs("viewer", host, endpoints, gateway)
      id = membership_container(context, engine, native, body, "Stopped")
      instance = Container.instance_name(id)
      stage_dns(native, instance, "viewer")
      spec = %{"hostname" => "web-01", "version" => 2, "tty" => true, "mounts" => []}

      assert :ok =
               DNS.install(native, instance, id, native.init["aarch64"], spec, plan, deadline())

      assert {:ok, data} =
               ScriptedIncus.read_file(
                 native.client,
                 instance,
                 "/.opsmaru/spec.json",
                 4096,
                 deadline()
               )

      assert %{
               "tty" => true,
               "mounts" => [],
               "files" => %{
                 "hostname" => "web-01\n",
                 "hosts" => hosts,
                 "resolv_conf" => "nameserver 127.0.0.11\noptions ndots:3 timeout:1 rotate\n"
               }
             } = Jason.decode!(data)

      assert hosts =~ "127.0.0.1\tlocalhost\n"
      assert hosts =~ "10.81.0.4\tweb-01\n"
      assert hosts =~ "10.82.0.2\tweb-01\n"
      assert hosts =~ "192.0.2.10\tupstream.reference.test\n"
      assert hosts =~ "10.180.0.1\thost.docker.internal\n"
      assert hosts =~ "2001:db8::1\tipv6.example\n"

      assert {:ok, row, _} = ScriptedIncus.get_instance(native.client, instance, deadline())
      assert {:ok, container} = Container.from_instance(row)

      assert {:started, :fixture, :ok} =
               DNS.start(native, container, deadline(), fn -> {:started, :fixture} end)

      for malformed <- [
            %{"ExtraHosts" => ["bad\nname:192.0.2.1"]},
            %{"ExtraHosts" => ["host.invalid:not-an-ip"]},
            %{"DnsOptions" => ["ndots:3\nnameserver 192.0.2.1"]},
            %{"DnsOptions" => false}
          ] do
        assert {:error, 400, "native engine: " <> _} =
                 DNS.inputs("viewer", malformed, endpoints, gateway)
      end
    end

    test "stages verified addresses, ordered bridge DNS, and only its shared aliases",
         %{context: context, engine: engine, native: native} do
      shared = body(~s({"primary":{"Aliases":["API","api."]},"side":{"Aliases":["PRIVATE"]}}))
      viewer = membership_container(context, engine, native, shared, "Stopped")

      peer =
        membership_container(
          context,
          engine,
          native,
          body(~s({"primary":{"Aliases":["Api"]},"third":{"Aliases":["other-network"]}})),
          "Stopped"
        )

      instance = Container.instance_name(viewer)
      fixture = prepare(context, shared)
      assert {:ok, plan} = DNS.inputs("viewer", %{"DnsSearch" => ["example.com"]}, fixture)
      stage_dns(native, instance, "viewer")

      spec = %{"version" => 1, "files" => %{"hosts" => "keep this value"}}

      assert :ok =
               DNS.install(
                 native,
                 instance,
                 viewer,
                 native.init["aarch64"],
                 spec,
                 plan,
                 deadline()
               )

      assert {:ok, data} =
               ScriptedIncus.read_file(
                 native.client,
                 instance,
                 "/.opsmaru/spec.json",
                 4096,
                 deadline()
               )

      assert %{
               "version" => 2,
               "dns" => %{"upstreams" => ["10.81.0.5"]},
               "files" => %{
                 "hosts" => "keep this value",
                 "resolv_conf" => "nameserver 127.0.0.11\noptions ndots:0\nsearch example.com\n"
               }
             } = Jason.decode!(data)

      assert_received {:incus, {:replace_dns_records, ^instance, records}}
      assert %{"version" => 1, "records" => names} = Jason.decode!(records)
      assert names["api"] == ["10.81.0.4", "10.81.0.6"]
      assert names["private"] == ["10.82.0.2"]
      assert names[binary_part(peer, 0, 12)] == ["10.81.0.6"]
      refute Map.has_key?(names, "other-network")

      assert {:ok, row, _} = ScriptedIncus.get_instance(native.client, instance, deadline())
      assert {:ok, %{dns: "ready"} = container} = Container.from_instance(row)

      ScriptedIncus.update(native, &%{&1 | dns_results: [:lost_after_write]})
      assert :ok = DNS.start(native, container, deadline(), fn -> :ok end)
      assert_received {:incus, {:replace_dns_records, ^instance, ^records}}
      refute_received {:incus, {:replace_dns_records, ^instance, _}}

      # Changed source inventory makes a lost no-write result distinguishable.
      ScriptedIncus.update(native, fn state ->
        %{state | dns_results: [:lost]}
        |> ScriptedIncus.put_instance(Container.instance_name(peer), fn row ->
          put_in(row["config"][Container.name_key()], "renamed")
        end)
      end)

      assert {:error, 503, _} = DNS.start(native, container, deadline(), fn -> :ok end)
      assert_received {:incus, {:replace_dns_records, ^instance, _}}
      refute_received {:incus, {:replace_dns_records, ^instance, _}}

      ScriptedIncus.update(native, fn state ->
        state
        |> ScriptedIncus.put_status(instance, "Running")
        |> Map.put(:dns_results, [:refused, :lost_after_write])
      end)

      :ok = DNS.refresh_peers(native, [@primary_id], deadline())
      assert_received {:incus, {:replace_dns_records, ^instance, updated}}
      assert_received {:incus, {:replace_dns_records, ^instance, ^updated}}
      refute_received {:incus, {:replace_dns_records, _, _}}
      assert Jason.decode!(updated)["records"]["renamed"] == ["10.81.0.6"]
    end

    test "peer refresh waits for a stopped recipient to confirm its new run",
         %{context: context, engine: engine, native: native} do
      viewer = membership_container(context, engine, native, body("{}"), "Stopped")
      peer = membership_container(context, engine, native)
      instance = Container.instance_name(viewer)
      peer_instance = Container.instance_name(peer)
      install_dns(native, context, viewer)

      assert_received {:incus, {:replace_dns_records, ^instance, initial}}
      assert Jason.decode!(initial)["records"][peer_instance]
      observer = self()

      ScriptedIncus.update(native, fn state ->
        %{
          state
          | before_state_change: fn ^instance, "start" ->
              send(observer, {:start_waiting, self()})

              receive do
                :continue_start -> :ok
              after
                2_000 -> raise "fixture start was not released"
              end
            end
        }
      end)

      start = Task.async(fn -> request(context, "POST", "/containers/#{viewer}/start", "") end)
      assert_receive {:start_waiting, starter}, 1_000
      assert_received {:incus, {:replace_dns_records, ^instance, ^initial}}

      ScriptedIncus.update(native, fn state ->
        ScriptedIncus.put_instance(state, peer_instance, fn row ->
          put_in(row["config"][Container.name_key()], "renamed-during-start")
        end)
      end)

      refresh =
        Task.async(fn ->
          short_deadline = System.monotonic_time(:millisecond) + 1_000

          ExUnit.CaptureLog.capture_log(fn ->
            assert :ok = DNS.refresh_peers(native, [@primary_id], short_deadline)
          end)
        end)

      refute Task.yield(refresh, 100)
      refute_received {:incus, {:replace_dns_records, ^instance, _}}

      send(starter, :continue_start)
      assert_receive {:incus, {:update_state, ^instance, "start", false}}, 1_000
      refute Task.yield(refresh, 100)
      refute_received {:incus, {:replace_dns_records, ^instance, _}}

      assert Task.await(refresh) =~ "DNS update could not be confirmed"
      refute_received {:incus, {:replace_dns_records, ^instance, _}}

      ScriptedIncus.update(native, &put_current_run(&1, instance, "Running"))

      assert {204, ""} = Task.await(start)
      assert_received {:incus, {:replace_dns_records, ^instance, updated}}
      assert %{"records" => names} = Jason.decode!(updated)
      assert names["renamed-during-start"] == ["10.81.0.6"]
      refute Map.has_key?(names, peer_instance)
      refute_received {:incus, {:replace_dns_records, ^instance, _}}
    end

    for {scenario, final_status, expected} <- [
          {"skips the final DNS write for an already exited workload", "Stopped", 204},
          {"reports an uncertain final DNS write without replaying start", "Running", 503}
        ] do
      test "start #{scenario}",
           %{context: context, engine: engine, native: native} do
        final_status = unquote(final_status)
        viewer = membership_container(context, engine, native, body("{}"), "Stopped")
        peer = membership_container(context, engine, native)
        instance = Container.instance_name(viewer)
        peer_instance = Container.instance_name(peer)
        install_dns(native, context, viewer)
        assert_received {:incus, {:replace_dns_records, ^instance, initial}}

        ScriptedIncus.update(native, fn state ->
          %{
            state
            | on_state: fn ^instance, "start", state ->
                %{state | dns_results: [:lost]}
                |> ScriptedIncus.put_instance(peer_instance, fn row ->
                  put_in(row["config"][Container.name_key()], "changed-peer")
                end)
                |> ScriptedIncus.put_status(instance, final_status)
                |> put_current_run(instance, final_status)
              end
          }
        end)

        assert {unquote(expected), body} =
                 request(context, "POST", "/containers/#{viewer}/start", "")

        assert_received {:incus, {:replace_dns_records, ^instance, ^initial}}
        assert_received {:incus, {:update_state, ^instance, "start", false}}

        if final_status == "Running" do
          assert body["message"] =~
                   "the container started and its DNS refresh could not be confirmed"

          assert_received {:incus, {:replace_dns_records, ^instance, attempted}}
          assert Jason.decode!(attempted)["records"]["changed-peer"] == ["10.81.0.6"]
        else
          assert body == ""
        end

        refute_received {:incus, {:replace_dns_records, ^instance, _}}
        refute_received {:incus, {:update_state, ^instance, _, _}}
      end
    end

    test "unpause publishes peer changes while frozen and leaves a failed recipient paused",
         %{context: context, engine: engine, native: native} do
      viewer = membership_container(context, engine, native, body("{}"), "Stopped")
      peer = membership_container(context, engine, native)
      instance = Container.instance_name(viewer)
      peer_instance = Container.instance_name(peer)
      install_dns(native, context, viewer)

      assert_received {:incus, {:replace_dns_records, ^instance, initial}}
      assert Jason.decode!(initial)["records"][peer_instance]

      ScriptedIncus.update(native, fn state ->
        state
        |> ScriptedIncus.put_status(instance, "Frozen")
        |> ScriptedIncus.put_instance(peer_instance, fn row ->
          put_in(row["config"][Container.name_key()], "renamed-while-paused")
        end)
      end)

      assert :ok = DNS.refresh_peers(native, [@primary_id], deadline())
      refute_received {:incus, {:replace_dns_records, ^instance, _}}
      assert {:ok, row, _} = ScriptedIncus.get_instance(native.client, instance, deadline())
      assert {:ok, %{status: "Frozen"} = selected} = Container.from_instance(row)
      path = "/containers/#{viewer}/unpause"

      ScriptedIncus.update(native, &%{&1 | dns_results: [:lost]})
      assert {503, %{"message" => message}} = request(context, "POST", path, "")
      assert message =~ "DNS record write outcome is unknown"
      assert_received {:incus, {:replace_dns_records, ^instance, updated}}
      assert Jason.decode!(updated)["records"]["renamed-while-paused"] == ["10.81.0.6"]
      refute_received {:incus, {:replace_dns_records, ^instance, _}}
      refute_received {:incus, {:update_state, ^instance, "unfreeze", _}}

      ScriptedIncus.update(native, fn state ->
        %{
          state
          | dns_results: [:lost_after_write],
            on_state: fn ^instance, "unfreeze", state ->
              send(
                state.observer,
                {:resumed_with, state.files[{instance, "/.opsmaru/state/dns.json"}]}
              )

              state
            end
        }
      end)

      assert {204, ""} = request(context, "POST", path, "")
      assert_received {:incus, {:replace_dns_records, ^instance, ^updated}}
      assert_received {:resumed_with, ^updated}
      refute_received {:incus, {:replace_dns_records, ^instance, _}}
      assert_received {:incus, {:update_state, ^instance, "unfreeze", false}}

      assert {:error, 503, "native engine: the state of the DNS recipient could not be confirmed"} =
               Lifecycle.unpause(context, selected, deadline())

      refute_received {:incus, {:replace_dns_records, ^instance, _}}
      refute_received {:incus, {:update_state, ^instance, _, _}}
    end

    test "a verified peer cannot produce a records file the shim would reject",
         %{context: context, engine: engine, native: native} do
      id = membership_container(context, engine, native, body("{}"), "Stopped")
      instance = Container.instance_name(id)
      assert {:ok, row, _} = ScriptedIncus.get_instance(native.client, instance, deadline())
      assert {:ok, [endpoint] = recipient, _} = EndpointRecords.read(row)

      many_names = Enum.map(1..513, &"record-#{&1}")
      long_label = String.duplicate("a", 60)

      oversized_ptr =
        Enum.map(1..300, &"ptr-#{&1}.#{long_label}.#{long_label}.#{long_label}.#{long_label}")

      for aliases <- [many_names, oversized_ptr, ["invalid..alias"]] do
        config = EndpointRecords.config([%{endpoint | "aliases" => aliases}])
        row = Map.update!(row, "config", &Map.merge(&1, config))
        assert {:error, 503, _} = DNSRecords.encode(recipient, [row])
      end
    end

    test "an internal-only network uses local DNS and refuses custom forwarding",
         %{context: context, engine: engine, native: native} do
      create =
        body(~s({"side":{}}))
        |> String.replace(~s("NetworkMode":"primary"), ~s("NetworkMode":"side"))

      endpoints = prepare(context, create)
      assert {:error, 400, _} = DNS.inputs("internal", %{"Dns" => ["1.1.1.1"]}, endpoints)
      assert {:ok, plan} = DNS.inputs("internal", %{}, endpoints)
      id = membership_container(context, engine, native, create, "Stopped")
      instance = Container.instance_name(id)
      stage_dns(native, instance, "internal")

      assert :ok =
               DNS.install(native, instance, id, native.init["aarch64"], %{}, plan, deadline())

      assert {:ok, data} =
               ScriptedIncus.read_file(
                 native.client,
                 instance,
                 "/.opsmaru/spec.json",
                 4096,
                 deadline()
               )

      assert %{"dns" => %{"upstreams" => []}} = Jason.decode!(data)
    end
  end

  describe "native network membership" do
    test "a running secondary is published after activation and removed with its address",
         %{context: context, engine: engine, native: native} do
      id = membership_container(context, engine, native)
      instance = Container.instance_name(id)
      parent = self()

      ScriptedIncus.update(native, fn state ->
        %{
          state
          | membership_results: [:lost_after_write],
            exec: fn ^instance, ["/.opsmaru/init", "network-activate", "eth1", "10.82.0.2/24"] ->
              {:ok, row, _} = ScriptedIncus.get_instance(native.client, instance, deadline())
              records = Jason.decode!(row["config"][@prefix <> "endpoints"])
              send(parent, {:before_activation, records, row["devices"]["eth1"]})
              set_active(native, instance, "eth1", "10.82.0.2")
              {:ok, %{status: 0, stderr: "", stdout: ""}}
            end
        }
      end)

      assert {200, ""} = membership(context, "side", "connect", id)

      assert_received {:before_activation, [%{"network_name" => "primary"}],
                       %{
                         "ipv4.address" => "10.82.0.2",
                         "ipv4.gateway" => "none",
                         "security.ipv4_filtering" => "true"
                       }}

      assert {200, body} = request(context, "/containers/#{id}/json")
      assert body["NetworkSettings"]["Networks"]["side"]["IPAddress"] == "10.82.0.2"

      ScriptedIncus.update(native, &%{&1 | membership_results: [:lost_after_write]})
      assert {200, ""} = membership(context, "side", "disconnect", id)

      assert {:ok, row, _} = ScriptedIncus.get_instance(native.client, instance, deadline())
      assert Map.keys(row["devices"]) == ["eth0"]
      assert Map.keys(row["state"]["network"]) == ["eth0"]
      assert row["state"]["network"]["eth0"] == live_address("10.81.0.4")
      assert row["config"][@prefix <> "endpoints.pending"] == nil
    end

    test "an unknown attach or activation cannot publish or replay a running membership",
         %{context: context, engine: engine, native: native} do
      id = membership_container(context, engine, native)
      instance = Container.instance_name(id)

      ScriptedIncus.update(native, &%{&1 | membership_results: [:lost]})
      assert {503, _} = membership(context, "side", "connect", id)
      assert_received {:incus, {:change_endpoint, ^instance, :patch, _}}
      refute_received {:incus, {:change_endpoint, ^instance, _, _}}
      refute_received {:incus, {:exec, _, _}}

      ScriptedIncus.update(native, fn state ->
        %{state | exec: fn _, _ -> {:error, :uncertain} end}
      end)

      assert {503, _} = membership(context, "side", "connect", id)
      assert_received {:incus, {:change_endpoint, ^instance, :patch, _}}

      assert_received {:incus,
                       {:exec, ^instance, ["/.opsmaru/init", "network-activate", "eth1", _]}}

      assert {503, _} = membership(context, "side", "connect", id)
      refute_received {:incus, {:change_endpoint, ^instance, _, _}}
      assert {200, body} = request(context, "/containers/#{id}/json")
      refute Map.has_key?(body["NetworkSettings"]["Networks"], "side")
    end

    test "a correct secondary address is insufficient if the primary link changed",
         %{context: context, engine: engine, native: native} do
      id = membership_container(context, engine, native)
      instance = Container.instance_name(id)
      set_primary_host_name(native, instance, "veth-original")

      ScriptedIncus.update(native, fn state ->
        %{
          state
          | exec: fn ^instance, ["/.opsmaru/init", "network-activate", "eth1", "10.82.0.2/24"] ->
              set_active(native, instance, "eth1", "10.82.0.2")
              set_primary_host_name(native, instance, "veth-replaced")
              {:ok, %{status: 0, stderr: "", stdout: ""}}
            end
        }
      end)

      assert {503, _} = membership(context, "side", "connect", id)
      assert_received {:incus, {:change_endpoint, ^instance, :patch, _}}
      refute_received {:incus, {:change_endpoint, ^instance, _, _}}

      assert {200, body} = request(context, "/containers/#{id}/json")
      refute Map.has_key?(body["NetworkSettings"]["Networks"], "side")
    end

    test "stopped secondary edits omit live activation and support sparse membership",
         %{context: context, engine: engine, native: native} do
      initial = body(~s({"primary":{},"side":{},"third":{}}))
      id = membership_container(context, engine, native, initial, "Stopped")
      instance = Container.instance_name(id)
      assert {200, ""} = membership(context, "side", "disconnect", id)
      assert {200, first} = request(context, "/containers/#{id}/json")
      assert Map.keys(first["NetworkSettings"]["Networks"]) == ["primary", "third"]

      assert {200, ""} = membership(context, "side", "connect", id)
      assert {200, second} = request(context, "/containers/#{id}/json")
      assert second["NetworkSettings"]["Networks"]["side"]["IPAddress"] == "10.82.0.2"

      assert {:ok, row, _} = ScriptedIncus.get_instance(native.client, instance, deadline())
      assert Enum.sort(Map.keys(row["devices"])) == ["eth0", "eth2", "eth3"]
      refute_received {:incus, {:exec, _, _}}
    end

    test "nested connect keeps its original request and aliases",
         %{context: context, engine: engine} do
      path = "/networks/nested_network/connect"
      body = ~s({"Container":"nested_container", "EndpointConfig":{"Aliases":["db"]}})

      task = Task.async(fn -> request(context, "POST", path, body) end)
      socket = EngineFixture.accept(engine)
      {head, ^body, _} = EngineFixture.read_request(socket)
      assert head =~ "POST #{path} HTTP/1.1"
      :ok = :gen_tcp.send(socket, "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n")
      :ok = :gen_tcp.close(socket)

      assert {200, ""} = Task.await(task)
      refute_received {:incus, {:change_endpoint, _, _, _}}
    end

    test "primary removal, mixed engines, managed DNS and unqualified aliases are refused pre-mutation",
         %{context: context, engine: engine, native: native} do
      id = membership_container(context, engine, native)
      instance = Container.instance_name(id)

      assert {400, _} = membership(context, "primary", "disconnect", id)

      assert {400, _} =
               membership(context, "side", "connect", id, %{
                 "EndpointConfig" => %{"Aliases" => ["db"]}
               })

      assert {400, _} = membership(context, "nested_only", "connect", id)

      mixed = Task.async(fn -> membership(context, "side", "connect", "nested_container") end)
      serve(engine, "GET /v1.57/containers/nested_container/json HTTP/1.1", "{}")
      assert {400, %{"message" => message}} = Task.await(mixed)
      assert message =~ "belongs to the nested engine"

      ScriptedIncus.update(
        native,
        &ScriptedIncus.put_file(
          &1,
          instance,
          "/.opsmaru/spec.json",
          ~s({"version":2,"dns":{"upstreams":[]}})
        )
      )

      assert {503, %{"message" => message}} = membership(context, "side", "connect", id)
      assert message =~ "without managed DNS"
      refute_received {:incus, {:change_endpoint, _, _, _}}
    end

    test "a terminal Incus address conflict selects a new automatic address only",
         %{context: context, engine: engine, native: native} do
      id = membership_container(context, engine, native, body("{}"), "Stopped")
      instance = Container.instance_name(id)

      automatic =
        {:error,
         %Error{
           kind: :native,
           http_status: 409,
           message: ~s(IP address "10.82.0.2" already defined on another NIC)
         }}

      ScriptedIncus.update(native, &%{&1 | membership_results: [automatic]})
      assert {200, ""} = membership(context, "side", "connect", id)

      assert_received {:incus,
                       {:change_endpoint, ^instance, :patch,
                        %{"devices" => %{"eth1" => %{"ipv4.address" => "10.82.0.2"}}}}}

      assert_received {:incus,
                       {:change_endpoint, ^instance, :patch,
                        %{"devices" => %{"eth1" => %{"ipv4.address" => "10.82.0.3"}}}}}

      refute_received {:incus, {:change_endpoint, ^instance, _, _}}

      requested =
        {:error,
         %Error{
           kind: :native,
           http_status: 409,
           message: ~s(IP address "10.83.0.9" already defined on another NIC)
         }}

      ScriptedIncus.update(native, &%{&1 | membership_results: [requested]})

      assert {409, _} =
               membership(context, "third", "connect", id, %{
                 "EndpointConfig" => %{"IPAMConfig" => %{"IPv4Address" => "10.83.0.9"}}
               })

      assert_received {:incus, {:change_endpoint, ^instance, :patch, _}}
      refute_received {:incus, {:change_endpoint, ^instance, _, _}}
    end

    test "concurrent stopped joins claim distinct IPv4 addresses",
         %{context: context, engine: engine, native: native} do
      first = membership_container(context, engine, native, body("{}"), "Stopped")
      second = membership_container(context, engine, native, body("{}"), "Stopped")

      tasks =
        for id <- [first, second],
            do: Task.async(fn -> membership(context, "side", "connect", id) end)

      assert Enum.map(tasks, &Task.await/1) == [{200, ""}, {200, ""}]

      ips =
        for id <- [first, second] do
          assert {200, result} = request(context, "/containers/#{id}/json")
          result["NetworkSettings"]["Networks"]["side"]["IPAddress"]
        end

      assert Enum.sort(ips) == ["10.82.0.2", "10.82.0.3"]
    end
  end

  defp membership_container(
         context,
         engine,
         native,
         create_body \\ body("{}"),
         status \\ "Running"
       ) do
    task = Task.async(fn -> create(context, create_body) end)
    serve_image(engine)
    assert {:ok, 201, %{"Id" => id}} = Task.await(task)
    instance = Container.instance_name(id)

    ScriptedIncus.update(native, fn state ->
      ScriptedIncus.put_instance(state, instance, fn row ->
        row = put_in(row["config"][@prefix <> "init"], Target.digests()["aarch64"])
        row = Map.put(row, "status", status)

        Map.put(row, "state", %{"pid" => 112, "network" => %{"eth0" => live_address("10.81.0.4")}})
      end)
    end)

    id
  end

  defp install_dns(native, context, id) do
    instance = Container.instance_name(id)
    stage_dns(native, instance, "viewer")
    assert {:ok, plan} = DNS.inputs("viewer", %{}, prepare(context))

    assert :ok =
             DNS.install(native, instance, id, native.init["aarch64"], %{}, plan, deadline())
  end

  defp put_current_run(state, instance, status) do
    now = DateTime.utc_now() |> DateTime.to_iso8601()
    record = %{"version" => 2, "run" => 1, "pid" => 112, "started_at" => now}

    record =
      if status == "Stopped",
        do: Map.merge(record, %{"finished_at" => now, "exit_code" => 0}),
        else: record

    ScriptedIncus.put_file(state, instance, "/.opsmaru/state/run.json", Jason.encode!(record))
  end

  defp stage_dns(native, instance, name) do
    ScriptedIncus.update(native, fn state ->
      files = Map.reject(state.files, fn {{owner, _}, _} -> owner == instance end)

      ScriptedIncus.put_instance(%{state | files: files}, instance, fn row ->
        config =
          row["config"]
          |> Map.put(Container.name_key(), name)
          |> Map.put(@prefix <> "init", native.init["aarch64"].sha256)
          |> Map.merge(DNS.config(%{}))

        Map.put(row, "config", config)
      end)
    end)
  end

  defp live_address(ip) do
    %{
      "state" => "up",
      "addresses" => [
        %{"family" => "inet", "scope" => "global", "netmask" => "24", "address" => ip}
      ]
    }
  end

  defp set_primary_host_name(native, instance, host_name) do
    ScriptedIncus.update(native, fn state ->
      ScriptedIncus.put_instance(state, instance, fn row ->
        put_in(row["state"]["network"]["eth0"]["host_name"], host_name)
      end)
    end)
  end

  defp set_active(native, instance, interface, ip) do
    ScriptedIncus.update(native, fn state ->
      ScriptedIncus.put_instance(state, instance, fn row ->
        put_in(row["state"]["network"][interface], live_address(ip))
      end)
    end)
  end

  defp membership(context, network, action, id, fields \\ %{}) do
    body = Map.put(fields, "Container", id) |> Jason.encode!()
    request(context, "POST", "/networks/#{network}/#{action}", body)
  end

  defp create(context, body),
    do: Lifecycle.create(context, EngineFixture.AllowHost, %{}, body, "1.57", deadline())

  defp prepare(context, body \\ body("{}")) do
    {:ok, prepared} = body |> Jason.decode!() |> Translate.prepare(nil, true)
    {:ok, endpoints} = Endpoints.prepare(prepared, context, body, "1.57", deadline())
    endpoints
  end

  defp body(endpoints) do
    ~s({"Image":"fixture","Cmd":["/fixture"],"HostConfig":{"NetworkMode":"primary"},"NetworkingConfig":{"EndpointsConfig":#{endpoints}}})
  end

  defp request(context, path), do: request(context, "GET", path, "")

  defp request(context, method, path, body, host \\ EngineFixture.AllowHost) do
    native = context.target.native
    native = put_in(native.init["aarch64"].sha256, Target.digests()["aarch64"])
    target = %{context.target | native: native}
    context = %{context | target: target, capabilities: %{context.capabilities | target: target}}

    response =
      method
      |> Test.conn(path, body)
      |> Conn.put_req_header("content-type", "application/json")
      |> Conn.put_private(:opsmaru_containers_peer, {context, self()})
      |> Plug.call(Plug.init(host: host, stream_timeout: 4_000))

    {response.status,
     if(response.resp_body == "", do: "", else: Jason.decode!(response.resp_body))}
  end

  defp qualify_fixture_shim(tmp_dir, digest) do
    source_path = Path.expand("../../lib/opsmaru/containers/native/target.ex", __DIR__)
    readme = Path.expand("../../priv/native_init/README.md", __DIR__)
    fixture = Path.join(tmp_dir, "fixture-native-init.md")
    File.write!(fixture, String.replace(File.read!(readme), Target.digests()["aarch64"], digest))

    {Target, original, filename} = :code.get_object_code(Target)

    on_exit(fn ->
      :code.purge(Target)
      {:module, Target} = :code.load_binary(Target, filename, original)
      :code.soft_purge(Target)
    end)

    source =
      Regex.replace(~r/^  @readme .+$/m, File.read!(source_path), "  @readme #{inspect(fixture)}")

    previous = Code.compiler_options()
    Code.compiler_options(ignore_module_conflict: true)

    try do
      [{Target, _}] = Code.compile_string(source, source_path)
    after
      Code.compiler_options(previous)
    end
  end

  defp leave_own_record(native, id, devices) do
    instance = Container.instance_name(id)

    config =
      Container.keys(%{
        id: id,
        name: instance,
        created: DateTime.utc_now(),
        image_id: @image_id,
        image_ref: "fixture",
        labels: %{},
        config: %{},
        init: "",
        autoremove: false
      })

    assert :ok ==
             ScriptedIncus.create_instance(
               native.client,
               %{"name" => instance, "devices" => devices, "config" => config, "source" => %{}},
               deadline()
             )
  end

  defp serve_image(engine) do
    response = Jason.encode!(%{"Id" => @image_id, "Architecture" => "arm64", "Config" => %{}})
    serve(engine, "GET /v1.57/images/fixture/json HTTP/1.1", response)
  end

  defp serve(engine, request_line, response, status \\ 200) do
    socket = EngineFixture.accept(engine)
    {head, "", _} = EngineFixture.read_request(socket)
    assert head =~ request_line

    :ok =
      :gen_tcp.send(
        socket,
        "HTTP/1.1 #{status} Fixture\r\nContent-Type: application/json\r\nContent-Length: #{byte_size(response)}\r\n\r\n" <>
          response
      )

    :ok = :gen_tcp.close(socket)
  end

  defp duplicate(address) do
    error = %Error{
      kind: :operation_failed,
      response: %Response{
        metadata: %{
          "status_code" => 400,
          "err" =>
            ~s(Failed creating instance: IP address "#{address}" already defined on another NIC)
        }
      }
    }

    {:error, error}
  end

  defp policy(name, id, ipam, internal?) do
    bridge = bridge(id)
    acl = bridge <> "-acl"
    subnet = ipam["Subnet"]
    [_, prefix] = String.split(subnet, "/")

    owner = %{
      (@prefix <> "owner") => "native",
      (@prefix <> "id") => id,
      (@prefix <> "request") => String.duplicate("d", 64)
    }

    config =
      Map.merge(owner, %{
        (@prefix <> "role") => "network",
        (@prefix <> "phase") => "ready",
        (@prefix <> "name") => name,
        (@prefix <> "created") => "2026-12-01T00:00:00Z",
        (@prefix <> "internal") => to_string(internal?),
        (@prefix <> "ipam") => Jason.encode!(%{"Driver" => "default", "Config" => [ipam]}),
        "ipv4.address" => "#{ipam["Gateway"]}/#{prefix}",
        "ipv4.routing" => "true",
        "ipv4.nat" => to_string(not internal?),
        "ipv6.address" => "none",
        "security.acls" => acl,
        "security.acls.default.ingress.action" => "reject",
        "security.acls.default.egress.action" => if(internal?, do: "reject", else: "allow")
      })

    config =
      if name == "primary",
        do: Map.put(config, "ipv4.dhcp.ranges", "10.81.0.1-10.81.0.15"),
        else: config

    network = %{
      "name" => bridge,
      "managed" => true,
      "type" => "bridge",
      "config" => config,
      "used_by" => ["/1.0/instances/existing?project=native"]
    }

    network_acl = %{
      "name" => acl,
      "config" => owner,
      "ingress" => [%{"action" => "allow", "source" => subnet, "state" => "enabled"}],
      "egress" =>
        if(internal?,
          do: [%{"action" => "allow", "destination" => subnet, "state" => "enabled"}],
          else: []
        )
    }

    {{bridge, network}, {acl, network_acl}}
  end

  defp stopped_static do
    %{
      "name" => "existing",
      "status" => "Stopped",
      "config" => %{},
      "expanded_devices" => %{
        "eth0" => %{
          "type" => "nic",
          "network" => bridge(@primary_id),
          "ipv4.address" => "10.81.0.3"
        }
      }
    }
  end

  defp bridge(id), do: "ocn-" <> binary_part(id, 0, 10)
  defp deadline, do: System.monotonic_time(:millisecond) + 4_000
end
