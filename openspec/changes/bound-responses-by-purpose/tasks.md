# Tasks

All evidence here is fixture evidence. Real Incus and Macus acceptance are separate, and consumer-owned.

## 1. Response limits

- [x] 1.1 Classify follow and transfer routes in `Docker.Lifetime`, and add `:follow_timeout`, `:transfer_timeout` and `response_timeout/2` to `Docker.Plug` (design decision 1). Verify the class of every listed route, the query flags, repeated keys in the limit, in native logs and in the name check of a nested create and rename, the option ranges and the defaults.
- [x] 1.2 Verify with a scripted engine that a flowing followed log outlives `:stream_timeout`, ends at `:follow_timeout`, and is cut at `:stream_timeout` when no other limit is set; that a create still ends at `:stream_timeout` and is sent once; and that cancelling a peer ends a long follow.

## 2. Incus channel lifetimes

- [x] 2.1 Add `:stream_timeout` to `Transport.ExecBridge` (design decision 3). Verify the exec's client with and without it, that invalid values and a client with a request context never create an exec, and that `Nested.readiness/2` still probes through a bridge that sets it.
- [x] 2.2 Open native SFTP and event sessions for the time left until the deadline. Verify with the real Incus client against local sockets that a subscription and an SFTP session outlive the connection's `stream_timeout` and still end at their deadline.
- [x] 2.3 Pace a native wait whose subscription ended, and cap the last log session at 60 seconds (design decision 4). Verify the number of reads, the answer, and that the last log session is given 60 seconds to open and the request's deadline to be read, that one opened late still allows a slow read, and that no attempt starts too late for one.
- [x] 2.4 Extend the event collector's lease to 24 hours (design decision 5).
- [x] 2.5 Open exec, SFTP and event sessions through one helper that bounds the opening by the time left for it (design decision 3). Verify with the real Incus client against a backend that accepts the connection and never answers, and one that accepts an exec but never opens its channels, that each opening ends near its deadline instead of at the connection's `timeout`, and that the exec is sent once.

## 3. Documentation and checks

- [x] 3.1 Describe the limits, and the settings a host must raise together, in `docs/embedding.md`.
- [x] 3.2 Pass `mise run check`.
- [ ] 3.3 Pass `mise run check:consumer`, which downloads the consumers' dependencies from Hex.
