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
