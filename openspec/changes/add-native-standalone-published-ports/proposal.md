# Proposal

## Why

A Docker publish request currently makes a standalone create ineligible for native placement. Hosts with a qualified Incus workload project need to keep otherwise eligible containers such as PostgreSQL on native OCI while exposing their confirmed guest publications.

## What Changes

- Let a host opt a native target into Incus proxy devices independently of managed Compose networks.
- Extend native placement to otherwise eligible standalone IPv4 TCP `-p` requests on qualified targets. Reuse the existing fixed and dynamic allocation and lifecycle behavior for ports.
- Give the host a read-only inventory of active, owned publications backed by exact Incus proxy devices.

## Capabilities

### New Capabilities

- `native-standalone-published-ports` covers native standalone port admission and verified publication inventory for host forwarding.

### Modified Capabilities

## Impact

The native target, create translation, port lifecycle and host inspection APIs gain an additive option. Existing targets retain their placement behavior and Compose uses the same device path. The embedding host owns guest-to-host transport, listener exposure and collision handling.
