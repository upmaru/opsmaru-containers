# Spec Delta

## ADDED Requirements

### Requirement: Teals frontend transport

The Cowboy frontend stream SHALL take its socket message tags from the Ranch transport's `messages/0`, so a `Teals.Ranch` listener works as `ranch_ssl` and `ranch_tcp` do. A teals `{:teals_read_closed, socket}` SHALL be read EOF that keeps writing open: the relay SHALL forward EOF to the engine and keep delivering engine output to the client. The closed tag of every transport except `ranch_tcp` SHALL end writing, so a later engine write ends the exchange with `reason: :caller_closed`. A teals passive message SHALL be ignored. The stream SHALL set only options `Teals.Ranch.setopts/2` accepts. Behaviour on `ranch_ssl` and `ranch_tcp` SHALL NOT change.

#### Scenario: Exec with redirected stdin over teals

- **WHEN** a client on a `Teals.Ranch` listener sends stdin and then `close_notify` on a raw stream
- **THEN** the engine receives the stdin followed by EOF, and engine output written after that EOF reaches the client followed by `close_notify`

#### Scenario: Exec without stdin over teals

- **WHEN** a client on a `Teals.Ranch` listener sends `close_notify` immediately after the 101
- **THEN** the engine observes EOF on its input and the client still receives all engine output

#### Scenario: Engine closes output first over teals

- **WHEN** the engine ends its output first on a teals raw stream
- **THEN** the client reads all output followed by `close_notify`, and bytes the client sends afterwards reach the engine

#### Scenario: OTP TLS unchanged

- **WHEN** a client on an OTP `:ssl` listener sends `close_notify` first
- **THEN** the relay forwards EOF to the engine and a later engine write ends the exchange with `reason: :caller_closed`, as in 0.2.0

### Requirement: Host cancellation of raw relays

`Docker.CowboyHandler` SHALL accept an optional `:relay_registry`, the name of a host-started `Registry` with duplicate keys. With it, each raw relay SHALL register itself under the request's `host_peer` before the host policy runs for that request. If registration fails, or `host_peer` is unset, the relay SHALL answer a Docker-shaped 503 with `reason: :not_ready` and SHALL NOT dial. `Opsmaru.Containers.Docker.Relays` SHALL list the relays registered under a key and SHALL cancel them. A cancelled relay SHALL end in any phase, close its backend and its client connection, and stop its exchange with `reason: :cancelled`. A relay cancelled during admission, the dial or the upstream handshake SHALL be answered with a Docker-shaped 403 and SHALL NOT be retried. A relay cancelled after it handed the engine's accepted upgrade to the handler SHALL send the 101 and then close the connection with no stream bytes. The status the exchange reports SHALL be the status the client receives. The library SHALL start no process for the registry. Without `:relay_registry`, the handler SHALL behave as before.

#### Scenario: Certificate revoked during streams

- **WHEN** a host has taken-over raw relays for one `host_peer` on an OTP `:ssl` listener and on a `Teals.Ranch` listener, and calls `Relays.cancel/2` for that key
- **THEN** within 5 s every one of those clients sees its connection close, the engine sees EOF on every backend, and each exchange stops with `reason: :cancelled`

#### Scenario: Other peers keep streaming

- **WHEN** relays for two `host_peer` values are open and the host cancels one of them
- **THEN** the relay of the other `host_peer` keeps relaying in both directions

#### Scenario: Cancelled during admission

- **WHEN** the host cancels a relay while its host policy is still running
- **THEN** the client receives a Docker-shaped 403, the engine is never dialed and the exchange stops with `reason: :cancelled`

#### Scenario: Cancelled after the engine accepted the upgrade

- **WHEN** the host cancels a relay after the engine accepted the upgrade and the relay handed it to the handler, but before the handler cast the switch to Cowboy
- **THEN** the client receives the 101 followed by a closed connection with no stream bytes, the exchange reports no status before the handler takes the upgrade, and it stops with status 101 and `reason: :cancelled`

#### Scenario: Registry not running for a raw relay

- **WHEN** `:relay_registry` names a registry that is not running
- **THEN** the client receives a Docker-shaped 503 and the engine is never dialed

