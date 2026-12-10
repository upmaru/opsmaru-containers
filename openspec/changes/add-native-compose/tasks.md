# Tasks

This change builds on add-native-oci-engine and starts after its task 7.5 is recorded. Tasks 3 to 9 start only after tasks 1 and 2 are recorded. **Tasks 2.1 to 2.3 are gates.** Tasks 2.3a and 2.3b are the narrow production shim implementation and hardware checks needed to qualify 2.3. A failed gate returns the change to planning.

## 1. What Compose sends

- [x] 1.1 Add reference Compose projects under `test/acceptance/compose/`: a web service and a database with a named volume and a health check, `depends_on` with each condition, a scaled worker, two networks with an internal one, fixed and ephemeral published ports, restart policies `always` and `on-failure:2`, an image with `VOLUME`, `extra_hosts`, `tmpfs` and `shm_size`, and a `run` one-off.
- [x] 1.2 Run them with the pinned Compose 5.8.0 against the nested engine through the listener, and record every request and its body shape (routes, network and volume create bodies, endpoint aliases, attach and events options). Correct the design where Compose differs from what it assumes. Recorded in `docs/native-compose-trace.md` (2026-12-05).

## 2. Qualification spike

Record results in [the spike evidence](../../../docs/native-compose-spike.md). Use explicit opt-in, a fresh isolated exOS LTS appliance with `instance_oci`, a restricted workload project with `features.networks=false` and `features.storage.volumes=true`, and scoped disposable objects in its default network registry. Keep the Alpine Incus 7.0.1 results as reference. The earlier project-owned bridge failed. The exOS LTS controls support decision 2 and leave production integration unverified.

