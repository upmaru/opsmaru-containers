# Spec Delta

## ADDED Requirements

### Requirement: Native volumes on Incus custom volumes

A volume create routed to native SHALL create a custom filesystem volume in the host-configured storage pool of the native project, with an Incus name of `ocv-` and 12 hex characters and the Docker name, labels and creation time on `user.opsmaru.containers.*` keys. Only the `local` driver without driver options SHALL be accepted; others SHALL be refused with a Docker-shaped 400 naming them. Creating an existing native volume name SHALL return that volume. Removing a volume an instance uses SHALL produce dockerd's in-use error. The native project MUST have `features.storage.volumes` enabled.

#### Scenario: Compose named volume

- **WHEN** the host selects native for `POST /volumes/create` named `shop_db-data`
- **THEN** a custom volume appears in the native project's pool and `docker volume inspect shop_db-data` shows the name, labels, `local` driver and `Scope: local`

#### Scenario: Volume in use

- **WHEN** a client removes a native volume mounted by a stopped native container
- **THEN** the client receives dockerd's in-use error and the volume remains

### Requirement: Native volume mounts and copy-up

A volume mount, an anonymous volume, and each image `VOLUME` path not covered by another mount SHALL be mounted at its target in a native container. The shim SHALL copy the image's content at the target into an empty volume once, keeping ownership, mode, timestamps, extended attributes and symlinks, unless the mount sets `NoCopy`. Read-only mounts SHALL be read-only. Tmpfs mounts and `/dev/shm` (64 MiB by default, or `ShmSize`) SHALL be tmpfs mounts. Anonymous volumes SHALL be removed with the container when `RemoveVolumes` or auto-remove is set. A volume of another engine SHALL be refused naming it.

#### Scenario: A new database receives a truly empty volume

- **WHEN** a native container mounts a newly created volume at an empty image directory
- **THEN** its workload sees an empty directory and native copy-up retains its transaction metadata outside the target

#### Scenario: Copy-up keeps ownership

- **WHEN** a native container from an image whose `/var/lib/app` is owned by `app` mounts an empty named volume there
- **THEN** the volume holds the image's files at its first start, owned by `app`, and later starts do not copy again

#### Scenario: Data survives recreate

- **WHEN** a Compose service with a named volume is recreated natively
- **THEN** the new container sees the data the old one wrote

#### Scenario: Interrupted population preserves volume data

- **WHEN** a container is interrupted during the copy-up of an empty native volume
- **THEN** only the original image and target may retry private staging, and an incomplete publication prevents attachment while preserving existing volume bytes

#### Scenario: Anonymous volume removed with the container

- **WHEN** a client runs `docker run --rm` natively with an image that declares `VOLUME /data`
- **THEN** the anonymous volume is created for the run and removed with the container

### Requirement: Merged volume routes

Volume listing, inspect, remove and prune SHALL serve both engines, with volume names unique across engines. Prune SHALL remove only unused anonymous native volumes unless `all` is set, and apply `label`. Listing SHALL apply `name`, `label`, `driver` and `dangling` to both engines and refuse other filters while native volumes exist.

#### Scenario: Compose down removes volumes

- **WHEN** a client runs `docker compose down -v` on a native project
- **THEN** its containers and named volumes are removed from the workload project and its owned bridges and their ACLs and allowlist entries are removed from the network registry and project configuration
