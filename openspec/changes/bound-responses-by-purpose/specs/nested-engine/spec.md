# Spec Delta

## ADDED Requirements

### Requirement: Exec bridge stream lifetime

`Transport.ExecBridge` SHALL accept an optional `:stream_timeout` of 1 ms to 24 hours that sets the lifetime of the exec channels it opens. Without it, the channels SHALL keep the lifetime of the Incus connection the host supplied. The option SHALL NOT change the host's client, the time allowed to create the exec, or the relay's own deadline. An invalid value, or one combined with `:request_context` or with a client that already carries a request context, SHALL fail the dial with `{:error, :invalid_options}` before any exec is created. `Nested` probes through the packaged bridge SHALL dial without the option and stay bound to the caller's request context.

#### Scenario: Stream longer than the connection's own limit

- **WHEN** the bridge dials with a `:stream_timeout` longer than the Incus connection's, and the engine is still sending when the connection's limit passes
- **THEN** the stream continues

#### Scenario: Option omitted

- **WHEN** the bridge dials without `:stream_timeout`
- **THEN** the exec is created with the host's client unchanged

#### Scenario: Client bound to a request context

- **WHEN** the bridge dials with a `:stream_timeout` and the target's client carries a request context
- **THEN** the dial fails with `{:error, :invalid_options}` and no exec is created

#### Scenario: Probing with the dialer that serves requests

- **WHEN** a host passes a bridge dialer with a `:stream_timeout` to `Nested.readiness/2`
- **THEN** the probe reaches the engine and ends with the caller's request context
