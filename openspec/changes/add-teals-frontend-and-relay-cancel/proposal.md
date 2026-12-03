# Proposal

## Why

Macus will serve the Docker Engine API on its Cowboy TLS gateway through `Docker.CowboyHandler` (Macus change `add-docker-engine`, task 1.6). Two gaps in 0.2.0 block that:

- **OTP `:ssl` loses output after stdin EOF.** The Docker CLI ends stdin on a hijacked TLS connection with a TLS 1.3 `close_notify`. OTP ends the session on it, so engine output written afterwards never reaches the client (design decision 4 of `add-cowboy-gateway-embedding`). Macus is moving its gateway to `teals` 0.1.0 (Hex, upmaru/teals), a rustls TLS 1.3 Ranch transport that keeps half-close. `Transport.CowboyStream` only understands `:ssl` and `:tcp` socket messages, so on a `Teals.Ranch` listener the relay never sees client data or EOF.
- **A host cannot end the Docker streams of a peer.** After takeover, the relay that owns the client socket and the backend runs in a process the library spawned, unlinked from anything the host holds. A Macus spike found that killing the Cowboy request process does not end the stream. When Macus revokes a client certificate, every Docker stream that certificate opened must end within 5 s, and the host has no handle to do that. Raw relays are not the only streams: a Macus real-Incus rerun on 2026-12-03 cancelled the attach and exec relays of an attached `docker run`, but the CLI stayed connected for about 17 s through its `POST /containers/{id}/wait` long-poll, which `Docker.Plug` serves. Followed logs, events and streaming stats have the same gap.

On 2026-12-03 Macus ran a scratch gateway on `Teals.Ranch` with a local patch to `CowboyStream`. The pinned Docker CLI 29.10.0 passed 21 of 21 exec, run and attach runs against a real engine and BuildKit built 3 of 3. That patch is the reference for the message handling, not its design.

## What Changes

- **`Transport.CowboyStream` handles teals sockets.** The reader takes the data, closed, error and passive tags from the Ranch transport's `messages/0` instead of matching `:ssl` and `:tcp` literally. It also handles teals' `{:teals_read_closed, socket}`:
  - `{:teals, s, data}`: client data.
  - `{:teals_read_closed, s}`: read EOF with writing still open. Engine output keeps flowing to the client.
  - `{:teals_closed, s}`: the connection ended. Read EOF, and later writes are refused as for `:ssl`.
  - `{:teals_error, s, reason}`: a read error.
  - `{:teals_passive, s}`: ignored.

  `:ssl` and `:tcp` keep their 0.2.0 behaviour. Only `active`, `send_timeout`, `send_timeout_close` and `exit_on_close` are set, all of which `Teals.Ranch.setopts/2` accepts.
- **Host-owned relay registry and cancel.** `Docker.CowboyHandler` takes an optional `:relay_registry`, the name of a `Registry` (`keys: :duplicate`) the host starts in its own supervision tree. Each raw relay registers under the request's `host_peer` before admission. A new `Opsmaru.Containers.Docker.Relays` module lists the relays registered for a key and cancels them: each ends at once in any phase, its client connection and backend close, and its exchange stops with the new reason `:cancelled`. A relay cancelled during admission, the dial or the upstream handshake is answered with a Docker-shaped 403; once the engine has accepted the upgrade the 101 is committed, and a cancel closes the connection after it. The library still starts no process of its own.
- **Plug requests in the same registry.** `Docker.Plug.init/1` takes the same optional `:relay_registry`. Each Plug request registers a small guard process under `conn.private[:opsmaru_containers_peer]` (the Plug's `host_peer`) before the host policy runs, and releases it when the request ends. `Relays.cancel/3` ends these requests too:
  - On Plug.Cowboy over HTTP/1.1 the connection is closed through Cowboy's `switch_protocol` without the terminating chunk, so a chunked response such as `wait` or followed logs ends as truncated, never as complete. A request that has not sent its response head gets a Docker-shaped 403 with `connection: close` first.
  - On other adapters and on HTTP/2 the request process is ended with the exit signal and the adapter decides how the connection ends.
- **Telemetry.** Add `:cancelled` to the closed `reason` set.
- **Test dependency.** `{:teals, "~> 0.1.0", only: :test}`. The library never references teals modules, so hosts without teals are unaffected.

Not in this change:

- A periodic recheck of the host policy for open streams. The host decides when to cancel.
- Cancelling relays that a host runs itself through `Raw.open/3` and `Raw.run/4`. The host already owns those processes.
- Releasing. Publishing a version that carries this change, the merged repeated-header fix (upmaru/opsmaru-containers#10) and the teals support is the user's call.

## Capabilities

### Modified Capabilities

- `docker-cowboy-gateway`: adds the teals frontend transport, host cancellation of raw relays and host cancellation of Plug requests.

## Impact

- **Code:** `Docker.Plug` (`:relay_registry`, guard registration and release), new internal `Docker.CowboyCloser` (the takeover that closes a cancelled Plug connection), `Transport.CowboyStream` (message tags, teals half-close), `Docker.CowboyHandler` (`:relay_registry`, registration, the 403 for a relay cancelled before the engine accepted the upgrade), new `Docker.Relays`, `Docker.Exchange` (`:cancelled`).
- **Wire behaviour:** unchanged for `:ssl`, `:tcp`, `Docker.Plug` and `Raw.relay/4`. Without `:relay_registry` the handler and the Plug behave as in 0.2.0.
- **Dependencies:** `teals` as a test-only dependency.
- **Documentation:** `docs/embedding.md` (teals listener, relay registry, `:cancelled`), `CHANGELOG.md`.
- **Evidence:** fixture evidence on a real `Teals.Ranch` listener with `Teals.Cowboy.StreamHandler` and a Go `crypto/tls` client, and on OTP `:ssl`. The Macus spike's real-engine runs used a local patch, not this code, so they are not evidence for it. Macus consumer acceptance stays Macus-owned.
