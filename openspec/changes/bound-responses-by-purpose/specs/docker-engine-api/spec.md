# Spec Delta

## ADDED Requirements

### Requirement: Response limits by route

`Docker.Plug` SHALL bound each response by a limit chosen from the request's route and query. Followed container logs, events, streaming stats and container wait SHALL use `:follow_timeout`. Image pull, push, load and save, classic build, container export and container archive SHALL use `:transfer_timeout`. Every other request SHALL use `:stream_timeout`. `:follow_timeout` and `:transfer_timeout` SHALL accept 1 ms to 24 hours and SHALL default to the value of `:stream_timeout`, whose maximum SHALL remain 1 hour. The query SHALL be read as dockerd reads it, taking the first value of a repeated key, and every check, route and native answer that depends on the query SHALL read the same value. A limit SHALL end the response whether or not data is flowing, and SHALL NOT cause a request to be sent again. The end of the client's connection and host cancellation SHALL end a response before its limit. `Docker.Plug.response_timeout/2` SHALL return the limit that applies to a request.

#### Scenario: Followed logs outlive the ordinary limit

- **WHEN** a client follows a container's logs, output keeps arriving, and `:stream_timeout` passes before `:follow_timeout`
- **THEN** the response continues to the engine's own end

#### Scenario: Finite logs keep the ordinary limit

- **WHEN** a client reads logs without `follow`
- **THEN** the response is bounded by `:stream_timeout`

#### Scenario: Repeated query key

- **WHEN** a client reads logs with `follow=1&follow=0`
- **THEN** the response is bounded by `:follow_timeout`, and with the values swapped by `:stream_timeout`

#### Scenario: Repeated name

- **WHEN** a client creates a nested container with `name=a&name=b`, and a native container is named `a`
- **THEN** the create is refused with a conflict and never reaches the nested engine

#### Scenario: A create is not extended

- **WHEN** a host sets `:follow_timeout` to 24 hours and a container create gets no answer from the engine
- **THEN** the create ends at `:stream_timeout` and is not sent again

#### Scenario: Open-ended does not mean unbounded

- **WHEN** a followed log is still sending at `:follow_timeout`
- **THEN** the response ends and its engine connection closes

#### Scenario: Cancelled follow

- **WHEN** the host cancels the peer of a followed log that has most of its limit left
- **THEN** the response ends within the cancel timeout with `reason: :cancelled`

#### Scenario: A host sets no new limit

- **WHEN** a host configures only `:stream_timeout`
- **THEN** every response ends at that limit, as before
