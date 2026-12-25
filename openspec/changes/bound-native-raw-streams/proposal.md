# Proposal

## Why

`Docker.CowboyHandler` documents `:stream_timeout`, 24 hours by default, as the lifetime of one raw exchange. Native raw streams never get it. They end when the open phase would have run out: `:admission_timeout` plus `:dial_timeout`, 31 seconds by default.

The handler passes one deadline to `Raw.open/3`, for policy, admission, the dial and the upstream handshake. A nested stream is finished with that deadline once it is open, and the tunnel then uses the stream deadline. A native stream has no dial. `Raw.open/3` hands the open deadline to `Native.Attach`, `Native.Logs` and `Native.Exec`, which keep it for as long as the stream lives.

A second limit sits below it. An attached exec and an interactive attach run over Incus exec WebSockets, and the Incus client ends those after its connection's `stream_timeout`, 60 seconds by default, whatever deadline the library gave. The request context around them is capped at 1 hour. Fixing only the first limit would move the cut from 31 to 60 seconds.

Reproduced with fixtures on 2026-12-25, through the real handler on a loopback listener with its default limits and a scripted Incus:

| Stream | Closed after |
| --- | --- |
| Attached exec | 31.1 s |
| Output-only attach | 31.0 s |
| Interactive attach | 31.0 s |

With the real Incus client against a local WebSocket, an exec channel closed at a lowered `stream_timeout` although its deadline was a day away. No real Incus or Docker CLI was used.

A user sees `docker exec`, `docker attach` and a foreground `docker run` on a natively placed container end after 31 seconds while the process keeps running. The exec's exit code is lost too, because the library stops waiting for it.

## What Changes

- `Raw.open/3` takes an optional `:stream_deadline`. `:deadline` keeps bounding the open phase, and a native stream lives until `:stream_deadline`. It defaults to `:deadline`, so a host that calls `Raw.open/3` itself sees no change until it passes one. `Raw.relay/4` already uses one deadline for both.
- `Docker.CowboyHandler` passes its stream deadline.
- The Incus channels behind an attached exec and an interactive attach last until the deadline they were opened for, whatever the connection's `stream_timeout` is and beyond 1 hour.
- Two steps inside a native stream that retried until its deadline stay short or slow down: opening the last log read of an output-only attach is given up after 60 seconds, and an exec whose output ended before its process did is polled less often, down to once a second.

Not in this change:

- Ordinary responses, the exec bridge and followed logs, which `bound-responses-by-purpose` covers (upmaru/opsmaru-containers#75).
- The Incus connection's `max_stream_bytes`, at most 1 GiB for one channel.
- Releasing a version.

## Capabilities

### Modified Capabilities

- `docker-cowboy-gateway`: the stream limit applies to native raw streams.
- `native-engine`: lifetime of attach and attached exec.

## Impact

- **Code:** `Docker.CowboyHandler`, `Docker.Raw`, `Native.Attach`, `Native.Logs`, `Native.Exec`, `Native.Incus`.
- **Wire behaviour:** native attach and attached exec last to the handler's `:stream_timeout`. Nothing changes for nested streams or for requests refused while opening.
- **Hosts:** a host on `Docker.CowboyHandler` changes nothing. A host that calls `Raw.open/3` with a short deadline passes `:stream_deadline` as well.
- **Evidence:** fixtures only. Real Incus and Macus acceptance stay separate.
