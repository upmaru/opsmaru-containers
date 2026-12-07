# Native Compose qualification spike

The Alpine reference run on 2026-12-06 used a fresh Apple Silicon Macus VM, Incus 7.0.1, Linux 6.18.62 and ZFS 2.4.4-1. The owner explicitly opted in. The probes used the VM's owner-only Incus socket because the installed gateway's public extension list did not advertise `instance_oci`. This is a reference run for the Compose design. Macus deployment requires separate exOS appliance acceptance.

## Verdict

**The original project-owned bridge failed.** Incus refused a managed bridge in `macus-docker-spike` with `features.networks=true`. The revised [Native Compose change](../openspec/changes/add-native-compose/design.md) adopts host-owned managed bridges and Incus IPv4 ACLs. The table below records the initial reference run. The [exOS LTS registry probe](#docker-registry-lifecycle-on-published-exos-lts) later qualified the revised bridge policy. The [remaining exOS LTS probes](#volume-port-restart-event-and-attach-probes-on-exos-lts) recorded the volume, port, restart, event, and terminal results.

| Task | Result | Observation |
| --- | --- | --- |
| 2.1 DNS | Component evidence | An unprivileged OCI entrypoint bind-mounted `/etc/resolv.conf` and listened on `127.0.0.11:53` over UDP and TCP. Alpine musl 1.2.5 `getent` and `ping`, Debian glibc 2.36 `getent ahostsv4`, and Go 1.25.14 lookups worked. Go forwarded a peer name to Incus dnsmasq and used the new record after a file push without a restart. These probes used the existing inherited bridge in `native-accept` with `features.networks=false`. |
| 2.2 Mounts | Component evidence | Two unprivileged Alpine OCI instances could bind the staging mount, mount tmpfs, and mount a differently sized tmpfs over `/dev/shm`. Both read the same shared volume bytes with UID 1234, GID 2345 and mode 0604. Both used the same process UID/GID mapping. A separate mount-ID mapping or distinct instance ID maps still needs verification. |
| 2.3 Original network model | **Fail** | Incus refused `type=bridge` in the project with `features.networks=true`. An omitted type selected OVN and failed because the OVS database socket was absent. Inherited-bridge probes confirmed some separate NIC behavior below. |
| 2.4 Volume lifecycle | Partial | Incus created a ZFS filesystem volume, attached it to two created instances in 56–72 ms per device add and refused deletion while attached. Volume creation timing remains open. |
| 2.5–2.8 | Open | Port modes, daemon restarts, lifecycle events and TTY attach remain open. |

## Mount and DNS observations

The copy-up prototype started two instances against an empty volume about 20 ms apart. The first held the marker's `flock` across a five-second copy delay and persisted `done`. The second waited 4.995 s, saw `done` and skipped copying its distinct source file. Both mounted the first copy and saw the same ownership and mode. The prototype mounted a 4 MiB tmpfs and a 10 MiB `/dev/shm`. While the first instance was confirmed stopped, the second still read the file with its metadata. A waited Incus start remounted the populated volume and skipped copying again.

The DNS test used an Alpine OCI image with Incus fingerprint `95937a26c74c63a08be927cebc9816a883ac133c810c411733d18fb2d0de5f0e` and a Debian Bookworm OCI image with fingerprint `bc7e97081d3b51d999cc58b3aed3a80a2cbaf24b7e88bd902d68a08d86fc77b4`. The Go responder answered the synthetic service name and forwarded an Incus peer name to the existing bridge resolver. After the record changed from the peer's address to the probe's address, fresh Go UDP and TCP lookups saw the new value. This probe covered IPv4 and forwarding, with no implementation claims about the full Docker DNS record set.

## Network observations

An explicit `POST /1.0/networks?project=macus-docker-spike` with `type=bridge` and a valid name returned `Network type does not support non-default projects`. The implicit type path attempted OVN and could not open the Open vSwitch database socket. No network was created in that project.

On the inherited bridge in `native-accept`, a static IPv4 set before first start appeared in the OCI network namespace. Incus accepted a running NIC's configuration update, but its address in the container still showed the previous value on the immediate read. Setting the address while stopped appeared after restart. Incus refused to add a NIC with another instance's static address. A second NIC on the same inherited bridge was rejected because it duplicated the instance DNS name on that network. This Alpine run covered only the inherited bridge.

The exOS appliance selects `incus-lts` for LTS and `incus` for Stable. The release drafts pin Incus 7.0.2 and 7.7.0 respectively. Both tagged network handlers apply the same eligibility check for non-default projects, and both use OVN as the implicit type there. Those source checks are separate from a live exOS run. [Appliance channel selection](https://github.com/upmaru/macus-appliance/blob/e5242b7164ce96a3674a8d455864365877246f04/nix/channels.nix), [Incus 7.0.2 network handler](https://github.com/lxc/incus/blob/v7.0.2/cmd/incusd/networks.go#L422-L446), [Incus 7.7.0 network handler](https://github.com/lxc/incus/blob/v7.7.0/cmd/incusd/networks.go#L433-L457).

## Disposable exOS LTS follow-up

The scoped follow-up used a fresh `exos-26.05-lts-1` draft VM with Incus 7.0.2, Linux 6.18.65 and ZFS. A first fresh VM hit an undefined-instruction kernel Oops in `nf_tables_commit_audit_log` before Incus became ready or any test bridge was created. Its disks and serial log were retained and only its isolated jobs were unloaded. A second fresh VM reached ready and ran the bridge probe. This result covers the bridge mechanisms exercised here.

- Two disposable managed Linux bridges in the VM's default network registry used an automatic and an explicit IPv4 subnet. Two restricted workload projects used `features.networks=false` and `restricted.networks.access`, each with only its own bridge in its allowlist. Each project listed and attached its bridge. Every attempt to attach directly to the other project's bridge failed with `Network not allowed in project`.
- Four OCI fixtures using a typed split image started with their requested static IPv4 addresses. Incus rejected reusing another NIC's fixed address and adding a second interface with the same instance DNS name on the same bridge.
- Temporarily allowlisting both bridges in one workload project allowed a second NIC to hot-add and hot-remove across different bridges. The hot-added interface appeared `DOWN` with no IPv4 address inside the OCI workload. Initial static address provisioning and live address provisioning therefore need separate qualification.
- HTTP worked between peers on the routed bridge. On the other bridge, `ipv4.routing=false` and `ipv4.nat=false` blocked both directions of cross-bridge HTTP and also blocked HTTP between peers on that same bridge. With routing enabled and NAT still disabled, local peer HTTP and cross-bridge HTTP worked in both directions. The project allowlist controls attachment but does not isolate routed traffic.
- This run was limited to the two approved bridge objects. The ACL and live address activation were tested on a separate fresh appliance below.

Cleanup removed the two bridges, both projects and all fixture instances and images. The original bridge's saved configuration matched after cleanup. The reference appliance was stopped and its scoped launchd jobs were unloaded. The disposable state and transcripts were retained.

### IPv4 ACL and running OCI NIC activation

A separate, explicitly approved run used a fresh `exos-26.05-lts-1` VM with Incus 7.0.2, Linux 6.18.65 and ZFS 2.4.4-1. Two disposable managed bridges used distinct automatic IPv4 subnets, IPv4 routing enabled, NAT disabled and IPv6 disabled. The restricted workload projects were `macus-docker-spike` and `native-accept`. Each hosted two source-bound TCP fixtures using the typed Alpine OCI image `bc3cdb3c7ae99860506c14cc04c564a926f7238501f709ad60f8684a40af68cf`. Every HTTP request opened a fresh connection to a fixture on one of the two private bridges.

| ACL on bridge A | Same-bridge TCP on A and B | Managed DNS at each bridge | Routed A to B | Routed B to A |
| --- | --- | --- | --- | --- |
| Absent | Passed on A and B | Passed on A and B | Passed | Passed |
| Default ingress and egress reject, empty rule lists | Rejected on A, passed on B | Passed on A and B | Rejected | Rejected |
| Default reject, plus ingress allow from A’s subnet and egress allow to A’s subnet | Passed on A and B | Passed on A and B | Rejected | Rejected |
| Detached | | | Passed | Passed |

The ACL protected the boundary in both directions with the same-subnet rules in place. The default-only result shows that the packaged appliance also sends same-bridge traffic through filtering. Both bridge-netfilter switches read as `1` from the OCI namespace. The scope was IPv4 TCP across the two disposable networks, which gave a controlled egress destination. Internet egress, IPv6 and source anti-spoofing remain unverified. [Incus 7.0.2 bridge ACL rules](https://github.com/lxc/incus/blob/v7.0.2/doc/howto/network_acls.md#bridge-limitations).

With the ACL detached, project A initially refused a NIC on bridge B. After adding bridge B to its allowlist, Incus hot-added `eth1` with the configured address in the device record. The OCI interface itself was down with no IPv4 address, and the B peer could not reach it. The already-running fixture entrypoint was root in an unprivileged OCI user namespace, with container UID 0 mapped to guest UID 1000000. The fixture had effective `CAP_NET_ADMIN` and brought `eth1` up and assigned the requested subnet prefix inside that namespace. The direct route selected `eth1` and its new source address. Source-bound TCP passed in both directions on bridge B. The instance process ID remained 1365, the fixture process remained running, the default route stayed on `eth0`, and primary peer traffic still passed. Hot-remove removed `eth1`, its address and its connected route. Its peer again became unreachable and the primary path stayed usable.

Cleanup removed the four instances, both images, both projects, both bridges and the ACL. The default project’s original network and ACL inventories matched, and the saved `incusbr0` configuration matched byte for byte. The isolated VM was stopped and its two launchd jobs were unloaded. This evidence covers static IPv4 activation with the fixture’s privileges.

### Production shim IPv4 activation

A fresh, explicitly approved `exos-26.05-lts-1` arm64 VM ran Incus 7.0.2, Linux 6.18.65 and ZFS 2.4.4-1. The run used the typed Alpine OCI image `bc3cdb3c7ae99860506c14cc04c564a926f7238501f709ad60f8684a40af68cf` and the production `priv/native_init` build with Go 1.25.14. The SHA-256 of the executable read from the running shim’s `/proc/23/exe` matched the pinned Linux arm64 digest `4b6c39806692cef8ab39a943d3d1e45ef8bad6efcd56ac3ce2303a5ebb5d79a3`. Incus used a PID 1 wrapper. PID 23 was the actual shim and parent of the workload at PID 31.

Two disposable host-owned managed bridges used separate private IPv4 subnets, with IPv6 and NAT disabled. Their restricted workload projects were `macus-docker-spike` and `native-accept`. The subject’s `eth0` held `10.231.175.80/24`, with the default route via `10.231.175.1`. The working peer on the second bridge was `10.86.191.80`. The test used Incus to attach, request activation and detach on the isolated remote.

```sh
incus config device add compose-production-shim:shim-activation eth1 nic \
  network=cmp-shim-b ipv4.address=10.86.191.81 ipv4.gateway=none --project macus-docker-spike
incus exec compose-production-shim:shim-activation --project macus-docker-spike -- \
  /.opsmaru/init network-activate eth1 10.86.191.81/24
incus config device remove compose-production-shim:shim-activation eth1 --project macus-docker-spike
```

- Before activation, `eth1` existed but was down without an IPv4 address. The secondary peer could not establish a TCP connection. The shim used its existing guest-root authority, with UID 0 mapped to guest UID 1000000 and `CapEff=000001ffffffffff` including `CAP_NET_ADMIN`. The workload at UID 65534 had `CapEff=0000000000000000` and received permission denied when it tried to access the control socket or shim path.
- The UID 0 negative control dropped `CAP_NET_ADMIN` from its bounding set before executing the same command. The peer had `CapEff=000001ffffffefff`. The foreground shim refused the request and the secondary link and address snapshots matched byte for byte. The authorized Incus exec peer retained the required capability in the shim’s user namespace. A workload with the same guest UID and capability would still share that authority.
- Activation through the existing shim rejected a primary interface, a missing interface, malformed IPv4 input and a conflicting address. Repeating the exact successful request was harmless. The direct route selected `eth1` with `10.86.191.81` as the source. Fresh source-bound HTTP connections passed in both directions, with each peer confirming the intended client address.
- Hot-remove removed the link, IPv4 address and connected route, and the secondary peer became unreachable again. The instance, shim and workload PIDs, the primary IPv4 and default route, and bidirectional primary TCP remained stable.
- Cleanup removed three fixtures, both project images, both restricted projects and both bridges. The original `incusbr0` and the full network and ACL inventories matched the saved baseline. The isolated VM stopped, both scoped jobs unloaded, and its dedicated loopback port closed.

The Linux Go tests also passed inside this unprivileged OCI. They exercised real Unix sockets as authorized guest root, guest root without effective `CAP_NET_ADMIN` and UID 65534. Scripted rtnetlink replies exercised address conflicts, exact repeat and rollback after link-up rejection.

The Docker connect and disconnect adapter checks the Incus runtime PID and the primary link's identity and addresses. It verifies the secondary device's gateway-free configuration and observes the address on connect or the link's absence on disconnect. The Incus state API does not expose the guest route table. The default-route checks above came from inside the guest during the shim hardware run. Adapter tests use scripted Incus responses.

This qualifies the production shim’s static IPv4 activation and hot-remove on the measured LTS appliance. The remaining network gate covers registry integration, isolation policy, dynamic addressing and future Docker route authorization against a same-UID workload.

## exOS LTS service DNS

Task 2.1 passed on 2026-12-07 on a fresh Apple Silicon Macus VM booting
the published `exos-26.05-lts-2` image (Incus 7.0.2, Linux 6.18.65,
ZFS 2.4.4-1). The run used the isolated `macus-docker-spike` project,
with an unprivileged OCI subject and peer attached to the inherited bridge.

- **Probe.** The Go 1.25.14 Linux arm64 responder from `b6e42df` had SHA-256
  `7634c3899a4346005c71c0ad6959119da2bc232d81b78486f8ac7f319bc0ed80`.
  The mapped-root entrypoint bind-mounted the generated `/etc/resolv.conf`.
  The inode and mount table matched the generated file, and socket inspection
  confirmed both UDP and TCP on `127.0.0.11:53`.
- **Resolvers.** Alpine musl userland and Debian 13.8 glibc `getent` resolved
  the injected service name through the generated resolver settings. Go
  1.25.14 resolved A, AAAA and PTR records and reached the bridge's dnsmasq
  for the Incus peer on UDP and TCP. The AAAA check exercised DNS record
  handling over the IPv4 listener. Dual-stack workload networking stays
  under task 9.5.
- **Update and cleanup.** An atomic replacement changed the service answer
  and removed a test alias. Fresh lookups saw the update with the same OCI
  and responder PIDs. The fixture removed its instances, image and project,
  and verified the inherited bridge configuration was unchanged.

This gate establishes resolver behavior on one inherited bridge. Project
network isolation, alias scoping across multiple managed networks, and
production shim integration remain separate tasks.

## exOS LTS mounts and copy-up

Task 2.2 passed on 2026-12-07 on a fresh Apple Silicon Macus VM with
`exos-26.05-lts-2` (Incus 7.0.2, Linux 6.18.65, ZFS 2.4.4-1).
The disposable `macus-docker-spike` project had two unprivileged OCI
containers sharing a custom filesystem volume with `security.shifted=true`.
The earlier copy-up prototype used a controlled release of the marker lock
for this run. The static Linux ARM64 build used Go 1.25.14 with binary
SHA-256 `7fd268dc05e2d4579f5db637847b0f1bd2de0f376ecc017ad3ab011f3e30eef6` and
source SHA-256 `31c3fa2b50e1bf7d8b94762f74cc0ca58a5ba577be78ac5b9688058b1ad1acd4`.

| Check | Observation |
| --- | --- |
| Independent ID maps | Both actual UID and GID maps covered 65,536 IDs per container, with disjoint starting offsets of 1,065,536 and 1,131,072. |
| Shared bind and ownership | The staging and final target referred to the same volume in each container. Both saw the copied file at device/inode `64:128`, with UID 1234, GID 2345 and mode `0604`. Each read the other's separate write with UID 1234, GID 2345 and mode `0660`. |
| Concurrent copy-up | The second container received `EWOULDBLOCK` on the same marker inode `64:2` while the first held its `flock`. It waited about 364 ms, then saw `done` and skipped copying. Its distinct source content never appeared in the volume. |
| Tmpfs mounts | Both containers mounted the requested 4 MiB tmpfs and 10 MiB `/dev/shm`. |
| Persistence | The second container read the first container's data while the first was stopped. An ordinary restart remounted the same data and ownership and skipped copy-up. |

The test removed both instances, the volume, the image and the project.
The VM stopped normally and both scoped jobs were unloaded. This fixture
copies a single regular file. Recursive metadata, symlinks, extended
attributes and interrupted copy-up remain in production task 4.2.

### Combined Docker mount candidate

The Docker API run used combined candidate `f797e6a` on the published
`exos-26.05-lts-2` appliance with Incus 7.0.2 and Docker Engine 29.10.0.
The arm64 init SHA-256 was
`2d74f62d82a418a66f4c66bab7325b41acdb15fe8ae73f60fd20bf8683056a22`.
The scratch listener explicitly admitted that digest for mounts.

- Two native Docker starts waited on one held `flock` and returned 204
  after release. Both saw the same winning file tree and hard-link inode
  through disjoint UID/GID maps. The read-only target rejected writes, and
  a write through the other target survived stopping and restarting a peer.
- An explicit 4 MiB tmpfs had mode 0700. The explicit 10 MiB and default
  64 MiB `/dev/shm` mounts both had mode 1777. `NoCopy` left an empty
  target unpopulated, and prepopulated external volume data survived start.
- A matching owner resumed an interrupted staging copy. A different owner,
  `NoCopy`, and malformed or publishing markers produced errors recorded
  in the V2 run record. The failed starts preserved the existing bytes.
- Two image handoff gaps kept the full mount qualification open. The pinned
  nested image had both binary and empty `user.*` xattrs. The unmounted
  native root lacked both before the shim read the image file. The
  image-declared `/srv/anon` contained a seed file in the pinned layer.
  The live mount table showed an OCI tmpfs covering that path underneath
  the shim's ZFS bind. The anonymous volume contained only its copy marker.

Both disposable projects were removed, the default registry matched its
baseline, and normal shutdown unloaded both scoped Macus jobs.

The targeted retest used combined candidate `e09e24f` with the repaired
image handoff, the same arm64 init digest, and a fresh appliance of the same
release. The binary user xattr `61ff00` survived the nested image handoff
into the unmounted native root and the named shifted ZFS volume. Copy-up
preserved the native source file's mode, UID, GID, and modification time.
The image-declared `/srv/anon/data` was present in the stopped native root
and in the anonymous shifted volume after start. Mount inspection showed
one ZFS mount at the target. Docker returned 409 for deleting the attached
volume and 404 for inspecting it after container removal with volumes.

The zero-length user xattr remained absent in the unmounted native root.
The nested image contained it. Go 1.24.4 retains its empty value in
`Header.PAXRecords` but leaves it out of `Header.Xattrs`, the field the
pinned umoci uses to restore attributes. This limits image import. The
shim's Linux fixture preserves an empty xattr supplied by its source
filesystem. [Go reader](https://github.com/golang/go/blob/go1.24.4/src/archive/tar/reader.go#L241-L284),
[umoci metadata restore](https://github.com/opencontainers/umoci/blob/v0.4.7/oci/layer/tar_extract.go#L149-L170).

The retest removed both scoped projects and restored the default registry
inventory. Normal shutdown unloaded both scoped jobs. Both hardware runs
cover the `2d74f62d…a22` shim. Mount admission requires qualification of
the newer shim digest. Production tasks 4.2 and 6.2 remain open.

## Ordinary bridge isolation on published exOS LTS

The 2026-12-07 IPv4 run used a fresh Apple Silicon VM booting
`exos-26.05-lts-2` (Incus 7.0.2). Two disposable managed bridges in the
VM's default registry served restricted projects `macus-docker-spike`
and `native-accept`. An automatically selected subnet and an explicitly
requested subnet, static addressing before start and while stopped,
duplicate-address refusal, and attachment allowlist enforcement passed.

| Policy under test | Local TCP and managed DNS | Fresh routed TCP between the two test bridges |
| --- | --- | --- |
| Ordinary NAT and routing, no ACL | Passed | Succeeded in both directions with original source addresses |
| Ordinary NAT and routing, own-subnet ingress allow, default ingress reject and default egress allow on both owned bridges | Passed | Refused in both directions |
| One internal bridge with its own-subnet ingress and egress allowed, reject defaults, and NAT disabled | Passed | Refused in both directions |

Managed IPv4 source filtering preserved communication from the assigned
address and refused the controlled unassigned-address case. The first external sink timed out in the ordinary baseline. A follow-up on
another disposable exOS LTS VM used a fixed public IPv4 Docker Registry
endpoint with verified TLS and an anonymous response. Both ordinary
fixtures obtained HTTP 401 with the measured ACL present. After one bridge
changed to the internal policy, its TCP connection failed while the other
bridge still received HTTP 401. The internal bridge continued resolving
the registry through Incus DNS. Restoring its ordinary policy restored
the HTTPS result. The test establishes external reachability and refusal
under the respective policies. It did not measure the source address at
the external endpoint. These were direct Incus controls. The exact Docker
registry path is a separate check.

The test bridges, ACLs and projects were removed. The inherited bridge
configuration matched before and after, and the isolated VM jobs were
unloaded.

## Docker registry lifecycle on published exOS LTS

Task 2.3's final registry check ran on 2026-12-07 on a fresh published
`exos-26.05-lts-2` VM (Incus 7.0.2), using the corrected network code
at `43ebf86` and pinned Docker Engine 29.10.0 in `native-accept`.
The disposable Docker listener selected the native engine for registry
requests. Its [registry workflow](../test/acceptance/compose/network_registry.sh)
created an automatically addressed ordinary network and an explicitly
addressed internal network for `macus-docker-spike`.

Docker showed the expected names, IDs, labels, subnets and gateways.
Direct Incus inspection found the two matching bridges and ACLs, verified
their owner and Docker IDs, confirmed the ordinary and internal policy
settings and the new workload allowlist entries, and verified that the
other project's configuration and the original bridge were unchanged.
After exact-ID Docker removal, both lookups returned 404 and Docker and
Incus inventory matched the baseline. The scoped fixture resources were
removed. Endpoint allocation and Docker live connect and disconnect
remain task 5.2.

## Volume, port, restart, event and attach probes on exOS LTS

The owner authorized these probes on a disposable Apple Silicon Macus VM running the published `exos-26.05-lts-2` with Incus 7.0.2, Linux 6.18.65, ZFS 2.4.4-1 and `instance_oci`. The appliance archive SHA-256 was `03a98e9e1faf1a1bf0a9b90c1cb2b5863bd49efdbe4fd6d7cbc5e84ebaab298a`. The Macus launcher revision was `7f7050edc98ad8bf7c9b9cca20eb17095fefeb00`, with `opsmaru_incus` 0.2.11. The probes used the VM's owner-only Incus socket, the restricted `macus-docker-spike` project, and a separate nested Docker control in `native-accept`. Two temporary managed bridges were created in the VM's default network registry.

### ZFS volume lifecycle

Incus created a custom filesystem volume in 113.86 ms and added it to a created, never-started OCI instance in 96.60 ms. These are individual elapsed times, including the Incus requests. The volume's `used_by` listed the instance and its project. Deletion while attached returned `The storage volume is still in use`. Removing the disk device allowed deletion.

### Published IPv4 ports

Non-NAT `bind=host` proxies transferred TCP and UDP from a routed peer. After changing the listener port before the instance's first start, the new port served the sentinel and the old port refused the connection. A duplicate non-NAT TCP listener caused Incus start to fail with `bind: address already in use`. The receiver saw the proxy's `127.0.0.1` source address.

Concrete and wildcard `nat=true` proxies retained the routed client's IPv4 address for TCP and UDP with a static destination. Incus also accepted a NAT rule over an already working host proxy socket, and the new rule redirected a client reaching that endpoint. The initial native path uses non-NAT proxies so Incus claims the host socket and reports collisions. The recorded peer address difference is the proxy's loopback address inside the container. This tested guest IPv4 publishing. Macus forwarding to macOS localhost needs its own acceptance.

The first run reached a missing route from the peer before the positive port control. The retry added routes for the two disposable bridge subnets only and left the peer's default route in place.

### Daemon restart policies

The Incus daemon was gracefully shut down and restarted through socket activation. Its PID changed from 896 to 11929. The Docker control used the pinned 29.10.0 nested engine, restarted separately with `systemctl restart docker.service` and live restore disabled. Its PID changed from 143 to 1288. Each started Docker fixture ran for more than eleven seconds before either a manual stop or the restart. In the table, the columns describe the workload immediately before its own daemon restart. `Created` means a container that had never been started.

| Daemon and setting | Running | Manually stopped | Created |
| --- | --- | --- | --- |
| Incus `boot.autostart=true` | Running | Running | Running |
| Incus `boot.autostart` unset | Running | Stopped | Stopped |
| Incus `boot.autostart=false` | Stopped | Stopped | Stopped |
| Docker `always` | Running | Running | Stopped |
| Docker `unless-stopped` | Running | Stopped | Stopped |
| Docker `on-failure:2` | Running | Running | Stopped |
| Docker `no` | Stopped | Stopped | Stopped |

To keep a created native `always` container stopped across host restart, leave Incus autostart disabled until the first successful Docker start. Docker 29.10.0's restore checks that a container has run before and delegates to its restart manager with the persisted exit code and elapsed run time. The control recorded the `on-failure:2` restore outcomes for this fixture. It did not capture every exit code across daemon shutdown. Native `on-failure` remains disabled across Incus host restart, a recorded difference from the two observed Docker restore cases. Its in-instance restart and retry-limit behavior is unchanged by the host restore decision. [Docker 29.10.0 restore](https://github.com/moby/moby/blob/docker-v29.10.0/daemon/daemon.go#L538-L549), [restart decision inputs](https://github.com/moby/moby/blob/docker-v29.10.0/daemon/container/container.go#L507-L515).

The library's scripted Docker route fixtures check the translation against the selected shim, including a successful first child that exits immediately. If the `always` autostart write loses its response, the library rereads the exact owned instance and reports an unconfirmed result when it cannot verify the setting. The fixture also checks that `next-exit` returns the awaited run after later retries, reports an unavailable exit when history was compacted, and that a single `logs -f` stream follows output across retries. This coverage is separate from the daemon control above.

Native `not-running` still waits for the Incus instance to stop. Docker 29.10.0 can wake an already queued `not-running` waiter at a child exit while entering backoff. The 367-exchange Compose reference trace made two waits, both with `condition=removed`. [Docker's restart state transition](https://github.com/moby/moby/blob/docker-v29.10.0/daemon/container/state.go#L289-L312), [reference Compose trace](native-compose-trace.md).

### Lifecycle event fields

The two event subscriptions were open before the mutations. Registry `network-created`, `network-updated`, and `network-deleted` came through the `default` stream with a network resource path and no `context` or event `project`. The workload stream included the following fields:

| Incus action | Observed context | Correlation needed |
| --- | --- | --- |
| `instance-created` | `location`, `storage-pool`, `type` | Resolve Docker ownership and identity from the instance. |
| `instance-started`, `instance-stopped`, `instance-deleted` | Empty | Use the instance's run record and retain identity across deletion. |
| `instance-updated` after disk add or remove | Empty | Compare the previous and current devices. |
| `instance-exec` | `command` | Use shim records for exec completion. |
| `storage-volume-created` | `type: custom` | Scope using the subscription, project query on the source, and owned volume metadata. |
| `storage-volume-updated`, `storage-volume-deleted` | Empty | Keep owned identity across deletion. The event project was absent. |

Registry network ownership must be cached before deletion. Device events came through as instance updates, so the collector needs observed endpoint and volume state to derive Docker membership and mount events.

### Main-process attach and terminal

The Go 1.25.14 Linux arm64 probe had SHA-256 `60dd895ba62ef5e4abb6cefe43dcf74e49031fec65a2ffbf22226af00915407a`. It served a guest-local attach socket and delegated a terminal to the child after the first attachment. The client buffered text before the instance start. An Incus exec relay connected to the socket after start and received the child's first output before the buffered text echo. The control channel changed the terminal from 40×100 to 30×90. The child reported stdin EOF. One child printed its first output and exited with code 17 in 960 µs. Detaching a separate relay left the same child PID alive while its heartbeat advanced. When no attach connected, the child started after 10,007 ms with the timeout flag set.

The corrected relay probe used Alpine's BusyBox `test` applet to check socket readiness after the direct `/bin/test` path returned 127. The Alpine image was an OCI test workload inside exOS LTS. The probe covered the terminal, guest control socket and Incus exec channel. Docker `/attach` and `/resize` routing, its detach-key handling, and the production shim remain part of implementation acceptance.

The runner removed its containers, volume and temporary bridges, restored the fixture projects' settings, and verified the original bridge was unchanged. It stopped the disposable VM, unloaded the scoped launch jobs, and retained the private logs. The installed Macus instance and OrbStack were untouched.

## Network options considered

1. **Host-owned Incus bridges with isolated workload projects.** The revised design uses a trusted appliance control plane to provision each Compose network as an ordinary Linux bridge in Incus's `default` network project and grant its isolated workload project access to that bridge. The workload project still owns its instances, images and volumes. Both appliance versions provide `restricted.networks.access` for restricted projects that inherit networks with `features.networks=false`. Starting with one bridge per Compose network preserves the proposed separate L2 segments and the native bridge's IPAM and DNS features without requiring OVN. The live exOS probes verified host-scoped create/delete, project allowlists, scoped ACL behavior and the production shim’s static IPv4 hot-add. Dynamic addressing and the final isolation policy still need qualification. The trusted control plane needs an explicit resource ownership rule and must reject access to unrelated bridges. [Incus 7.0.2 project access](https://github.com/lxc/incus/blob/v7.0.2/internal/server/project/project.go#L247-L274), [Incus 7.7.0 project access](https://github.com/lxc/incus/blob/v7.7.0/internal/server/project/project.go#L303-L331), [Incus bridge ACLs](https://linuxcontainers.org/incus/docs/main/howto/network_acls/#differences-between-bridge-and-ovn-networks).
2. **A single inherited bridge for a limited first slice.** The reference run demonstrates the bridge, DNS and static IPv4 mechanics already available to isolated OCI workloads. Every workload attached to the same bridge shares that L2 segment, so the project boundary and alias scoping alone cannot enforce multiple Compose networks or internal-network semantics. Compose cases that need these network guarantees should stay on the nested engine until an isolated native design is qualified. [Incus managed networks](https://linuxcontainers.org/incus/docs/main/explanation/networks/#fully-controlled-networks).
3. **Project-owned OVN.** Incus supports this choice when project-owned networks are required. It requires an OVN deployment and an uplink. Review it if the host-owned bridge model fails a required isolation or lifecycle constraint. [Incus managed networks](https://linuxcontainers.org/incus/docs/main/explanation/networks/#fully-controlled-networks).

The revised design adopts the host-owned bridge model. Registry ownership and lifecycle checks and qualification of the final network policy remain open. The reference run used the two explicitly approved isolated projects. The test instances, images, volumes and projects were removed, and both isolated launchd jobs were unloaded after the guest stopped. The state and transcripts were retained for investigation.
