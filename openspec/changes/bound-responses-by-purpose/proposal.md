# Proposal

## Why

`Docker.Plug` ends every response at one deadline, `:stream_timeout`, measured from the start of the relay. The default is 5 minutes and the maximum is 1 hour. The deadline applies while bytes are still flowing, so `docker logs -f`, `docker events`, `docker stats` and `docker wait` stop on it, and so does a pull or push that needs longer. Raising the one value would also raise the time a create may hold a host's lock.

A second limit is hidden below it. The Incus channels that carry a response end after the Incus connection's `stream_timeout`, 60 seconds by default, whatever deadline the library gave the request:

- `Transport.ExecBridge` runs each engine stream over exec WebSockets with that lifetime. On a default connection, every nested response and every raw stream ends after 60 seconds.
- A native `docker logs -f` reads through an SFTP session with that lifetime, and ends as if the container had stopped.
- A native `docker wait` subscribes to Incus events for that long. When the subscription ends it keeps re-reading the container without a pause until its deadline.

Both were reproduced with fixtures on 2026-12-24. In a host's gateway on teals, a log stream sending every 100 ms stopped at a lowered `:stream_timeout`. Over the packaged bridge and the real Incus client, a stream sending every 200 ms stopped at 60 seconds on a default connection, for an ordinary response and for a raw one.

## What Changes

- `Docker.Plug` takes two more limits, chosen by the request's route:
  - `:follow_timeout` for responses that are open-ended by design: followed container logs, events, streaming stats and wait.
  - `:transfer_timeout` for finite responses whose length depends on data size: image pull, push, load and save, a classic build, and container export and archive.
  - Both take up to 24 hours, the maximum of a raw stream. Both default to `:stream_timeout`, so a host that sets neither sees no change.
- Every other request, including each create, rename, start and stop, keeps `:stream_timeout` and its 1 hour maximum.
- `Docker.Plug.response_timeout/2` tells a host which limit applies to a request, so its listener's idle limit can follow it.
- `Transport.ExecBridge` takes `:stream_timeout`, up to 24 hours, for the lifetime of the exec channels. The default stays the connection's own.
- Native log and wait sessions last until the request's deadline, and opening one takes no longer than the time left for it. Native exec sessions are opened the same way. A wait whose subscription ends early re-reads once a second.
- The native event collector renews its Incus subscriptions daily instead of every 15 minutes. A renewal ends open followers, so 15 minutes was a limit on `docker events` too.

Not in this change:

- Native raw streams (attach and attached exec), which take their limits from `Docker.CowboyHandler`.
- The Incus connection's `max_stream_bytes`, at most 1 GiB for one stream.
- How a response cut at its deadline looks to the client.
- Releasing a version.

## Capabilities

### Modified Capabilities

- `docker-engine-api`: response limits by route.
- `nested-engine`: exec channel lifetime of the bridge.
- `native-engine`: session lifetime of followed logs, wait and events.

## Impact

- **Code:** `Docker.Plug`, new internal `Docker.Lifetime` and `Docker.Query`, every module that reads a Docker query, `Transport.ExecBridge`, `Nested`, `Native.Incus`, `Native.Logs`, `Native.Wait`, `Native.Events`.
- **Wire behaviour:** none until a host sets the new options, except that native followed logs and waits last to the existing deadline instead of 60 seconds, and that a repeated query key takes its first value everywhere, as in dockerd. A nested create or rename that repeats `name` can no longer pass the check against native names with one value and use another.
- **Hosts:** a host that wants long streams sets the new options and the bridge's `:stream_timeout`, and keeps its listener's idle limit above them.
- **Evidence:** fixtures only. Real Incus and Macus acceptance stay separate.
