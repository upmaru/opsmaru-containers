# Spec Delta

## ADDED Requirements

### Requirement: Native follow lifetime

The Incus sessions behind native followed logs and native wait SHALL last until the request's deadline, whatever the Incus connection's own stream limit is. A native wait whose event subscription ends early SHALL keep re-reading the container at its re-read interval until its condition holds, its client leaves or its deadline passes. After a followed container stops, the reader SHALL spend at most 60 seconds opening a session for the last output. The native event collector SHALL keep its Incus subscriptions for 24 hours before it renews them.

#### Scenario: Following a container for longer than the connection's limit

- **WHEN** a client follows the logs of a running native container and the Incus connection's stream limit passes
- **THEN** later output still reaches the client

#### Scenario: Subscription lost during a wait

- **WHEN** the event subscription of a native wait ends while the container runs
- **THEN** the wait reads the container about once a second and still answers its exit code

#### Scenario: Followed container removed

- **WHEN** a followed native container is removed and no new session can be opened
- **THEN** the response ends within 60 seconds of the stop
