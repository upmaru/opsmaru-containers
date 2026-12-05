# What Compose 5.8.0 sends (add-native-compose task 1.2)

Task 1.2 of [add-native-compose](../openspec/changes/add-native-compose/tasks.md), run on 2026-12-05 with Zack's explicit opt-in. It records what the pinned Compose sends to the library's listener for the reference project, so native translation can be built against observed requests rather than assumed ones. It is nested-engine evidence only: no native object was created.

**Environment**
- The isolated Macus runtime and nested engine of the [native OCI acceptance](native-oci-acceptance.md): Incus 7.0.1, Docker Engine 29.10.0 (API 1.57) in project `macus-docker-spike`. arm64.
- Listener: [`scripts/acceptance/native_listener.exs`](../scripts/acceptance/native_listener.exs) from `develop` at `0604b30`, in a directory of its own. Only `nested.sock` was used.
- Recorder: [`test/acceptance/compose/record.mjs`](../test/acceptance/compose/record.mjs) in front of `nested.sock`.
- Client: the pinned Docker CLI 29.10.0 and Compose 5.8.0 (darwin/arm64), with a fresh configuration.
- Workflow: [`test/acceptance/compose/workflow.sh`](../test/acceptance/compose/workflow.sh) over [`reference/compose.yaml`](../test/acceptance/compose/reference/compose.yaml), project `ocref-trace`.
- Raw recordings, step logs and listener telemetry stay in the consumer's ignored spike directory (`native/compose-trace`).

**Verdict:** the fourth run passed all 30 steps with 0 failures, ending with `down -v` and an empty leftover check. It recorded 367 exchanges. The first three runs found three bugs in the task 1.1 tooling, fixed here (see "Fixes to the fixtures").

## Routes

Every versioned request used API 1.57. Counts are for the whole workflow; `{id}` is a 64-hex ID and `{name}` a name.

| Route | Count | Status |
| --- | ---: | --- |
| `HEAD /_ping` | 46 | 200 |
| `GET /info` | 1 | 200 (attached `up`, before `/events`) |
| `POST /images/create` | 3 | 200 |
| `GET /images/{ref}/json?manifests=1` | 12 | 200 |
| `GET /networks` (label filters) | 12 | 200 |
| `GET /networks/{name}` | 8 | 404 ×4, 200 ×4 |
| `POST /networks/create` | 4 | 201 |
| `DELETE /networks/{id}` | 4 | 204 |
| `GET /volumes` (label filter) | 6 | 200 |
| `GET /volumes/{name}` | 2 | 404, 200 |
| `POST /volumes/create` | 1 | 201 |
| `DELETE /volumes/{name}?force=1` | 1 | 204 |
| `GET /containers/json` (label filters) | 44 | 200 |
| `GET /containers/{id}/json` | 110 | 200 |
| `POST /containers/create?name=…` | 15 | 201 |
| `POST /containers/{id}/attach` | 8 | 101 |
| `POST /containers/{id}/start` | 18 | 204 |
| `POST /containers/{id}/wait?condition=removed` | 2 | 200 |
| `POST /containers/{id}/stop` | 21 | 204 ×11, 304 ×10 |
| `POST /containers/{id}/restart`, `pause`, `unpause`, `kill?signal=KILL` | 1 each | 204 |
| `DELETE /containers/{id}?force=1` (and `&v=1` for `down -v`) | 13 | 204 |
| `GET /containers/{id}/logs?stdout=1&stderr=1&tail=5&timestamps=1` | 6 | 200 |
| `POST /containers/{id}/exec` | 7 | 201 |
| `POST /exec/{id}/start` | 7 | 101 |
| `GET /exec/{id}/json` | 7 | 200 |
| `GET /events` | 1 | 200, open until the client closed |

Not sent at all: `POST /networks/{id}/connect` and `disconnect`, `POST /containers/{id}/resize`, `GET /containers/{id}/top`, `archive`, `stats`, and anything under `/build`, `/grpc` or `/session`.

## Findings

