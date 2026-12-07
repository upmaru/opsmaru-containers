# Native init shim

The init shim is the entrypoint of every native container, so it runs inside each one. It starts the Docker process exactly as specified, records each run's exit status, and writes the process output as timestamped log records. The library reads those files through `opsmaru_incus`. See the [add-native-oci-engine design](../../openspec/changes/add-native-oci-engine/design.md).

The package ships its source only. No binary is built at compile time or included in the Hex package. A host that runs native containers builds the shim itself and passes the binaries in its context.

## Modes

| Invocation | Run by | Does |
| --- | --- | --- |
| `init` | Incus, as `oci.entrypoint` | runs the process in `spec.json` and records it |
| `init exec [--user U] [--cwd D] -- ARGV...` | the library, through Incus exec | sets up a Docker exec, then replaces itself with `ARGV` |
| `init attach [--stdin] [--run N]` | an attach caller, through Incus exec | relays main-process output, optional stdin, and terminal resizing for the current run |
| `init kill SIGNAL` | the library, through Incus exec | signals the process through the control socket |
| `init stop [--signal S] [--timeout SECONDS]` | the library, through Incus exec | sends the stop signal, then SIGKILL after the timeout (default 10 s, negative waits forever) |
| `init network-activate INTERFACE IPv4/PREFIX` | the qualification harness, through Incus exec | asks the running init to activate a secondary NIC that Incus has attached |

`kill` and `stop` exit 0 when init accepted the request, 1 when it refused or is not running, and 2 for a usage error. `exec` exits with the command's code. When the command cannot start, it exits 127 for a missing file, 126 for permission, and 128 for anything else, with the reason on stderr. Init's own diagnostics go to its stderr, which is the Incus console log.

## Files

Everything is under `/.opsmaru`, a root-owned directory with mode 0700.

### `spec.json` (written by the library)

The library uses version 1 for the common process configuration and writes
version 2 for a native container with an active health check and a verified
shim that supports it. Unknown versions and fields fail startup.

Version 2 can also include `"dns": {"upstreams": ["192.0.2.1"]}`. Init then
reads `state/dns.json` and listens on `127.0.0.11:53` over UDP and TCP before
launching the child. `upstreams` is an ordered array of up to three numeric IP
addresses, using port 53. An empty array serves local records and returns
SERVFAIL for other queries. Omit `dns` to keep the container's current resolver
behavior.

The record file is a JSON object of the form
`{"version":1,"records":{"service":["192.0.2.20","2001:db8::20"]}}`.
Lookups use the last valid snapshot and pick up an atomically replaced file
while init is running. The responder answers A, AAAA and PTR records and
forwards other queries to the configured upstreams. The Docker request
producer for this configuration is a separate Native Compose task.

Optional version 2 `files` and `mounts` prepare the container filesystem
before the resolver or workload starts.

- `files` accepts `hostname`, `hosts`, and `resolv_conf` text up to
  64 KiB each. Init writes them under `state/` and bind-mounts them over
  their counterparts in `/etc`. A later update to a bound file writes
  the same source inode in place.
- `mounts` is an ordered array of at most 256 entries. A `volume` entry
  has a `source` of `/.opsmaru/mnt/<decimal index>`, an absolute `target`,
  and optional `read_only` and `no_copy` booleans. The source must be a
  writable Incus staging mount. `read_only` applies to the guest target.
  New owned native volumes carry `layout: "split"`. Init binds only the
  volume's `data` directory and keeps the marker and private stage beside
  it. Entries with no layout keep the original volume-root binding. An
  unknown layout fails startup.
  An entry that copies requires `copy_owner` as `sha256:<64 lowercase
  hex digits>` derived from the resolved image identity and target.
- A `tmpfs` entry has a `target`, optional `size` in bytes, and optional
  `mode` as a permission integer (1023 is octal 01777 and is the default).
  Size zero or omitted uses the kernel default except at `/dev/shm`,
  where it is 64 MiB. An enabled mounts array without a `/dev/shm` entry
  adds that default. Omitting `mounts` keeps the container's existing
  mounts.

