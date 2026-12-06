# Spec Delta

## ADDED Requirements

### Requirement: Engine selection for networks and volumes

The optional engine-selection callback SHALL also be called for network create and volume create, with the decoded body, under the same deadline and defaults: a missing callback, a non-object body, or a failing or late answer SHALL select `nested`. For container create, the request given to the callback SHALL include the engine of each network and volume the body references.

#### Scenario: Compose project routed by label

- **WHEN** a host selects native for every create labelled `com.docker.compose.project=shop` and a client runs `docker compose -p shop up -d`
- **THEN** the project uses only native objects, with its owned bridge in the shared registry and its volumes and containers in the restricted workload project

#### Scenario: Host without the callback

- **WHEN** a host does not implement the callback and a client runs `docker network create n`
- **THEN** the network is created in the nested engine exactly as before this change

### Requirement: Engine affinity

A container SHALL use only networks and volumes of its own engine. A container create, or a network connect, that references a network or volume of the other engine SHALL be refused with a Docker-shaped 400 naming the object and its engine, and MUST NOT be sent to either engine.

#### Scenario: Nested run on a native network

- **WHEN** the host selects nested for `docker run --network shop_default alpine` and `shop_default` is native
- **THEN** the client receives a 400 naming `shop_default` as a native network and no container is created

### Requirement: Merged network, volume and event routes

Network and volume routes SHALL resolve each object to the engine that owns it, merge listings and prunes from both engines, and keep names unique across engines. `GET /events` SHALL merge both engines' events. Network and volume routes and `/events` in the route table SHALL record whether native objects are translated or refused, with a reason.

#### Scenario: Routes follow the object

- **WHEN** one nested and one native volume exist and a client inspects each
- **THEN** each request is served by the engine that owns that volume
