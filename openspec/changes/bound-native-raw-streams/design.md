# Design

## Context

See [proposal.md](proposal.md). One native raw stream has these limits, and the lowest wins:

| Limit | Owner | Before |
| --- | --- | --- |
| Open phase | `Docker.CowboyHandler`, `:admission_timeout` + `:dial_timeout` | 31 s, also applied to the whole stream |
| Exec channel lifetime | the Incus connection's `stream_timeout` | 60 s by default, at most 1 h |
| Request context of the channels | `Native.Incus` | at most 1 h |
| Stream | `Docker.CowboyHandler`, `:stream_timeout` | 24 h, reached only by nested streams |

## Decisions

### 1. Two deadlines, one per phase

`Raw.open/3` gets `:stream_deadline` next to `:deadline`. The native openers take both. Everything that must finish before the 101 uses the open deadline: reading the instance and its run record, noting the end of the logs, claiming the exec, and opening its session. What outlives the 101 uses the stream deadline.

An exec is opened inside its pipe, whose start is bounded by the open deadline. If Incus does not answer in time, the pipe is ended together with the channels it owns, the client gets an HTTP error, and the exec is not sent again. A detached exec has no stream and keeps the open deadline.

The new option defaults to `:deadline`, which is the old behaviour.

Alternatives considered:

- **Pass the stream deadline as `:deadline`.** A stalled dial or a stalled claim would then hold a relay for 24 hours.
- **Move the native streams to `Raw.run/4`, which knows the stream deadline.** The sessions exist before it is called. The pipe and the attach broker would need a message to extend a timer that has no reason to be short.

### 2. Exec channels follow the deadline they were opened for

`opsmaru_incus` ends a WebSocket after the `stream_timeout` of the connection it was opened with, and an open channel cannot be extended. The connection's constructor accepts at most 1 hour, as does a request context. `Native.Incus.exec_session/4` therefore opens the exec with a private copy of the client whose `stream_timeout` is the time left, and with no request context. The exit read after the output uses the same copy, so it also works after the first hour.

Cleanup does not depend on the context: the channels end with the process that opened them. Creating the exec and each channel upgrade are bounded by the connection's `timeout`, or by the time left until the deadline when that is less.

`bound-responses-by-purpose` uses the same copy for SFTP and event sessions, and one helper now makes it for all three.

### 3. Steps inside a long stream stay bounded

- After the container of an output-only attach stops, the reader opens one more session for the last output, and retried until its deadline. It now gives up after 60 seconds, so a container removed at that moment does not hold the client for a day.
- When an exec closes its output but its process keeps running, the library waits for the exit code. It polled Incus every 50 ms. The interval now doubles up to 1 second. A quick exit is still seen at once.

An output-only attach needs no longer SFTP session: its reader already opens a new session when one ends, and keeps its position.

## Risks

- A native stream now holds its Incus channels, or polls Incus about ten times a second, for as long as its container runs and its client stays. Nested raw streams already hold an exec for as long. A client that vanishes without closing its connection is noticed at the next write, at the end of the container or at the stream limit. `Docker.Relays.cancel/3` ends it at once.
- Incus and any proxy in front of it can still end an idle connection. No keepalive is added here.
