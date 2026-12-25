# Tasks

All evidence here is fixture evidence. Real Incus and Macus acceptance are separate, and consumer-owned.

## 1. Reproduction

- [x] 1.1 Show with the real handler, a scripted Incus and lowered limits that native attach and attached exec close at the open limit, and time them once with the default limits (31.0 to 31.1 seconds).
- [x] 1.2 Show with the real Incus client and a local WebSocket that exec channels close at the connection's `stream_timeout`.

## 2. Limits

- [x] 2.1 Add `:stream_deadline` to `Raw.open/3`, pass it from `Docker.CowboyHandler`, and give the native openers both deadlines (design decision 1). Verify that all three native streams carry bytes after the open limit, that an exec records its exit, that an attach may wait for its start, that each ends at the stream limit, and that a stalled exec start is refused at the open limit and sent once.
- [x] 2.2 Open exec sessions for the time left until the deadline (design decision 2). Verify that a channel outlives the connection's `stream_timeout`, that neither the channels nor the exit read are capped at 1 hour, and that a shorter deadline still ends them.
- [x] 2.3 Cap opening the last log read at 60 seconds and slow down the exit poll (design decision 3). Verify the number of polls and the exit code. The 60 second cap of an attach has no test of its own; it is the one `bound-responses-by-purpose` tests for logs.

## 3. Documentation and checks

- [x] 3.1 Describe the raw stream limits in `docs/embedding.md`.
- [x] 3.2 Pass `mise run check`.
