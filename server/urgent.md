# Urgent iPhone pages

Phase 1 passed the four live checks on build 29. Use only the three page
tools below. Reconnect old MCP sessions to refresh the tool list. Use
fixtures and fake transports for automated tests.

## Sending a page

Use `mobile_page(alertId, botId, level, title, body, ttlSeconds)` only when
Andrey needs to act urgently. Choose a configured bot. A tap opens that bot.
Lead with the need and deadline. Skiros adds the level prefix. Keep the
title, body and cancellation reason safe for the lock screen.

Every page starts with one Time Sensitive notification. TTL is 1–86400
seconds, minimum 300 for E1 and E2. Pending pages expire at the earlier of the
sender’s TTL and the level limit. E1 and E2 can ring at any hour. Reserve them
for emergencies or explicit requests to page Andrey.

| Level | First alarm attempt | Further attempts | Pending limit from start |
| --- | --- | --- | --- |
| W (default) | Never | None | TTL |
| E2 | 3 min | Every 45 s | 15 min |
| E1 | 1 min | Every 45 s until minute 15, then every 5 min | 60 min |

Only one page can escalate. E1 preempts E2. Other overlapping emergencies
get the initial notification alone and return `escalationBusy: true`.
Only a page that will escalate warns “Alarm rings soon unless you open this”.

For E1 and E2, `noCapableDevice: true` means no registered device with a
push token supports the pager. Older builds can receive the gentle alert
but cannot receive loud retries or cancellation updates.

Skiros keeps one receipt per `alertId` (up to 64 bytes) and level.
Retry with the same pair. Replaying an older level returns its final status
without sending anything or replacing the current page. To send a new page
at a level already used for this incident, use a new `alertId`.

An unused level starts a new attempt with a fresh `pageId`. Before
downgrading an active page (E1 to E2 or W, or E2 to W), explicitly cancel
it with its current `pageId` and a reason. After a timeout check
`mobile_page_status(alertId)` before retrying.

- `mobile_page_status(alertId)` reads the latest attempt. APNs acceptance
  does not prove delivery.

| State | Meaning |
| --- | --- |
| `pending` (legacy `active`) | Skiros has recorded no interaction. |
| `seen` | Andrey opened the alert, closed it with X or stopped its alarm. The page still awaits a decision. |
| `accepted` | Andrey chose “I'm on it” and committed to act. |
| `declined` | Andrey chose “Not now”. |
| `expired` | The pending limit or the seen page’s deadline passed. |
| `canceled` | The page was canceled. |

- `mobile_page_cancel(alertId, reason, pageId)` stops retries and requests
  a silent visible update naming who took over or why. Both pending and seen
  pages can be canceled before `expiresAt`. The observed `pageId` is required.
  Omission returns 422. An in-flight push can still arrive.
- Chief of Staff receives `seen`, `accepted`, `declined`, `canceled` and
  `expired` events, plus `e1_15m_unanswered` if E1 remains pending at minute 15
  with `ttlSeconds > 900`. This includes E1 pages with `escalationBusy: true`.
  Skiros queues events durably and retries while Acrux is offline.

The tools POST JSON to `/v1/mobile/page`, `/v1/mobile/page/status` and
`/v1/mobile/page/cancel` with sender bearer auth. Success returns the requested
attempt’s status (200 or 202). A missing page returns 404 and invalid input returns 422.
An active downgrade to an unused level returns 409 `active_page_cancel_first`. A stale cancel
guard returns 409 `page_id_mismatch`.

## iPhone responses

The iOS app uses its device bearer token for both requests.

- `POST /v1/mobile/wake/ack` with `{"wakeId":"<pageId>"}` returns 204. Skiros
  records `seen` and queues its durable callback, stops escalation, releases
  the alarm slot and suppresses the unanswered milestone. If the server records
  `seen` before expiry, `expiresAt` becomes the full sender TTL measured from
  page creation.
  For example, an E2 with a one-hour TTL seen at 14 minutes 50 seconds
  accepts a decision or cancellation until minute 60.
  A late seen request after a terminal state is a no-op.
- `POST /v1/mobile/page/respond` takes `{"pageId":"<32 lowercase hex digits>","state":"accepted"}`
  or the same body with `"state":"declined"`. Skiros records the first
  decision even if the seen request has yet to arrive. It immediately queues
  a durable callback for the decision. Success returns HTTP 200 and
  `{"pageId":"<pageId>","state":"<decision>"}`. Identical retries return the
  same success even after the original TTL or a replacement attempt.
  The opposite decision or a request for an expired or canceled attempt returns
  HTTP 409 with `{"error":{"code":"page_conflict","message":"..."},"pageId":"<pageId>","state":"<current state>"}`.
  An unknown page ID returns 404 `page_not_found`. Invalid input returns
  422 `invalid_response`.

Both legacy sender tools and their send endpoints have been retired.

## Recovery and upgrades

For upgrades from a pre-pager server, let the old wake finish. Run the candidate with `-check`
against the stopped service's database. If a legacy wake is active or unreadable,
restart the previous binary immediately. The pager refuses to start in this case.
An old notification already in transit can still sound.

Skiros queues cancellation updates with the state change. Recovery sends
pending stops by page ID. A crash after APNs accepts a stop but before
the result commits can repeat the silent update. Delivery remains best effort.
Chief callbacks use the global route even when hidden from the phone.

Skiros saves the initial gentle push before dispatch. On restart it picks up
unsent work. It reserves each push once just before contacting APNs. A crash
between reservation and recording the result leaves delivery uncertain.
Skiros does not repeat that gentle push. Alarm grace starts at dispatch and
the original incident deadline still applies.

Skiros treats pre-pager alert receipts as W receipts. A W retry through the pager returns
`legacy` with the original counts, empty `pageId` and zero `expiresAt`.
Status also returns `legacy` until a newer attempt exists. A pending old
receipt returns 503 `dispatch_outcome_unknown`. Neither case sends another
W or replaces a newer emergency.

## Skiros setup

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

## iPhone behavior

Enable notifications, sounds, Time Sensitive delivery and Wake-up Alarms.
Loud retries carry no APNs sound. The notification service extension checks
local stopped-page state before adding the chime. Each retry expires at
the incident deadline or 90 seconds after dispatch, whichever comes first.
The phone must reach Skiros to stop server retries. Background delivery and
alarm playback are never guaranteed.

The synthetic payloads in `testdata/pager/` share an E1 attempt across
`gentle.json`, `loud.json` and `cancel.json`. Set `wakeUntil` in the loud
fixture to the test clock’s Unix seconds plus 90. The separate `w.json`
has no escalation warning.
