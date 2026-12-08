# Spec Delta

## ADDED Requirements

### Requirement: Native health checks

The shim SHALL run a native container's health check, from the create body merged over the image's, with Docker's test forms, defaults, interval, timeout, retries, start period and start interval, as the container's user with its environment and working directory. It SHALL record Docker's health states, failing streak and last five results. Inspect SHALL report `State.Health`, listing SHALL show the health in `Status` and support the `health` filter, and events SHALL report health status changes.

#### Scenario: Compose waits for healthy

- **WHEN** a Compose service `web` depends on `db` with `condition: service_healthy` and both run natively
- **THEN** `web` starts only after `db`'s health check has passed, as it does on nested

#### Scenario: Failing check

- **WHEN** a native container's health check fails `retries` times in a row after its start period
- **THEN** inspect shows `unhealthy` with the failing streak and the probes' output

### Requirement: Native restart policies

The shim SHALL apply `always`, `unless-stopped` and `on-failure` with an optional maximum retry count when the child exits, with dockerd's backoff, and SHALL NOT restart after a Docker stop. Each restart SHALL start a new run, and inspect SHALL report `RestartCount` and `Restarting`. The shim SHALL keep a bounded history of exit records so that wait and events see every run's exit even when several runs end between two reads. For restarts of the Incus host, `always` SHALL start the instance after its first successful Docker start, `unless-stopped` SHALL restore its last state, and `no` and `on-failure` SHALL NOT start it.

#### Scenario: On-failure limit

- **WHEN** a native container with `on-failure:2` exits with code 1 every time
- **THEN** it runs three times, inspect shows `RestartCount` 2 and exit code 1, and the instance stops

#### Scenario: Restarts between reads

- **WHEN** a native container with restart policy `always` exits three times within one second while `docker events` runs
- **THEN** the stream shows `die` with each run's exit code and `start` for each restart, in order

#### Scenario: Stop is not a failure

- **WHEN** a client stops a native container with restart policy `always`
- **THEN** the container stays stopped until it is started or the Incus host restarts

#### Scenario: Always policy before first start

- **WHEN** a native container with restart policy `always` has been created and the Incus host restarts before its first successful Docker start
- **THEN** the container stays created and its workload does not start

#### Scenario: Explicit start after an Incus host reboot

- **WHEN** an instance with restart policy `no` was running before its Incus host rebooted and is now confirmed stopped
- **THEN** Docker lists it as exited, inspect reports it stopped without the old PID, and an explicit start can start the same instance even if Incus retains the previous running power marker

### Requirement: Native published ports

Port bindings and publish-all on a native container SHALL become Incus proxy devices listening on the Incus host. IPv4 proxy devices SHALL claim the host socket in non-NAT mode. An empty host port SHALL be chosen at start from the host-configured range, skipping ports the native project's proxy devices use. Concurrent starts SHALL NOT be given the same ephemeral port. A start whose listen address is taken SHALL produce dockerd's port-allocated error and leave the container created. Inspect and listing SHALL report the bound ports, and an optional host callback SHALL be told the bound ports after start, stop, kill and remove without changing the response.

#### Scenario: Fixed port

- **WHEN** a client runs `docker run -d -p 8080:80 nginx` natively
- **THEN** a request to port 8080 on the Incus host reaches nginx, and `docker port` shows `80/tcp -> 0.0.0.0:8080`

#### Scenario: Ephemeral port reported to the host

- **WHEN** a Compose service publishes `"80"` natively
- **THEN** the container gets a host port from the configured range, `docker compose port` shows it, and the host callback receives it

#### Scenario: Concurrent ephemeral ports

- **WHEN** Compose starts two replicas of a service that publishes `"8000"` at the same time
- **THEN** both start, and `docker compose port --index 1` and `--index 2` show different host ports

### Requirement: Native main-process stdin and TTY

`Tty`, `OpenStdin`, `AttachStdin` and `StdinOnce` SHALL be translated. The shim SHALL run the child on a terminal or with a stdin pipe as requested and relay them through an attach socket. When an attach with stdin is registered before start, the shim SHALL hold the child until the attach connects or a bounded timeout passes, which attach requests SHALL reach through an Incus exec of the shim's `attach` mode, with resize and detach keys. A TTY container's output SHALL also be written to its logs.

#### Scenario: Attach before start

- **WHEN** a client runs `docker run -it alpine sh -c 'echo ready; read x; echo $x'` natively and types `hi`
- **THEN** the client sees `ready` and then `hi`, and no output is lost to the attach arriving before the start

#### Scenario: Compose run

- **WHEN** a client runs `docker compose run web sh` on a native project from a terminal
- **THEN** an interactive shell runs in a native container on the project's network

### Requirement: Native events

`GET /events` SHALL merge the nested engine's events with native container, network and volume events translated from Incus lifecycle events and the shim's run and health records, applying `type`, `container`, `event`, `label`, `network`, `volume` and `image` to both and refusing other filters while native objects exist. A native `die` event SHALL carry the run's exit code. Native events SHALL be collected from before the first native create or start of a target, whether or not a stream is open. Native events of the last 60 seconds SHALL be replayed for a `since` inside that window, and native events older than that SHALL NOT be replayed.

#### Scenario: Compose sees an exit

- **WHEN** `docker compose up` runs attached on a native project and a service exits with code 3
- **THEN** Compose reports that the service exited with code 3

#### Scenario: Subscribed after the first start

- **WHEN** Compose starts a native container and then subscribes to `/events` with `since` set to when `up` began, 2 seconds earlier
- **THEN** the stream begins with that container's `start` event

#### Scenario: In-instance restart

- **WHEN** a native container with restart policy `always` exits and the shim restarts it while `docker events` runs
- **THEN** the stream shows `die` with the exit code and then `start` for that container

### Requirement: Compose evidence

A Compose workflow on native SHALL be recorded as verified only with fixture evidence, real-Incus evidence and a differential that runs the same reference Compose project with the pinned Compose against nested and native and compares results. Nested passthrough evidence SHALL NOT count for native networks, volumes or events.

#### Scenario: Not yet run

- **WHEN** the Compose differential has not run against real Incus
- **THEN** the evidence ledger does not record the native network, volume and event routes as verified
