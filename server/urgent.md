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
