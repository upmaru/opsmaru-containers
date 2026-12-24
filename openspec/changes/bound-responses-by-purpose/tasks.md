# Tasks

All evidence here is fixture evidence. Real Incus and Macus acceptance are separate, and consumer-owned.

## 1. Response limits

- [x] 1.1 Classify follow and transfer routes in `Docker.Lifetime`, and add `:follow_timeout`, `:transfer_timeout` and `response_timeout/2` to `Docker.Plug` (design decision 1). Verify the class of every listed route, the query flags, the option ranges and the defaults.
- [x] 1.2 Verify with a scripted engine that a flowing followed log outlives `:stream_timeout`, ends at `:follow_timeout`, and is cut at `:stream_timeout` when no other limit is set; that a create still ends at `:stream_timeout` and is sent once; and that cancelling a peer ends a long follow.

## 2. Incus channel lifetimes

- [x] 2.1 Add `:stream_timeout` to `Transport.ExecBridge` (design decision 3). Verify the exec's client with and without it, and that invalid values never create an exec.
- [x] 2.2 Open native SFTP and event sessions for the time left until the deadline. Verify with the real Incus client against a local WebSocket that a subscription outlives the connection's `stream_timeout` and still ends at its deadline. SFTP sessions use the same helper and have no test of their own lifetime.
- [x] 2.3 Pace a native wait whose subscription ended, and cap the last log session at 60 seconds (design decision 4). Verify the number of reads and the answer. The 60 second cap has no test of its own.
- [x] 2.4 Extend the event collector's lease to 24 hours (design decision 5).

## 3. Documentation and checks

- [x] 3.1 Describe the limits, and the settings a host must raise together, in `docs/embedding.md`.
- [x] 3.2 Pass `mise run check`.
- [ ] 3.3 Pass `mise run check:consumer`, which downloads the consumers' dependencies from Hex.
