# Tasks

Evidence classes stay distinct. Fixture tests run the handler on real loopback listeners (OTP `:ssl`, plain TCP and `Teals.Ranch` with `Teals.Cowboy.StreamHandler`) against a scripted engine. The Macus spike's real-engine Docker CLI runs used a local patch and are not evidence for this code. Macus consumer acceptance stays Macus-owned.

## 1. Teals frontend transport

- [x] 1.1 Take the reader's data, closed, error and passive tags from `transport.messages/0` and handle `{:teals_read_closed, socket}` as read EOF that keeps writing open (design decision 1). Set `peer_closed` on the closed tag of every transport but `ranch_tcp`.
- [x] 1.2 Add `teals` as a test-only dependency and a `Teals.Ranch` fixture listener with `Teals.Cowboy.StreamHandler`. On it, verify with the Go `crypto/tls` client:
  - client `close_notify` after stdin forwards EOF to the engine and engine output written afterwards still reaches the client (exec with redirected stdin);
  - client `close_notify` straight after the 101 with no stdin, then engine output (exec and run without stdin);
  - engine EOF first sends `close_notify` and the client's later bytes still arrive;
  - buffered stdin, the engine tail and tunnelled bytes in both directions, with exact telemetry byte counts.
- [x] 1.3 Verify that the existing `:ssl` and `:tcp` half-close, takeover and cleanup tests pass unchanged.

  - Verified on 2026-12-03 by `test/opsmaru/docker_cowboy_teals_test.exs` ("teals transport") on teals 0.1.0 from Hex, and by the unchanged `test/opsmaru/docker_cowboy_handler_test.exs` (its Go client helpers moved to `test/support/go_client.ex`). With the 0.2.0 `CowboyStream` restored, 7 of the 11 new tests fail.
  - An OTP `:ssl` client usually answers the server's `close_notify` by closing TCP without its own, which teals reports as `:truncated` (`:caller_closed`); sometimes its own `close_notify` gets out first and the exchange ends cleanly. The OTP-client teals tests accept either. The Go `crypto/tls` client always ends cleanly.

## 2. Relay cancellation

- [x] 2.1 Add `:relay_registry` to `Docker.CowboyHandler`, registration under `host_peer` before admission, the 503 refusal when registration fails, and the 403 for a relay cancelled before the 101 (design decisions 2 and 3).
- [x] 2.2 Add `Docker.Relays` with `list/2` and `cancel/3`, and `:cancelled` to the exchange reason set.
- [x] 2.3 Verify that:
  - cancelling a peer ends its taken-over relays on OTP `:ssl` and on teals within 5 s: both clients see the connection close, the engine sees EOF, and each exchange stops with `reason: :cancelled`;
  - a relay registered under another `host_peer` keeps relaying;
  - a relay cancelled during admission answers 403 with `reason: :cancelled` and never dials;
  - a relay cancelled after the engine accepted the upgrade, with the handler held before its switch, sends the 101 and then closes, with status 101 and `reason: :cancelled`;
  - a missing registry answers 503 and never dials;
  - without `:relay_registry` nothing registers;
  - the registry lists no relay after its exchange ends.

  - Verified on 2026-12-03 by `test/opsmaru/docker_cowboy_teals_test.exs` ("relay cancellation"), including a relay that traps exits, which `cancel/3` kills after half its timeout.

## 3. Documentation and checks

- [x] 3.1 Document the teals listener, the relay registry and its ordering guarantee, and `:cancelled` in `docs/embedding.md` and the module docs. Add the change to the `Unreleased` section of `CHANGELOG.md`.
- [x] 3.2 Run `mise run check` and `openspec validate --all --strict --no-interactive`.

  - `mise run check` passed on 2026-12-03: format, compile, strict Credo, 158 tests, the reference check, strict OpenSpec validation and `check:bridge`. `mise run check:consumer` passed as well.
- [x] 3.3 Record the evidence classes this change adds, and that the change sits on `develop` with the repeated-header fix (upmaru/opsmaru-containers#10). Do not release.

  - Recorded on 2026-12-03. This change adds fixture evidence only: loopback OTP `:ssl`, TCP and `Teals.Ranch` listeners with a scripted engine, OTP and Go `crypto/tls` clients. It adds no real-engine, real-Incus or Macus evidence, and no ledger entry changed. The branch starts from `develop` at the merge of #10. No release, tag or publish was made.