1. **Every network is in the create body; Compose never connects.** Each container create names all its networks in `NetworkingConfig.EndpointsConfig`, and `HostConfig.NetworkMode` names the first of them in sorted order (`ocref-trace_back` for `web`, though the file lists `front` first). No `connect` request was sent, for `up`, the scaled worker or `run`. Each endpoint carries `Aliases` and zero `GwPriority`, `IPPrefixLen` and `GlobalIPv6PrefixLen`; no `IPAMConfig`, `MacAddress` or `DriverOpts`.
2. **Aliases:** a service container gets its container name and service name (`ocref-trace-web-1`, `web`), plus the file's aliases on that network only (`www` on `front`). A `run` one-off gets only its container name, so `tools` does not resolve as a service while a one-off runs.
3. **Networks are looked up, then created.** `up` lists networks by `com.docker.compose.project`, then by `com.docker.compose.network=<name>`, then inspects `<project>_<name>` (404) and creates it. The create body is `{"Name", "Driver": "", "IPAM": null, "Options": null, "Internal", "Attachable": false, "Ingress": false, "ConfigFrom": null, "ConfigOnly": false, "Scope": "", "Labels"}`, with labels `project`, `network`, `config-hash` and `version`.
4. **Volumes are looked up, then created,** by name (404, then `{"Name", "Labels"}` with `project`, `volume`, `config-hash` and `version`). The named volume reaches the container as a `HostConfig.Binds` entry, `ocref-trace_dbdata:/var/lib/postgresql/data:rw`; `Mounts` is `null`. The image `VOLUME` with no mount (`cache`'s `/data`) is not in the body at all: dockerd creates the anonymous volume, and `down -v` removes it with `DELETE /containers/{id}?force=1&v=1`.
5. **Other create fields:** `HostConfig.Tmpfs` as a map (`{"/run/cache": "size=8m,mode=1777"}`), `ShmSize` in bytes (`134217728`) and `0` when unset, `ExtraHosts` with the literal `host-gateway`, `PortBindings` with empty `HostIp` and, for ephemeral ports, empty `HostPort` (TCP and UDP), `ExposedPorts` to match, `RestartPolicy` (`always`, `on-failure` with `MaximumRetryCount` 2, or an empty name), and `Healthcheck` in nanoseconds with `StartPeriod` and `StartInterval`. Every container carries the labels `project`, `service`, `oneoff`, `container-number` (not on one-offs), `config-hash`, `depends_on`, `image`, `project.config_files`, `project.working_dir` and `version`; one-offs add `slug`.
6. **Creates and starts overlap.** `up` creates on two connections at once: both networks and the volume in the same millisecond, and both `worker` replicas together. Starts in this run went one at a time on one connection, in dependency order. `depends_on` was enforced by polling `GET /containers/{id}/json` (110 inspects), not by events.
7. **`run`:** create with `AutoRemove`, `OpenStdin`, `AttachStdin` and `StdinOnce` set (and `Tty` without `-T`), then attach with `stdin=1`, then `wait?condition=removed`, then start, as decision 11 assumes. The wait's chunked response was still open when the client closed.
8. **Attached `up`:** one output-only attach per service container, all before their starts, then `GET /info` and `GET /events`. The events query was `type=container`, labels `com.docker.compose.project=<project>` and `com.docker.compose.oneoff=False`, and `since` set to the time `up` began, **in the daemon's clock** (read from `/info`). The subscription arrived after the first container had already started, so Compose relies on `since` replaying the events between.
9. **`exec`:** `AttachStdin`, `AttachStdout` and `AttachStderr` are all true even with `-T` and no stdin; `Tty` false, `DetachKeys` empty, `Env` null. Start is `{"Detach": false, "Tty": false}` with `Upgrade: tcp`, and the exit code comes from `GET /exec/{id}/json`. `--wait` and `up -d` use no attach.
10. **`down`** lists containers, also by `com.docker.compose.hook=pre_start`, and networks, also by `com.docker.compose.relay-network`. It stops each container (304 for those already stopped), removes them with `force=1`, then removes networks and, with `-v`, volumes with `force=1`. At its start, `down` also opened a connection with the HTTP/2 prior-knowledge preface (`PRI * HTTP/2.0`). It got no answer before it closed, the listener wrote no telemetry for it, and `down` went on normally.
11. **Clock:** the guest's clock was 6 h 52 min behind the Mac during the run, so container log timestamps and `since` were in guest time. Native events come from the same Incus host clock, so they compare correctly with the nested daemon's; anything stamped by the macOS host would not.

## Design corrections

- **What Compose needs (`up`):** no network connect; all networks at create, with `NetworkMode` naming the first in sorted order; the alias rules of finding 2; volumes through `Binds`.
- **Decision 2:** `ConfigFrom: null`, `ConfigOnly: false`, `IPAM: null` and `Options: null` are what Compose sends and must be accepted; only a set value is refused.
- **Decision 3:** the endpoint for `HostConfig.NetworkMode` is `eth0`, and the others follow in `EndpointsConfig` order, not "the first in the request". Connect stays for `docker network connect`, which Compose does not use.
- **Decision 12:** Compose subscribes after its first start and replays from `since`, so native events need a short replay window. A per-target collector, started before a native create or start and stopped when idle, keeps the native events of the last 60 seconds. A `since` inside that window replays them, and an older `since` keeps the recorded difference.

## Fixes to the fixtures

- **`web` and `worker` never started:** Alpine's BusyBox has no `httpd` applet (`httpd: not found`, exit 127, restarting). Both now answer HTTP with `nc -lk -e`, which it has; the handler is in `/tmp` because Docker mounts tmpfs `noexec`.
- **`migrate` raced Postgres:** `pg_isready` over the Unix socket passed while the entrypoint's init server ran, before the TCP listener, so `migrate` got `Connection refused` and `up --wait` failed. The health check now uses `-h 127.0.0.1`.
- **`exec` output was lost through the recorder,** while every step still passed: Node closed the client's side when the CLI half-closed after the upgrade, so no output reached it (0 bytes down). The recorder's sockets are now half-open, with a check that output after the client's EOF arrives; the workflow now also fails a step that should print and printed nothing.

## Not covered

- The native listener: task 9.1 runs the same workflow against both sockets.
- `POST /containers/{id}/resize`: the TTY `run` ran under `script` with no window size, so the CLI sent none.
- `logs -f`, `up --build`, `compose cp`, `top` and `events`, which the workflow does not run.
- linux/amd64 and a Linux client.
