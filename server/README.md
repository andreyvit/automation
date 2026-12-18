# Automation Server

One Go process connects a private Telegram chat and signed HTTP events to
T3 on the same machine. No T3 Connect. Native T3 schedules run independently.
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

## Rehearsal and cutover

1. Before enabling a real route, verify the service account's T3 session
   against the installed build. Test text, direct OGG/Opus transcription
   (including long and mixed-language notes), a photo, an album, a switch
   during preparation and a reply to the old route. Confirm no output from
   unrelated runs. Check failure notices with a disposable provider. Test
   a restart only in an isolated environment.
2. Inventory each assistant's model, instructions, skills, MCP access and
   paths. Measure dispatch latency on a long thread because each submission reads the run list twice. Record pass or fail for each actual dependency, including calendar,
   contacts, iCloud exports and any Mac delegation. Check Git sync on main
   from each writer. A checkout alone doesn't supply Mac-only data.
3. Move a disposable conversation both ways first. Check context, missing
   attachments, checkout location and the immediate continuation turn.
   Use a harmless continuation. Returning creates another import with a
   new ID. Rehearse replacing schedules and verify a single firing.
4. Obtain separate approval with the gaps, return plan and current schedule
   inventory. Until then leave original conversations and schedules alone.
   After approval, move one conversation at a time during a quiet window.
   Verify each in T3, restore the intended project checkout, replace schedules
   between firings and update saved references, including audit and mobile
   links. Stop on any failure. A moved source becomes read-only.
5. Keep the bot on disposable destinations until both moves are verified.
   Pause chat use, confirm no pending jobs, stop the service, update the two
   IDs and set Live to true. Run `-rebind` with the same data directory
   to keep the Telegram offset and webhook receipts while clearing old reply
   mappings and resetting to /chief. Never delete state to bypass the check.
   Run `-check`, start and confirm /where and both routes before private use.
