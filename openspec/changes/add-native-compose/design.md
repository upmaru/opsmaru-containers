# Design

## Context

**Planning status.** The Alpine probe established that Incus refuses a project-owned Linux bridge. The exOS LTS follow-up verified host-owned managed bridges, project attachment allowlists, an IPv4 ACL with explicit same-subnet rules, and live address activation by a mapped-root OCI fixture. Decision 2 adopts that network model. The production shim passed the IPv4 activation gate. The service DNS and shifted-volume copy-up probes passed on exOS LTS. The remaining [qualification tasks](tasks.md#2-qualification-spike) stay open. The [spike evidence](../../../docs/native-compose-spike.md) records the controls and limits.

See [proposal.md](proposal.md) and the change this builds on, [add-native-oci-engine](../add-native-oci-engine/design.md) (called "the native change" below; its decisions are cited as N1 to N15). The native change runs a container as an Incus OCI application container with the library's init shim as its entrypoint. It routes container-scoped requests per container, and leaves networks, volumes and events on the nested engine. Its non-goals included Compose, because Compose needs those.

```
docker compose (pinned 5.8.0)
   │  networks, volumes, containers, events
   ▼
opsmaru_containers ── select_engine/2 at network, volume and container create
   ├─ nested objects ──► dockerd in the engine instance (images and builds always)
   └─ native objects ──► Incus via opsmaru_incus
        ├─ default network project ─► owned managed bridge and ACL
        └─ restricted workload project
             ├─ Docker volume ─► Incus custom volume    ocv-<12 hex>
             └─ Docker container ─► OCI instance         oc-<12 hex>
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
- Native Compose networks use managed Linux bridges and Incus ACLs in the appliance registry, with support qualified per address family. Containers and custom volumes belong to the restricted workload project.
- A host chooses the engine per network, volume and container, and can keep one Compose project in one engine.
- Never silently different: what native cannot honour is refused and named.

**Non-Goals:**

- Additional network drivers, swarm and the `host` and `container:<id>` network modes.
- Volume drivers and driver options; volume subpaths; volumes shared between engines.
- Native `docker cp`, `top`, `stats` and `update`.
- Historical native events.
- Moving networks, volumes or containers between engines.
- Forwarding published ports beyond the Incus host.

## Decisions

### 1. The host chooses the engine for networks and volumes too

`select_engine/2` (N3) is also called for `POST /networks/create` and `POST /volumes/create`, with the decoded body under `:body`. The same defaults apply: no callback, a non-object body, a failure or a late answer selects `nested`.

An optional trusted per-request placement map constrains all three Compose-labelled creates before engine selection. It maps exact Compose project names to their required engine. An unlisted project uses nested unless the host implements `place_compose/3`. For a valid labelled create, that optional callback receives the admitted context, exact project name and absolute selection deadline before any backend create. It runs in the requesting process so the host can commit placement under the same lock that serializes its creates. The host must honor the deadline. The library adds a successful choice to the request-local context and applies the retained placement checks. An explicit Docker refusal is returned as an error. A raised, malformed or late result returns a 503. A retained native project requires an available native route and a successful native selection. An unavailable route, a failing or late selector, unsupported options, or conflicting references refuse the request before either engine receives a create. Nested placement keeps the existing bind and reference checks. Hosts supply the map from their own verified placement state, and the library does not discover or persist that state. Ordinary requests without the Compose project label retain the existing selector and defaults.

For `POST /containers/create`, the request map gains `:references`: the networks named in `HostConfig.NetworkMode` and `NetworkingConfig.EndpointsConfig`, and the volumes named in `HostConfig.Binds` and `Mounts`, each with the engine that owns it (`:nested`, `:native` or `:missing`). The library resolves them when the host implements the callback or supplies placement for the Compose project.

A container may use only networks and volumes of its own engine, and a network connect may only join a container and a network of the same engine. A mismatch is a Docker-shaped 400 naming the object and its engine. `Native.eligibility/1` stays a body check. `Native.affinity/1` takes `:references` and returns the engine they require, or a conflict when they name both.

Names are unique across engines for networks and volumes, as N11 makes them for containers. A nested create checks native names first, and the reverse. The host serializes network and volume creates per target, as it does container creates.

- **Why:** Compose creates networks before any container, so the choice must be made where the host can see it: every Compose object carries `com.docker.compose.project`. A host that routes the project native at its first network can route each later create by affinity.
- **Rejected: following the container.** A network has no container when it is created.
- **Rejected: nested containers on native networks.** A container inside the engine instance cannot join an Incus bridge in another project.

### 2. An exOS Docker network is an Incus-managed Linux bridge

A native network uses one ordinary Incus `bridge` in the appliance's `default` network project. The workload project uses `features.networks=false`, `restricted=true`, `restricted.devices.nic=managed` and an explicit `restricted.networks.access` allowlist. The workload project owns its instances, images, profiles and volumes. This works with the exOS LTS Linux bridge backend and requires no OVN. Keep the existing primary inherited bridge available through the host's existing policy.

- **Registry authority:** The host opts in by supplying trusted `opsmaru_incus` access to the default network registry on the same backend as the configured restricted workload project. It establishes that project's identity and prerequisites. An existing target without registry access keeps its single-container behavior. Native network create on such a target returns a Docker-shaped unavailable error.
- **Identity and ownership:** The Docker ID is 64 random hex characters. The Incus name is `ocn-` plus the first 10 hex characters, within Linux's interface name limit. Bridge metadata stores the role, Docker ID, name, labels, options, IPAM, internal flag, creation time, and owning workload project under `user.opsmaru.containers.*`. An associated ACL carries the same owner and Docker network ID. Match registry, owner and resource identity on every lookup, mutation and event. A prefix or label alone confers no ownership.
- **Driver and options:** Support `bridge` with `default` IPAM, and preserve the Compose defaults for absent or null fields. Require local scope. Refuse `Attachable`, `Ingress`, `ConfigFrom` and `ConfigOnly` when enabled. `com.docker.network.driver.mtu` becomes `bridge.mtu`. Refuse arbitrary bridge names and other unsupported `com.docker.network.*` options. Record and ignore unknown options outside that namespace as dockerd does.
- **IPAM:** Without a request, Incus chooses the IPv4 subnet using `ipv4.address=auto`. Otherwise use the requested IPv4 subnet and gateway, or the first host address if the gateway is omitted. When `EnableIPv6` is set, apply the same family-specific configuration to `ipv6.address` and IPv6 IPAM. Otherwise set `ipv6.address=none`. Record selected subnets and gateways for inspect. Map `IPRange` to the corresponding DHCP ranges and reserve `AuxiliaryAddresses` during allocation.
- **Ordinary ACL:** Keep routing and NAT enabled. Before granting workload-project access, attach an owned managed-bridge ACL with same-subnet ingress allowed, default ingress reject and default egress allow. The exOS LTS control observed fresh cross-bridge TCP reachability with NAT alone. With this ingress ACL on both owned bridges, fresh direct connections between them were refused and same-bridge TCP and managed DNS continued. This qualifies a boundary between owned Compose bridges. The inherited bridge and other unmanaged destinations keep their existing policies. A separate exOS LTS control verified ordinary outbound HTTPS and internal refusal against the same fixed external endpoint.
- **Internal ACL:** Leave routing on for each enabled family and disable its NAT. Before granting project access, attach a managed bridge ACL with default reject in both directions. Allow ingress from and egress to the bridge's own subnet for each enabled family. Preserve same-bridge traffic and Incus baseline services, such as bridge-local DNS and DHCP, while denying new directly routed traffic to and from other subnets. On exOS LTS, an empty default-reject ACL also rejected same-bridge IPv4 TCP. The [measured IPv4 controls](../../../docs/native-compose-spike.md#ipv4-acl-and-running-oci-nic-activation) used a second disposable subnet as the egress destination. Qualify external egress, source-address filtering and ordinary bridge isolation before enabling native Compose for the relevant backend and address family.
- **IPv6 enablement:** Retain native IPv6 IPAM and endpoints in the design. The current exOS ACL and shim gates cover IPv4. Keep dual-stack projects on the nested engine until IPv6 address assignment, live activation, same-bridge traffic, DNS, neighbor discovery and routed ACL behavior are verified on the intended backend. If the host explicitly selects native on an unqualified backend, return Docker-shaped unavailability before mutation so the project stays in one engine.
- **Registry lifecycle:** Set up an owned bridge, its policy and its exact allowlist entry before returning the Docker network. Serialize changes affecting the same registry and workload project. Merge allowlist changes with its current value under Incus's concurrency preconditions so unrelated entries survive. On partial or uncertain success, observe current objects, policy, attachment and ownership before retry or cleanup. Removing or pruning an unused network removes only its allowlist entry and owned bridge and ACL. Check all attached endpoints before deleting any resource and return dockerd's active-endpoints error when in use. Preserve any artifact whose owner or references cannot be confirmed. Reconcile partial creates and removals from Incus metadata without a separate database.
- **Default network, listing and inspect:** The built-in Docker names stay with the nested engine. A native container using default or bridge mode still joins the existing inherited default network without user-network DNS. Merged network listing, resolution and event collection filter the registry by owner. Native inspect reports the configured endpoints and applies the existing Docker filters.

### 3. Endpoints and static addresses

Record each endpoint as an Incus NIC named `eth<n>` with `network=<incus-name>` and the assigned static IPv4 and, when enabled, IPv6 addresses. Keep each address until disconnect or removal. Choose a valid requested address or the lowest free address in each configured range, excluding its gateway, auxiliary addresses, current leases and reserved static addresses. Capture each prefix from the actual managed bridge. Set `security.ipv4_filtering=true` on managed IPv4 endpoints with an assigned static address. Check the owned bridge's current policy before enabling attachment, including older registry objects. Record the Docker endpoint ID, aliases and supported driver options on the instance. Map a requested MAC to Incus `hwaddr`. Links remain refused.

The network selected in `HostConfig.NetworkMode` is `eth0`; the other endpoints follow the recorded `EndpointsConfig` order. Compose sends these endpoints at create and does not connect them individually. Incus provisions pre-start devices. A connect to a running instance reserves the address and attaches a secondary NIC. It completes only after successful live activation, then publishes endpoint metadata and updates DNS. Disconnect removes the device, address and connected route. A paused container keeps dockerd's connect error.

- **Live activation, IPv4 slice:** After the host confirms the device and assigned address in Incus state, an Incus exec of the pinned `/.opsmaru/init` submits the activation request to the existing mode-0600 socket owned by root inside the guest namespace. Appliance authorization belongs to the host's Incus control path. The Unix socket's guest-root permissions do not distinguish another process running as the same guest UID. The already-running foreground shim validates the exact secondary interface name (`eth1` or higher), its presence and a single assigned IPv4 address with a non-default prefix. It rejects a primary interface, malformed values, or a conflicting configured address before changing the interface. It uses its existing namespace authority to bring up that link and set its address and connected route. The request carries no gateway or route input. Other interfaces, routes, identities and privileges stay untouched. An exact already-applied request succeeds without replacing unrelated state. A denied request from an ordinary non-root workload makes no change. IPv6 live activation has its own acceptance gate and must preserve the same endpoint, routing and authority boundaries.
- **Failure handling:** The caller reconciles a partial or uncertain attachment or activation from the device and interface state before retry or removal. It reports a failed activation as an unsuccessful connect, with no successful endpoint record, DNS publication or connect event. It removes its own unused device on a definite failed activation when it can verify identity. Existing shim versions without this mode remain usable but refuse live connect before adding a NIC.
- **Allocation lock:** Serialize each choice with its claim per registry and network, from reading leases and static addresses until the device is written. A create with several endpoints takes locks in name order. If the deadline expires, answer 503. If Incus rejects a duplicate address for an automatic allocation, choose again under the lock within the request deadline and a three-attempt limit. A requested address stays fixed and a conflicting request fails.
- **Qualification gate:** The mapped-root fixture demonstrated the system calls with `CAP_NET_ADMIN`. Use the packaged production shim, its existing socket and an ordinary non-root workload for tasks 2.3a and 2.3b. A secondary NIC must start down without an address, become usable both ways over source-bound IPv4 TCP, and be removed without restarting the shim or workload. Record their exact PIDs and the primary address and default route before and after. Confirm no authority is added and record the verified binary digest. Gate any later Docker route exposure on the required authorization of workload root, whose same-UID access is outside this fixture result.

### 4. Service DNS: the shim answers on 127.0.0.11

Docker resolves, for a container on a user-defined network: the names, network aliases and short IDs of the containers on the networks it shares, and forwards everything else. Compose relies on this for its service names.

For a native container on at least one user-defined network, the shim runs a DNS responder on `127.0.0.11:53`, UDP and TCP, as Docker's embedded server does. It answers A and AAAA queries for names in `/.opsmaru/state/dns.json` (version 1: name to addresses, case-insensitive, with a TTL of 600 s as Docker uses) and PTR for those addresses. Every other query is forwarded, unchanged, to the resolvers the container had before (the bridge's dnsmasq, which also resolves instance names), or to `HostConfig.Dns` when set. Names with several containers answer with all their addresses, in random order.

The library computes each container's records from the endpoints of the networks it is on: each container's Docker name, its 12-hex short ID, and each alias of its endpoint on that network. It pushes the file:

- at create and before each start, as part of the existing pre-start step that closes SFTP sessions (N13). A start holds that recipient's DNS lock until it confirms the new run and checks its running DNS records against current peers. This includes changes present in that inventory even if their own refresh expired waiting for the lock. An unconfirmed final publication reports that the container started and its DNS update could not be confirmed;
- before Docker unpause, after checking the owned instance is still frozen and before resuming it;
- to every running container on a network after a create, connect, disconnect, rename or remove changes that network's members.

The shim re-reads the file when its identity, size or modification time changes. A push to a running peer that fails is retried once and then logged, and never fails the request that caused it.

The responder is standard-library Go, like the rest of the shim, and parses only the message forms it answers. Malformed queries are dropped.

- **Rejected: Incus network zones.** Incus's built-in DNS server only serves zone transfers.
- **Rejected: `raw.dnsmasq` host records per bridge.** Every change restarts the bridge's dnsmasq, a container on two networks reads only one resolver, and aliases would not be scoped to the networks a container shares.
- **Rejected: naming instances after containers.** That covers container names but not aliases, and Docker names allow `_` and `.`, which Incus names do not.
- **Recorded difference:** Docker drops a stopped container from DNS. Natively its names keep resolving to its reserved address until it is removed or disconnected, because a container's own exit happens without the library.

### 5. Generated host files

Today a native container keeps its image's or Incus's `/etc/hosts`, `/etc/hostname` and `/etc/resolv.conf` (a recorded difference of the native change). In this change the library generates them as dockerd does, in the spec's new `files` field, and the shim bind-mounts them over the image's paths before starting the child:

- `/etc/hostname`: the spec hostname.
- `/etc/hosts`: localhost entries, the container's verified managed-network addresses with its hostname, and `HostConfig.ExtraHosts`. The trusted native target supplies the IPv4 address of the inherited default bridge for `host-gateway`. A missing address refuses the alias before container creation.
- `/etc/resolv.conf`: `nameserver 127.0.0.11` and `options ndots:0` on a user-defined network, otherwise the resolvers Incus wrote, with `HostConfig.Dns`, `DnsSearch` and `DnsOptions` applied as dockerd applies them.

The files live under `/.opsmaru/state/`. Generated host files and custom resolver options require a qualified shim and a managed network. Live membership changes for a container with generated files remain gated until in-place updates are verified.

### 6. A Docker volume is an Incus custom volume

`POST /volumes/create` routed to native creates a custom volume of content type `filesystem` in the storage pool the host passes to `Native.Target.new/3` (`storage_pool`). The project must have `features.storage.volumes=true`. For the qualified exOS LTS ZFS path, set `security.shifted=true` on the custom volume so Incus can mount it for containers with different UID/GID maps.

- **Identity:** a Docker volume's name is its identity. The Incus name is `ocv-` plus the first 12 hex characters of SHA-256 over the exact Docker name within its project and pool. The database's unique volume name gives concurrent native creates one backing object. Verify the complete stored Docker name and ownership before accepting any lookup. Refuse a foreign object or truncated-hash collision with 409. After an uncertain create, read that exact key once and require positive driver-backed usage from the scoped volume state. Incus can expose the metadata row while the driver is still creating the backing. A missing or mismatched identity or absent backing evidence leaves the request unconfirmed. Never replay the create or try another key within that request. Keys: `user.opsmaru.containers.role=volume`, `.name`, `.created`, `.labels`, `.anonymous` and `.volume_layout=split` for newly created volumes.
- **Driver:** empty or `local`, with no `DriverOpts`. Anything else is refused. `ClusterVolumeSpec` is refused.
- **Create** of an existing native name returns it, as dockerd does for the `local` driver, including when the caller supplies different labels. It keeps the existing volume's labels.
- **Remove** of a volume used by an instance gets dockerd's 409 `volume is in use`. `force` does not override that, as in dockerd.
- **Prune** removes unused native volumes: anonymous ones by default, all with `all=true`, filtered by `label`. Preserve dockerd's all-volume default for API versions before 1.42.
- **Listing and inspect** merge both engines, with `Mountpoint` reported as the volume's Incus path (`<pool>/custom/<project>_<name>/data` for the split layout and the original root for existing volumes), `Scope: local` and no `UsageData`.
- **Anonymous volumes:** a volume mount without a source, a `Binds` entry with only a container path, and each image `VOLUME` path not covered by another mount create a native volume with a 64-hex name and `.anonymous=true`, as dockerd does. `RemoveVolumes` on container delete, and `--rm`, delete them. This removes the native change's recorded difference for image volumes.

### 7. Mounts and copy-up are done by the shim

Each volume mount becomes a `disk` device with `pool` and `source`, mounted by Incus at a staging path, `/.opsmaru/mnt/<n>`, not at its target. The library supplies `layout: "split"` in V2 mount entries only when owned Incus volume metadata declares that layout. The data directory sits alongside the marker and the private copy stage on the same filesystem. Existing volumes without that metadata still use the original root, and the shim refuses unknown layout values or unexpected entries in a split storage root without moving or deleting data. Before starting the child, the shim, for each entry of the spec's `mounts`, in order:

1. takes an exclusive `flock` on the shared volume's `.opsmaru-populated` marker inode and holds it across inspection, copying and publication. Several containers can start with one volume and every participating shim observes the marker under this lock.
   - A `done` marker permits attachment without copying. If the marker is empty and the data directory already has user entries, copy-up leaves those entries intact and marks the volume `done`. `NoCopy` permits a volume with an empty marker without populating it or marking it `done`.
   - For an unclaimed empty volume, the shim syncs a `staging` marker with the copy owner and a private directory name before it creates that directory. The owner is derived from the exact resolved image identity and target path. The shim copies and syncs the image's contents in that directory, keeping ownership, mode, timestamps, extended attributes and symlinks. Only a retry for the same owner can recreate interrupted private staging.
   - Before exposing any copied paths, the shim verifies the data directory is still empty and the copy-up entries are intact and syncs a `publishing` marker. It then moves the staged entries without replacing existing paths, syncs the result and writes and syncs `done`. An interrupted publication or malformed marker prevents startup and preserves all bytes for inspection. `NoCopy` and contenders from another image cannot bypass an incomplete marker.

   A second container waits on the lock while the first copies. After a successful publication it sees `done` and uses the complete volume;
2. bind-mounts the held data directory over the target (the staging root for legacy volumes), creating the target directory if missing, read-only when `ReadOnly` is set;
3. for a tmpfs mount (`HostConfig.Tmpfs` or `Mounts` of type `tmpfs`), mounts a tmpfs with the size and mode;
4. mounts `/dev/shm` as a tmpfs of `ShmSize`, 64 MiB by default, as dockerd does. This removes the native change's `/dev/shm` difference.

Bind mounts mapped by `map_bind_source/2` stay Incus `disk` devices at their targets, as today.

- **Why the shim:** Incus mounts a disk device over its target, so the image's content there is hidden before any process could copy it. A staging path keeps it visible to the shim.
- **Cost:** `incus config show` lists volumes at `/.opsmaru/mnt/<n>`; the inspect `Mounts` shows Docker's view. The workload target of a split volume contains only workload data, so an empty source can be initialized by applications such as PostgreSQL. Legacy targets still expose their original marker. The private stage is removed after a completed copy and kept for inspection after a failed publication.
- **Why a lock on the volume:** containers that share a volume share nothing else the shim can see, and the library starts no process that could coordinate them. A `flock` on a file in the shared filesystem is visible to every container that mounts it. Task 2.2 checks that it holds across two containers on idmapped mounts of one custom volume.
- **Gate (task 2.2):** an unprivileged OCI container's root must be able to bind-mount and mount tmpfs in its own mount namespace, and custom volumes must be idmapped so copied ownership is right inside.

### 8. Published ports are Incus proxy devices

Each binding in `HostConfig.PortBindings`, and each `ExposedPorts` entry under `PublishAllPorts`, becomes a `proxy` device `port-<proto>-<port>-<n>` with `bind=host`, `listen=<proto>:<HostIp or 0.0.0.0>:<HostPort>` and `connect=<proto>:127.0.0.1:<port>`. TCP and UDP are translated; SCTP is refused. An IPv6 `HostIp` listens on that address.

- **Ephemeral ports:** an empty or zero `HostPort` is chosen at start, as dockerd does, from the host's `ports` range passed to `Native.Target.new/3` (default 49153 to 60999, dockerd's), skipping ports used by any proxy device in the native project. The device is updated before the start. A host port range (`8000-8010`) takes the first free port in it.
- **Port lock:** starts run concurrently (Compose starts a scaled service's replicas at once), so the choice and its claim are made under a `:global` lock per target, held from reading the project's proxy devices until the chosen port is written to the device, and released before the Incus start. The next start then sees the port as used. A lock not acquired within the request's deadline answers 503.
- **Conflicts:** a start that fails because a listen address is in use gets dockerd's 500 `Bind for <ip>:<port> failed: port is already allocated`, and the container stays created.
- **Reporting:** inspect's `NetworkSettings.Ports` and `HostConfig.PortBindings`, listing's `Ports`, and `GET /containers/{id}/json` after start show the bound ports. The optional host callback `ports_changed(context, container_id, ports)` is called after a native start, stop, kill or remove, with the bound ports or `[]`. Its result does not change the response; a failure or a late answer is reported through telemetry. Macus forwards from macOS with it.
- **IPv4 proxy mode:** use non-NAT so Incus claims the host socket and rejects an occupied listener. The [exOS LTS port probe](../../../docs/native-compose-spike.md#published-ipv4-ports) verified TCP, UDP, a pre-start listener update and a duplicate TCP bind. Concrete and wildcard NAT preserved the peer address but allowed redirection over a port already bound by a host proxy. The receiver behind a non-NAT proxy sees the proxy's loopback address. Record the source-address difference from Docker.

### 9. Health checks run in the shim

`Healthcheck` from the create body, merged over the image's as dockerd merges it, goes into the spec's `healthcheck` field: `test` (`NONE`, `CMD` or `CMD-SHELL`), `interval`, `timeout`, `retries`, `start_period` and `start_interval`, with Docker's defaults (30 s, 30 s, 3, 0, 5 s).

The shim runs each probe as `exec` mode does (N9): as the container's user, in its working directory, with its environment, `CMD-SHELL` through `/bin/sh -c`. It keeps Docker's state machine (`starting`, `healthy`, `unhealthy`, the failing streak, and probes during the start period that do not count), kills a probe at its timeout, and writes `/.opsmaru/state/health.json` atomically with the last five results (start, end, exit code, the first 4,096 bytes of output). Probes stop while the instance is frozen, and the state resets at each run.

- Inspect reports `State.Health` and `Config.Healthcheck`. Inspection and listing report the initial `starting` health while a configured active workload has no verified probe state, or when a verified child has already exited before its first health sample. A never-started or unconfigured container has no health object in inspect. Listing shows `Up 2 minutes (healthy)` for a proven healthy probe, and the `health` filter uses verified evidence.
- Events report `health_status: healthy` and `health_status: unhealthy` (decision 12).
- This removes the native change's recorded difference for image health checks.

### 10. Restart policies run in the shim

`HostConfig.RestartPolicy` `always`, `unless-stopped` and `on-failure` with `MaximumRetryCount` go into the spec's `restart` field. When the child exits, the shim decides as dockerd's restart manager does:

- not after `init stop` (a Docker stop), which the shim records;
- `on-failure` only for a non-zero exit, and at most `MaximumRetryCount` times;
- with a delay that starts at 100 ms and doubles on each consecutive restart up to 1 minute, and resets when the child ran for 10 s or more.

During the delay, `run.json` (version 2) shows `restarting: true`. Each restart opens a new run, so logs, attach and wait keep telling runs apart.

**Exit history.** `run.json` holds only the current run, and a short-lived child can exit and restart several times between two reads (the delays start at 100 ms). So the shim also appends each finished run's exit record (run number, start and finish times, exit code, signal, `oom_killed`) to `/.opsmaru/state/exits.log`, one bounded record per line, and keeps the newest 256 by rewriting the file atomically when it passes 512. A reader keeps the last run number it has handled and reads every record after it. A wait answers from the awaited run's record whether or not later runs replaced `run.json`; after its first verified sample the event stream uses contiguous records to emit `die` and `start` in run order, even when several runs finish between samples. If the oldest kept record is newer than the reader's position, runs were lost to the bound. Docker has no such case, so the event stream emits the runs it has and reports the gap through telemetry. With a 100 ms first delay doubling, fewer than ten runs fit in a second, far under the bound. `RestartCount` is the number of restarts since the last Docker start. When the shim does not restart, it exits and Incus stops the instance, as today.

For restarts of the Incus host, a created `always` container starts with `boot.autostart=false` and switches to `true` after its first successful Docker start. A later Docker stop preserves that setting. Incus would otherwise start a never-started instance during host recovery, which Docker does not. `unless-stopped` leaves `boot.autostart` unset so Incus restores the last running state. `no` and `on-failure` set it to `false`. The [daemon restart probe](../../../docs/native-compose-spike.md#daemon-restart-policies) observed Docker 29.10.0 restoring the previously running and manually stopped `on-failure:2` fixtures. Docker uses a persisted exit status and retry count when making that decision. The native host restart stays stopped in these cases. This is a recorded difference for host restarts; the shim still applies `on-failure` on child exit.

- **Wait and attach** answer at the awaited run's exit record, from the exit history, whether or not the shim restarts. A wait on a container with a restart policy polls the exit history through the files API every second, because the instance stays running.
- **Rejected: Incus `boot.autorestart`.** Its fixed limit is not Docker's backoff or retry count, and an OCI entrypoint's exit may not count as unexpected.

Incus also restores `volatile.last_state.power=RUNNING` across host shutdown
for an instance with `boot.autostart=false`. The saved marker can coexist with
a stopped instance after reboot. When a stopped OCI instance still has this
marker, corroborate its live state with a second observation after a bounded
interval that covers the measured stop-hook flap. A live status or Incus's
`Invalid PID` response still blocks a second start. Two stopped reads yield a
stopped instance for Docker list, inspect and lifecycle operations. Keep the
existing Incus stop/delete safeguards and issue a start only once.

### 11. Main-process stdin and TTY

`Tty`, `OpenStdin`, `AttachStdin` and `StdinOnce` move from refused to translated. With `Tty`, the shim starts the child on a pseudo-terminal; with `OpenStdin`, it keeps a pipe (or the terminal) for its stdin. It serves `/.opsmaru/state/attach.sock`, which relays the child's stdin, output and terminal size.

`POST /containers/{id}/attach` with stdin, and attach to a TTY container, run an Incus exec of `/.opsmaru/init attach` with the exec's TTY when the container has one. That process connects to the socket and relays the streams; `POST /containers/{id}/resize` reaches it through the Incus control channel, as exec resize does. Detach keys are handled by the library on the client stream, as dockerd does. `StdinOnce` closes the child's stdin when the first attach ends.

The shim writes TTY output to the log records as stdout. Docker logs and log followers send those selected bytes as an unframed HTTP stream. Non-TTY logs keep Docker's multiplexed framing.

**Attach before start.** `docker run -it` and `compose run` send attach, then start, then wait. An Incus exec needs a running instance, so the attach cannot reach the socket when it arrives. The library therefore:

1. answers the attach at once with the upgrade, as dockerd does, and registers it under `:global` by container ID, as attached exec is registered (N9). It reads up to 64 KiB of the client's stdin into a buffer and then stops reading, so the client's writes wait on the socket rather than being dropped;
2. at start, when an attach with stdin is registered for the container, pushes `/.opsmaru/state/start.json` (`{"await_attach": true}`) before the Incus start. The shim then prepares the child's terminal or pipes but does not `execve` the child until the first connection to the attach socket, or until 10 s have passed, after which it starts the child anyway and records `attach_timeout` in the run record. A start with no attach registered pushes `{"await_attach": false}`;
3. once Incus acknowledges the instance start, opens the Incus exec of `/.opsmaru/init attach` before waiting for the shim's run record. The library passes the expected run (the previous persisted run plus one, or 1 when there is no previous record). The helper waits up to 10 seconds for the socket and bounds its handshake to 2 seconds. The socket verifies that run before granting I/O or resize. The library does not resubmit an exec with an uncertain outcome. Once connected, it writes the buffered stdin and terminal size and relays both ways.

Because the child has not run before the attach connects, no output is produced that the attach could miss, and stdin typed before the start reaches the child in order. `docker start -a -i` on an existing container takes the same path. An attach to a running container binds to the current unfinished run and sees only output from then on. A known restart delay is refused. If the run changes before the socket handshake, the helper fails without attaching to the next run. Resize is scoped to a pending or active TTY attach for that run.

Closed-stdin non-TTY attach continues to follow log output. The route and create-field tables keep their existing classifications until the measured shim is qualified for container `resize` and stdin attach. `attach/ws` stays refused.

- **Why in this change:** a nested container cannot join a native project's networks (decision 1), so without this, `docker compose run`, which attaches stdin and by default a TTY, would have no engine to run in once a project is native. Zack chose to include it (2026-12-05).

### 12. Native events

`GET /events` starts the nested engine's stream first, as N11 does for listing, so dockerd validates the query. When the native project has containers, networks or volumes, a library-owned stream process (as attached exec uses, N9) merges it with native events:

| Native source | Docker event |
| --- | --- |
| `instance-created`, `instance-deleted` with the role key | container `create`, `destroy` |
| `instance-started` | container `start`, and network `connect` for each endpoint the first time |
| `instance-stopped` and `instance-shutdown`, with the run record | container `die` with `exitCode`, then `stop` when a Docker stop caused it |
| `instance-paused`, `instance-resumed` | `pause`, `unpause` |
| `instance-updated`, correlated with the stream's cache and reconciled endpoint state | `rename`, network `connect` and `disconnect` |
| `instance-exec` for the shim's modes | `exec_create`, `exec_start`, and `exec_die` from the exec record; `kill` from `init kill` |
| `network-created`, `network-deleted` with the role key | network `create`, `destroy` |
| `storage-volume-created`, `storage-volume-deleted` with the role key | volume `create`, `destroy`; `mount` and `unmount` at start and stop |
| the exit history and current-run health record, sampled on an approximately one-second cadence for opted-in owned running containers that configure them | automatic recovery emits `die` with `restarting=true` when the retry is known, then `start` for the next proven run. Health emits observed `health_status: healthy` or `health_status: unhealthy` transitions. |

Filters `type`, `container`, `event`, `label`, `network`, `volume` and `image` apply to both. Any other filter is refused with a Docker-shaped 400 while native objects exist. Events from the two sources are written in the order they arrive.

- **Replay window:** Compose subscribes after its first start, with `since` set to when `up` began, so it needs the events in between (task 1.2). Incus keeps no history, so the events must be collected before anyone subscribes:
  - **Collector:** one process per target, registered under `:global` by target as attached exec is (N9), subscribed to the workload project's Incus events and, when enabled, the network registry's events filtered to the target's owned bridges. Capture ownership before a bridge delete, as its metadata may already be gone when the event arrives. The collector translates owned events with the table above and retains the last 60 seconds.
  - **Start:** a native container create or start, or a native network or volume create, ensures the collector is running and subscribed before it calls Incus, so that request's own events are kept. `GET /events` ensures it too.
  - **Lifetime:** the collector is independent of the request that started it. It stops after 60 seconds with no running native instance and no open event stream. The next qualifying request starts a new collector. The collector's Incus readers use a separate 15-minute lease. When a reader expires, the collector records the gap through subscription and ownership recovery. A native mutation can wait for a new live cursor within its existing five-second startup budget and request deadline. It dispatches once, after the cursor is available.
  - **Replay:** an event stream reads the collector's window, then follows it. A `since` inside the last 60 seconds replays the available native events. The collector may start after `since`: the measured attached Compose run uses the daemon's clock at the beginning of `up`, starts a container, then subscribes. Replay includes the first retained native start and marks earlier collection coverage as partial. Native and nested times both come from the Incus host's clock.
  - **Host restart:** the window is lost when the collector's node stops, as the native change's attached execs are.
- **Recorded differences:** A requested history range older than the replay window uses nested history. Native events before collector startup are unavailable. A source outage is a gap from loss through restored subscription and ownership reconciliation, and known gaps intersecting the requested window are reported. A finite opted-in response carries `X-Opsmaru-Native-Event-History: partial` and includes eligible native records ingested before the nested stream ends. Incus supplies no ingestion watermark, so the library cannot guarantee that all native records with earlier timestamps have arrived. Ordinary nested-only responses keep Docker's original history behavior and carry no native-history header. Docker 29.10.0 sends replay and live records on one stream without a boundary marker. The initial merge emits the ordered native replay before interleaving with the nested stream, so ordering across the two historical sources remains unqualified. Polled events use the shim's exit, start or probe completion timestamp. A collector starts with the first verified sample of each workload, rotates a bounded set of reads across larger active targets, and reports missing run records instead of fabricating transitions. A current health snapshot cannot recover every change between samples. Docker 29.10.0 emits `restart` for the explicit restart request. Automatic retries emit the marked `die` and the subsequent `start`. Explicit restart and outer stop translation remain separate.

For a terminal `die`, an Incus `instance-shutdown` or `instance-stopped` event schedules a bounded record read. The owned OCI instance must be stopped before and after the read, with the same full Docker ID and Incus `last_used_at`. The shim run must start at or after that LXC pre-start timestamp and finish no later than the lifecycle event. A terminal read uses the bounded exit journal to replay proven retries after the same-cycle sample and keeps the independently verified final exit. A repeated hint can suppress only a `die` already published for that child. Missing retry entries mark a gap. An unverified or lost terminal hint covers the uncertain interval from a proven position or Incus cycle start through the hint. When neither timestamp is known, the collector marks the interval since it began collecting. [Incus LXC hook registration](https://github.com/lxc/incus/blob/v7.0.2/internal/server/instance/drivers/driver_lxc.go#L925-L941), [pre-start timestamp](https://github.com/lxc/incus/blob/v7.0.2/internal/server/instance/drivers/driver_common.go#L1028-L1051).

A host can enable the translated route with `events: true` on its native target. Scripted fixtures cover owned container `create`, `start`, `die`, `destroy`, `pause`, `unpause` and `rename`, health and in-instance retry polling, plus owned network and volume `create` and `destroy`. The default remains the nested relay. Explicit `stop` and `restart`, exec and kill, endpoint connect and disconnect, and volume mount and unmount remain pending. Native differential, real Incus and consumer acceptance remain open.

### 13. Shim spec version 2

`spec.json` gains `files`, `mounts`, `dns`, `healthcheck`, `restart`, `tty`, `open_stdin` and `stdin_once`, and becomes version 2. `run.json` gains `restarting`, `restart_count` and `attach_timeout`, and the shim adds `exits.log` (decision 10), reads `start.json` (decision 11), and accepts the bounded secondary NIC control request (decision 3). The shim refuses a spec version it does not know. The library writes version 2 for new containers and keeps reading version 1 run records, so containers created by the native change keep working with their own shim (N4: a container keeps its shim for life). The README's digests and `check:init` cover the new build.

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

The recorded differences lose `hostname files`, `image health checks`, `image volumes` and `/dev/shm`, and gain: stopped containers still resolve (decision 4), volume marker files on legacy volume targets (decision 7), non-NAT proxied source addresses (decision 8), `on-failure` restoration after a host restart (decision 10), and event history and polling (decision 12).

### 15. Routes and evidence

The network routes, the volume routes and `GET /events` gain the `native` field of N15, and `mix docker.reference` requires it on them. Each serves both engines: the object resolves to its engine by ID, unique prefix or name, as containers do.

Evidence follows N15:

- **Fixture:** translation against the scripted Incus backend, and shim unit tests for DNS answers, mounts, health checks and restarts.
- **Real Incus:** the workflows against explicitly isolated exOS LTS with `instance_oci`, documenting the exact Incus release and backend and address families. Qualify another appliance channel before advertising parity there.
- **Differential:** the reference Compose projects (task 1) run with the pinned Compose against a nested-only and a native-only host listener, comparing exit codes, `compose ps` and `port` output, service output, DNS answers from inside the services, health and restart timelines, and `down -v` cleanup, normalising IDs, addresses, generated subnets and the recorded differences.
- **Consumer:** Macus acceptance.

## Risks / Trade-offs

- **[The shim grows]** → It now mounts, serves DNS, runs probes and restarts its child. Each is a mode or a loop in the same binary, unit-tested, and the spike gates each before translation starts. A shim bug is still a container bug, as before.
- **[DNS records are pushed, not served live]** → A stopped or paused peer gets current records at its next start or Docker unpause; a failed push to a running peer leaves its records stale until the next change or start. The push is retried once and logged.
- **[Fan-out writes]** → A membership change writes one file per running container on the network. Compose projects are small; the cost is one files API call each.
- **[Addresses held while stopped]** → Static addresses mean a network's address range bounds its containers, stopped ones included, as on Docker only for running ones.
- **[Port ranges are the host's]** → The library sees only the native project's proxy devices. Ports bound by other processes on the Incus host show up as a failed start, not before.
- **[Allocation across nodes]** → Address and port locks are `:global`, so they hold across connected nodes. Unconnected nodes behind one target rely on Incus refusing a duplicate static address, and see a duplicate ephemeral port as a port-allocated start, as they already need shared serialization for creates (N11).
- **[Polling for in-instance changes]** → Restarts and health changes inside a running instance are visible only by reading the shim's records, once a second per container and only while an event stream or a wait needs them. File reads emit `instance-file-retrieved` events (the native change's risks), which the event stream filters out.
- **[Cross-engine projects]** → Engine affinity refuses a Compose project that mixes engines. A host whose policy can send one service nested and another native gets a clear refusal, not a broken project.
- **[More Incus objects]** → Each Compose network is a Linux bridge and each volume a dataset in the guest. `docker network prune` and `volume prune` clean them as on Docker.

## Planning history

- **2026-12-05, this design:** written after Zack asked whether Compose could also run natively, on top of the native change as of PR #11 (`0248626`). Not yet qualified: task 2 gates translation.
- **2026-12-05:** Zack chose to include main-process stdin and TTY (decision 11).
- **2026-12-05, review:** address and ephemeral port choices are locked with their claims (decisions 3 and 8), and concurrent connects and starts are tested.
- **2026-12-05, task 1.2:** corrected from the [Compose trace](../../../docs/native-compose-trace.md): no network connect (decision 3's `eth0`), Compose's network create defaults (decision 2), and a 60-second native event replay window (decision 12).

- **2026-12-06, exOS follow-up:** adopted host-owned bridges and Incus IPv4 ACLs with restricted workload-project attachment and defined the production shim activation gate.
