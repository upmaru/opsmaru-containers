# Design

## Context

The native Compose lifecycle already creates non-NAT Incus proxy devices, allocates dynamic ports before start, and verifies the devices against persisted port metadata. The host's body-only eligibility check currently refuses all non-default port fields. Native create inherits port admission from the managed network registry.

## Goals

Reuse the existing port parser, authorization, allocator and lifecycle. Preserve the host's routing decision and the previous result for calls to body-only eligibility. Give the host a fresh read from its explicitly configured target for startup reconciliation and session admission.

## Decisions

1. A native target can take a `proxy_registry` client for the same Incus backend and default project. Build the same verified registry descriptor used by Compose and keep it separate from the managed network registry. A proxy-only target needs the existing restricted project, managed NIC, explicit network allowlist and proxy permission. The presence of a descriptor is a placement hint. Create and start verify live project permissions before accepting a publication.
2. Add target-aware eligibility as an additive API. Permit explicit IPv4 TCP bindings on loopback or wildcard and run the existing parser in the read-only check. Whole-image `-P` retains the prior placement because protocol support depends on the image. Compose retains its qualified IPv4 TCP and UDP behavior. Keep other standalone and Compose placement decisions where the host and existing route policy own them. The ordinary body-only check retains its refusal.
3. Export a read-only bounded publication snapshot of the host-supplied target. Reuse native container ownership parsing and verify the exact assigned proxy against local and expanded devices. Provide full Docker ID, Incus instance name, observed Incus UUID and generation, and effective Docker-style port bindings. Report only active publications. A mismatch on an active owned port record makes the snapshot unconfirmed so the host can withdraw stale listeners. Hosts may use lifecycle callbacks as wake-up signals and read inventory on start or after missed events.

## Risks and Trade-offs

- Configuration can drift after placement. The existing live authorization remains the create and start authority. Inventory reports the current project policy and bindings subject to the caller's deadline.
- Guest port conflicts still belong to Incus and use the existing Docker-shaped error. Host listener collisions and cross-engine arbitration belong to the embedding host.

## Migration Plan

Older target constructors and body-only eligibility retain their defaults. A host enables the separate capability only for its qualified workload project. Existing Compose targets continue through the Compose registry. Port declarations already persisted by the native lifecycle remain valid.
