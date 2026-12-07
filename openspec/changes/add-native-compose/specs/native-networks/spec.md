# Spec Delta

## Purpose

Provide native Docker networks, endpoint addresses and service discovery using Incus-managed bridges, with registry ownership scoped to a restricted workload project.

## ADDED Requirements

### Requirement: Native networks on Incus bridges

A native network SHALL create one managed Linux bridge in the exOS appliance's default network project through explicitly supplied registry access. Its restricted workload project SHALL inherit networks with `features.networks=false` and SHALL receive access to its owned bridge through `restricted.networks.access`. Native network operations without the configured access SHALL report Docker-shaped unavailability.

#### Scenario: Compose default network

- **WHEN** a host selects native for a supported Compose IPv4 network
- **THEN** its owned bridge appears in Incus's default network project, its restricted workload project gains access, and `docker network inspect` shows the Docker name, labels and assigned subnet

#### Scenario: No registry access

- **WHEN** a Docker request selects native for a network on a target without the trusted network registry configuration
- **THEN** it receives a Docker-shaped unavailable error, and existing native single-container operations remain available

### Requirement: Native network options and address families

Native networks SHALL accept the `bridge` driver and `default` IPAM and honour requested subnets, gateways and ranges for IPv4 and for IPv6 when enabled. The bridge SHALL have a random 64-hex Docker ID and an Incus name of `ocn-` and 10 hex characters. Unsupported drivers and options SHALL result in a Docker-shaped 400. If native is explicitly selected on a backend without qualification for a requested address family, the request SHALL report Docker-shaped unavailability before mutation.

#### Scenario: Unsupported driver

- **WHEN** the host selects native for a network create with driver `macvlan`
- **THEN** the client receives a 400 naming the driver, and the registry and allowlist are unchanged

#### Scenario: Dual stack after qualification

- **WHEN** a host selects native for a dual-stack network on an IPv6-qualified backend
- **THEN** inspect reports the configured IPv4 and IPv6 subnets and each connected endpoint receives the requested or allocated address from each enabled family

#### Scenario: Dual stack before qualification

- **WHEN** a host selects native for an IPv6-enabled network on a backend whose IPv6 behavior is still unqualified
- **THEN** it receives a Docker-shaped unavailable error and the registry and project allowlist are unchanged

### Requirement: Ordinary network policy

An ordinary native IPv4 network SHALL retain routing and NAT, with an owned managed-bridge ACL that allows same-subnet ingress, rejects other new ingress by default, and allows egress. It SHALL preserve same-bridge TCP and managed DNS. The host SHALL verify the matching policy before granting access or attaching an endpoint.

#### Scenario: Two ordinary Compose bridges

- **WHEN** containers on two owned ordinary native bridges try fresh direct routed connections across the bridges
- **THEN** the connections are refused and containers on each bridge can still reach their own peers

### Requirement: Internal network policy

An internal native network SHALL retain routing for local delivery and disable NAT for each enabled family. Its Incus-managed ACL SHALL allow same-subnet ingress and egress with default reject in both directions. New routed traffic SHALL fail across the internal network boundary. Same-bridge communication and baseline Incus bridge services such as managed DNS SHALL remain available.

#### Scenario: Internal network and routed peer

- **WHEN** a native container on an internal network exchanges traffic with a same-bridge peer and attempts traffic in both directions with an isolated routed peer
- **THEN** same-bridge TCP and managed bridge DNS work, and neither direction of new routed traffic succeeds

### Requirement: Shared network registry ownership and lifecycle

Registry bridges and associated ACLs SHALL carry the Docker network ID and owning workload-project identity. Operations SHALL act only on matching owned resources. Provision and verify the policy before granting project access. On failure or uncertain completion, observe ownership and current state before retry or cleanup. Removing or pruning a network without endpoints SHALL remove only its owned resources and exact allowlist entry.

#### Scenario: Two projects on one appliance

- **WHEN** two restricted projects use the shared registry and one project lists, prunes or removes a network
- **THEN** it sees and changes only its owned objects, and the other project's allowlist entries, bridges and ACLs stay intact

#### Scenario: Partial registry mutation

- **WHEN** bridge or ACL provisioning times out after a mutation may have completed
- **THEN** the next attempt observes the recorded owner and actual state before continuing, and does not create a duplicate or delete an unrelated object

#### Scenario: Remove with endpoints

- **WHEN** a client removes a native network with an attached endpoint
- **THEN** the client receives dockerd's active-endpoints error and the bridge, ACL and project access remain available

### Requirement: Native network endpoints

