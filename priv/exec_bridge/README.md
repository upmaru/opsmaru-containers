# Exec socket bridge helper

`exec_socket_bridge.go` is the guest-side helper for
`Opsmaru.Containers.Transport.ExecBridge`. The package ships its source only.
No binary is built at compile time or included in the Hex package. A host
that selects the bridge builds the helper itself and installs it in its
engine image.

## Protocol

Use an absolute Unix socket path for the Docker API, such as
`exec-socket-bridge /run/docker.sock`. To reach a separately verified TCP
publication, invoke `exec-socket-bridge --loopback-tcp PORT` with a decimal
port from 1 to 65535. This mode dials only IPv4 `127.0.0.1` inside the engine.
The host verifies each publication and owns any host-side listener.

- **Stdin** carries raw bytes to the socket peer. Stdin EOF half-closes the
  peer's write side.
- **Stdout** starts with `OCB1`. Frames follow, each a one-byte type and a
  four-byte big-endian length.
  - Type 0 carries 1 to 16,384 data bytes.
  - Type 1 has length 0 and ends output only.
- **Stderr** carries diagnostics.
- **Exit codes:** 0 when both directions end cleanly, 1 for a dial or stream
  failure, and 2 for a usage error.

## Build

Use Go 1.25.14, which `mise.toml` pins. Build from this directory:

```bash
CGO_ENABLED=0 GOOS=linux GOARCH=arm64 go build -trimpath -buildvcs=false -ldflags='-s -w -buildid=' -o exec-socket-bridge .
```

Use `GOARCH=amd64` for x86-64 guests. `mise run check:bridge` runs `go vet` and
the unit tests. It then builds both architectures twice from clean caches and
fails if the two builds differ.

These SHA-256 digests come from that recipe with go1.25.14:

| Target | SHA-256 |
| --- | --- |
| linux/amd64 | `7ffed22027b3e3e333fa70adcd9d9a7ccf04ff9554c742d610d97a6362683027` |
| linux/arm64 | `062371e382f40b1ea054c0fc3115bfcbbd919e72a89f36b827bfbd18c816445d` |

If you change the source, `go.mod` or the toolchain, update this table.

## Install

Copy the binary into the engine image at a root-owned absolute path, for
example `/usr/local/libexec/opsmaru/exec-socket-bridge`, mode `0755`. Pass
that path as the bridge's `:helper` option. Set `:socket` for the Unix
socket or `:loopback_port` for the verified TCP publication.