- [x] 2.1 **Gate: service DNS.** A prototype shim binds `127.0.0.11:53` in an OCI container, bind-mounts a generated `/etc/resolv.conf`, answers from a records file, re-reads it after a push to the running instance, and forwards other names to the bridge's dnsmasq. Check `getent`, glibc, musl and Go resolvers.
  - Passed on 2026-12-07 on published exOS LTS with the isolated OCI probe. The [exOS DNS evidence](../../../docs/native-compose-spike.md#exos-lts-service-dns) records the resolver bind, forwarding and live reload.
- [x] 2.2 **Gate: mounts.** In an unprivileged OCI container, the shim bind-mounts a custom volume from its staging path over a target, mounts tmpfs and `/dev/shm`, and copies image content into an empty volume with ownership as seen inside the container. Check that the custom volume is idmapped, that two containers share one volume, that a stopped instance keeps the volume's data, and that two containers started at once on one new volume copy it once: the second blocks on the marker's `flock` until the copy is complete.
  - Passed on 2026-12-07 on published exOS LTS with Incus 7.0.2 and a shifted ZFS volume. The [exOS mount evidence](../../../docs/native-compose-spike.md#exos-lts-mounts-and-copy-up) records the distinct maps, flock contention, mounts and restart.
- [x] 2.3 **Gate: networks.** Qualify one host-owned managed bridge per network in the shared registry with explicit restricted-project access. Verify automatic and requested subnets, duplicate address refusal, static IPv4 for created and stopped OCI devices, scoped ACL behavior, and live add and removal through tasks 2.3a and 2.3b. Verify same-bridge TCP and DNS, routed ingress and egress to disposable controls, ordinary-network isolation and external egress including source-address filtering, and cleanup without touching the original bridge.
  - The exOS LTS control found cross-bridge routing on ordinary NAT-only bridges. The measured owned ACL candidate blocked fresh cross-bridge connections and preserved local TCP and DNS. Static IPv4 source filtering and controlled external egress passed on the disposable appliance. The corrected [Docker registry path](../../../docs/native-compose-spike.md#docker-registry-lifecycle-on-published-exos-lts) passed with owned ACLs applied before granting access. IPv6 qualification remains task 9.5.
- [x] 2.3a **Production shim activation slice.** The existing guest-root-owned control socket accepts the bounded IPv4 request of decision 3. The verified build and refused and idempotent requests are recorded in the [production activation evidence](../../../docs/native-compose-spike.md#production-shim-ipv4-activation).
- [x] 2.3b **Production shim real-Incus acceptance.** The pinned production binary passed on fresh exOS LTS 7.0.2 with a non-root workload. The [production activation evidence](../../../docs/native-compose-spike.md#production-shim-ipv4-activation) records the commands, exact identity and digest, before and after traffic and interface state, and cleanup.
- [x] 2.4 Volumes: create, attach to a created container, delete while attached (the error), and the time to create and attach on ZFS.
- [x] 2.5 Ports: a `proxy` device on an OCI container with `bind=host`, TCP and UDP, the error when the port is taken, updating the device before start, and whether `nat=true` with a static address keeps the client address and can listen on a wildcard address. Choose NAT or not in the design.
- [x] 2.6 Restarts: `boot.autostart` true, unset and false across an Incus daemon restart, compared with dockerd's behaviour for each restart policy when it restarts.
- [x] 2.7 Events: the lifecycle events the selected exOS LTS Incus release emits for shared registry networks and workload volumes, devices and execs, and what their `context` carries.
- [x] 2.8 Stdin and TTY: a child on a terminal relayed through an attach socket and an Incus exec of the shim's `attach` mode, with resize, stdin EOF and detach. Include attach before start, as `docker run -it` sends it: stdin typed before the start, output the child writes at once, a child that exits within 10 ms, and the 10 s timeout when no attach connects.
- [x] 2.9 Record the verdicts and update the design where a result differs. The [remaining exOS LTS probes](../../../docs/native-compose-spike.md#volume-port-restart-event-and-attach-probes-on-exos-lts) record 2.4–2.8. Decisions 8 and 10 use non-NAT IPv4 port bindings and defer `always` autostart until the first successful start. Docker's exit-state restoration for `on-failure` differs from native Incus host restoration.

## 3. Host contract and route table

- [x] 3.1 Call `select_engine/2` for network and volume create, with the same defaults. Add `:references` for container create, resolved only when the host implements the callback. Verify hosts without the callback are unchanged (the full existing suite).
- [x] 3.2 Add `storage_pool`, `ports` and explicit network registry access to `Native.Target.new/3`, with restricted-project prerequisite checks. Add the optional `ports_changed/3` callback.
- [x] 3.3 Add the `native` field to the network and volume routes and `/events` in `priv/docker/routes.json`, and extend the reference check.
- [ ] 3.4 Update `priv/docker/native-create.json` for decision 14, with the new recorded differences.

- [x] 3.5 Let hosts optionally resolve placement for a valid Compose-labelled create of an unlisted project in a trusted placement map. Use the request process and existing deadline, and verify all three create paths and failure without fallback with offline fixtures.

## 4. Shim version 2

- [ ] 4.1 Spec and run record version 2, read alongside version 1.
- [ ] 4.2 Generated host files and the mounts of decision 7, with copy-up under the marker's `flock`, including concurrent populations and an interrupted copy.
- [ ] 4.3 The DNS responder on `127.0.0.11` (UDP and TCP, A, AAAA and PTR, forwarding, file re-read).
- [ ] 4.4 Health checks with Docker's state machine and `health.json`.
- [ ] 4.5 Restart policies with Docker's backoff and `RestartCount`, and the bounded exit history, with several restarts between two reads.
- [ ] 4.6 The attach socket and `attach` mode, and holding the child for the first attach when `start.json` asks for it.
- [ ] 4.7 Unit tests for each, README formats and new digests, and `mise run check:init`.

## 5. Networks and DNS

- [ ] 5.1 Native network identity, family-specific bridge, IPAM and ACL lifecycle, registry ownership and allowlist reconciliation, unsupported driver refusal and address-family qualification checks, inspect, remove and prune. Test partial failures, retries, ownership conflicts and preservation of unrelated registry resources.
- [ ] 5.2 Endpoints: static address allocation under the network lock, endpoint records, create with several endpoints, connect and disconnect with the qualified live activation path, and engine affinity. Test that concurrent connects and creates on one network get distinct addresses, and that a duplicate Incus refuses is chosen again.
- [ ] 5.3 DNS records per container and their push at create, before start and on membership changes.
- [ ] 5.4 Merged network listing and resolution, and cross-engine name checks.

## 6. Volumes

- [x] 6.1 Native volume identity, create, inspect, remove (in use), prune and merged listing.
- [ ] 6.2 Volume, anonymous, image `VOLUME` and tmpfs mounts in create translation, and `RemoveVolumes`.

## 7. Ports, health and restarts in the library

- [ ] 7.1 Proxy devices, ephemeral ports at start under the port lock (with a test that concurrent starts get distinct ports), the port-allocated error, reporting in inspect and listing, and `ports_changed/3`.
- [ ] 7.2 `State.Health`, the `(healthy)` status and the `health` filter.
- [ ] 7.3 Restart policy translation, `boot.autostart`, and wait and logs across in-instance restarts.
- [ ] 7.4 Main-process attach with stdin and TTY, and container resize.

- [x] 7.5 Reconcile confirmed stopped state with the saved Incus power marker after a reboot. Exercise Docker list, inspect and start with a scripted stopped instance and the actual SDK's state reads with both stable stopped and transient stop-hook responses.

## 8. Events

- [ ] 8.1 The merged event stream, the translation table of decision 12, the per-target workload and ownership-filtered registry collector and its 60-second replay window for `since` (started before a native create or start, stopped when idle), filters and refusals, with a scripted event source.
- [ ] 8.2 Exit history and health record polling for in-instance restarts and health changes, with a test that several restarts between polls each produce `die` and `start`.

## 9. Evidence and documentation

- [x] 9.1 A Compose differential over the reference projects against a nested-only and a native-only listener, normalising only the recorded differences.
- [x] 9.2 With explicit opt-in, run it against isolated exOS LTS and record the exact Incus and shim versions and real-Incus evidence. Leave unchecked until run.
  - Passed the 42-step nested and native reference workflows on isolated ARM64 exOS LTS with Incus 7.0.2. The [acceptance report](../../../docs/native-compose-acceptance.md) records backend ownership, the exact shim, the corrected offline comparison, and the teardown boundary.
- [x] 9.3 Document native Compose in the README and `docs/embedding.md`: network registry ownership, restricted project features, qualification per address family, storage pool, port range, `ports_changed/3`, engine choice per Compose project, and the recorded differences.
- [x] 9.4 Run `mise run check`.
- [ ] 9.5 Before enabling native IPv6 on an appliance backend, qualify dual-stack subnet and endpoint allocation and inspect, IPv6 live activation, same-bridge TCP, DNS and neighbor discovery, and routed ACL isolation. Verify unchanged primary routing and cleanup. Keep dual-stack Compose nested until that deployment gate passes.
- [ ] 9.6 Verify full VM reboot recovery through Macus on disposable exOS LTS with the released library. Observe the same stopped native instances before restarting them with Compose, verify the original container and volume identities and persisted data, then tear down the fixture.