Each network a native container joins SHALL be an Incus NIC with static addresses for its enabled families, held for the life of the endpoint. Static IPv4 endpoints SHALL use managed NIC source filtering. For each family use the requested address when valid, or the lowest free address. Concurrent creates and connects SHALL allocate distinct addresses. Connect and disconnect SHALL add and remove the device on created, running and stopped containers. A cross-engine or cross-owner network attachment SHALL be refused before mutation.

#### Scenario: Address survives restart

- **WHEN** a native container on a native network is restarted
- **THEN** inspect shows the same address on that network before and after

#### Scenario: Concurrent connects

- **WHEN** two clients connect two native containers to one native network at the same time without requested addresses
- **THEN** both connects succeed and inspect shows a different address for each

#### Scenario: Cross-engine connect

- **WHEN** a client connects a nested container to a native network
- **THEN** the client receives a 400 naming the network's engine and nothing changes

### Requirement: Live secondary NIC activation

A running endpoint SHALL become connected only after the existing shim activates its host-assigned secondary NIC and qualified address prefixes. The shim SHALL verify the secondary interface and its assigned addresses, use its existing authority, and leave primary interface and default routing intact. Endpoint publication SHALL follow observed activation. Removing the NIC SHALL remove its address and connected route.

#### Scenario: Trusted live IPv4 activation

- **WHEN** Incus adds an initially down, unaddressed secondary NIC and the trusted controller supplies its assigned address and prefix
- **THEN** the existing foreground shim and workload stay running with unchanged PIDs, primary connectivity continues, and source-bound TCP works in both directions over the new NIC

#### Scenario: Invalid or unavailable activation

- **WHEN** a request describes the primary NIC, a missing interface, an invalid address, or conflicting current data
- **THEN** activation fails before changing the interface, and no successful endpoint is published

#### Scenario: Ordinary non-root workload request

- **WHEN** a non-root workload tries to submit a secondary NIC activation using the shim control interface
- **THEN** the request has no effect, and qualification requires no new privileges for the shim or workload

#### Scenario: Hot remove after activation

- **WHEN** the client disconnects the live secondary endpoint
- **THEN** the interface, assigned address and connected route disappear, and traffic on the primary network continues

### Requirement: Native service DNS

For a native container on a user-defined native network, the shim SHALL answer DNS queries on `127.0.0.11` for the Docker names, short IDs and endpoint aliases of the containers on the networks it shares, with every matching address, and SHALL forward all other queries to the container's upstream resolvers. Names of containers on networks it does not share SHALL NOT resolve through it. The library SHALL push each container's records before every start and to every running member when a network's membership changes. A failed push to a running peer SHALL NOT fail the request that caused it.

#### Scenario: Service name resolves

- **WHEN** a Compose project with services `web` and `db` runs natively on one network
- **THEN** `getent hosts db` in `web` returns the address of `db`'s container

#### Scenario: Scaled service

- **WHEN** a service `worker` runs with two replicas natively
- **THEN** a lookup of `worker` from another service on the network returns both addresses

#### Scenario: Not shared

- **WHEN** containers `a` and `b` are on different native networks
- **THEN** a lookup of `b` from `a` fails as it does under Docker

#### Scenario: Outside names

- **WHEN** a service on a native network looks up a public name
- **THEN** the shim forwards the query and the service receives the upstream answer

### Requirement: Generated host files

The shim SHALL bind-mount `/etc/hostname`, `/etc/hosts` and `/etc/resolv.conf` generated by the library as dockerd generates them, including `HostConfig.ExtraHosts` and the DNS options of the create body. On a user-defined network, `/etc/resolv.conf` SHALL name `127.0.0.11`.

#### Scenario: Extra host

- **WHEN** a native container is created with `--add-host api.test:10.1.2.3`
- **THEN** `/etc/hosts` in the container contains `10.1.2.3 api.test`

### Requirement: Merged network routes

Network listing, inspect, remove and prune SHALL serve both engines. A network reference SHALL resolve by full ID, name or unique ID prefix across both engines, with dockerd's not-found and ambiguous errors. Listing SHALL apply `driver`, `id`, `label`, `name`, `scope` and `type` to both engines and refuse other filters while native networks exist. Network names SHALL be unique across engines.

#### Scenario: One list

- **WHEN** one nested and one native user network exist and a client runs `docker network ls`
- **THEN** both are listed with the nested engine's `bridge`, `host` and `none`

#### Scenario: Name taken in the other engine

- **WHEN** a nested network is named `shop_default` and the host selects native for a network create with that name
- **THEN** the client receives dockerd's name conflict error and no Incus network is created
