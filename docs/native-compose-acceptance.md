# Native Compose acceptance on exOS LTS

On 2026-12-07, the pinned Docker Compose reference workflow passed on a
fresh disposable ARM64 exOS LTS appliance, once against nested dockerd and
once against the library's native Incus path. Both lanes completed all 42
steps with their expected exit statuses. The comparison of the retained
workflow output, request traces and native ownership ledger also passed
after correcting the mount selection in the comparator.

## Tested runtime

| Component | Observed or pinned identity |
| --- | --- |
| Appliance | `exos-26.05-lts-2`, ARM64, Linux `6.18.65`, ZFS `2.4.4-1` |
| Appliance archive SHA-256 | `03a98e9e1faf1a1bf0a9b90c1cb2b5863bd49efdbe4fd6d7cbc5e84ebaab298a` |
| Incus server and client | Incus `7.0.2`, `opsmaru_incus` `0.2.11` |
| Docker reference | Engine image `docker-engine-29.10.0-2`, Docker CLI `29.10.0`, API `1.57`, Compose `5.8.0` |
| Appliance host | Macus `7f7050edc98ad8bf7c9b9cca20eb17095fefeb00` |
| Library candidate | `c3d1fa20ada6af42c78ad802b9f55697c9660654` |
| Running Linux ARM64 shim SHA-256 | `70c9c4f081a048a3898d794463a7fb9495a4076d3c69d46ce8b789f79bc50eec` |

The candidate differs from integrated library revision
`708c9b206ae25750a593d61bab7ff6a8bfab8908` only by the three ARM64
capability entries in the shim manifest. The test used the guarded
[reference listener and workflow](../test/acceptance/compose/README.md),
with the nested engine in `native-accept` and the restricted native workload
project `macus-docker-spike`. The projects used separate Docker socket
connections and separate Compose project names.

## Results

- The ownership comparison matched exact native Incus containers for
  `cache`, `db`, `egress-control`, `flaky`, `migrate`, `tools`, `web` and
  `worker`. It also matched the `front` and `back` networks in each cycle,
  the `dbdata` named volume, and the anonymous image-volume lifecycle
  checks. At most two test bridges were present at once.
- PostgreSQL reached healthy on the split data mount. The migration ran,
  web became healthy, and the stored SQL row survived `down` and a second
  `up`. The workflow checked the 8 MiB web tmpfs and the effective 128 MiB
  database `/dev/shm`.
- Both workers started after the previous 60-second event-reader boundary.
  Their start requests completed with HTTP 204 at about +62 and +70
  seconds after the first native network create. The attached Compose
  run received its own output and events. A separate later subscription
  replayed the control container's already completed start.
- Both lanes verified service DNS and upstream forwarding, the
  `host-gateway` alias, ordinary egress to the controlled sink and blocked
  internal egress, fixed and distinct ephemeral guest TCP bindings, and a
  reported guest UDP binding. The workflow also verified stdin, TTY
  one-offs, explicit lifecycle commands, and the bounded retry service.
- Both lanes removed their Compose workloads and volumes. The final
  visible registry network inventory matched its baseline. After a
  graceful Macus stop timed out, a bounded recovery stopped the private
  appliance. Its two launchd jobs were absent and its loopback listener
  was closed. The original wrapper stopped at its comparator error
  before it verified individual deletion of the remaining Incus project,
  image and ACL records. Once both offline comparisons passed, the
  operator sealed the evidence and removed the stopped fixture's two disk
  files, EFI state and seed ISO. The serial log was retained, with both jobs
  absent and the listener closed before and after disposal.

## Comparison and limits

The native mount table contained both Incus's inherited 64 MiB `/dev/shm`
and the shim's later 128 MiB tmpfs overmount. The original comparison
selected the inherited row. Two independent offline comparisons of the
archived outputs used the final row for the paired stacks and produced
the same report. The Linux 6.18 appliance emitted the mounted rows in
allocation order, with the shim overmount installed after Incus's entry.
The archived per-lane `steps.tsv` files have SHA-256
`34952721d85e743b6810ddb27e50cfa1d66b195cb18370fe1bfb61adb877c7ff`.
The corrected comparison JSON has SHA-256
`93eb6fb11f11a54eff9959cd3bf69dbfeaa646722e9f1da1dde8cef91c5dcda5`.
[Comparator correction](https://github.com/upmaru/opsmaru-containers/pull/61)

The native 128 MiB tmpfs row had `nosuid,nodev`. The nested row also had
`noexec`. The comparison verifies mount type and size. This run covers the
ARM64 IPv4 profile and leaves dual-stack, AMD64 appliance qualification,
mixed-source historical event ordering, attached main-process resize,
UDP payload delivery, macOS localhost forwarding and public Macus
enrollment to their own acceptance paths. [Platform probes](native-compose-spike.md)
