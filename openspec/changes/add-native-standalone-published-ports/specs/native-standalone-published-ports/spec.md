## Purpose

Allow eligible standalone Docker containers on Incus to publish guest ports and supply verified publication data to the host for local forwarding.

## ADDED Requirements

### Requirement: Explicit standalone port capability

A host SHALL be able to configure native standalone port admission independently of managed networks. The library SHALL authorize the qualified project before native publication writes and reuse the existing native port lifecycle.

#### Scenario: Valid standalone publication on a qualified project

- **WHEN** the host enables the capability and routes an otherwise eligible standalone IPv4 TCP publish request on loopback or wildcard to native OCI
- **THEN** the native instance SHALL use the existing fixed or dynamically allocated Incus proxy device and the Docker API SHALL report the active binding

#### Scenario: Passive target or refused request

- **WHEN** the host omits the capability or the standalone request uses whole-image publication or unsupported values
- **THEN** the placement check SHALL retain its refusal and the native API SHALL preserve its Docker-shaped refusals

#### Scenario: Project policy drifts

- **WHEN** the project no longer has the required restriction or live proxy permission
- **THEN** a native publication create or start SHALL fail before allocating or updating a proxy device

### Requirement: Verified active publication inventory

The host SHALL be able to query the opted-in native target for active publications. The inventory SHALL use current owned instance records and exact host-bound Incus proxy devices.

#### Scenario: Active publication matches its proxy

- **WHEN** a live owned native instance has an assigned binding whose metadata and proxy device agree
- **THEN** the inventory SHALL return the instance name, full Docker ID, Incus UUID and generation and actual published address, protocol and ports

#### Scenario: Stop, removal or absent assignment

- **WHEN** an instance is stopped, removed, foreign, or has no assigned publication
- **THEN** the inventory SHALL omit its publication

#### Scenario: Inventory cannot confirm an active owned publication

- **WHEN** the configured project is unavailable or active owned port metadata disagrees with its proxy device
- **THEN** the inventory SHALL report a failed observation
