# Spec Delta

## ADDED Requirements

### Requirement: Engine selection for networks and volumes

For requests without a trusted Compose placement, the optional engine-selection callback SHALL also be called for network create and volume create, with the decoded body, under the same deadline and defaults: a missing callback, a non-object body, or a failing or late answer SHALL select `nested`. For container create, the request given to the callback SHALL include the engine of each network and volume the body references.

#### Scenario: Compose project routed by label

- **WHEN** a host selects native for every create labelled `com.docker.compose.project=shop` and a client runs `docker compose -p shop up -d`
- **THEN** the project uses only native objects, with its owned bridge in the shared registry and its volumes and containers in the restricted workload project

#### Scenario: Host without the callback

- **WHEN** a host does not implement the callback and a client runs `docker network create n`
- **THEN** the network is created in the nested engine exactly as before this change

### Requirement: Trusted Compose project placement

A host MAY supply a trusted per-request map of Compose projects to their engines. When present, it SHALL constrain container, network and volume creates carrying the exact `com.docker.compose.project` label, using the request's case-insensitive `Labels` field. A project absent from the map SHALL use the nested engine. Nested requests SHALL retain the existing bind and reference checks. A project retained on the native engine SHALL be refused before either engine receives a mutation if native selection fails, is late or selects nested, if the route is unavailable, or if the create otherwise cannot use the native engine. A request without a Compose project label SHALL retain the existing selection behavior.

#### Scenario: Retained native project with unavailable selection

- **WHEN** a labelled create belongs to a retained native project and the native path is unavailable or its selector does not answer within the deadline
- **THEN** the request receives a Docker-shaped refusal and neither engine receives the create

#### Scenario: Existing nested project creates a new volume

- **WHEN** a labelled volume create belongs to a project placed on the nested engine
- **THEN** it uses the existing nested volume creation path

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
