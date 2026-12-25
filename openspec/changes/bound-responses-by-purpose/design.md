# Design

## Context

See [proposal.md](proposal.md). Three limits apply to one ordinary response, and the lowest wins:

| Limit | Owner | Today |
| --- | --- | --- |
| Response deadline | `Docker.Plug` | 5 min, at most 1 h, for every route |
| Incus channel lifetime | the Incus connection's `stream_timeout` | 60 s by default, at most 1 h |
| Listener idle limit | the host | host-defined |

## Decisions

### 1. The route decides which limit applies

The library owns the route table, so it owns the classification. A host only sets values.

| Class | Routes | Option |
| --- | --- | --- |
| Follow | `GET /containers/{name}/logs` with `follow` true, `GET /events`, `GET /containers/{name}/stats` unless `stream` is false, `POST /containers/{name}/wait` | `:follow_timeout` |
| Transfer | `POST /images/create`, `/images/load`, `/images/{name}/push` and `/build`; `GET /images/get`, `/images/{name}/get` and `/containers/{name}/export`; `GET` and `PUT /containers/{name}/archive` | `:transfer_timeout` |
| Other | everything else | `:stream_timeout` |

Query flags are read as dockerd reads them: empty, `0`, `no`, `false` and `none` are false in any case, an absent `follow` is false and an absent `stream` is true. A repeated key takes its first value, as Go's `Form.Get` does. Every Docker query is read with that one function (`Docker.Query`), because the nested engine gets the query unchanged: a limit, a name check or a native answer taken from another value would be about a different request. The create and rename checks against native names had that fault.

No route in the first two classes creates or renames an object by name, so a host that serializes such writes never holds its lock for longer than `:stream_timeout`. `wait` is a POST but changes nothing on the nested engine. On the native engine it may remove an auto-remove container, once, after its exit. No request is ever replayed.

Alternatives considered:

- **One larger `:stream_timeout`.** It also extends creates, and its 1 hour maximum still cuts a followed log.
- **An idle limit in place of a deadline.** A quiet `wait` or event stream looks the same as a dead one, and a stream that keeps sending would have no bound at all.
- **No limit for follows.** Every stream must end without the client's help. 24 hours is what raw streams already have.

### 2. A deadline is not the only end

A follow also ends when its client disconnects, when the engine ends it, and when the host cancels its peer through `Docker.Relays`. None of these depends on the deadline, so a longer one does not delay a revocation.

### 3. Channel lifetimes follow the deadline

`opsmaru_incus` ends a WebSocket or SFTP session after the `stream_timeout` of the connection it was opened with. Its constructor accepts at most 1 hour, and a request context is capped at 1 hour too. Neither can be extended on an open channel, and a nested engine's stream cannot be resumed on a second one.

The library therefore opens long-lived channels with a private copy of the host's client whose `stream_timeout` is the lifetime wanted, and with no request context. The channel still ends with the process that opened it. One helper in `Native.Incus` makes that copy for exec, SFTP and event sessions, the event collector's included. It replaces the copy that `bound-native-raw-streams` made for exec sessions.

Without a context, only the connection's `timeout` bounds opening a session, and a host may set it above the time the request has left. The copy's `timeout` is therefore at most the time left to open the session, which is a deadline of its own next to the lifetime. It covers the whole opening of an event or SFTP session. Opening an exec takes one request for the exec and one per channel, and each is bounded that way; the pipe or relay that owns the exec bounds them together, as before. Later requests on the session keep the same `timeout`.

- **Native logs and wait** take the time left until the request's deadline.
- **The bridge** cannot: `dial/3` gets the dial deadline, which for a raw stream is far shorter than the stream. The host states the lifetime in the bridge's `:stream_timeout`. The relay's own deadline still ends the stream first. Combining it with `:request_context` is refused, because the context would end the channels at its own, shorter limit. So is a target whose client already carries a context. Dropping that context instead would take away the host's means to cancel, and keeping it would cut streams at most an hour in, with nothing to say why.
- **Nested probes** bind the client to the caller's request context, and a host may probe with the dialer that serves requests. `Nested` therefore dials the packaged bridge without `:stream_timeout`. A host dialer that wraps the bridge has to leave the option out of its probes itself.

### 4. Long native follows stay bounded per step

- After a followed container stops, the reader opens one more session for the last output, and retried until the request's deadline. Opening it is now capped at 60 seconds, so a removed container does not hold a 24 hour request. The cap is not the session's lifetime: a slow client may read the last output until the deadline. A session keeps the time it had to open as the timeout of each request on it, so the last attempt starts with 5 of the 60 seconds left. When the request's deadline is nearer than that, attempts go on until the deadline, which ends the reads as well.
- A wait whose subscription is gone sleeps out the one second re-read interval. The re-read decides the answer; events only make it faster. Subscribing again would add a failure path for no correctness.

### 5. The event collector renews daily

A renewal closes the collector's readers and may miss events, so it ends open followers rather than hide a gap. Its lease becomes 24 hours, the longest a follower can live. A follower opened late in a lease can still end at the renewal, visibly. Handing over between overlapping readers would avoid that, but needs events to be deduplicated, and one visible reconnect a day does not justify it.

## Risks

- A host that raises `:follow_timeout` but not the bridge's `:stream_timeout` or its listener's idle limit still sees the lower limit. `docs/embedding.md` lists all three together.
- Each follow holds one Incus exec, or one SFTP or event session, for its lifetime. They belong to admitted clients, who can already hold raw streams for 24 hours.
