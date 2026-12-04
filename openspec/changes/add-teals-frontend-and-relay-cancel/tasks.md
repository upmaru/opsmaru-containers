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
  - a relay cancelled after the engine accepted the upgrade, with the handler held before its switch, sends the 101 and then closes, with status 101 and `reason: :cancelled`, and no status is committed while the upgrade waits for the handler;
  - a missing registry answers 503 and never dials;
  - without `:relay_registry` nothing registers;
  - the registry lists no relay after its exchange ends.

  - Verified on 2026-12-03 by `test/opsmaru/docker_cowboy_teals_test.exs` ("relay cancellation"), including a relay that traps exits, which `cancel/3` kills after half its timeout.

## 3. Plug request cancellation

- [x] 3.1 Add `:relay_registry` to `Docker.Plug.init/1`, the guard (registration before admission, the responding handshake, synchronous release), the 503 refusal when registration fails, and `Docker.CowboyCloser` (design decision 4).
- [x] 3.2 Verify on Plug.Cowboy behind `Docker.CowboyHandler`:
  - cancelling a peer ends its `wait` long-poll on OTP `:ssl` and its followed logs on teals, together with a raw exec relay, within 5 s: each connection closes without a terminating chunk, every backend sees EOF, and every exchange stops with `reason: :cancelled`;
  - another peer's followed logs keep streaming and end normally;
  - a Plug request cancelled during admission answers 403 and closes, with no dial;
  - a missing registry answers 503 with no admission;
  - a finished request leaves no registration.
- [x] 3.3 Verify that a Plug request on a non-Cowboy adapter ends with the exit signal.
- [x] 3.4 Close the gaps found in review of PR #12: a cancel with a short timeout reports `{:error, :timeout}` and never kills a guard or its saved request process, while the guard still ends its request; a cancel while the head is on its way (`before_send`) sends the head and then closes, never a 101; a stopped registry ends its guarded requests with `reason: :not_ready` (503 during admission); with a registry configured, a raw relay or Plug request without a peer key is refused with a 503 instead of registering under `nil`.

  - Verified on 2026-12-03 by `test/opsmaru/docker_cowboy_teals_test.exs` ("Plug request cancellation"): Plug.Cowboy behind `Docker.CowboyHandler` on OTP `:ssl` and `Teals.Ranch`, and `Plug.Test` for the exit-signal path, including one process serving a finished request and then a cancelled one. With the guard forced to the exit-signal path on Cowboy, the wait/logs test and the admission test fail: Cowboy then ends the `wait` response with its terminating chunk and answers 500 during admission.
  - Task 3.4 verified on 2026-12-04 by five tests in the same describe block: a 50 ms cancel while `before_send` holds the head, a guard that outlives the timeout beside a live saved request process, a `before_send` that holds the head during a normal cancel, a registry stopped mid-stream and one stopped during admission. Each was checked against a mutation of the fix: the revision that killed straggling guards with their saved request process fails both timeout tests; with the guard closing at once while the head is held the client receives `HTTP/1.1 101 Switching Protocols`; ignoring the registry's exit fails both registry tests. Two more tests cover the unset peer key, one for a raw relay and one for a Plug request; with the `nil` refusal removed both get past registration.
  - A Go `crypto/tls` client reads a cancelled raw relay as a clean EOF on both OTP `:ssl` and teals (test "a Go client reads a cancelled raw relay as a clean EOF"). The pinned Docker CLI v29.10.0 (`cli/command/container/exec.go`) then takes `docker exec`'s exit code from `ExecInspect`, so a cancelled exec exits 0 unless the host's policy refuses that call. Neither OTP `:ssl` nor teals 0.1.0 offers an abortive close that would surface as a read error, so the library cannot change this; the documentation tells hosts to update their policy before cancelling.

## 4. Documentation and checks

- [x] 4.1 Document the teals listener, the relay registry for raw relays and Plug requests and its ordering guarantee, and `:cancelled` in `docs/embedding.md` and the module docs. Add the change to the `Unreleased` section of `CHANGELOG.md`.
- [x] 4.2 Run `mise run check` and `openspec validate --all --strict --no-interactive`.

  - `mise run check` passed on 2026-12-03: format, compile, strict Credo, the full suite, the reference check, strict OpenSpec validation and `check:bridge`. `mise run check:consumer` passed as well.
- [x] 4.3 Record the evidence classes this change adds, and that the change sits on `develop` with the repeated-header fix (upmaru/opsmaru-containers#10). Do not release.

  - Recorded on 2026-12-03. This change adds fixture evidence only: loopback OTP `:ssl`, TCP and `Teals.Ranch` listeners with a scripted engine, OTP and Go `crypto/tls` clients. It adds no real-engine, real-Incus or Macus evidence, and no ledger entry changed. Macus reported a real-Incus rerun of commit `c00cffe` (teals and raw relay cancel) on 2026-12-03: that is Macus-owned evidence for that commit, not for the Plug cancellation added afterwards. The branch starts from `develop` at the merge of #10. No release, tag or publish was made.
  - Macus reported its acceptance of `develop` at `5d839dc` (the merge of #12) on 2026-12-04: spike `b381593` on its isolated teals runtime, with opsmaru_incus `5412c6c` (whose `lib/` matches 0.2.11), passed 3 of 3 runs. Its Docker CLI gate cases (21/21), BuildKit (3/3) and Incus file transfers passed. In a two-peer cancel, `cancel/3` on the Docker CLI's peer returned `{:ok, 7}` and ended its attached `run`, attached exec, followed logs and events, while the other peer's Plug followed logs and `wait` kept going; cancelling that peer then ended its followed logs without a terminating chunk. A client without a peer key got the 503 on `containers/json`, `_ping` and a raw attach. This is Macus-owned evidence for that commit; it did not exercise the 403 during admission or the `:not_ready` ending after a registry stops. `release/0.3.0` starts from `develop` at `5d839dc` to prepare 0.3.0; the release itself is recorded after its merge.
- [x] 4.4 Close what review and CI found on the 0.3.0 release PR (#13): the handler, not `Raw.open/3`, commits an accepted upgrade's 101, so a relay cancelled before it hands the upgrade over reports the 403 the client receives (design decision 3); and the telemetry suite detaches its handlers after each test, so a blocking `:stop` handler from its passivity test no longer holds later suites' exchange observers.

  - Verified on 2026-12-04. The held-handler test now also refutes any request event while the upgrade waits in the suspended handler's mailbox; with the handler passing `commit_upgrade: true` it fails, receiving the request event with status 101. With CI's seed 447199 and `--max-cases 6`, 37 Cowboy and teals tests failed on `develop`'s test code (every one waiting for a `:stop` event); with the detach they pass.
