# Design

## Context

See [proposal.md](proposal.md). After `CowboyTunnel.takeover/7`, three processes hold a raw exchange:

```
Cowboy connection process   waits in takeover/7, monitors the relay
relay (spawned by handler)  owns the backend; runs Raw.run/4 → RawTunnel pumps (linked tasks)
CowboyStream reader         owns the client socket, monitors the relay
```

Before takeover the relay is in `Raw.open/3` (admission, dial, handshake), which runs synchronously and cannot read its mailbox. The handler process waits for it and a watcher ends it if the client goes away.

## Decisions

### 1. Socket message tags come from the transport

The reader calls `transport.messages/0` once and matches the data, closed, error and passive tags it returns. `ranch_ssl`, `ranch_tcp` and `Teals.Ranch` all implement it. The only teals message outside that tuple is `{:teals_read_closed, socket}`, which teals sends in place of the closed tag when the peer ended writing and the socket can still send. It is matched literally: deriving it from the tag names would be a convention, not an API.

What the closed tag means differs by transport:

| Transport | Closed tag | Writing afterwards |
| --- | --- | --- |
| `ranch_tcp` (`exit_on_close: false`) | `tcp_closed`: the peer's FIN | still open |
| `ranch_ssl` | `ssl_closed`: OTP ended the session | refused |
| `Teals.Ranch` | `teals_closed`: both directions ended | refused |

So the reader sets `peer_closed`, which makes `send/3` refuse further writes, on the closed tag of every transport except `ranch_tcp`. An unknown transport is treated like TLS: refusing is safe, writing into an ended session is not. `teals_read_closed` reports read EOF without setting `peer_closed`, so the relay forwards EOF to the engine and keeps writing its output, as over TCP.

After `teals_read_closed` teals makes the socket passive and reports read EOF again on each later arm. The reader never arms after EOF, so that is harmless. `teals_passive` only follows `active: n`, which the reader never sets, and is ignored.

Alternative considered: one hardcoded clause per teals message ahead of the existing ones, as the spike patch did. It works, but it binds the library to three transports by name when Ranch already says which tags a transport uses.

### 2. A host-owned `Registry`, keyed by `host_peer`

The host starts `{Registry, keys: :duplicate, name: Name}` and passes `relay_registry: Name` to the handler. The relay registers itself under `host_peer` as its first act, before `Raw.open/3`, with its exchange handle as the value. Registry entries disappear when the relay exits, so the registry never lists a dead relay for long and needs no cleanup.

`host_peer` is already the host's per-request identity hook (`request.host_peer` in the host callbacks). A host that wraps the handler can compute it per request, for example from the client certificate's fingerprint, and pass it with the other options.

Ordering: registration happens before the host's `context/1` and `authorize/2` run for that request. A host that first makes its policy refuse a peer and then calls `Relays.cancel/2` ends every relay of that peer: a relay registered before `cancel/2` read the registry is cancelled, and one registered after it is admitted only through the updated policy, which refuses it.

If the registry is not running, registration raises. The relay then refuses the request with a Docker-shaped 503 and `reason: :not_ready`, before any dial: a relay the host cannot cancel must not start. The same holds for a relay whose `host_peer` is unset: under `nil` it would share one key with every request missing a peer term, so a cancel for the peer's real key, such as a revoked certificate's fingerprint, would never reach it. With a registry configured, an unset key is therefore refused with the 503 "Docker request peer is not set" rather than registered; Plug requests follow the same rule for `conn.private[:opsmaru_containers_peer]`.

The registry must take duplicate keys. `Registry` has no public call that reports its key kind, so the library cannot refuse a unique-key registry up front. With one, the first relay for a key registers and works, and a second concurrent relay for the same key fails to register and gets the 503. The documentation says so rather than promising a refusal.

Alternatives considered:

- **A host callback for every relay** (`on_relay(pid, info)`). More general, but each host would rebuild the same registry, and the ordering guarantee would depend on host code.
- **A periodic policy recheck, as `opsmaru_incus`'s gateway lease does.** It adds a timer per stream and a recheck budget, and a slow host callback then ends healthy streams. The host knows when a certificate is revoked, so it should say so.
- **A library-started registry.** The library must not start processes.

### 3. Cancel is an exit signal

`Relays.cancel(registry, host_peer, timeout \\ 5_000)` looks up the relays, records `:cancelled` on each exchange (the first recorded reason wins), sends each relay the exit signal `{:shutdown, :cancelled}` and waits for each to exit. One still alive after half the timeout (only possible if it traps exits) is killed. It returns `{:ok, count}`.

An exit signal works in every phase, including inside `Raw.open/3`, which cannot read its mailbox. Killing the relay is already how the handler ends it (deadline, lost caller, failed takeover), and what follows is already tested:

- the RawTunnel pump tasks are linked and die with it;
- the backend it dialed closes with its owner, and linked bridge processes exit;
- the CowboyStream reader monitors it and exits, so the client socket's owner is gone: OTP `:ssl` closes the connection, and teals closes it as `close/1` does, within its `close_timeout` (1 s by default);
- the Cowboy connection process in `takeover/7` monitors it, closes the socket and exits;
- the exchange observer monitors it and emits the stop event with the recorded `:cancelled`.

During admission, the dial or the upstream handshake, the handler sees the relay exit with `{:shutdown, :cancelled}` and replies 403 `{"message":"Docker stream cancelled by the host"}`, committed with `reason: :cancelled`. An upstream request already sent is never retried.

Once the engine has accepted the upgrade, the relay sends `{:upgrade, response}` to the handler. The handler, not the relay, commits the 101 to the exchange, as it casts `switch_protocol` (`Raw.open/3` is called with `commit_upgrade: false`). A relay's messages reach the handler before its `:DOWN`, so there are two cases:

