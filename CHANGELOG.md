# Changelog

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
