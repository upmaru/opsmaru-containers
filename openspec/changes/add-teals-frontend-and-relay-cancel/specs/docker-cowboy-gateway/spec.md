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

`Docker.CowboyHandler` SHALL accept an optional `:relay_registry`, the name of a host-started `Registry` with duplicate keys. With it, each raw relay SHALL register itself under the request's `host_peer` before the host policy runs for that request. If registration fails, the relay SHALL answer a Docker-shaped 503 with `reason: :not_ready` and SHALL NOT dial. `Opsmaru.Containers.Docker.Relays` SHALL list the relays registered under a key and SHALL cancel them. A cancelled relay SHALL end in any phase, close its backend and its client connection, and stop its exchange with `reason: :cancelled`. A relay cancelled during admission, the dial or the upstream handshake SHALL be answered with a Docker-shaped 403 and SHALL NOT be retried. A relay cancelled after the engine accepted the upgrade SHALL send the committed 101 and then close the connection with no stream bytes. The library SHALL start no process for the registry. Without `:relay_registry`, the handler SHALL behave as before.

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

- **WHEN** the host cancels a relay after the engine accepted the upgrade but before the handler cast the switch to Cowboy
- **THEN** the client receives the 101 followed by a closed connection with no stream bytes, and the exchange stops with status 101 and `reason: :cancelled`

#### Scenario: Registry not running

- **WHEN** `:relay_registry` names a registry that is not running
- **THEN** the client receives a Docker-shaped 503 and the engine is never dialed
