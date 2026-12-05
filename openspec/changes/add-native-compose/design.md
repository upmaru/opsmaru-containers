# Design

## Context

**Planning status.** Gate 2.3 failed on the Incus 7.0.1 Alpine reference appliance. Incus rejected a managed bridge in the network-isolated project. Decision 2 and its dependent network requirements need revision before implementation. The [spike evidence](../../../docs/native-compose-spike.md) records the observed behavior and the options to qualify on exOS.

See [proposal.md](proposal.md) and the change this builds on, [add-native-oci-engine](../add-native-oci-engine/design.md) (called "the native change" below; its decisions are cited as N1 to N15). The native change runs a container as an Incus OCI application container with the library's init shim as its entrypoint. It routes container-scoped requests per container, and leaves networks, volumes and events on the nested engine. Its non-goals included Compose, because Compose needs those.

```
docker compose (pinned 5.8.0)
   │  networks, volumes, containers, events
   ▼
opsmaru_containers ── select_engine/2 at network, volume and container create
   ├─ nested objects ──► dockerd in the engine instance (images and builds always)
   └─ native objects ──► native project (via opsmaru_incus)
        ├─ Docker network  ─► Incus managed bridge   ocn-<10 hex>
        ├─ Docker volume   ─► Incus custom volume    ocv-<12 hex>
        └─ Docker container ─► OCI instance           oc-<12 hex>
             /.opsmaru/init: process, mounts, DNS on 127.0.0.11,
                             health checks, restarts, attach socket
```

### What Compose needs

What Compose 5.8.0 sends was recorded by task 1.2 before any translation is written, by running the reference project against the nested engine through a recording proxy ([trace](../../../docs/native-compose-trace.md)). The design takes the following from it:

- `up`: list networks and volumes by `com.docker.compose.project` label, inspect each by name and create it on a 404, pull images, and create containers with **every** network in `NetworkingConfig.EndpointsConfig` and `HostConfig.NetworkMode` naming the first in sorted order. Compose sends no network connect. A service container's aliases are its container name, its service name and the file's aliases on that network; a `run` one-off gets only its container name. Named volumes arrive as `HostConfig.Binds` entries (`<project>_<name>:<path>:rw`), and image `VOLUME`s are left to the engine. Creates run on two connections at once. Without `-d`, `up` attaches to each container's output before starting it, then reads `GET /info` and subscribes to `/events` with `since` set, in the daemon's clock, to when `up` began, after its first start.
- `depends_on` conditions: `service_started` (start), `service_healthy` (inspect `State.Health.Status`) and `service_completed_successfully` (inspect `State.ExitCode`), all by polling inspect, including with `--wait`.
- `ps`, `logs`, `exec`, `stop`, `restart`, `kill`, `pause`, `rm`, `port` and `down` use container and network routes the native change or this one serves. `exec` sets `AttachStdin` even with `-T`. `down -v` removes containers with `v=1`, which removes their anonymous volumes, then named volumes with `force=1`.
- `run`: a one-off container with `AutoRemove`, stdin and, by default, a TTY, then attach with stdin, `wait?condition=removed`, and start.

### What Incus offers, from the documentation

These need a real-Incus check, which task 2 does:

