# Spec Delta

## ADDED Requirements

### Requirement: Native raw stream lifetime

The Incus channels behind a native attached exec and a native interactive attach SHALL last until the stream's deadline, whatever the Incus connection's own stream limit is, and SHALL end with the process that opened them. After an output-only attach's container has stopped, the library SHALL stop trying to read the last output after at most 60 seconds.

#### Scenario: Exec longer than the connection's limit

- **WHEN** a native attached exec is still running when the Incus connection's stream limit passes
- **THEN** its later output still reaches the client, and its exit code is recorded when it ends

#### Scenario: Attach waits for a start

- **WHEN** a client attaches interactively to a stopped native container that starts after the open limit has passed
- **THEN** the attach joins the new run

#### Scenario: Process outlives its output

- **WHEN** a native attached exec closes its output while its process keeps running
- **THEN** the library polls Incus for the exit at most about once a second, and records the real exit code
