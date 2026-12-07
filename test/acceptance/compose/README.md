# Reference Compose projects

Fixtures for [add-native-compose](../../../openspec/changes/add-native-compose/tasks.md). They are disposable and run only against an isolated engine with explicit opt-in (`OPSMARU_DOCKER_ACCEPTANCE=isolated`).

- [`reference/compose.yaml`](reference/compose.yaml) (task 1.1): a web service and a Postgres database with a named volume and a health check, `depends_on` with each condition, a worker scaled to two replicas, two networks with one internal, fixed and ephemeral (TCP and UDP) published ports, restart policies `always` and `on-failure:2`, images with `VOLUME` (one mounted, one anonymous), `extra_hosts` with `host-gateway`, `tmpfs`, `shm_size`, and a `run` one-off with stdin and a TTY. Images are pinned by digest and are multi-architecture, arm64 included.
- [`workflow.sh`](workflow.sh): the pinned Compose workflow over that project against one Docker socket: `up --wait` and an attached `up`, `ps`, `port`, service DNS and mounts from inside the services, `logs`, `exec` with stdin, `run` with and without a TTY, `restart`, `pause`, `stop`, `start`, `kill`, the restart-policy service, `down` and `down -v`, then a check that nothing of the project is left. It stops before pulling anything unless the Docker CLI is 29.10.0 and Compose 5.8.0. Each step's exit code goes to `steps.tsv` and its output to a numbered log, and a step with an unexpected code, including the TTY run and the interrupted attached `up`, fails the run.
- [`record.mjs`](record.mjs) (task 1.2): a recording proxy between Compose and a listener socket. It relays bytes unchanged and writes one JSON line per exchange: method, path, decoded query and filters, the shaping headers, the JSON body and its key shape, and the response status, kept from the response head so a stream still open at close (`/events`) is recorded as unfinished with its status. After a `101` it relays raw and records byte counts.

Steps that should print also fail when their log is empty. Task 1.2 ran `workflow.sh` through `record.mjs` in front of a nested-only listener (`scripts/acceptance/native_listener.exs`, `nested.sock`) and summarized the requests in [`docs/native-compose-trace.md`](../../../docs/native-compose-trace.md). Raw recordings contain the fixture's request bodies and stay with the run's ignored acceptance state.

## Service DNS qualification

Task 2.1 uses the [Compose DNS probe](../native_compose_dns/) derived from
the Alpine qualification. Build the Linux arm64 probe with the pinned Go
toolchain from the repository root. Store the binary in the acceptance
run's scratch directory.

```sh
mise exec -- go -C test/acceptance/native_compose_dns test ./...
GOOS=linux GOARCH=arm64 CGO_ENABLED=0 mise exec -- \
  go -C test/acceptance/native_compose_dns build -trimpath -ldflags=-buildid= \
  -o "$SCRATCH/compose-dns-gate" .
```

With explicit opt-in, use a disposable exOS LTS appliance and isolated
Incus project. In the unprivileged OCI test instance, bind-mount a generated
`/etc/resolv.conf` with `nameserver 127.0.0.11` and `options ndots:0`. Start
the probe as the entrypoint's DNS process:

```sh
/.opsmaru/compose-dns-gate --records /.opsmaru/state/dns.json \
  --upstream "$BRIDGE_DNS:53"
```

The record file has the shape
`{"version":1,"records":{"compose-acceptance":["10.11.0.20"]}}`.
Use the actual test service address. Query the injected name from glibc,
musl and Go, and query an Incus peer through the bridge resolver over UDP
and TCP. Replace the record file by rename inside the running container
and check that a fresh lookup returns the new address. Record the guest
and resolver versions, the bind mount, and the observed answers in
[the spike evidence](../../../docs/native-compose-spike.md).

## Network registry qualification

Use a fresh disposable exOS LTS VM with the existing
[acceptance listener](../../../scripts/acceptance/native_listener.exs).
Set `OPSMARU_NATIVE_NETWORK_REGISTRY=isolated` in addition to the listener's
existing opt-in. Use `macus-docker-spike` and `native-accept` for the two
workload projects and the disposable VM's loopback HTTPS endpoint.
Configure the native workload project as restricted with managed NICs
and an explicit inherited-bridge allowlist before starting the listener.

Run [`network_registry.sh`](network_registry.sh) with the same listener
directory and opt-ins, a fresh absolute `OPSMARU_COMPOSE_OUT` evidence
directory, and an unused `OPSMARU_COMPOSE_SUBNET` and
`OPSMARU_COMPOSE_GATEWAY` within the disposable VM. The workflow creates
one automatic ordinary network and one explicit internal network through
`native.sock`. It checks Docker inventory, inspect and exact-ID cleanup.

Compare the Incus bridge, ACL and project allowlist before and after the
workflow. Record registry API results separately from traffic and endpoint
qualification.

## Native Compose differential

Task 9.1 compares the reference workflow on two sockets of one disposable
listener. The nested socket uses a host without an engine selector and a
target without native capabilities. The native socket uses the configured
native workload project, network registry, storage pool and event collector.
Image pulls use the pinned nested engine in both runs.

