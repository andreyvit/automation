# Automation Server

One Go process connects a private Telegram chat and signed HTTP events to
local or remote T3 threads. No T3 Connect. Native T3 schedules run independently.
The Mac app is a separate build in [mac](../mac/README.md).

## Local checks

Run from `server/` with Go 1.27.3 or newer.

```sh
go test -race ./...
go vet ./...
CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -o /tmp/automation-server ./cmd/automation-server
```

Tests use local fixtures. They don't verify a deployed T3 version, live
Telegram delivery, real voice transcription or access to Mac tools.

## Private setup

Use a dedicated unprivileged account named `automation-server`. The
[unit](deploy/automation-server.service) expects the Linux binary under
`/srv/automation-server/bin/` and an owner-only writable directory at
`/srv/automation-server/data` (0700). Exclude this directory from backups.
Keep the binary and unit root-owned. Keep the following JSON outside Git at
`/etc/automation-server/config.json`, owned by the service account, mode 0600.
Replace every example value. Use a random status token of at least 32 bytes.

```json
{
  "Bot": {
    "Owner": 123456789,
    "Routes": {"chief":"disposable-thread-a","therapy":"disposable-thread-b"},
    "Live": false
  },
  "TelegramToken": "<new-bot-token>",
  "ScribeKey": "<transcription-key>",
  "StatusToken": "<random-private-status-credential>",
  "Hooks": {}
}
```

Use a separate bot with no other poller or webhook. Never reuse a running
bot's token. Owner must match both Telegram sender and private chat ID.
Only use synthetic content in test mode. **Live=false labels replies TEST.
It does not simulate delivery.** Verify both thread IDs first.

With the service stopped, run the binary as its service user with `-pair`.
Pipe a fresh local T3 pairing token to stdin from a secure source. Never
put credentials in arguments, shell history or logs. Run `-check` to
validate the config and connection without polling. Both commands use the
same state lock as the service. T3 must listen on 127.0.0.1:3773.
On startup the service allows a minute for T3 to begin accepting connections.
Authentication and protocol failures alert immediately. Check the systemd unit paths before enabling. Stop the unit to roll back a
first install. For upgrades, retain the previous binary and matching private
configuration, stop the service and restore them together. Never run two
copies against one bot.

The service binds only to 127.0.0.1:3884. Expose only via a private
tailnet proxy if needed. GET /status requires a Bearer status token.
[Signed webhook configuration and sender example](internal/hooks/README.md).
Use native T3 cron tasks for scheduled work. Their results stay in T3.

## Chat behavior

- The default is /chief. /therapy switches until another command, even
  across restarts. /therapy followed by text switches and sends. /where
  shows the active route. A reply to a labeled message targets that route
  once. Unknown commands and conflicting or unknown replies stay local.
- Send text, photos, photo albums or Telegram voice notes. Voice audio
  goes to ElevenLabs Scribe. An album closes after one quiet second.
  Each route submits in arrival order. T3 queues behind an active turn.
- Media preparation has five minutes from intake. Once ready, submission
  retries for up to 90 seconds with the same request identity. On uncertain
  delivery, check T3 before resending. The bot reports runs that need input
  and sends a link. Answer those in T3.
- The queue removes message data after acceptance or expiry. Removal is
  logical, not secure erasure of database pages. Telegram and T3 retain their
  own history. Only run references are needed while waiting for completion.
  Telegram retries only a rejected chunk or a failed dial for up to 90
  seconds. A lost response or restart during a send triggers a short warning
  instead of replaying the answer. The warning can also fail if Telegram
  stays down. Check T3 and the status counter. If the original run is outside
  the recent history window, the bot retrieves its status and links to T3.

## Test and switch

1. Confirm that t3-skiros.service serves T3 on 127.0.0.1:3773. Use two
   throwaway chats, Live=false and empty Hooks. Verify both IDs in T3
   before starting. The `-check` command reads each configured thread
   without dispatching. Telegram and Scribe still need separate testing.
   Send made-up text to Chief, switch with /therapy and send a short voice
   note and a photo. Reply to the earlier Chief answer. Check both chats
   in T3 and confirm /where still reports Therapy.
2. Use a bare thread ID for local T3 or `https://host#thread-id` for a
   remote route. With the service stopped and the binding updated, pass a
   scoped pairing code from that host on stdin to `-pair -pair-route chief`.
   Each remote origin uses its own session. A sleeping remote host never
   receives a fallback through the local route. Normal startup requires
   local T3 only. Explicit `-check` requires all hosts online.
3. Pause chat use, confirm no pending jobs, stop the service, update the two
   IDs and set Live to true. Run `-rebind` with the same data directory
   to keep the Telegram offset and webhook receipts while clearing old reply
   mappings and resetting to /chief. Never delete state to bypass the check.
   Run `-check`, start and confirm /where and both routes before private use.

## Optional Mobile enrollment

The private config can include a `Mobile` object containing the fields in
[the synthetic bundle](testdata/mobile/config-response.json) **except**
`skirosToken`, `t3BaseURL`, `threadId` and `environmentId`. Set the Skiros HTTPS origin, keys, word limit and bot profiles. Each bot ID must match a Telegram route key.
Restart after editing. Omit `Mobile` to keep this listener disabled.

Only proxy 127.0.0.1:3885 behind tailnet-only HTTPS on port 8444.
Leave 3884 private for hooks and status. The phone listener currently
serves GET /healthz, POST /v1/mobile/enroll and GET /v1/mobile/config.

After enrollment, send a device Bearer token on both bot endpoints.
POST /v1/mobile/bots/{botID}/messages with commandId, messageId and text.
Retry with the same three values. A successful response contains an opaque
runId and queued=true (dispatch behind active work). GET
/v1/mobile/bots/{botID}/runs/{runId} streams NDJSON. Ignore empty progress
heartbeats. A progress event with text carries a settled interim assistant
message. Deduplicate by messageId within the run across reconnects. Reopen the same stream after an early EOF to recover the final
completed or failed event. The server stores receipt metadata and reads
answers from T3. Only the submitting installation and original bot can
read that run. Phone requests never select a T3 thread directly.

Run `automation-server -enroll-code` as the service user on the host.
It contacts a Unix socket in the private data directory. Treat stdout
as a secret. The printed code expires after 120 seconds, five failed
guesses, one successful enrollment, a restart or a replacement code.
Use a new code if the enrollment response is lost. After receiving a
token, retry config downloads with that token. Re-enrolling the same
installation replaces its previous token. Only token digests persist.