Init copies an unclaimed empty volume under a `.opsmaru-populated` flock.
For split volumes, even an empty data directory exposes no shim metadata
at the workload target. The same mounted filesystem retains the lock and
marker across starts and shared attachments. The split layout comes from
the owned Incus volume's metadata. The shim refuses unexpected entries in
its storage root without moving or deleting them.
Private staging preserves regular files, directories, symlinks, hard
links and their metadata. An already populated volume keeps its existing
files. The same image and target can retry interrupted private staging.
The shim holds directory handles throughout copy-up and checks the
staging directory and locked marker identities before advancing state.
For a hard link it reopens the recorded staged inode just long enough
to create the link, so large image trees need no handle per inode.
Interrupted publication or an invalid marker prevents attachment and
leaves the volume for inspection. `no_copy` skips copy-up without
claiming the volume or bypassing an incomplete marker. Setup errors
are recorded in `state/run.json` before the workload starts.

Overlapping targets are refused. The mount producer and hardware
qualification of these shim paths are tracked separately.

An optional version 2 `healthcheck` also accepts a Docker `test` array.
`["CMD", "check", "arg"]` runs that command directly, and
`["CMD-SHELL", "check"]` runs it through `/bin/sh -c`. Omit `healthcheck` or
set its `test` to `["NONE"]` to disable probing. The probe runs with the
workload's user, groups, working directory and environment. `interval`,
`timeout`, `start_period` and `start_interval` are nanoseconds. Missing or
zero settings use Docker's defaults of 30 s, 30 s, 0 and 5 s, respectively.
Positive durations must be at least 1 ms. The default `retries` is 3.
At create, the library merges omitted or zero settings and an empty test from
the image's health configuration. Requests below Docker API 1.44 ignore their
own `StartInterval` before image inheritance. A disabled check retains its
resolved Docker configuration for inspect without starting a probe.

Version 2 also accepts `restart: {"name":"on-failure","maximum_retry_count":2}`
for an in-instance restart policy. `always` and `unless-stopped` ignore the
exit code. `on-failure` restarts nonzero exits and a count of zero removes
the retry limit. Empty or `no` leaves restart disabled. An intentional
`init stop` cancels pending restarts. The 100 ms delay doubles up to a minute
and resets after a run of at least 10 seconds. That reset preserves the
retry count. Starting the shim again resets the count and continues the
durable run numbers.

The shim reuses its mounts, resolver and control socket during backoff.
Every successful child launch has its own health monitor and log run.
The next attempt recreates a missing working directory, then starts only
after the previous workload process group has exited. Init signals that group
only while it still owns the unreaped group leader. If it cannot prove
ownership or confirm exit, it suppresses the next attempt. A workload that
leaves the group with a new session is outside this containment guarantee.

Version 2 also accepts `tty`, `open_stdin` and `stdin_once` booleans.
`tty` launches the workload on a controlling terminal and combines its output
under stdout in the logs. `open_stdin` keeps workload input available over
a pipe or the terminal. With `stdin_once`, ending the first input session
closes that pipe or uses the terminal’s configured canonical EOF character
to deliver pending input and end the next read. Raw terminals cannot
half-close their input independently of their output.

```json
{
  "version": 1,
  "argv": ["/docker-entrypoint.sh", "nginx", "-g", "daemon off;"],
  "env": ["PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"],
  "cwd": "/",
  "user": "nginx",
  "group_add": [],
  "hostname": "3f1c0a9b2d4e",
  "stop_signal": "SIGQUIT",
  "log": {"driver": "local", "max_size": 20971520, "max_files": 5}
}
```

- Unknown fields are rejected, and the file may be at most 1 MiB.
- `argv` is executed exactly. A first element without `/` is looked up in the process's `PATH`.
- `cwd` is created when missing, with mode 0755 and owned by root, as dockerd creates a container's working directory. A `cwd` that exists but is not a directory fails the start with dockerd's `Cannot mkdir` message and exit code 128.
- `env` is applied the way dockerd and runc apply it:
  1. the environment starts with `PATH` (a default) and `HOSTNAME`;
  2. each `env` entry replaces a variable or appends a new one, and an entry without `=` removes that variable;
  3. `HOME` is added from the user's passwd entry if still unset, or `/` without an entry.
- `user` takes `name`, `uid`, `name:group` or `uid:gid`, resolved from the container's `/etc/passwd` and `/etc/group` as runc resolves it. Supplementary groups come from `/etc/group` when no group is given. `group_add` entries are always added.
- `log.driver` is `local` (`json-file` and an empty value mean the same) or `none`. The defaults are 20 MiB × 5, and `max_size` must be at least 4,096.

### `state/run.json` (written by init)

```json
{"version": 1, "run": 3, "pid": 5, "started_at": "2026-11-27T10:00:00.123456789Z",
 "finished_at": "2026-11-27T10:00:04.5Z", "exit_code": 3, "signal": null,
 "oom_killed": false, "error": null}
```