#### Scenario: Raw relay without a peer key

- **WHEN** `:relay_registry` is set and `host_peer` is not
- **THEN** the client receives a Docker-shaped 503 "Docker request peer is not set", nothing registers and the engine is never dialed

### Requirement: Host cancellation of Plug requests

`Docker.Plug.init/1` SHALL accept the same optional `:relay_registry`. With it, each Plug request SHALL register under `conn.private[:opsmaru_containers_peer]` before the host policy runs for that request, and SHALL be unregistered when the request ends. If registration fails, or `conn.private[:opsmaru_containers_peer]` is unset, the request SHALL be answered with a Docker-shaped 503 with `reason: :not_ready` before admission. `Relays.cancel/3` SHALL end registered Plug requests: the engine stream SHALL close and the exchange SHALL stop with `reason: :cancelled`. On Plug.Cowboy over HTTP/1.1 the client connection SHALL close; a response already started SHALL end without its terminating chunk, and a request that has not sent its response head SHALL first be answered with a Docker-shaped 403 with `connection: close`. An ordinary request SHALL never be answered with a 101. On other adapters the request process SHALL be ended with the exit signal `{:shutdown, :cancelled}`. When `Relays.cancel/3` returns `{:ok, count}`, every cancelled request process SHALL have exited. `Relays.cancel/3` SHALL NOT kill a guard or the request process it saved; a request still ending at the end of the timeout SHALL be reported as `{:error, :timeout}` and SHALL still be ended by its guard. If the registry stops while a Plug request is registered, the request SHALL end as if cancelled, answered with a Docker-shaped 503 instead of the 403, and its exchange SHALL stop with `reason: :not_ready`. Without `:relay_registry`, the Plug SHALL behave as before.

#### Scenario: Revoked peer with a wait long-poll and followed logs

- **WHEN** a peer has an open `POST /containers/{id}/wait` long-poll on an OTP `:ssl` listener and a `GET /containers/{id}/logs?follow=1` stream on a `Teals.Ranch` listener, both served by `Docker.Plug` through Plug.Cowboy, and the host calls `Relays.cancel/2` for that peer
- **THEN** within 5 s both client connections close without a terminating chunk, the engine sees EOF on both backends, and both exchanges stop with `reason: :cancelled`

#### Scenario: Other peer untouched

- **WHEN** another peer has a followed logs stream open while the first peer is cancelled
- **THEN** that stream keeps delivering output and ends normally

#### Scenario: Plug request cancelled before its response head

- **WHEN** the host cancels a Plug request while its host policy is still running
- **THEN** the client receives a Docker-shaped 403 followed by a closed connection, the engine is never dialed and the exchange stops with status 403 and `reason: :cancelled`

#### Scenario: Plug request cancelled while its head is on its way

- **WHEN** the host cancels a Plug request after the request has started to send its response head, for example while a host `before_send` callback runs
- **THEN** the client receives that response head, never a 101, and then a closed connection, and the exchange stops with `reason: :cancelled`

#### Scenario: Cancel with a short timeout

- **WHEN** the host cancels a peer with a 50 ms timeout while that peer's Plug request is still handing over its response head
- **THEN** `Relays.cancel/3` returns `{:error, :timeout}`, the guard is not killed, and the guard still sends the head and closes the connection once the head is handed over

#### Scenario: Saved request process is never killed

- **WHEN** a registered guard does not exit within the cancel timeout
- **THEN** `Relays.cancel/3` returns `{:error, :timeout}` and neither the guard nor the request process it saved is killed

#### Scenario: Registry stopped under a Plug request

- **WHEN** the host stops the registry while a Plug request is streaming followed logs
- **THEN** the client connection closes without a terminating chunk, the engine sees EOF and the exchange stops with `reason: :not_ready`

#### Scenario: Plug request without a peer key

- **WHEN** `:relay_registry` is set and the request carries no `:opsmaru_containers_peer`
- **THEN** the request is answered with a Docker-shaped 503 "Docker request peer is not set", nothing registers and the host policy does not run

#### Scenario: Plug request finishes

- **WHEN** a registered Plug request ends normally
- **THEN** its registration is gone and a later cancel for that peer does not affect the process that served it
