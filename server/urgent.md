# Urgent iPhone alerts

Only an explicit `mobile_urgent_alert` call sends an alert. No hooks, timers,
Telegram events, or completion handlers call it. Use only when Andrey needs
to act immediately. Supply the configured mobile bot ID, T3 environment and
thread IDs, a lock-screen-safe title and body, TTL in seconds (1–86400), and
a unique alert ID (up to 64 bytes). Reuse that ID for the same incident.
The server keeps dispatch summaries indefinitely, without message text.
If the server dies during dispatch, the ID stays reserved. A 503 with
`dispatch_outcome_unknown` means Apple may have accepted it.

Skiros runs `/srv/automation-server/bin/mobile-urgent` on stdio. Acrux runs
the same command via SSH. The MCP sends only to the private loopback API.
Keep these files beside the server config, readable by automation-server
(mode 0600). Never put credentials in T3 settings.

- `alerts.token` contains 32 random bytes encoded as 64 hex digits.
  Restart Automation Server after changing it.
- `apns.p8` contains the Apple APNs signing key for
  `com.tarantsov.automation.mobile`.
- `apns.json` contains the Apple `keyId` and `teamId` string fields.

The server reads Apple credentials on first send and caches the provider
token for 45 minutes. Restart after key rotation for immediate replacement.
The registration selects sandbox or production. Zero accepted devices
means no confirmed acceptance. Apple does not confirm display or delivery.

## Emergency wake-up

Use `mobile_wake_up` only for a genuine emergency that requires waking Andrey,
or at his express request. No automatic escalation from normal alerts.
Supply the same fields as an urgent alert. Use a stable incident ID and
30–900 seconds for ttlSeconds (typically 300). Repeat the exact call to
read status without extending the deadline. Another incident gets a conflict
until the current one ends. Scheduled and APNs acceptance do not prove delivery.

The server retains the active job across restarts, sends immediately and
every 45 seconds, and deletes the active record on acknowledgment or expiry.
The ID, counts, expiry and outcome remain for deduplication.
An acknowledgment from any enrolled device ends retries. A push already
in flight can still arrive. Expiry stops new sends, not an already ringing alarm.

On iPhone, enable notifications, sounds and Time Sensitive delivery, then
Settings → Emergency wake-ups → Enable Wake-up Alarms. A wake push requests
a 24-second repeating chime. If iOS runs the app and AlarmKit is allowed,
it also schedules a system alarm three seconds later. Opening the notification,
choosing “I’m awake”, or stopping the alarm acknowledges it. The phone must
reach Skiros to stop server retries. If background delivery is delayed or
disabled, only ordinary notification sound rules apply. Never rely on this
as a guaranteed emergency channel.
