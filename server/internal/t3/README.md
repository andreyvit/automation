# T3 bridge client

`New(baseURL, sessionFile)` takes an HTTP loopback or HTTPS origin and a private file path. Share one client between routes. Keep the session file in a private directory outside source control and backups.

- `Pair(ctx, token)` exchanges a plain owner-issued pairing token for a DPoP session with orchestration read and operate scopes. It atomically replaces the mode 0600 file with the key, token, expiry and pinned host identity. Stop the service before pairing.
- `Check(ctx)` verifies the environment, protocol 2, renewable sessions, uploads, a proof-bound ticket, the socket upgrade and an Effect RPC Ping. Each operation rechecks the environment. Renewal happens on demand near expiry or once on ticket rejection. A revoked session or a lapse beyond T3's renewal window requires pairing again.
- `Submit(ctx, message)` queues a separate user turn behind active work. It returns the run ID. Keep the same globally unique message ID, thread and content until acceptance. Each call checks for an accepted run before uploading. A retry before commit can mint new upload slots. The command and message IDs stay fixed, so concurrent retries share T3's command receipt. T3 sweeps abandoned uploads.
- Persist the run ID before dropping the payload. Call `Wait(ctx, thread, runID)` after acceptance or restart. It subscribes from a current bounded snapshot. It reads committed state again on relevant events and never polls. Canceling the context closes the subscription. T3 keeps running.

The caller owns retry deadlines and reconnects. Use `errors.Is` with `ErrAuth`, `ErrProtocol`, `ErrRejected`, `ErrTransport` and context errors. Avoid logging requests, socket URLs, responses or session contents.

A completed run yields its last top-level final answer, or the last settled unphased answer if the provider omits phases. If the answer fell outside T3's snapshot window or there is no text, the result still includes status and a thread link. The client does not page old history, follow continuation runs, answer questions or send scheduled output.

## Local verification

Run `go test -race ./internal/t3` from the server module. Set `T3_SOURCE` to a local T3 checkout with dependencies installed and add `-count=1` to check fixture proofs, exchange forms and RPC payloads with T3's own TypeScript verifier and schemas under Node. These tests use a loopback fixture and synthetic data. They do not start T3 or verify a deployed host.

## Mobile history

The phone reconciles progress and completion by message ID. A display-only final can carry the combined answer in the run stream under the last message ID. The history snapshot owns the displayed text for each ID. When earlier finals have their own rows, the last row contains only its own text.

A bounded read can reach a reply before the WebSocket does. A later snapshot can repeat the same rows with new assistant IDs once the matching event arrives. Events beyond the original read's `snapshotSequence` cannot announce an already visible row.