Each write replaces the file atomically: a synced temporary file is renamed over it, then the directory is synced.

- Init writes the version from the spec. Version 1 keeps the format above. Version 2 adds
  `restarting`, `restart_count`, and `attach_timeout` with defaults of false, 0, and false.
  Both readers accept either version. The count must be an unsigned 32-bit integer.
- `run` is one more than the previous record's, or one more than the newest run in the logs if that is higher.
- Init writes the file once after the process starts, without `finished_at`, then again when the process exits.
- A process killed by a signal has `exit_code` 128 plus the signal number, and `signal` set.
- A process that could not start has no `pid` and has an `error`.
- `oom_killed` is true when the cgroup's `memory.events` `oom_kill` count rose during the run.
- Log records are synced before the final record is written. So once a record has `finished_at`, every log record of that run is on disk.

### `state/health.json` (written by init when configured)

```json
{"version": 2, "run": 3, "status": "starting", "failing_streak": 0, "log": []}
```

Each active health configuration gets an atomic, mode-0600 record, reset at
start and updated after each probe. Its `run` matches `run.json`. Readers
must confirm that the current run has a health check and that the numbers
match. `status` is `starting`, `healthy` or `unhealthy`. `log` keeps the five
most recent results in chronological order. A result has UTC `start` and
`end`, an integer `exit_code` and combined `output`. Launch errors and
timeouts use exit code -1. The combined stdout and stderr capture keeps its
first 4,096 bytes with `...` for overflow. A timeout prepends Docker's
diagnostic to that capture, so the result's `output` can also include the
diagnostic bytes. The entire five-result record stays within 128 KiB,
including those diagnostics and JSON escaping.
[Docker 29.10.0 timeout handling](https://github.com/moby/moby/blob/docker-v29.10.0/daemon/health.go#L122-L141)

Probes run one at a time and the next delay starts after each result.
While the state is `starting`, Docker caps `start_interval` at the time
remaining in `start_period` before returning to the regular `interval`.
A failure is ignored for the streak if it began in the start period while
still `starting`. A success resets the streak. Timeout and
workload exit terminate the active probe's process group. Init bounds the
output drain if a completed probe leaves the output pipe open.
[Docker 29.10.0 probe scheduling](https://github.com/moby/moby/blob/docker-v29.10.0/daemon/health.go#L237-L266)

The version 1 producer remains in use. Compose projection and coordination
with Incus pause and resume are separate tasks. Custom image shells are
outside the current `/bin/sh -c` contract.


### `state/exits.log` (written by version 2 init)

The shim syncs each finished child's log records and appends one exit
record before publishing the finished run in `run.json`. Exit records
contain `version` (2), `run`, `started_at`, `finished_at`, `exit_code`,
`signal` and `oom_killed`. An unsuccessful exec has no exited child and
records its error in `run.json`. During backoff, `run.json` preserves the
previous exit and sets `restarting` to true with the scheduled restart count.

The history is mode 0600. Records are JSON lines bounded to 1,024 bytes
including the newline. The file keeps at most 512 lines and atomically
compacts to the most recent 256 on the next append. Startup removes a
partial final line from an interrupted append and preserves complete
records. A version 1 shim run does not create or update the history.

### `logs/NNNNNNNNNN.log` (written by init)

Files are numbered from `0000000001.log` and never renamed. A file that reaches `max_size` is closed, and the next record starts the next file. When more than `max_files` files exist, the oldest is deleted. Each file starts with the 4 bytes `OCL1`, followed by records:

| Field | Size | Meaning |
| --- | --- | --- |
| stream | 1 byte | 1 stdout, 2 stderr |
| flags | 1 byte | bit 0: partial, with no trailing newline; other bits are 0 |
| run | 4 bytes, big-endian | the run that wrote it |
| time | 8 bytes, big-endian | nanoseconds since the Unix epoch, when the bytes were read |
| length | 4 bytes, big-endian | 1 to 16,384 |
| data | length bytes | the output, exactly |

- Output is split at each newline and at 16 KiB.
- Bytes with no newline are written as a partial record after 100 ms, or when the stream ends.
- Both streams go into one file in the order init read them.
- After the process exits, init reads its pipes for up to 1 s more, so a descendant that keeps a pipe open cannot hold init.
- A write that fails is cut back to the last whole record. Records that cannot be written are counted and reported on init's stderr.
- When init starts, it continues the newest file if that file is whole and below `max_size`.

### `state/start.json` and `state/attach.sock`

An input-enabled or TTY workload opens a private Unix attach socket for each
run. The root-owned start directive is an object with one boolean,
`{"await_attach":true}` or `{"await_attach":false}`. Init consumes it once
before the first workload exec. When enabled with open stdin, init prepares
the terminal or pipe, then waits for an input-bearing relay. After 10 seconds
without one, it starts anyway and marks `attach_timeout` in `run.json`.
Automatic restarts do not repeat that wait. A legacy workload never reads
this directive or opens the socket.

`init attach --stdin` relays input and output. Without `--stdin` it only
relays output and, on a TTY, terminal dimensions. The attach helper relays
initial size and `SIGWINCH` over the private socket. Use `--run N` to
restrict a relay to a positive run number. A mismatched helper
cannot claim input, resize, or receive output. A relay closes at the end of
the current run, while the workload exit remains available in the run
record. Ending a helper leaves the workload running unless its own input
or exit behavior ends it. Init disconnects a slow helper when its output
queue fills and continues logging. Unattached resize and pre-start
buffering for output-only attach are outside this shim contract. Docker
request wiring is tracked separately.

### `state/control.sock` (served by init)

A Unix socket, mode 0600, open while the process runs. Each connection carries one JSON request line and gets one reply line:

- requests: `{"op":"kill","signal":"SIGHUP"}` or `{"op":"stop","signal":"SIGTERM","timeout":10}`
- replies: `{"ok":true}` or `{"ok":false,"error":"..."}`

Signals are names with or without `SIG`, or numbers. When Incus stops the container gracefully, init gets SIGTERM and sends the spec's `stop_signal` to the process. Init forwards SIGINT, SIGHUP, SIGQUIT, SIGUSR1, SIGUSR2 and SIGWINCH unchanged.

The Linux qualification path also accepts
`{"op":"network-activate","interface":"eth1","cidr":"192.0.2.17/24"}`.
It requires an existing secondary `eth<n>` and one unicast IPv4 address
with a non-default prefix. Init applies the address and raises the link
in its own network namespace. It refuses an IPv4 address conflict and
accepts an exact repeat. The request has no gateway or route parameter.
The socket is owned by guest root. Activation additionally checks kernel
peer credentials, a stable peer PID descriptor, and effective
`CAP_NET_ADMIN` in init’s user namespace. It refuses a guest-root peer
that has dropped that capability. A same-UID peer with the capability
still shares this guest trust boundary. No Docker route uses the control yet.

### Exec environment

The exec's own environment comes from the Incus exec environment, but `exec` mode does not take all of it:

- It reads the JSON array of names in `OPSMARU_EXEC_ENV` and takes only those variables, in that order. Variables that Incus adds itself are therefore dropped.
- `OPSMARU_EXEC_UNSET` is a JSON array of names to remove, as a Docker `Env` entry without `=` does.

The result is applied on top of the spec's `env`, using the rules above. `--user` and `--cwd` default to the spec's `user` and `cwd`, and the spec's `group_add` always applies.

## Build

Use Go 1.25.14, which `mise.toml` pins. Build from this directory:

```bash
CGO_ENABLED=0 GOOS=linux GOARCH=arm64 go build -trimpath -buildvcs=false -ldflags='-s -w -buildid=' -o native-init .
```

Use `GOARCH=amd64` for x86-64 guests. `mise run check:init` runs `go vet` and the unit tests. It then builds both architectures twice from clean caches, and fails if the two builds differ or if they don't match this table.

These SHA-256 digests come from that recipe with go1.25.14:

| Target | SHA-256 |
| --- | --- |
| linux/amd64 | `d5bd410c08edc778d14e7c5a57035d419c27035395b7902d24d5ab88cf6cc00a` |
| linux/arm64 | `70c9c4f081a048a3898d794463a7fb9495a4076d3c69d46ce8b789f79bc50eec` |

Native mounts V2: `70c9c4f081a048a3898d794463a7fb9495a4076d3c69d46ce8b789f79bc50eec`

Native attach V2: `70c9c4f081a048a3898d794463a7fb9495a4076d3c69d46ce8b789f79bc50eec`

Native generated files V2: `70c9c4f081a048a3898d794463a7fb9495a4076d3c69d46ce8b789f79bc50eec`

If you change the source, `go.mod` or the toolchain, update this table. The library refuses a shim binary whose digest it does not list.

## Install

Build one binary per guest architecture and pass both in the context as `native_init: %{"aarch64" => path, "x86_64" => path}`. The library copies the right one into each new native container at `/.opsmaru/init`, mode 0755.
