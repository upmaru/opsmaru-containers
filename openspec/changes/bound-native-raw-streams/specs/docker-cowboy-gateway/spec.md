# Spec Delta

## ADDED Requirements

### Requirement: Open and stream limits of native raw streams

`Docker.CowboyHandler` SHALL bound the open phase of a raw stream by `:admission_timeout` plus `:dial_timeout`, and an open raw stream by `:stream_timeout`, for the native engine as for the nested one. `Raw.open/3` SHALL accept an optional `:stream_deadline` for the lifetime of a native stream, and SHALL use `:deadline` for it when the option is absent.

#### Scenario: Native stream passes the open limit

- **WHEN** a native attach or attached exec is still open when `:admission_timeout` plus `:dial_timeout` has passed
- **THEN** the stream stays open and carries bytes in the directions it had before

#### Scenario: Native stream reaches the stream limit

- **WHEN** a native attach or attached exec is still open at `:stream_timeout`
- **THEN** its client connection and its Incus session close

#### Scenario: Incus does not open the exec

- **WHEN** Incus does not answer the start of an attached exec within the open limit
- **THEN** the client receives an HTTP error and the exec is not sent again

#### Scenario: Host passes one deadline

- **WHEN** a host calls `Raw.open/3` without `:stream_deadline`
- **THEN** a native stream ends at `:deadline`, as before
