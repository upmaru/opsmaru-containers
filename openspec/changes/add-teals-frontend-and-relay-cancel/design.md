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

If the registry is not running, registration raises. The relay then refuses the request with a Docker-shaped 503 and `reason: :not_ready`, before any dial: a relay the host cannot cancel must not start.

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

Once the engine has accepted the upgrade, `Raw.open/3` commits its 101 to the exchange and the relay sends `{:upgrade, response}` to the handler. A cancel from then on is not turned into a 403:

- the request event has already reported status 101, and the engine has accepted the stream;
- after the handler casts `switch_protocol`, Cowboy writes the 101 whatever the handler does, so checking for the relay's exit before the cast would only narrow the window, not close it.

So the 101 goes out, `CowboyTunnel.takeover/7` finds the relay gone and closes the connection with no stream bytes, and the exchange stops with status 101 and `reason: :cancelled`.

## Risks / Trade-offs

- **Output in flight is dropped on cancel.** Cancel is for revocation and shutdown, so the stream ends without a graceful EOF. The client sees the connection close.
- **`host_peer` granularity is the host's choice.** A static `host_peer` in the dispatch options puts every relay under one key.
- **teals is evidenced by fixtures here.** The Docker CLI runs on teals in the Macus spike used a local patch, not this code. They are not evidence for this change.