Before a real run, obtain explicit approval for the disposable exOS LTS VM.
Use distinct `macus-docker-spike` and `native-accept` projects, private Incus
credentials, and the pinned loopback HTTPS server certificate. Use the
pinned Docker 29.10.0 CLI and engine (API 1.57), Compose 5.8.0, fresh workload
projects, an unused VM port 18080 and a listener directory that does not
exist yet. Configure the native workload project before starting the listener.

- `features.networks=false`, `restricted=true`, and `restricted.devices.nic=managed`
- A nonempty `restricted.networks.access` including the disposable VM's inherited bridge
- `restricted.devices.proxy=allow` and `features.storage.volumes=true`
- A ZFS pool supporting shifted custom filesystem volumes

Run [the listener](../../../scripts/acceptance/native_listener.exs) with its
documented environment and these additional variables. Set
`OPSMARU_COMPOSE_NONCE` to the same unused 8–24 character lowercase
alphanumeric nonce in both shells. The native socket uses that exact Compose
project in the library's trusted placement map. The reference project
uses `host-gateway`, so supply the observed IPv4 address of the inherited
bridge to its native target.

```sh
export OPSMARU_NATIVE_NETWORK_REGISTRY=isolated OPSMARU_DOCKER_ACCEPTANCE=isolated
export OPSMARU_COMPOSE_DIFFERENTIAL=isolated OPSMARU_NATIVE_STORAGE_POOL="$FIXTURE_ZFS_POOL"
export OPSMARU_NATIVE_HOST_GATEWAY="$FIXTURE_INHERITED_BRIDGE_IPV4"
MIX_ENV=test mise exec -- mix run --no-halt scripts/acceptance/native_listener.exs
```

The listener checks the pinned arm64 shim and the existing attach and health
capabilities. Full verification also needs mount and copy-up support,
generated files and service DNS, restart policies, and the Compose event
path enabled for that exact build. A missing production capability is a
failed prerequisite. The fixture uses the product's digest allowlist.

From another shell with the same isolated flags and listener directory, set
`OPSMARU_DOCKER_CLI` and `OPSMARU_DOCKER_PLUGIN_DIR` to the independent pinned
binaries and `OPSMARU_COMPOSE_OUT` to a new absolute directory.
Run a nonce-scoped temporary HTTP responder on the inherited IPv4 NIC of the
owned nested engine instance, outside both Compose bridge subnets. Set
`OPSMARU_COMPOSE_EGRESS_HOST`, `OPSMARU_COMPOSE_EGRESS_PORT` and
`OPSMARU_COMPOSE_EGRESS_TOKEN` to its address, port and nonce. It must return
that nonce on a request to the path named by the nonce. Remove the responder
before disposing of the engine.

```sh
mise exec -- sh test/acceptance/compose/differential.sh --dry-run
mise exec -- sh test/acceptance/compose/differential.sh
```

The runner uses the nested control first so both runs can use port 18080.
Each lane gets a fresh private Docker configuration. The ownership ledger
joins each Docker container, network and volume create response to the full
identity read from the correct Incus project before sending the response.
This observes short-lived `--rm` containers before they can disappear. The
evidence includes the exact OCI shim, ready managed networks and their
workload grants, and shifted volume identities and backing. Missing or
uncertain ownership fails the comparison.

The egress probe confirms the responder is outside both Compose subnets. The
ordinary-only control reaches it before and after the internal-only cache's
attempt, which must fail at the network layer. The comparison checks service counts, health and exits,
the fixed port, distinct ephemeral TCP allocations and the UDP allocation,
DNS names, mount paths and sizes, SQL data across `down` and a second
`up`, attach output, one-off removal, and the retry limit. Generated IDs,
hostnames, addresses, timestamps, output order, ephemeral port numbers and
the attached interrupt's 0/130 status can vary. The attached Compose run must
receive a start event and attach output from its own workloads. Compose may
subscribe while a start request is still running.

The separate replay probe reads the guest's Docker daemon clock before
starting the ordinary-only control. Once that start succeeds, it uses a
bounded curl request on the same private recording socket with the daemon
timestamp as `since`, the full control ID and the exact Compose project
label. It must receive the control's start event. The recorder verifies the
clock reply, successful start response and later subscription in that order
across all connections. The probe creates no extra workload or bridge.
Mixed-source replay chronology, explicit TTY resize, UDP datagram delivery
and macOS forwarding require independent tests.

After the workflow, `down -v` must remove the second-cycle anonymous
volumes and the labelled objects. The script removes a first-cycle cache
or migration anonymous volume only if its saved identity matches and it
has no container reference. The native lane also requires the matching
Incus attachment evidence. Keep the private evidence on failure and
reconcile exact IDs before removing ambiguous resources. Compare the Incus
instances, volumes, bridges, ACLs and allowlist with the isolated VM's
baseline before disposing of the two test projects.

Run the dry-run and ownership parser checks offline.

```sh
sh -n test/acceptance/compose/workflow.sh
sh -n test/acceptance/compose/differential.sh
mise exec -- node --test test/acceptance/compose/compare.test.mjs
```
