# Changelog

## Unreleased

- Build and test with `opsmaru_incus` 0.2.15 instead of 0.2.11. No library
  code changes, and the requirement stays `~> 0.2.11`, because nothing here
  needs a newer version. A host that reaches Incus over HTTPS should use
  `opsmaru_incus` 0.2.14 or newer, which fixes security problems with
  certificate checks. `docs/embedding.md` now says so, and explains which
  connections keep an old certificate after it is replaced. Evidence is
  fixture tests only.

## 0.5.4 — 2026-12-25

- Fix native `docker exec`, `docker attach` and foreground `docker run`
  streams that ended after 31 seconds while the process kept running. On
  `Docker.CowboyHandler` they now last until its `:stream_timeout`, 24 hours
  by default, whatever the Incus connection's own `stream_timeout` is. The
  open limit still bounds opening them. `Raw.open/3` takes an optional
  `:stream_deadline` for this, which defaults to `:deadline`. A host that
  calls `Raw.open/3` itself with a short open deadline has to pass it.
  [#76](https://github.com/upmaru/opsmaru-containers/pull/76)
- Add `:follow_timeout` and `:transfer_timeout` to `Docker.Plug`, each up to
  24 hours. The first bounds followed logs, events, streaming stats and
  container wait. The second bounds image pull, push, load and save, classic
  builds, and container export and archive. Both default to
  `:stream_timeout`, which keeps its 5 minute default and 1 hour maximum and
  bounds everything else, including creates. `Docker.Plug.response_timeout/2`
  returns the limit for a request, so a host can match its listener's idle
  limit to it.
  [#75](https://github.com/upmaru/opsmaru-containers/pull/75)
- Add `:stream_timeout`, up to 24 hours, to `Transport.ExecBridge`. Without
  it a bridge stream still ends after the Incus connection's
  `stream_timeout`, 60 seconds by default, so a host that raises the Plug's
  limits has to set it too. It cannot be combined with `:request_context` or
  with a client that already carries a request context: such a dial is
  refused. `Nested.ensure/3` and `Nested.readiness/2` leave the option out of
  their probes and accept the same dialer. See
  [limits on long responses](https://github.com/upmaru/opsmaru-containers/blob/7ceb9b939fa3911ad6ceb42bbc71fd1091502fe9/docs/embedding.md#limits-on-long-responses).
  [#75](https://github.com/upmaru/opsmaru-containers/pull/75)
- Native followed logs last until the request's limit instead of the Incus
  connection's `stream_timeout`. A native wait whose event subscription has
  ended reads Incus once a second instead of without a pause. The native
  event collector renews its subscriptions daily instead of every 15
  minutes, because each renewal ends open followers.
  [#75](https://github.com/upmaru/opsmaru-containers/pull/75)
- Opening a native exec, file or event session is bounded by the time the
  request has left, not only by the Incus connection's `timeout`. Opening the
  session for the last log read takes at most 60 seconds.
  [#75](https://github.com/upmaru/opsmaru-containers/pull/75)
- Read a repeated query key by its first value everywhere, as dockerd does.
  A nested create or rename that repeats `name` was checked against native
  names by its last value, while dockerd used the first.
  [#75](https://github.com/upmaru/opsmaru-containers/pull/75)
- Evidence for this release is fixture tests only. Real Incus, a real Docker
  engine and Macus were not part of it.

## 0.5.3 — 2026-12-10

- Add opt-in standalone IPv4 TCP publication through Incus proxy devices,
  with fixed or allocated host ports. The host can read confirmed bindings
  and instance identity for listener reconciliation.
  [#71](https://github.com/upmaru/opsmaru-containers/pull/71)
- Add the optional `place_compose/3` callback. Hosts can choose an engine
  before an unlisted Compose project's first network, volume, or container
  create. A failed placement refuses the create, and existing placements
  still apply. A fixture verifies native Compose proxy inventory across
  create, start, and stop.
  [#72](https://github.com/upmaru/opsmaru-containers/pull/72)

## 0.5.2 — 2026-12-09

- Add opt-in `:loopback_port` to the Incus exec bridge. With the matching
  Go helper, hosts can connect to a verified published TCP port at
  `127.0.0.1` inside the engine. The existing Unix socket invocation and
  OCB1 framing retain their behavior.

## 0.5.1 — 2026-12-08

- Fix native Docker container state after an Incus host reboot. Docker list
  and inspect report an instance as stopped when live Incus state confirms
  it, even when the instance retains its previous running power marker.
  Compose can then start the original container. Active stop transitions
  remain protected.

## 0.5.0 — 2026-12-07

- Add opt-in native Docker Compose for exact host-selected projects on
  qualified ARM64 exOS LTS. The native lane supports managed IPv4 networks
  with per-bridge ACLs, service DNS and generated host files, shifted ZFS
  volumes, and guest TCP and UDP port bindings. Existing and unregistered
  Compose projects use the nested engine. Native request errors preserve
  the chosen project placement.
- Add qualified V2 mounts, copy-up and main-process attach. Newly created
  volumes keep copy-up metadata outside the mounted data directory.
  Existing volume records retain their original layout. The nested engine
  remains the Docker image store and handles BuildKit.
- Preserve raw terminal output in native Docker logs, including followed
  streams, while ordinary logs keep Docker multiplex framing.
- Add native health, restart and event reporting. Configured workloads
  report Docker's initial `starting` health before a confirmed probe.
  Native event readers use a separate bounded lease. Mutations can wait
  for reader recovery within the existing startup budget, and replay
  reports actual coverage gaps.
- Qualify the exact ARM64 shim on published exOS LTS with Incus 7.0.2.
  Both 42-step Compose workflows and the corrected archived traces passed.
  Dual-stack, AMD64 appliance support and macOS localhost forwarding
  require separate qualification. See the
  [native Compose acceptance report](https://github.com/upmaru/opsmaru-containers/blob/34cab392972eebf80d63e2ce1758320b969d9842/docs/native-compose-acceptance.md).

## 0.4.0 — 2026-12-06

- Add opt-in native Incus OCI support for eligible Docker containers.
  Hosts supply the native target, Linux init shim and placement policy.
  The native routes cover container lifecycle, inspection, listing, logs,
  output-only attach and exec. Existing hosts keep the nested engine by
  default. Docker Engine image operations and BuildKit continue through
  the nested engine. See [native containers](https://github.com/upmaru/opsmaru-containers/blob/bf9690782b1e2d0e52fe5534c21a3a08e0294380/docs/embedding.md#route-containers-to-the-native-engine).
- Fix native Docker errors to use `application/json` and let interactive
  exec finish when Incus reaches its output barrier. Require
  `opsmaru_incus ~> 0.2.11` for control-first exec sessions in the native
  image handoff. The packaged exec bridge retains the OCB1 protocol and
  the same Linux binaries when built with Go 1.25.14.
- Keep native create cleanup bounded after the request expires, verify an
  uncertain delete by observation, and report the instance name if cleanup
  cannot be confirmed. Give each image conversion its own temporary
  workspace when several projects share a nested engine. Reject native
  exec assignments to the shim's reserved `OPSMARU_EXEC_ENV` and
  `OPSMARU_EXEC_UNSET` controls. These fixes preserve the qualified init
  shim digest.
- Add opt-in IPv4 network listing, inspection, creation, removal and prune
  through a host-supplied Incus network registry, and a bounded IPv4 NIC
  activation operation in the Linux init shim. Compose workloads continue
  to use the nested engine while native Compose qualification is open.
- Record an 11-case native OCI differential on isolated exOS LTS with
  Incus 7.0.2 and published `opsmaru_incus` 0.2.11. That run used the
  earlier shim and a temporary IPv4 workaround for the draft nested image.
  The later production shim passed its own live NIC activation probe.
  See [native OCI acceptance](https://github.com/upmaru/opsmaru-containers/blob/bf9690782b1e2d0e52fe5534c21a3a08e0294380/docs/native-oci-acceptance.md#follow-up-differential-on-exos-lts--2026-12-06-ict)
  and [native Compose spike evidence](https://github.com/upmaru/opsmaru-containers/blob/bf9690782b1e2d0e52fe5534c21a3a08e0294380/docs/native-compose-spike.md#production-shim-ipv4-activation).

## 0.3.0 — 2026-12-04

- `Docker.CowboyHandler` serves raw streams on `Teals.Ranch` listeners
  (the `teals` package, a rustls TLS 1.3 Ranch transport).
  `Transport.CowboyStream` now takes its socket message tags from the
  transport's `messages/0` and handles teals' read EOF, so after the Docker
  CLI's stdin `close_notify` the engine sees EOF and its later output still
  reaches the client. On OTP `:ssl` that output is still lost. `:ssl` and
  `:tcp` behaviour is unchanged. `teals` is a test-only dependency.
- Add `Docker.Relays` and the handler option `:relay_registry`: a host
  starts a `Registry` with duplicate keys, each raw relay registers under its
  `host_peer` before the host policy runs, and `Relays.cancel/3` ends every
  relay for a key. It closes the engine stream and the client connection,
  answers a relay still in admission, the dial or the upstream handshake
  with a 403 (once the relay has handed the engine's accepted upgrade to the
  handler, the 101 is sent and the connection closes), and reports the new
  telemetry reason `:cancelled`. The reported status is always the one the
  client receives. `Raw.open/3` takes `commit_upgrade: false` for listeners
  that commit the upgrade where they write it.
  The registry must take duplicate keys.
- `Docker.Plug` takes the same `:relay_registry`, so `Relays.cancel/3` also
  ends a peer's long Plug responses, such as `docker run`'s `wait`
  long-poll, followed logs, events and streaming stats. Each request
  registers under `conn.private[:opsmaru_containers_peer]` before the host
  policy runs. On Plug.Cowboy over HTTP/1.1 the connection closes and a
  started response ends without its terminating chunk; a request that has
  not answered gets a 403 first, and one whose head is already on its way
  sends that head before closing, never a 101. Other adapters get the exit
  signal. A guard ends its own request within about 1.5 s, also after a
  short cancel timeout has returned `{:error, :timeout}`; `cancel` never
  kills a request process itself, so a reused process serving a later
  request is safe. If the registry stops, its Plug requests end with
  `reason: :not_ready`. A relay or request that cannot register is refused
  with a 503 before any dial, and so is one without a peer key (`host_peer`
  or `:opsmaru_containers_peer` unset) while a registry is configured.
- `Docker.CowboyHandler` forwards repeated `X-Docker-Expose-Session-Grpc-Method`
  request headers as separate headers. Cowboy joins repeated headers into one
  value, which hid every BuildKit session method from dockerd, so
  `docker buildx build` with the Docker driver failed with
  `no local sources enabled`. Found by Macus's qualification spike on an
  owner-private Unix socket.
- Evidence for this release is fixture tests: loopback OTP `:ssl`, TCP and
  `Teals.Ranch` listeners against a scripted engine, with OTP and Go
  `crypto/tls` clients. Separately, Macus's own acceptance of `develop` at
  `5d839dc` on its isolated teals runtime passed 3 of 3 runs: its Docker CLI
  gate cases, BuildKit, a two-peer cancel covering raw relays and Plug
  requests, and the 503 for a client without a peer key. That evidence is
  Macus-owned; it did not exercise the 403 during admission or the
  `:not_ready` ending after a registry stops.

## 0.2.0 — 2026-11-26

- Split `Raw.relay/4` into `Raw.open/3` and `Raw.run/4` for listeners that
  write the frontend handshake themselves. Both must run in the same process,
  and `relay/4` keeps its return values and wire bytes.
- Add `Docker.CowboyHandler`, compiled only when the host includes Cowboy, to
  serve Docker raw streams on a host-owned Cowboy listener with a fallback
  for everything else. Cowboy writes `101 Switching Protocols` where dockerd
  writes `101 UPGRADED`; the headers are identical. On TLS, output the engine
  sends after the client's `close_notify` is lost: OTP does not deliver it,
  so the relay refuses those writes and reports `:caller_closed`. How the
  pinned Docker CLI half-closes its hijacked TLS connection is not yet
  measured.
- Package the exec bridge as `Transport.ExecBridge`, an explicit opt-in
  dialer with validated options, visible byte limits, optional keepalive and
  a bounded close that never deletes or retries. The Go helper ships as
  source in `priv/exec_bridge` with a reproducible build and recorded
  digests. The bridge qualified on Incus 7.0.1, opsmaru_incus 0.2.10, Docker
  29.10.0 and arm64 as an acceptance script. The packaged module has fixture
  evidence only, and the intermittent stdin write stall stays open.
- Emit optional `:telemetry` exchange events (`start`, `request`, `stop`)
  from `Docker.Plug`, `Raw` and `Docker.CowboyHandler`, with bounded,
  secret-free metadata. The catalogue is in `docs/embedding.md`.
- Require `opsmaru_incus ~> 0.2.10` and add the optional `telemetry ~> 1.3`
  dependency.

## 0.1.0 — 2026-11-26

- Add the fixture-tested Docker relay foundation, the host embedding and
  nested lifecycle contracts, and the pinned Docker 29.10.0 route inventory.
  On the pinned stack (opsmaru_incus 0.2.10, isolated Incus 7.0.1, Docker
  Engine 29.10.0) the replacement bridge passed the exec qualification gates:
  six read-only differential cases, plus pinned Docker CLI 29.10.0, Compose
  5.8.0 and Buildx 0.39.1 checks (pull, run, attached exec, logs, build,
  image inspection, Compose up/down, BuildKit). The intermittent stdin write
  stall remains open, and Macus consumer acceptance is separate.
- Wire the release workflow for staged Hex publishing: keyless Workload
  Identity via the release environment, an initial 0.1.0 bootstrap wait,
  staged-release resume, and public checksum/docs verification before the
  GitHub Release.