- **Network zones cannot serve containers.** "The built-in DNS server supports only zone transfers through AXFR. It cannot be directly queried for DNS records." ([network zones](https://linuxcontainers.org/incus/docs/main/howto/network_zones/)). Containers would need a separate DNS server pulling the zone.
- **A bridge's dnsmasq** resolves instance names (first spike, task 1.8), not arbitrary aliases, and changing `raw.dnsmasq` restarts it.
- **`boot.autorestart`** "will attempt up to 10 restarts over a 1 minute period upon unexpected instance exit" ([instance options](https://linuxcontainers.org/incus/docs/main/reference/instance_options/)). That is neither Docker's backoff nor its `on-failure` count, and an OCI entrypoint's exit may not count as unexpected.
- **`boot.autostart`** unset restores the last state when the daemon starts.
- **Proxy devices** forward a host address and port into an instance, and with `nat=true` need a static NIC address.

## Goals / Non-Goals

**Goals:**

- The reference Compose projects (task 1) behave the same on nested and native under the pinned Compose: `up` with and without `-d` and `--wait`, `ps`, `logs -f`, `exec`, `run`, `restart`, `stop`, `port`, `down` and `down -v`, with service names resolving, health-gated start order, restart policies and published ports.
- Networks, volumes and containers of a native Compose project are ordinary Incus networks, custom volumes and instances in the native project.
- A host chooses the engine per network, volume and container, and can keep one Compose project in one engine.
- Never silently different: what native cannot honour is refused and named.

**Non-Goals:**

- Network drivers other than `bridge`; `host`, `container:<id>` network modes; swarm.
- Volume drivers and driver options; volume subpaths; volumes shared between engines.
- Native `docker cp`, `top`, `stats` and `update`.
- Historical native events.
- Moving networks, volumes or containers between engines.
- Forwarding published ports beyond the Incus host.

## Decisions

### 1. The host chooses the engine for networks and volumes too

`select_engine/2` (N3) is also called for `POST /networks/create` and `POST /volumes/create`, with the decoded body under `:body`. The same defaults apply: no callback, a non-object body, a failure or a late answer selects `nested`.

For `POST /containers/create`, the request map gains `:references`: the networks named in `HostConfig.NetworkMode` and `NetworkingConfig.EndpointsConfig`, and the volumes named in `HostConfig.Binds` and `Mounts`, each with the engine that owns it (`:nested`, `:native` or `:missing`). The library resolves them only when the host implements the callback.

A container may use only networks and volumes of its own engine, and a network connect may only join a container and a network of the same engine. A mismatch is a Docker-shaped 400 naming the object and its engine. `Native.eligibility/1` stays a body check. `Native.affinity/1` takes `:references` and returns the engine they require, or a conflict when they name both.

Names are unique across engines for networks and volumes, as N11 makes them for containers. A nested create checks native names first, and the reverse. The host serializes network and volume creates per target, as it does container creates.

- **Why:** Compose creates networks before any container, so the choice must be made where the host can see it: every Compose object carries `com.docker.compose.project`. A host that routes the project native at its first network can route each later create by affinity.
- **Rejected: following the container.** A network has no container when it is created.
- **Rejected: nested containers on native networks.** A container inside the engine instance cannot join an Incus bridge in another project.

### 2. A Docker network is an Incus managed bridge

`POST /networks/create` routed to native creates a managed `bridge` network in the native project. The project must have `features.networks=true`, which `Native.Target.new/3` checks.

- **Identity:** a 64-hex Docker ID from a CSPRNG. The Incus name is `ocn-` plus the first 10 hex characters, within Linux's 15-character interface name limit. Keys: `user.opsmaru.containers.role=network`, `.id`, `.name`, `.created`, `.labels`, `.options`, `.ipam` and `.internal`. Only networks with the role key are native networks.
- **Driver:** empty or `bridge`. Others are refused. `Attachable` and `Ingress` are accepted for `false`; `Scope` must be empty or `local`; `ConfigFrom` and `ConfigOnly` are refused when set; Compose sends `null` and `false`, and `IPAM: null` and `Options: null`, which are accepted.
- **IPAM:** driver `default` only. Without a config, `ipv4.address=auto` and Incus chooses the subnet; the chosen subnet and gateway are recorded in `.ipam` so inspect shows them. A config's `Subnet` and `Gateway` become `ipv4.address=<gateway>/<prefix>` (the first host address when no gateway is given), and `IPRange` becomes `ipv4.dhcp.ranges`. IPv6 follows the same rules when `EnableIPv6` is set, otherwise `ipv6.address=none`. `AuxiliaryAddresses` are recorded and excluded from allocation.
- **Internal:** `ipv4.nat=false`, `ipv6.nat=false`, and an egress ACL that allows only the bridge's own subnets, so the network has no outside connectivity.
- **Options:** `com.docker.network.driver.mtu` becomes `bridge.mtu`, and `com.docker.network.bridge.name` is refused. Every other `com.docker.network.*` option is refused, and other options are recorded and ignored, as dockerd's bridge driver ignores unknown ones.
- **Default network:** `bridge` and the native change's default network stay the nested engine's names. A native container with `NetworkMode` `default` or `bridge` still joins the native project's default network (N12) and gets no service DNS, as on Docker's default bridge.
- **Remove:** a network with any NIC device of a native instance is refused with dockerd's `error while removing network: network … has active endpoints` (403). Otherwise the Incus network is deleted. Prune removes native networks with no instances, applying `label` and `until`.
- **Listing and inspect** merge both engines, nested first, with the filters `driver`, `id`, `label`, `name`, `scope` and `type`. Inspect of a native network lists its containers with their endpoint IDs, MAC and addresses.

### 3. Endpoints and static addresses

Each network a native container joins is a `nic` device named `eth<n>` with `network=<incus-name>` and a static `ipv4.address` (and `ipv6.address` when enabled). The library chooses the address at create or connect: `IPAMConfig.IPv4Address` when given and inside the subnet, otherwise the lowest free address in the range, excluding the gateway, auxiliary addresses, current leases and the static addresses of every instance on the network. Addresses are kept for the life of the endpoint.

- **Why static:** service DNS records (decision 4) and `nat` proxies (decision 8) need an address that does not change when a container restarts. Docker changes it; Compose does not rely on that.
- Docker's endpoint ID (64 hex), aliases, `DriverOpts` and `Links` are recorded in `user.opsmaru.containers.endpoint.<network-id>`. `MacAddress` becomes the device's `hwaddr`. `Links` are refused.
- `POST /networks/{id}/connect` on a native container adds the device (live on a running instance), then pushes DNS records (decision 4). Disconnect removes both. `Force` on disconnect is accepted. Connecting a paused container gets dockerd's error.
- On a native create with more than one endpoint, the network named in `HostConfig.NetworkMode` is `eth0` and the others follow in `EndpointsConfig` order, which is recorded, so inspect returns the same order. Compose puts every network in the create body and never connects (task 1.2); connect serves `docker network connect`.
- **Allocation lock:** the host serializes creates, but not connects, so the library serializes each choice with its claim itself. It holds a `:global` lock per target and Incus network, as image handoffs are locked (N2), from reading the network's leases and static addresses until the NIC device is written by the instance create or the device add. A create with several endpoints takes its networks' locks in name order. A lock not acquired within the request's deadline answers 503. If Incus still refuses the device because another NIC on the network holds the address (a host on a node the lock does not reach), the library chooses again under the lock, at most three times, and then answers 503. Task 2.3 confirms that Incus refuses a duplicate static address on a managed bridge.

### 4. Service DNS: the shim answers on 127.0.0.11

Docker resolves, for a container on a user-defined network: the names, network aliases and short IDs of the containers on the networks it shares, and forwards everything else. Compose relies on this for its service names.

For a native container on at least one user-defined network, the shim runs a DNS responder on `127.0.0.11:53`, UDP and TCP, as Docker's embedded server does. It answers A and AAAA queries for names in `/.opsmaru/state/dns.json` (version 1: name to addresses, case-insensitive, with a TTL of 600 s as Docker uses) and PTR for those addresses. Every other query is forwarded, unchanged, to the resolvers the container had before (the bridge's dnsmasq, which also resolves instance names), or to `HostConfig.Dns` when set. Names with several containers answer with all their addresses, in random order.

The library computes each container's records from the endpoints of the networks it is on: each container's Docker name, its 12-hex short ID, and each alias of its endpoint on that network. It pushes the file:

- at create and before each start, as part of the existing pre-start step that closes SFTP sessions (N13);
- to every running container on a network after a create, connect, disconnect, rename or remove changes that network's members.

The shim re-reads the file when its modification time changes. A push to a running peer that fails is retried once and then logged, and never fails the request that caused it.

The responder is standard-library Go, like the rest of the shim, and parses only the message forms it answers. Malformed queries are dropped.

- **Rejected: Incus network zones.** Incus's built-in DNS server only serves zone transfers.
- **Rejected: `raw.dnsmasq` host records per bridge.** Every change restarts the bridge's dnsmasq, a container on two networks reads only one resolver, and aliases would not be scoped to the networks a container shares.
- **Rejected: naming instances after containers.** That covers container names but not aliases, and Docker names allow `_` and `.`, which Incus names do not.
- **Recorded difference:** Docker drops a stopped container from DNS. Natively its names keep resolving to its reserved address until it is removed or disconnected, because a container's own exit happens without the library.

### 5. Generated host files

Today a native container keeps its image's or Incus's `/etc/hosts`, `/etc/hostname` and `/etc/resolv.conf` (a recorded difference of the native change). In this change the library generates them as dockerd does, in the spec's new `files` field, and the shim bind-mounts them over the image's paths before starting the child:

- `/etc/hostname`: the spec hostname.
- `/etc/hosts`: localhost entries, the container's addresses with its hostname, and `HostConfig.ExtraHosts`, which therefore moves from refused to translated (`host-gateway` resolves to the default network's gateway).
- `/etc/resolv.conf`: `nameserver 127.0.0.11` and `options ndots:0` on a user-defined network, otherwise the resolvers Incus wrote, with `HostConfig.Dns`, `DnsSearch` and `DnsOptions` applied as dockerd applies them.

The files live under `/.opsmaru/state/` and are rewritten in place, so a running process sees changes after a connect or disconnect.

### 6. A Docker volume is an Incus custom volume

`POST /volumes/create` routed to native creates a custom volume of content type `filesystem` in the storage pool the host passes to `Native.Target.new/3` (`storage_pool`). The project must have `features.storage.volumes=true`.

- **Identity:** a Docker volume's name is its identity. The Incus name is `ocv-` plus 12 hex characters of a random ID, because Docker names allow characters Incus names may not. Keys: `user.opsmaru.containers.role=volume`, `.name`, `.created`, `.labels` and `.anonymous`.
- **Driver:** empty or `local`, with no `DriverOpts`. Anything else is refused. `ClusterVolumeSpec` is refused.
- **Create** of an existing native name returns it, as dockerd does for the `local` driver, unless the labels differ, which dockerd also accepts.
- **Remove** of a volume used by an instance gets dockerd's 409 `volume is in use`. `force` does not override that, as in dockerd.
- **Prune** removes unused native volumes: anonymous ones by default, all with `all=true`, filtered by `label`.
- **Listing and inspect** merge both engines, with `Mountpoint` reported as the volume's Incus path (`<pool>/custom/<project>_<name>`), `Scope: local` and no `UsageData`.
- **Anonymous volumes:** a volume mount without a source, a `Binds` entry with only a container path, and each image `VOLUME` path not covered by another mount create a native volume with a 64-hex name and `.anonymous=true`, as dockerd does. `RemoveVolumes` on container delete, and `--rm`, delete them. This removes the native change's recorded difference for image volumes.

### 7. Mounts and copy-up are done by the shim

Each volume mount becomes a `disk` device with `pool` and `source`, mounted by Incus at a staging path, `/.opsmaru/mnt/<n>`, not at its target. Before starting the child, the shim, for each entry of the spec's `mounts`, in order:

1. unless the mount sets `NoCopy`, populates the volume once, as dockerd's copy-up does. Several containers can start on one new volume at the same time, so the shim serializes on the volume itself. It opens (creating if missing) the marker file `.opsmaru-populated` at the volume's root and takes an exclusive `flock` on it, held across the check, the copy and the marker write:
   - if the marker says `done`, nothing is copied;
   - otherwise, if the volume holds nothing but the marker, the image's content at the target path is copied in, keeping ownership, mode, timestamps, extended attributes and symlinks, then synced, and the marker is written as `done` and synced;
   - otherwise (content written another way, or a copy interrupted by a crash, which is copied again over itself) the marker is written as `done` without copying, as dockerd does not copy into a volume that is not empty.

   A second container blocks on the lock until the first has finished, then sees `done` and starts on the complete volume;
2. bind-mounts the staging path over the target, creating the target directory if missing, read-only when `ReadOnly` is set;
3. for a tmpfs mount (`HostConfig.Tmpfs` or `Mounts` of type `tmpfs`), mounts a tmpfs with the size and mode;
4. mounts `/dev/shm` as a tmpfs of `ShmSize`, 64 MiB by default, as dockerd does. This removes the native change's `/dev/shm` difference.

Bind mounts mapped by `map_bind_source/2` stay Incus `disk` devices at their targets, as today.

- **Why the shim:** Incus mounts a disk device over its target, so the image's content there is hidden before any process could copy it. A staging path keeps it visible to the shim.
- **Cost:** `incus config show` lists volumes at `/.opsmaru/mnt/<n>`; the inspect `Mounts` shows Docker's view. The marker file is a recorded difference: a process listing the volume's root sees it.
- **Why a lock on the volume:** containers that share a volume share nothing else the shim can see, and the library starts no process that could coordinate them. A `flock` on a file in the shared filesystem is visible to every container that mounts it. Task 2.2 checks that it holds across two containers on idmapped mounts of one custom volume.
- **Gate (task 2.2):** an unprivileged OCI container's root must be able to bind-mount and mount tmpfs in its own mount namespace, and custom volumes must be idmapped so copied ownership is right inside.

### 8. Published ports are Incus proxy devices

Each binding in `HostConfig.PortBindings`, and each `ExposedPorts` entry under `PublishAllPorts`, becomes a `proxy` device `port-<proto>-<port>-<n>` with `bind=host`, `listen=<proto>:<HostIp or 0.0.0.0>:<HostPort>` and `connect=<proto>:127.0.0.1:<port>`. TCP and UDP are translated; SCTP is refused. An IPv6 `HostIp` listens on that address.

- **Ephemeral ports:** an empty or zero `HostPort` is chosen at start, as dockerd does, from the host's `ports` range passed to `Native.Target.new/3` (default 49153 to 60999, dockerd's), skipping ports used by any proxy device in the native project. The device is updated before the start. A host port range (`8000-8010`) takes the first free port in it.
- **Port lock:** starts run concurrently (Compose starts a scaled service's replicas at once), so the choice and its claim are made under a `:global` lock per target, held from reading the project's proxy devices until the chosen port is written to the device, and released before the Incus start. The next start then sees the port as used. A lock not acquired within the request's deadline answers 503.
- **Conflicts:** a start that fails because a listen address is in use gets dockerd's 500 `Bind for <ip>:<port> failed: port is already allocated`, and the container stays created.
- **Reporting:** inspect's `NetworkSettings.Ports` and `HostConfig.PortBindings`, listing's `Ports`, and `GET /containers/{id}/json` after start show the bound ports. The optional host callback `ports_changed(context, container_id, ports)` is called after a native start, stop, kill or remove, with the bound ports or `[]`. Its result does not change the response; a failure or a late answer is reported through telemetry. Macus forwards from macOS with it.
- **Source addresses:** a proxy without NAT shows connections as coming from `127.0.0.1`. With static addresses (decision 3), `nat=true` keeps the client address, as Docker's DNAT does. Task 2.5 decides which one is used; if `nat` cannot listen on a wildcard address, the non-NAT proxy is used and the source address is a recorded difference.

### 9. Health checks run in the shim

`Healthcheck` from the create body, merged over the image's as dockerd merges it, goes into the spec's `healthcheck` field: `test` (`NONE`, `CMD` or `CMD-SHELL`), `interval`, `timeout`, `retries`, `start_period` and `start_interval`, with Docker's defaults (30 s, 30 s, 3, 0, 5 s).

The shim runs each probe as `exec` mode does (N9): as the container's user, in its working directory, with its environment, `CMD-SHELL` through `/bin/sh -c`. It keeps Docker's state machine (`starting`, `healthy`, `unhealthy`, the failing streak, and probes during the start period that do not count), kills a probe at its timeout, and writes `/.opsmaru/state/health.json` atomically with the last five results (start, end, exit code, the first 4,096 bytes of output). Probes stop while the instance is frozen, and the state resets at each run.

- Inspect reports `State.Health` and `Config.Healthcheck`. Listing shows `Up 2 minutes (healthy)`, and the `health` filter is supported.
- Events report `health_status: healthy` and `health_status: unhealthy` (decision 12).
- This removes the native change's recorded difference for image health checks.

### 10. Restart policies run in the shim

`HostConfig.RestartPolicy` `always`, `unless-stopped` and `on-failure` with `MaximumRetryCount` go into the spec's `restart` field. When the child exits, the shim decides as dockerd's restart manager does:

- not after `init stop` (a Docker stop), which the shim records;
- `on-failure` only for a non-zero exit, and at most `MaximumRetryCount` times;
- with a delay that starts at 100 ms and doubles on each consecutive restart up to 1 minute, and resets when the child ran for 10 s or more.

During the delay, `run.json` (version 2) shows `restarting: true`. Each restart opens a new run, so logs, attach and wait keep telling runs apart.

**Exit history.** `run.json` holds only the current run, and a short-lived child can exit and restart several times between two reads (the delays start at 100 ms). So the shim also appends each finished run's exit record (run number, start and finish times, exit code, signal, `oom_killed`) to `/.opsmaru/state/exits.log`, one bounded record per line, and keeps the newest 256 by rewriting the file atomically when it passes 512. A reader keeps the last run number it has handled and reads every record after it. A wait answers from the awaited run's record whether or not later runs replaced `run.json`; the event stream emits `die` and `start` for each run it has not seen, in order. If the oldest kept record is newer than the reader's position, runs were lost to the bound. Docker has no such case, so the event stream emits the runs it has and reports the gap through telemetry. With a 100 ms first delay doubling, fewer than ten runs fit in a second, far under the bound. `RestartCount` is the number of restarts since the last Docker start. When the shim does not restart, it exits and Incus stops the instance, as today.

For restarts of the Incus host, `always` sets `boot.autostart=true`, `unless-stopped` leaves it unset (Incus restores the last state), and `no` and `on-failure` set it to `false`. Task 2.6 checks this against dockerd's behaviour when the daemon restarts.

- **Wait and attach** answer at the awaited run's exit record, from the exit history, whether or not the shim restarts. A wait on a container with a restart policy polls the exit history through the files API every second, because the instance stays running.
- **Rejected: Incus `boot.autorestart`.** Its fixed limit is not Docker's backoff or retry count, and an OCI entrypoint's exit may not count as unexpected.

### 11. Main-process stdin and TTY

`Tty`, `OpenStdin`, `AttachStdin` and `StdinOnce` move from refused to translated. With `Tty`, the shim starts the child on a pseudo-terminal; with `OpenStdin`, it keeps a pipe (or the terminal) for its stdin. It serves `/.opsmaru/state/attach.sock`, which relays the child's stdin, output and terminal size.

`POST /containers/{id}/attach` with stdin, and attach to a TTY container, run an Incus exec of `/.opsmaru/init attach` with the exec's TTY when the container has one. That process connects to the socket and relays the streams; `POST /containers/{id}/resize` reaches it through the Incus control channel, as exec resize does. Detach keys are handled by the library on the client stream, as dockerd does. `StdinOnce` closes the child's stdin when the first attach ends.

Output from a TTY container is also written to the log records as stdout, so `docker logs` works as it does for Docker's TTY containers.

**Attach before start.** `docker run -it` and `compose run` send attach, then start, then wait. An Incus exec needs a running instance, so the attach cannot reach the socket when it arrives. The library therefore:

1. answers the attach at once with the upgrade, as dockerd does, and registers it under `:global` by container ID, as attached exec is registered (N9). It reads up to 64 KiB of the client's stdin into a buffer and then stops reading, so the client's writes wait on the socket rather than being dropped;
2. at start, when an attach with stdin is registered for the container, pushes `/.opsmaru/state/start.json` (`{"await_attach": true}`) before the Incus start. The shim then prepares the child's terminal or pipes but does not `execve` the child until the first connection to the attach socket, or until 10 s have passed, after which it starts the child anyway and records `attach_timeout` in the run record. A start with no attach registered pushes `{"await_attach": false}`;
3. once the start has returned, opens the Incus exec of `/.opsmaru/init attach`, retrying while the instance is still starting, writes the buffered stdin and the client's terminal size, and then relays both ways.

Because the child has not run before the attach connects, no output is produced that the attach could miss, and stdin typed before the start reaches the child in order. `docker start -a -i` on an existing container takes the same path. An attach to a container that is already running connects straight to the socket and, as in Docker, sees only output from then on.

Container `resize` and attach with stdin move from refused to translated in the route table. `attach/ws` stays refused.

- **Why in this change:** a nested container cannot join a native project's networks (decision 1), so without this, `docker compose run`, which attaches stdin and by default a TTY, would have no engine to run in once a project is native. Zack chose to include it (2026-12-05).

### 12. Native events

`GET /events` starts the nested engine's stream first, as N11 does for listing, so dockerd validates the query. When the native project has containers, networks or volumes, a library-owned stream process (as attached exec uses, N9) merges it with native events:

| Native source | Docker event |
| --- | --- |
| `instance-created`, `instance-deleted` with the role key | container `create`, `destroy` |
| `instance-started` | container `start`, and network `connect` for each endpoint the first time |
| `instance-stopped` and `instance-shutdown`, with the run record | container `die` with `exitCode`, then `stop` when a Docker stop caused it |
| `instance-paused`, `instance-resumed` | `pause`, `unpause` |
| `instance-updated`, diffed against the stream's cache of the instance | `rename`, network `connect` and `disconnect` |
| `instance-exec` for the shim's modes | `exec_create`, `exec_start`, and `exec_die` from the exec record; `kill` from `init kill` |
| `network-created`, `network-deleted` with the role key | network `create`, `destroy` |
| `storage-volume-created`, `storage-volume-deleted` with the role key | volume `create`, `destroy`; `mount` and `unmount` at start and stop |
| the exit history and health record, polled every second for running containers that have a restart policy or a health check | `die`, `start` and `restart` for in-instance restarts; `health_status` |

Filters `type`, `container`, `event`, `label`, `network`, `volume` and `image` apply to both. Any other filter is refused with a Docker-shaped 400 while native objects exist. Events from the two sources are written in the order they arrive.

- **Replay window:** Compose subscribes after its first start, with `since` set to when `up` began, so it needs the events in between (task 1.2). Incus keeps no history, so the events must be collected before anyone subscribes:
  - **Collector:** one process per target, registered under `:global` by target as attached exec is (N9), subscribed to the native project's Incus events. It translates them with the table above and keeps those of the last 60 seconds.
  - **Start:** a native container create or start, or a native network or volume create, ensures the collector is running and subscribed before it calls Incus, so that request's own events are kept. `GET /events` ensures it too.
  - **Lifetime:** the collector is not linked to the request that started it. It stops after 60 seconds with no running native instance and no open event stream; the next request of the list above starts a new one.
  - **Replay:** an event stream reads the collector's window, then follows it. A `since` inside the window replays the kept native events, merged with nested history by time. Native and nested times both come from the Incus host's clock.
  - **Host restart:** the window is lost when the collector's node stops, as the native change's attached execs are.
- **Recorded differences:** `since` and `until` older than the replay window, or older than the collector's start, replay nested history only, because Incus keeps no event history. Polled events arrive up to a second late and carry the time they were read.

### 13. Shim spec version 2

`spec.json` gains `files`, `mounts`, `dns`, `healthcheck`, `restart`, `tty` and `open_stdin`, and becomes version 2. `run.json` gains `restarting`, `restart_count` and `attach_timeout`, and the shim adds `exits.log` (decision 10) and reads `start.json` (decision 11). The shim refuses a spec version it does not know. The library writes version 2 for new containers and keeps reading version 1 run records, so containers created by the native change keep working with their own shim (N4: a container keeps its shim for life). The README's digests and `check:init` cover the new build.

### 14. Translation table

`priv/docker/native-create.json` changes class for these fields, each with its translation:

| Field | Was | Becomes |
| --- | --- | --- |
| `NetworkingConfig.EndpointsConfig`, `HostConfig.NetworkMode` naming a user network | refused | decision 3 |
| `HostConfig.ExtraHosts` | refused | decision 5 |
| `HostConfig.DnsOptions` | refused | decision 5 |
| `Mounts` of type `volume` and `tmpfs`, `HostConfig.Tmpfs`, `Volumes` | refused | decisions 6 and 7 |
| `HostConfig.ShmSize` | ignored | decision 7 |
| `HostConfig.PortBindings`, `PublishAllPorts` | refused | decision 8 |
| `Healthcheck` | ignored | decision 9 |
| `HostConfig.RestartPolicy` | `no` only | decision 10 |
| `Tty`, `OpenStdin`, `AttachStdin`, `StdinOnce` | refused | decision 11 |

`HostConfig.VolumesFrom`, `Links`, `Privileged`, `CapAdd`, `Devices` and the other refusals stay refused. `Mounts` of type `volume` with `VolumeOptions.Subpath` or a non-`local` `DriverConfig` are refused.

The recorded differences lose `hostname files`, `image health checks`, `image volumes` and `/dev/shm`, and gain: stopped containers still resolve (decision 4), volume marker files (decision 7), proxied source addresses if `nat` is not used (decision 8), and event history and polling (decision 12).

### 15. Routes and evidence

The network routes, the volume routes and `GET /events` gain the `native` field of N15, and `mix docker.reference` requires it on them. Each serves both engines: the object resolves to its engine by ID, unique prefix or name, as containers do.

Evidence follows N15:

- **Fixture:** translation against the scripted Incus backend, and shim unit tests for DNS answers, mounts, health checks and restarts.
- **Real Incus:** the workflows against isolated Incus 7.0.1 with `instance_oci`.
- **Differential:** the reference Compose projects (task 1) run with the pinned Compose against a nested-only and a native-only host listener, comparing exit codes, `compose ps` and `port` output, service output, DNS answers from inside the services, health and restart timelines, and `down -v` cleanup, normalising IDs, addresses, generated subnets and the recorded differences.
- **Consumer:** Macus acceptance.

## Risks / Trade-offs

- **[The shim grows]** → It now mounts, serves DNS, runs probes and restarts its child. Each is a mode or a loop in the same binary, unit-tested, and the spike gates each before translation starts. A shim bug is still a container bug, as before.
- **[DNS records are pushed, not served live]** → A peer that is offline when its network changes gets its records at its next start; a failed push to a running peer leaves its records stale until the next change or start. The push is retried once and logged.
- **[Fan-out writes]** → A membership change writes one file per running container on the network. Compose projects are small; the cost is one files API call each.
- **[Addresses held while stopped]** → Static addresses mean a network's address range bounds its containers, stopped ones included, as on Docker only for running ones.
- **[Port ranges are the host's]** → The library sees only the native project's proxy devices. Ports bound by other processes on the Incus host show up as a failed start, not before.
- **[Allocation across nodes]** → Address and port locks are `:global`, so they hold across connected nodes. Unconnected nodes behind one target rely on Incus refusing a duplicate static address, and see a duplicate ephemeral port as a port-allocated start, as they already need shared serialization for creates (N11).
- **[Polling for in-instance changes]** → Restarts and health changes inside a running instance are visible only by reading the shim's records, once a second per container and only while an event stream or a wait needs them. File reads emit `instance-file-retrieved` events (the native change's risks), which the event stream filters out.
- **[Cross-engine projects]** → Engine affinity refuses a Compose project that mixes engines. A host whose policy can send one service nested and another native gets a clear refusal, not a broken project.
- **[More Incus objects]** → Each Compose network is a Linux bridge and each volume a dataset in the guest. `docker network prune` and `volume prune` clean them as on Docker.

## Open Questions

- Whether `nat=true` proxies can listen on a wildcard address (task 2.5).

## Planning history

- **2026-12-05, this design:** written after Zack asked whether Compose could also run natively, on top of the native change as of PR #11 (`0248626`). Not yet qualified: task 2 gates translation.
- **2026-12-05:** Zack chose to include main-process stdin and TTY (decision 11).
- **2026-12-05, review:** address and ephemeral port choices are locked with their claims (decisions 3 and 8), and concurrent connects and starts are tested.
- **2026-12-05, task 1.2:** corrected from the [Compose trace](../../../docs/native-compose-trace.md): no network connect (decision 3's `eth0`), Compose's network create defaults (decision 2), and a 60-second native event replay window (decision 12).
