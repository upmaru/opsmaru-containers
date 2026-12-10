# Proposal

## Why

[add-native-oci-engine](../add-native-oci-engine/proposal.md) runs single containers natively on Incus, but it keeps Compose on the nested engine: Compose needs user-defined networks, service DNS, named volumes, events, health checks and restart policies, and native containers have none of them. So a host that runs Compose projects still puts every service inside dockerd, where Incus cannot see, limit or audit it. That is most of what developers run.

Macus now runs Docker containers natively when they are eligible, and keeps Compose-labelled creates nested only until Compose can go native too. This change is follow-up 3 of the foundation change ("native networks and volumes" and published-port reporting), widened to everything a Compose project needs.

## What Changes

- **Native networks.** Use one Incus-managed Linux bridge per native Docker network in the exOS appliance's default network project. The trusted host gives a restricted workload project access to its own bridges. Incus ACLs preserve same-bridge traffic and enforce the internal network's routed boundary. Network identity and ownership stay on Incus objects. Connect and disconnect manage the instance's static NIC, and the running init shim activates a live-added secondary NIC. The current live-activation gate covers IPv4. IPv6 network and endpoint behavior remains in the design and requires its own acceptance before a host routes dual-stack workloads to native.
- **Service DNS, as Docker's embedded resolver does it.** The init shim answers DNS on `127.0.0.11` in each native container on a user network. It resolves container names, short IDs and network aliases (Compose's service names) for the networks that container shares, from a records file the library pushes, and forwards everything else to the bridge. The shim also writes the container's `/etc/hosts`, `/etc/hostname` and `/etc/resolv.conf` as dockerd does, which removes a recorded difference of the previous change and makes `ExtraHosts` translatable.
- **Native named volumes.** `POST /volumes/create` routed to native creates an Incus custom filesystem volume in a host-chosen pool. Volume mounts, anonymous volumes and image `VOLUME` paths become disk devices that the shim mounts at their targets, copying the image's content into an empty volume as dockerd does. Tmpfs mounts and `ShmSize` become shim mounts.
- **Published ports.** `PortBindings` and `PublishAllPorts` become Incus `proxy` devices that listen on the Incus host. Ephemeral host ports come from a host-configured range. Inspect and listing report them, and an optional host callback is told when they change, so the host can forward them further. Forwarding from macOS stays with the host.
- **Health checks.** The shim runs `Healthcheck` (from the image or the create body) with Docker's interval, timeout, retries, start period and start interval, and records the result. Inspect reports `State.Health`, listing shows `(healthy)` and filters on `health`, so Compose's `depends_on: condition: service_healthy` works.
- **Restart policies.** `always`, `unless-stopped` and `on-failure[:N]` are run by the shim inside the running instance, with Docker's backoff and `RestartCount`, and mapped onto `boot.autostart` for host restarts.
- **Events.** `GET /events` merges the nested engine's stream with native events. Native container, network and volume events are translated from Incus lifecycle events, with exit codes, health changes and in-instance restarts read from the shim's records.
- **Engine choice for networks and volumes.** The host's `select_engine/2` callback is also asked at `POST /networks/create` and `POST /volumes/create`. A container create is given the engines of the networks and volumes it references, so a host can keep a Compose project in one engine. A host with a trusted placement map can also supply `place_compose/3` to establish the engine for a previously unlisted Compose project before its first workload create. A container may only use networks and volumes of its own engine. A mismatch returns a refusal naming the object.
- **Main-process stdin and TTY.** The shim gains an attach socket, so `docker compose run`, `docker run -it`, `docker attach` with stdin, and services with `tty` or `stdin_open` run natively.

Not in this change:

- Additional network drivers, swarm-scoped networks, and `--network container:<id>` and `host`.
- Volume drivers other than `local`, `local` driver options (NFS, bind-type volumes), and volume subpaths.
- Forwarding published ports from macOS, which is Macus's.
- `docker cp` (`/archive`), so `compose cp` and `compose watch` sync actions stay refused for native containers. `top`, `stats` and `update` stay refused.
- Historical native events: `since` in the past replays only nested history.
- Any Macus code. Macus chooses native for a Compose project through the callback, in its own change.

## Capabilities

### New Capabilities

- `native-networks`: native Docker networks on Incus bridges, endpoints, static addresses, service DNS and generated host files.
- `native-volumes`: native Docker volumes on Incus custom volumes, volume, anonymous and tmpfs mounts, and copy-up.

### Modified Capabilities

- `native-engine`: health checks, restart policies, published ports, main-process stdin and TTY, native events, and the translation table rows they change.
- `docker-engine-api`: engine selection for networks and volumes, engine affinity at container create, and merged network, volume and event routes.

## Impact

- **New modules** under `Opsmaru.Containers.Native` (networks, endpoints, DNS records, volumes, ports, health, events).
- **Shim:** new spec fields (`mounts`, `dns`, `hosts`, `healthcheck`, `restart`, `tty`), files (`/.opsmaru/state/dns.json`, `health.json`, `attach.sock`) and controls (attach and secondary NIC activation), and a format version bump that the library reads alongside version 1. New digests.
- **Changed:** `Opsmaru.Containers.Host` (`select_engine/2` on two more routes, optional `place_compose/3` and `ports_changed/3`), `Native.Target.new/3` (storage pool, port range, and opt-in Incus network registry access), `priv/docker/native-create.json` (rows move from refused to translated), `priv/docker/routes.json` (a `native` field on network and volume routes and `/events`), and the evidence ledger.
- **Incus:** workloads and volumes stay in the restricted project with `features.networks=false` and `features.storage.volumes=true`. The host supplies trusted access to the default network registry via `opsmaru_incus` for managed bridges and ACLs. This uses Incus Linux bridges without OVN.
- **Hosts** opt in per network and volume, as per container. Hosts that never return `native` for them see no change.
- **Evidence:** a Compose differential that runs the same pinned Compose 5.8.0 projects against nested and native, plus fixture and real-Incus evidence per route.