- The relay sent the upgrade before the cancel: the handler commits and casts the switch, and Cowboy writes the 101 whatever the handler does after that, so checking for the relay's exit before the cast would only narrow the window, not close it. `CowboyTunnel.takeover/7` finds the relay gone and closes the connection with no stream bytes, and the exchange stops with status 101 and `reason: :cancelled`.
- The relay died after the engine accepted but before it sent the upgrade: the handler sees only the `:DOWN` and answers the 403, and the exchange stops with status 403, `outcome: :sent` (the engine saw the request) and `reason: :cancelled`.

Either way the status the exchange reports is the one the client receives. In review of the 0.3.0 release, `Raw.open/3` committed the 101 itself, so a cancel in that window reported 101 while the client got the 403.

### 4. Plug requests register a guard

`Docker.Plug` runs in the host adapter's request process, which the library does not own. On Cowboy that process is linked to the connection, and when it dies mid-response Cowboy ends the stream cleanly: a chunked response gets its terminating chunk and the connection stays open. A `docker run` waiting on `POST /containers/{id}/wait` would then read a complete, empty response. Killing the request process is therefore not enough.

With `:relay_registry`, `Docker.Plug.call/2` spawns a guard before admission. The guard traps exits, registers under `conn.private[:opsmaru_containers_peer]` with `{:plug, exchange, request_pid}` as its value, and monitors the request process. The request releases it synchronously when it ends (the guard unregisters before it replies), so on adapters that serve several requests in one process the next request is never cancelled for the previous one. If the guard cannot register, the request gets the same Docker-shaped 503 as a raw relay, before admission.

Before it hands its response head to the adapter, the request tells the guard it is responding and waits for the reply; once the adapter has the head, it tells the guard it is sent and waits again. The guard handles messages one at a time, so it knows whether a cancel landed before the head (waiting), while the head is on its way (responding, for example inside a host `before_send` callback), or after it (sent). When `Relays.cancel/3` sends the guard its exit signal:

- **Plug.Cowboy over HTTP/1.1** (`conn.adapter` is `{Plug.Cowboy.Conn, req}`): the guard sends Cowboy stream commands to the connection process on the request's stream.
  - If the request was not yet responding, the guard first sends `{:response, 403, headers, body}` with `connection: close` and the body `{"message":"Docker request cancelled by the host"}`, and commits 403 with `reason: :cancelled`.
  - Then it sends `{:switch_protocol, %{}, Docker.CowboyCloser, nil}`. Cowboy sends no 101 once a response has started and no terminating chunk, stops the request process, and calls `CowboyCloser.takeover/7`, which closes the socket. The client sees its chunked response end without the last chunk, which HTTP clients report as an unexpected EOF.
  - Both commands come from the guard, so they reach the connection in order. The guard does not kill the request process itself; it waits for Cowboy to stop it and kills it only if it is still alive after a second.
  - If the head is on its way, a `switch_protocol` from the guard could reach Cowboy before the head, and Cowboy would answer the ordinary request with a 101. So the guard waits for the request's "sent" message and answers it with the close: the request process sends `switch_protocol` itself, after its head, and Erlang delivers both to the connection in order. The wait shares the guard's one-second budget; if the head never comes, the guard kills the request.
- **Any other adapter, or HTTP/2:** the guard sends the request process the exit signal `{:shutdown, :cancelled}`. How the connection then ends is the adapter's choice and is not verified here.

The exchange observer sees the request process exit and stops with the recorded `:cancelled`. `Relays.cancel/3` waits for the guard, which exits once the request process has, and returns `{:ok, count}` only then.

`cancel/3` never kills a guard, nor the request process it saved. After a release, an adapter that reuses request processes may already be serving a later request in that process, and nothing outside the guard can tell. The guard can: once it is ending its request it answers a release only when that request has finished on its own, and then exits without killing anything; until then the request process cannot move on, because its handshake and release calls wait for the guard. The guard's own one-second budget plus a 500 ms kill wait bound its work at about 1.5 s. A guard still alive at the end of the timeout makes `cancel/3` return `{:error, :timeout}` while the guard finishes ending its request. Raw relays, which are their own request, are still killed at half the timeout. While waiting, `cancel/3` checks each remaining entry, so one that exited while an earlier one was awaited is never treated as a straggler.

An earlier revision killed a straggling guard together with its saved request process. That leaves a request running unregistered if only the guard dies, and kills an unrelated later request if the guard had just released, so both were dropped.

`Registry.register/3` links the guard to its registry partition. The guard traps exits, so an exit from that link (the host stopped or restarted the registry) reaches it as a message. Its registration is gone and `cancel/3` could no longer find the request, so the guard ends the request the same way as a cancel, with a Docker-shaped 503 "Docker relay registry is not available" in place of the 403, and records `reason: :not_ready`, as a request that cannot register at all.

Alternative considered: closing the connection by killing the Cowboy connection process. It ends every stream on the connection and is invisible to Cowboy's own shutdown; the `switch_protocol` path is the takeover Cowboy already supports and `Docker.CowboyHandler` already uses.

## Risks / Trade-offs

- **Output in flight is dropped on cancel.** Cancel is for revocation and shutdown, so the stream ends without a graceful EOF. The client sees the connection close.
- **`host_peer` granularity is the host's choice.** A static `host_peer` in the dispatch options puts every relay under one key.
- **Plug requests on adapters other than Plug.Cowboy** end by the exit signal only. Whether the connection closes and how a chunked response ends is up to the adapter.
- **The guard costs one process and three round trips per Plug request** when `:relay_registry` is set: register, responding and sent, release.
- **teals is evidenced by fixtures here.** The Docker CLI runs on teals in the Macus spike used a local patch, not this code. They are not evidence for this change.
