# Automation Mobile ↔ Automation Server HTTP Contract

This contract defines the HTTP interface between **Automation Mobile** (iOS) and **Automation Server** (running on a tailnet VPS) for:

1. Health probe / reachability check (`GET /healthz`)
2. APNs device token registration (`PUT /v1/mobile/devices/{installationID}`)
3. Bot-triggered urgent Time Sensitive push alerts (`POST /v1/mobile/page`)
4. Daily Apple Health snapshot uploads (`PUT /v1/health/days/{YYYY-MM-DD}`)
5. Rotating OTP device enrollment (`POST /v1/mobile/enroll`) and authenticated config sync (`GET /v1/mobile/config`)

---

## 1. Transport, Base URL & Authentication

- **Transport:** Tailnet-only **HTTPS** (`https://<automation-server-host>`). Plain `http://` is rejected by clients. Do not expose these endpoints on the public internet.
- **Content-Type:** `application/json; charset=utf-8` on all JSON request and response bodies.
- **Timestamps:**
  - Control-plane metadata (`updatedAt`, `exportedAt`, `queriedThrough`, `metricLastSampleAt.*`, `acceptedAt`, `registeredAt`, `currentExportedAt`) uses **RFC 3339** (`YYYY-MM-DDTHH:MM:SSZ` or explicit offset, e.g. `2026-12-18T20:15:00Z`).
  - Health sample timestamps inside `data.metrics[].data[]` use the legacy `HealthAutoExport` local layout **`yyyy-MM-dd HH:mm:ss Z`** (e.g. `2026-12-18 08:30:00 -0800`) for strict backwards compatibility with LifeBase.
- **Separate Bearer auth scopes:**
  - `Authorization: Bearer <token>` is REQUIRED (non-empty) on every authenticated route.
  - **Unauthenticated bootstrap route:** `POST /v1/mobile/enroll` MUST NOT accept or require a Bearer token; it authenticates via a single-use rotating OTP code minted locally on Automation Server (see §7).
  - **Device token (`mobile:device` scope):** held by the iPhone (in iOS Keychain), minted per device via `POST /v1/mobile/enroll`. Authorized ONLY for:
    - `POST /v1/mobile/bots/{botID}/messages` and `GET /v1/mobile/bots/{botID}/runs/{runId}`
    - `GET /v1/mobile/config`
    - `PUT /v1/mobile/devices/{installationID}`
    - `POST /v1/mobile/wake/ack`, `POST /v1/mobile/page/respond`
    - `PUT /v1/health/days/{YYYY-MM-DD}`
    - `GET /healthz`
  - **Bot alert token (`mobile:alerts` scope):** held by trusted T3 bots / alert CLI on your tailnet hosts. Authorized ONLY for:
    - `POST /v1/mobile/page`, `POST /v1/mobile/page/status`, `POST /v1/mobile/page/cancel`
    - `GET /healthz`
  - Keeping scopes separate ensures a compromised phone token cannot forge urgent alerts and a compromised bot token cannot overwrite Health data, read mobile config, or hijack APNs device registration.

### Standard Error Envelope

All `4xx` / `5xx` responses return JSON:

```json
{
  "error": {
    "code": "stale_snapshot",
    "message": "Server already holds a newer snapshot for 2026-12-18.",
    "currentExportedAt": "2026-12-19T00:05:12Z",
    "currentDayComplete": true
  }
}
```

### Standard Status Codes

| Status | Meaning | Client Handling |
|---|---|---|
| `200 OK` / `201 Created` | Request succeeded; MUST include typed JSON ACK body. | Validate JSON body; mark succeeded. |
| `204 No Content` | Request succeeded with empty body. | Mark succeeded only when body is empty. |
| `202 Accepted` | Alert accepted for APNs dispatch (see §4), or mobile message accepted without a known run. | Inspect per-device APNs result for alerts. For messages see the opt-in receipt below. |
| `401 Unauthorized` | Missing, invalid, or expired Bearer token. | Permanent auth error: surface in Settings; stop hot-retrying until token is updated. |
| `403 Forbidden` | Valid Bearer token that lacks the required scope (`mobile:device` vs `mobile:alerts`). | Permanent config error: surface in Settings; do not retry. |
| `409 Conflict` | Monotonic write rejected (stale `exportedAt`, `dayComplete: true → false` downgrade, or empty/partial drop). MUST include server state metadata (`currentExportedAt`, `currentDayComplete` on Health routes). | Validate JSON body; reconcile local state from server's `currentExportedAt` / `currentDayComplete` (never blindly mark rejected local state as accepted). |
| `422 Unprocessable Entity` | Schema, date key, unit, or field validation failed. | Permanent payload error: surface error; do not retry identical payload. |
| `429 Too Many Requests` / `5xx` | Transient overload or server failure. | Keep day/registration pending; retry with backoff. |

---

## 2. Health Probe — `GET /healthz`

The app checks Automation Server reachability here. Only the server connects to T3.

- **Auth:** Optional (accepts unauthenticated tailnet requests or any valid Bearer token).
- **Response (`200 OK`):**

```json
{
  "status": "ok",
  "time": "2026-12-18T20:15:00Z"
}
```

---

## 3. APNs Device Registration — `PUT /v1/mobile/devices/{installationID}`

Idempotently registers or refreshes an iOS installation's APNs device token.

- **Auth scope:** `mobile:device`
- **Path parameter:**
  - `installationID`: stable client-generated UUID stored in iOS Keychain (survives token refreshes; changes only on fresh install/reset).
- **Request body:**

```json
{
  "deviceToken": "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
  "apnsEnvironment": "production",
  "bundleId": "com.tarantsov.automation.mobile",
  "deviceName": "User iPhone",
  "appVersion": "0.1.0",
  "updatedAt": "2026-12-18T20:15:00Z"
}
```

- **Field validation (`422` on violation):**
  - `deviceToken`: lowercase hex APNs token (64–200 hex chars, non-empty).
  - `apnsEnvironment`: `"sandbox"` or `"production"`.
  - `bundleId`: non-empty reverse-DNS bundle identifier (e.g. `com.tarantsov.automation.mobile`).
  - `deviceName`: non-empty human-readable device name.
  - `appVersion`: non-empty semantic/marketing version string.
  - `updatedAt`: valid RFC 3339 timestamp.
- **Server semantics:**
  - Upserts by `installationID`. If the same `deviceToken` is currently bound to an older `installationID`, detach it from the older record to prevent duplicate pushes.
  - If `updatedAt` is strictly older than the stored `updatedAt` for the same `installationID`, return `409 Conflict` with JSON envelope `{ "error": { "code": "stale_registration", "message": "...", "currentUpdatedAt": "<RFC3339>" } }`.
  - When APNs returns `410 Unregistered` or `BadDeviceToken`, the server marks the token inactive and stops sending to it until re-registered.
- **Response (`200 OK`):**

```json
{
  "installationID": "550e8400-e29b-41d4-a716-446655440000",
  "apnsEnvironment": "production",
  "registeredAt": "2026-12-18T20:15:01Z"
}
```

---

## 4. Urgent pages

Trusted senders use the `mobile:alerts` token. See the [pager contract](../server/urgent.md)
for timing, receipt fields, idempotency and error codes.

- `POST /v1/mobile/page` takes `alertId`, `botId`, `title`, `body`, `ttlSeconds` and optional `level` (W by default).
- `POST /v1/mobile/page/status` takes `alertId`. Page states are `pending`
  (legacy `active`), `seen`, `accepted`, `declined`, `expired` and `canceled`.
- `POST /v1/mobile/page/cancel` requires `alertId`, the observed `pageId` and a lock-screen-safe `reason`.

The phone uses its `mobile:device` bearer token for the following requests.

- `POST /v1/mobile/wake/ack` takes `{"wakeId":"<pageId>"}` and returns
  `204 No Content`. Opening the alert, closing it with X or stopping its
  alarm records `seen`. The server queues a durable `seen` callback, stops
  escalation, releases the alarm slot and suppresses the unanswered milestone.
  Pending pages expire at the sender’s TTL or the level limit, whichever
  comes first. E2 has a 15-minute limit, E1 has a 60-minute limit and W
  has no extra limit. If the server records `seen` before expiry, `expiresAt`
  becomes the full sender TTL measured from page creation. The page accepts
  a decision or cancellation until then. A late seen request leaves a
  terminal state in place.
- `POST /v1/mobile/page/respond` takes `{"pageId":"<32 lowercase hex digits>","state":"accepted"}`
  for “I'm on it” or `"state":"declined"` for “Not now”. The first decision
  wins, even when it arrives before the seen request. The server immediately
  queues a durable callback for that decision. HTTP 200 returns
  `{"pageId":"<pageId>","state":"<decision>"}`. An identical retry returns
  the same result after the TTL or after a replacement attempt.
  An opposite decision or an attempt already expired or canceled returns
  HTTP 409 with `{"error":{"code":"page_conflict","message":"..."},"pageId":"<pageId>","state":"<current state>"}`.
  An unknown attempt returns HTTP 404 `page_not_found`. Invalid input
  returns HTTP 422 `invalid_response`.

## 5. Daily Apple Health Upload — `PUT /v1/health/days/{YYYY-MM-DD}`

Idempotently uploads one local calendar day's `HealthAutoExport`-compatible JSON snapshot from the iPhone.

- **Auth scope:** `mobile:device`
- **Optional cadence header** `X-Health-Sync: <build>:<sync UUID>:<trigger>:<state>`. The build is a positive UInt32. One random UUID covers all days and follow-up passes in one sync invocation. The trigger is one of `hk_observer`, `bg_refresh`, `protected_data_unlocked`, `foreground`, `manual_settings`, `onboarding_complete`, `follow_up`, `launch` or `other`. State is `background` or `foreground` at pass start. The phone counts inactive as foreground.
- **Private receipts.** After authentication, the server records only these four fields, UTC receipt time and outcome (`stored`, a conflict code, `invalid_health_day`, `revoked` or `storage_error`). Missing, repeated or invalid headers produce no receipt. Journal failure never changes the upload result. No separate requests or offline event forwarding. This header stays out of the day document.
- **Retention.** Beside the server database, `health-receipts/<installation UUID>/` holds up to 512 files per installation (directory 0700, files 0600). Receipts expire after 72 hours. Startup removes expired receipts and resumes expiry timers. Count distinct sync IDs per installation, since a single wake can send several days. Client-reported trigger and state describe the pass, without proving what woke the process.
- **Path parameter:**
  - `YYYY-MM-DD`: strict ISO calendar date (`^\d{4}-\d{2}-\d{2}$`). Returns `422` if invalid.
- **Request body:**
  Exact `HealthAutoExport-YYYY-MM-DD.json` shape (`data.metrics[]`) plus additive top-level metadata fields. Unknown top-level fields are safely ignored by LifeBase's Go parser (`applehealth.go`).

```json
{
  "schemaVersion": 1,
  "day": "2026-12-18",
  "timeZone": "America/Los_Angeles",
  "exportedAt": "2026-12-19T08:05:12Z",
  "queriedThrough": "2026-12-19T08:05:08Z",
  "dayComplete": true,
  "metricLastSampleAt": {
    "step_count": "2026-12-18T23:54:00-08:00",
    "heart_rate": "2026-12-18T23:59:00-08:00",
    "sleep_analysis": "2026-12-18T07:12:00-08:00"
  },
  "data": {
    "metrics": [
      {
        "name": "step_count",
        "units": "count",
        "data": [
          {
            "date": "2026-12-18 08:15:00 -0800",
            "qty": 42.5,
            "source": "Apple Watch"
          }
        ]
      },
      {
        "name": "heart_rate",
        "units": "count/min",
        "data": [
          {
            "date": "2026-12-18 08:15:00 -0800",
            "Min": 64,
            "Avg": 68.5,
            "Max": 74,
            "source": "Apple Watch"
          }
        ]
      },
      {
        "name": "sleep_analysis",
        "units": "hr",
        "data": [
          {
            "date": "2026-12-18 00:00:00 -0800",
            "sleepStart": "2026-12-17 23:10:00 -0800",
            "sleepEnd": "2026-12-18 07:12:00 -0800",
            "inBedStart": "2026-12-17 23:00:00 -0800",
            "inBedEnd": "2026-12-18 07:15:00 -0800",
            "totalSleep": 7.5,
            "asleep": 0,
            "core": 4.2,
            "deep": 1.6,
            "rem": 1.7,
            "awake": 0.5333333333333333,
            "inBed": 8.25,
            "source": "Apple Watch"
          }
        ]
      }
    ]
  }
}
```

<a id="supported-metrics--wire-units-27-v1-metrics"></a>

### Supported Metrics & Wire Units (31 v1 metrics)

Omit metrics with no samples. Each included metric needs exactly one matching RFC 3339 timestamp in `metricLastSampleAt`. Quantity rows use a numeric `qty` and may omit `source` when unavailable.

| `name` | `units` | Row shape |
|---|---|---|
| `step_count` | `count` | `{ date, qty, source }` (minute sum, fractional preserved) |
| `active_energy` | `kcal` | `{ date, qty, source }` (minute sum) |
| `apple_exercise_time` | `min` | `{ date, qty, source }` (minute sum) |
| `apple_stand_hour` | `count` | `{ date, qty, source }` (hour-aligned `.stood`, `qty: 1`) |
| `weight_body_mass` | `lb` | `{ date, qty, source }` |
| `sleep_analysis` | `hr` | 1 summary row/day stamped at wake-day midnight: `{ date, sleepStart, sleepEnd, inBedStart, inBedEnd, totalSleep, asleep, core, deep, rem, awake, inBed, source }` |
| `resting_heart_rate` | `count/min` | `{ date, qty, source }` (daily, stamped at midnight) |
| `heart_rate_variability` | `ms` | `{ date, qty, source }` |
| `heart_rate` | `count/min` | `{ date, Min, Avg, Max, source }` (minute buckets via discrete min/avg/max) |
| `apple_stand_time` | `min` | `{ date, qty, source }` (minute sum) |
| `apple_sleeping_wrist_temperature` | `degF` | `{ date, qty, source }` |
| `blood_oxygen_saturation` | `%` | `{ date, qty, source }` (0–100 percentage points) |
| `breathing_disturbances` | `count` | `{ date, qty, source }` |
| `flights_climbed` | `count` | `{ date, qty, source }` (minute sum) |
| `time_in_daylight` | `min` | `{ date, qty, source }` (minute sum) |
| `walking_asymmetry_percentage` | `%` | `{ date, qty, source }` (0–100 percentage points) |
| `walking_double_support_percentage` | `%` | `{ date, qty, source }` (0–100 percentage points) |
| `walking_heart_rate_average` | `count/min` | `{ date, qty, source }` (daily, stamped at midnight) |
| `walking_running_distance` | `mi` | `{ date, qty, source }` (minute sum) |
| `walking_speed` | `mi/hr` | `{ date, qty, source }` |
| `walking_step_length` | `in` | `{ date, qty, source }` |
| `running_stride_length` | `m` | `{ date, qty, source }` (minute average) |
| `running_ground_contact_time` | `ms` | `{ date, qty, source }` (minute average) |
| `running_vertical_oscillation` | `cm` | `{ date, qty, source }` (minute average) |
| `running_speed` | `mi/hr` | `{ date, qty, source }` (minute average) |
| `running_power` | `W` | `{ date, qty, source }` (minute average) |
| `running_cadence` | `count/min` | `{ date, qty, source }` (one derived average per run segment, dated at segment start) |
| `vo2_max` | `ml/(kg·min)` | `{ date, qty, source }` |
| `mindful_minutes` | `min` | `{ date, qty, source }` |
| `cardio_recovery` | `count/min` | `{ date, qty, source }` |
| `blood_pressure` | `mmHg` | `{ date, systolic, diastolic, source }` |

**Blood pressure.** Keep both numeric readings from one measurement in the same row. A missing reading, readings split across rows or a numeric `qty` invalidates the whole upload. Corrections replace the full series of pairs and its single `metricLastSampleAt.blood_pressure` timestamp together.

**Rolling upgrades.** Upgrade the server before enabling new metrics on the phone. Older servers reject unfamiliar metrics and cannot validate stored days containing them. Keep the expanded allowlist on rollback. The server stores the phone’s averages without resampling. A newer export replaces each included metric’s rows and timestamp together. Older 21- and 27-metric clients can still upload corrections without losing omitted metrics. The stored `metricsCount` may exceed the number submitted.

**Size limit.** Both the request body and the merged snapshot must fit in 16 MiB (16,777,216 bytes). Oversize input or a merge over the limit returns `422 invalid_health_day` and leaves the stored day intact.

### Completeness, Preservation & Conflict Rules (`409 Conflict`)

1. **Earliest-query timestamp (`queriedThrough`):** The client MUST capture `queriedThrough` **before** executing the sequential HealthKit queries for `{YYYY-MM-DD}` (`queriedThrough <= exportedAt`). `dayComplete` MUST be `true` ONLY when every query in that batch succeeded AND `queriedThrough >= nextLocalMidnight(day, timeZone)`. The server rejects `dayComplete: true` with `422` if `queriedThrough < nextLocalMidnight(day, timeZone)`.
2. **Path vs body validation (`422`):** `schemaVersion` MUST be `1`; `day` MUST match the path parameter `{YYYY-MM-DD}`; `exportedAt` and `queriedThrough` MUST be valid RFC 3339 timestamps with `queriedThrough <= exportedAt`; `data.metrics` MUST be a JSON array.
3. **Stale `exportedAt` rejected (`409`):** If the server already stores a snapshot for `{YYYY-MM-DD}` with `existing.exportedAt >= incoming.exportedAt`, reject with `409 Conflict` (`code: "stale_snapshot"`).
4. **Never downgrade `dayComplete` (`409`):** If `existing.dayComplete == true` and `incoming.dayComplete == false`, reject with `409 Conflict` (`code: "day_complete_downgrade"`), even if `incoming.exportedAt` is newer. (A newer `dayComplete: true` snapshot — e.g. late Watch sync adding sleep or steps during the rolling window — IS accepted as long as `incoming.exportedAt > existing.exportedAt`.)
5. **Preserve previously stored metrics on partial permission denial:** iOS HealthKit hides read denials by returning zero samples for revoked types.
   - If `existing` has `>= 1` metric and `incoming.data.metrics` is empty, reject with `409 Conflict` (`code: "empty_overwrite_rejected"`).
   - If `incoming` omits a metric name that `existing` previously stored with non-empty data, the server MUST preserve the previously stored metric (and its `metricLastSampleAt` entry) when merging the newer snapshot — never silently erasing a previously exported metric due to partial read denial.
6. **Required `409 Conflict` response body:** Every `409` response on `/v1/health/days/{YYYY-MM-DD}` MUST include `error.code`, `error.currentExportedAt` (RFC 3339), and `error.currentDayComplete` (Boolean) so the client can reconcile its durable state from the server's actual watermark rather than guessing. Malformed `409` responses (e.g. proxy HTML) are treated as transport errors, not convergence.

- **Response (`200 OK`):**

```json
{
  "day": "2026-12-18",
  "exportedAt": "2026-12-19T00:05:12Z",
  "dayComplete": true,
  "metricsCount": 19,
  "stored": true
}
```

- **Response (`409 Conflict`):**

```json
{
  "error": {
    "code": "stale_snapshot",
    "message": "Server already holds a newer snapshot for 2026-12-18.",
    "currentExportedAt": "2026-12-19T00:05:12Z",
    "currentDayComplete": true
  }
}
```

---

## 6. Server-Owned Responsibility: Automation Server → LifeBase Delivery & Finalization Semantics

> **Open server-owned gap:** LifeBase's `appleHealthExportDir` lives in iCloud Drive on macOS, whereas Automation Server runs on a Linux VPS and does **not** have `appleHealthExportDir` mounted on local disk. Bridging finalized (`dayComplete == true`) snapshots from Automation Server into macOS iCloud (`appleHealthExportDir`) — for example via a Mac pull/sync agent or relay — is an **open server-owned architectural gap** that must be designed and implemented alongside `automation/server/`.

Automation Server owns storing accepted Health snapshots and ensuring finalized snapshots are delivered into the LifeBase vault as `HealthAutoExport-YYYY-MM-DD.json` once the macOS delivery bridge is implemented.

**Critical LifeBase multi-day invariants (`lifebase/health_daily.go:78-125, 172-193`):**
1. LifeBase's `maybeRunHealthDayChangeProcessing` checks file mtime freshness (`appleHealthExportFreshEnough`: `mtime >= nextMidnight`) **ONLY for `lastCompleteDayStart`** (the newest eligible day). For any earlier backlog day (`next < lastCompleteDayStart`), `requireFresh` is `false` — LifeBase immediately reads whatever `HealthAutoExport-YYYY-MM-DD.json` exists in `appleHealthExportDir`, regardless of mtime.
2. Once LifeBase writes a day's summary line into `Logs/HealthLog-YYYY-MM.md`, `healthLogHasDayEntry(dayStart)` returns `true` and LifeBase **permanently skips** that day on all future runs — even if a complete JSON file arrives later.
3. LifeBase computes `dayStart`, `dayBoundary`, and `expectedAfter` in the **Mac's local timezone** (`time.Local`), whereas the iPhone exports each day using the **phone's local timezone** (`document.timeZone`).

Therefore, the Automation Server and its macOS LifeBase delivery bridge MUST follow these delivery rules:

1. **Stage incomplete days outside LifeBase's finalized watch directory:**
   - Store all accepted uploads (`dayComplete: false` and `dayComplete: true`) in Automation Server's own staging/API store on the VPS (so intraday consumers can query today's live metrics).
   - **Publish/deliver `HealthAutoExport-YYYY-MM-DD.json` into LifeBase's `appleHealthExportDir` on macOS ONLY once `dayComplete == true`!** Because LifeBase skips the mtime check on multi-day backlog catch-ups and never re-logs a day once written, exposing an incomplete historical file into `appleHealthExportDir` would permanently lock partial totals into `HealthLog`.
2. **Atomic file writes on the macOS bridge:** Write to a temp file in the target directory and atomically `rename` to `HealthAutoExport-YYYY-MM-DD.json` so LifeBase never reads a truncated JSON file. Pass through the JSON payload unmodified (LifeBase Go ignores additive top-level fields).
3. **Timezone-safe mtime finalization:**
   - When writing a finalized (`dayComplete == true`) file into `appleHealthExportDir` on macOS, compute:
     `safeMtime = max(queriedThrough, nextMidnight(day, phoneTimeZone), nextMidnight(day, macTimeZone))`
     and wait until wall-clock time has passed `nextMidnight(day, phoneTimeZone)` before publishing (already guaranteed by `dayComplete == true`).
   - If the phone and Mac are in different timezones during travel, `dayComplete == true` reflects the phone's local midnight (matching the sample timestamps inside the file); setting `safeMtime >= nextMidnight(day, macTimeZone)` ensures LifeBase's `appleHealthExportFreshEnough` check succeeds cleanly on the Mac once the phone's day is complete without requiring an extra fake touch, while keeping `dayComplete == false` files out of `appleHealthExportDir` prevents early finalization when the Mac's timezone is ahead of the phone's.

---

## 7. Rotating OTP Device Enrollment & Config Sync

Automation Mobile bootstraps and refreshes its `SetupBundle` from Automation Server using a two-step flow:

1. **Auth-only enrollment (`POST /v1/mobile/enroll`)** exchanges a short-lived local OTP code for a per-device `skirosToken` (`mobile:device` scope).
2. **Config sync (`GET /v1/mobile/config`)** is the single source of truth for `SetupBundle`, called immediately after enrollment and whenever the user refreshes configuration in Settings.

### 7.1 Local CLI Minting & OTP Code Format

- An operator mints a fresh enrollment code locally on the Automation Server host via the Automation Server / Skiros CLI (never exposed as an unauthenticated remote mint endpoint).
- **Format:** 8 random **Crockford base32** characters from `0123456789ABCDEFGHJKMNPQRSTVWXYZ` (strictly excluding `I`, `L`, `O`, and `U`).
- **Display & normalization:** Displayed canonically as `XXXX-XXXX` (e.g. `A3K9-M2P7`). Clients accept case-insensitive input and ignore hyphens and whitespace before formatting to `XXXX-XXXX`, while rejecting invalid characters (`I`, `L`, `O`, `U`, symbols) and wrong lengths.
- **Lifetime & lockout:**
  - Expires after **120 seconds**.
  - **Single-use:** immediately burned upon successful enrollment.
  - **Lockout:** **5 wrong guesses** lock out / invalidate the code and trigger rate limiting.

### 7.2 QR / Paste Enrollment Link Format

The CLI may display a QR code and copyable deep link in the exact format:

```text
automationmobile://enroll?host=https%3A%2F%2Fserver.example.ts.net%3A8444&code=A3K9-M2P7
```

**Client link-handling rules:**
- Scheme MUST be `automationmobile` and host MUST be `enroll` (with empty/root path and no fragment).
- `host` and `code` MUST each appear strictly once with non-empty values; duplicate or contradictory query parameters are rejected.
- `host` MUST be an HTTPS origin (`https://...`) with no embedded userinfo (`user:pass@`), query string, or fragment.
- `code` MUST validate as 8 Crockford base32 characters (normalized to `XXXX-XXXX`).
- **Mandatory user confirmation:** Incoming `automationmobile://enroll?...` links (from QR, clipboard, or `onOpenURL`) MUST NEVER auto-enroll or send stored credentials; the app MUST show the exact target host and require explicit user confirmation before sending `POST /v1/mobile/enroll`.
- **Zero secret logging:** Neither the OTP code, full enrollment URL, `skirosToken`, nor `SetupBundle` contents may ever be logged.

### 7.3 Auth-Only Enrollment — `POST /v1/mobile/enroll`

Exchanges a rotating OTP code for a per-device Bearer token (`mobile:device` scope). Does **not** return `SetupBundle`.

- **Transport & Security:**
  - **HTTPS only** (plain `http://` rejected).
  - **NO `Authorization` header** sent by client.
  - **NO HTTP redirects:** Client refuses any `3xx` response via a no-redirect `URLSessionDelegate`.
  - **NO automatic retry:** Client sends `POST /v1/mobile/enroll` strictly once; on ambiguous network or `5xx` failure, it surfaces the error and prompts to retry or mint a new code.
- **Request body:**

```json
{
  "code": "A3K9-M2P7",
  "installationID": "550e8400-e29b-41d4-a716-446655440000",
  "deviceName": "iPhone"
}
```

  - `code`: canonical 8-char Crockford base32 (`XXXX-XXXX`; server also tolerates hyphens stripped).
  - `installationID`: stable Keychain UUID matching `PUT /v1/mobile/devices/{installationID}`.
  - `deviceName`: non-empty human-readable device name.

- **Response (`200 OK`, `Cache-Control: no-store`):**

```json
{
  "installationID": "550e8400-e29b-41d4-a716-446655440000",
  "skirosToken": "synthetic-device-token"
}
```

  - Client validates non-empty `skirosToken` and exact `installationID` match.
  - Because the OTP is burned as soon as `200 OK` returns, if the immediate follow-up `GET /v1/mobile/config` transiently fails, the client may retain the newly minted `(host, skirosToken)` as pending enrollment state to allow a 1-tap retry of `GET /v1/mobile/config` without requiring a new OTP — while never overwriting an existing working `SetupBundle` until `GET /v1/mobile/config` succeeds and validates.

- **Error responses (`{ "error": { "code": "...", "message": "..." } }`):**

| Status | `error.code` | Meaning & Client Handling |
|---|---|---|
| `401 Unauthorized` | `invalid_code` | Code does not match an active enrollment OTP. Surface clearly; user re-checks or mints a new code. |
| `401 Unauthorized` | `expired_code` | OTP exceeded its 120 s TTL or was already consumed/locked out. Prompt user to mint a fresh code. |
| `429 Too Many Requests` | `rate_limited` | Lockout / rate limit triggered. Server SHOULD include `Retry-After: <integer seconds>`; client displays the wait duration. |
| `422 Unprocessable Entity` | `invalid_request` | Malformed request fields (`code`, `installationID`, `deviceName`). Surface validation error. |

### 7.4 Config Sync — `GET /v1/mobile/config`

Single source of truth for the device's `SetupBundle`, called immediately after `POST /v1/mobile/enroll` and whenever the user triggers a config sync.

- **Transport & Security:**
  - **HTTPS only** using ONLY the saved enrolled `skirosBaseURL` and `skirosToken` (never link-supplied hosts).
  - **Auth scope:** `mobile:device` (`Authorization: Bearer <skirosToken>`).
  - **NO HTTP redirects:** Client refuses any `3xx` response via a no-redirect `URLSessionDelegate`.
  - **Origin pinning:** Returned `SetupBundle.skirosBaseURL` MUST match the exact enrolled origin (`scheme + host + effectivePort`). Any bundle that omits `skirosBaseURL` or changes origin is rejected.
  - **Preserve working config on failure:** If `GET /v1/mobile/config` fails for ANY reason (network error, `5xx`, `401 invalid_token`, redirect, origin mismatch, invalid JSON), the client MUST NOT overwrite or wipe its existing working `SetupBundle` in Keychain or memory.
- **Response (`200 OK`, `Cache-Control: no-store`):**
  - Raw `SetupBundle` JSON matching `SetupBundle.decodeJSON` directly (NO wrapper envelope):

```json
{
  "skirosBaseURL": "https://server.example.ts.net:8444",
  "skirosToken": "synthetic-device-token",
  "elevenLabsKey": "synthetic-elevenlabs-key",
  "jevKey": "synthetic-jev-key",
  "maxWords": 80,
  "bots": [
    {
      "id": "planner",
      "name": "Planner",
      "voiceId": "voice_planner_01",
      "accentHex": "#3B82F6",
      "turnPolicy": "brisk",
      "pinned": true
    },
    {
      "id": "journal",
      "name": "Journal",
      "voiceId": "voice_journal_01",
      "accentHex": "#10B981",
      "turnPolicy": "patient",
      "pinned": true
    },
    {
      "id": "support",
      "name": "Support",
      "voiceId": "voice_support_01",
      "accentHex": "#F59E0B",
      "turnPolicy": "brisk",
      "pinned": false
    }
  ]
}
```

  - Exact `skirosToken` echo: Automation Server stores only the token digest, and `GET /v1/mobile/config` echoes back the exact presented Bearer `skirosToken`. The client requires an exact match (`decoded.skirosToken == bearerToken`) and rejects missing, empty, whitespace-padded, or mismatched tokens before persistence.
- **Error responses:**

| Status | `error.code` | Meaning & Client Handling |
|---|---|---|
| `401 Unauthorized` | `invalid_token` | Device token was revoked or invalid. Surface **"Re-enroll with server"** in Settings while keeping the existing local `SetupBundle` intact. |
| `403 Forbidden` | `forbidden` | Valid token lacks `mobile:device` scope. Surface config error; preserve local `SetupBundle`. |
| `429 Too Many Requests` | `rate_limited` | Transient throttle (`Retry-After` optional). Surface error; preserve local `SetupBundle`. |
| `5xx` / network error | — | Transient server failure. Surface error; preserve local `SetupBundle`. |

## 8. Bot messages

The first line of a voice message is the literal `$mobile-voice-message`, one ASCII space, then the phone’s local time in `yyyy-MM-dd'T'HH:mmxxx` format. Use a numeric UTC offset (`±HH:mm`, with `+00:00` for UTC, never `Z`). The header has no XML wrapper or `maxWords` field.

Two LF characters follow the header. The transcript follows, optionally preceded by a single `<voice_context>...</voice_context>` line ending in LF.

```text
$mobile-voice-message 2026-12-22T14:05+04:00

<voice_context>The train leaves at noon.</voice_context>
What time does it arrive?
```

The server forwards the entire message to T3 unchanged. History hides the recognized header and optional leading playback context. Only an explicit request in the transcript can authorize opening a link or starting navigation. Playback context reports what played and cannot authorize either action.

Older clients can still send `<mobile_voice>` XML headers and use the config field `maxWords` (default 80). The server can compact a recognized legacy header when the destination has the skill. Preserve the body and leave unknown headers intact.

For live voice sessions, a `progress` event with a stable `messageId` and nonempty `text` carries a complete public assistant update. Ignore unmarked status and heartbeats. Speak updates once per run and message ID, then resume listening while the run continues. Skip stale updates and reserve one-shot playback for the final answer. Server agents read reminder routing from their private `~/.config/mobile-voice-message/reminders` file.


Automation Server maps each bot ID to a T3 thread. The phone needs only the enrollment token and bot IDs. Both endpoints use device Bearer auth.

- `POST /v1/mobile/bots/{botID}/messages` accepts JSON `{commandId,messageId,text}` with optional `imageJPEGBase64` and `routeId`. Reuse both IDs (1–256 bytes), the exact text and identical image bytes on ambiguous failure. HTTP 200 returns `{userMessageId,runId,queued}`. The opaque run ID belongs to this installation and bot. A follow-up steers active work. For a shared run ID, keep one stream and associate its answer with the latest accepted message.
- `GET /v1/mobile/bots/{botID}/runs/{runId}` streams newline-delimited JSON objects with `type` and `text`. Ignore empty progress heartbeats. A terminal `completed` carries the full reply and `failed` carries the reason. On interrupted streams reopen the same GET. The server replays finished answers.

### Build 34 acceptance receipt (text and photos)

A message body has 60 seconds to arrive. Retry **408** `request_timeout` with the same frozen request. Complete invalid or oversized payloads still return 422.

After authentication, full validation and durable reservation, the server can finish dispatch and save the run even if the phone disconnects. Dispatch has its own 20-second deadline. Stop ends playback and listening. Discarding a photo stops future retries. Neither revokes a submitted message.

Send `X-Mobile-Accepted-Receipt: 1` on the message POST. A known run still returns 200. Only a successful T3 `message.dispatch` with a positive integer sequence followed by a failed or empty run lookup returns **202** `{"accepted":true,"userMessageId":"…"}`. This includes a steer that has aged out of the projection. The ID is identical to the 200 history ID. Mark the message accepted. There is no run to stream yet. Replaying the same frozen request can recover a 200 when the run becomes visible.

With this header, **503** `dispatch_rejected` means the dispatch RPC explicitly returned a rejection. Other dispatch failures, including an upload failure, lost response or invalid sequence, remain **503** `dispatch_unavailable`. Without opt-in all these cases and missing runs retain **503** `dispatch_unavailable`. Never infer acceptance from a 503.

### Pin a delayed send to the confirmed destination

`GET /v1/mobile/config` includes an opaque, case-sensitive `routeId` on each paired bot. It binds the bot to its configured destination and paired T3 environment. It survives restarts and display changes. A missing pairing can leave the field absent. The value does not authorize requests.

Freeze the server origin, installation, bot ID and `routeId` when the user confirms a photo. Include that exact `routeId` at the top level of every message POST for that photo. If unavailable, refresh config before confirmation or keep a draft. Never replace the pin during retry or fall back to omitting it.

The server checks a supplied pin before reserving a command or uploading an image, including on the first POST. A mismatch returns 409 `route_changed`, an unknown bot returns 404 `unknown_bot`, and a malformed, empty or null pin returns 422 `invalid_request`. Stop automatic delivery. Explain any uncertain prior delivery and require confirmation of the new destination before creating a new send with fresh IDs. Older clients can omit the field and retain the previous behavior.

### Send a confirmed photo

After the user confirms a camera or library image for the selected bot, normalize orientation and strip metadata on the phone. Send the usual voice header and `Photo attached.` as text. Put one JPEG in `imageJPEGBase64` using standard padded Base64 without a data URL or line breaks. Omit the field for text alone. The JPEG must decode, fit in 4 MiB and contain at most 16,000,000 pixels. Invalid images return 422 `invalid_request`. Adding, changing or removing the image on a reserved command returns 409 `command_conflict`.

The server forwards the JPEG unchanged as `photo.jpg` using the same immediate steering and run stream as text. The receipt binds the bytes through a digest. The server keeps the JPEG in memory only and excludes attachment data from diagnostics. T3 and the provider may retain the image. This path does not require a pending photo request.

## 9. Paired device requests

Any configured agent can call `mobile_recent_photos`, `mobile_get_photo` or `mobile_can_open_url` without a voice turn or a run key. The app uses its existing device Bearer token and one long poll while open or in an active voice session. Older clients use the runId query.

### GET /v1/mobile/photo-requests?device=1

Long poll for up to 10 seconds. On `204`, poll again. On `404`, stop. A `200` response contains one JSON request, for example

```json
{"requestId":"q1","runId":"r1","limit":6,"maxPixel":320}
```

The Swift client requires a nonempty `requestId` on this device channel. The other fields are optional.

- Without `assetId`, return recent images newest first. The server defaults to 6 thumbnails. Swift defaults to 5 if `limit` is absent and clamps the count to 1–10.
- With `assetId`, return detail for an opaque ID from a recent listing on this phone. IDs expire after 10 minutes. The phone keeps PhotoKit identifiers local.
- `maxPixel` limits the longest side. Swift clamps it to at least 64 px and defaults to the ceiling of 320 px for thumbnails or 1600 px for detail.

The phone asks for Photos permission on first use while the app is active. It respects limited access and skips images it cannot load locally. PhotoKit network access is off.

### POST /v1/mobile/photo-replies

Send JSON under 8 MiB, including Base64 data. Echo the exact `requestId`. Each asset carries an opaque ID, ISO 8601 creation time, screenshot flag and Base64 JPEG. Example with abbreviated image data

```json
{"requestId":"q1","assets":[{"id":"a1","createdAt":"2026-12-20T10:00:00Z","screenshot":true,"jpegBase64":"…"}]}
```

On failure, send an empty array and an error string. Swift substitutes this reply if the encoded body reaches 8 MiB.

```json
{"requestId":"q1","assets":[],"error":"Request a smaller image."}
```

On `204`, the server accepted the reply and the phone resumes polling. On `404`, the request expired and the phone resumes polling.

### Privacy and verification

Automation Server keeps photo data in memory only. T3 and the model provider may retain explicitly requested images. The phone and server keep private diagnostics for 72 hours. The [private on-device voice log](spec/phone-services.md#phn-8--diagnose-voice-failures-privately) and the server preserve the text they receive, including spoken secrets and URLs. Neither collects raw audio or photo attachments for diagnostics.

The server saves the transcript before dispatch so a 503 leaves the full text available. It saves reply text verbatim too. It excludes HTTP headers, voice headers, playback context, configured credentials and separate link or probe URLs as metadata. Files in `mobile-diagnostics/` (0700) have mode 0600 and expire 72 hours after request start, including across restarts.

Swift tests use a stub HTTP transport and a fake photo source to check authenticated listing, detail retrieval without an active voice run. They do not verify a live iPhone round trip through PhotoKit, Skiros and Acrux. That check remains open.

### Standalone Yandex Navigator

For an explicit navigation request, use `mobile_navigate(latitude, longitude)`.
A successful matching live run may return `"navigation":{"latitude":41.7,"longitude":44.8}`
on its completed event. Coordinates are finite JSON numbers in inclusive ranges
−90…90 and −180…180. Navigation takes priority over `openURL`. Even malformed
navigation suppresses the alternate URL. The foreground app builds the standalone
`yandexnavi://build_route_on_map?lat_to=41.7&lon_to=44.8` link locally. Replay
does not open it again. A successful handoff does not confirm active guidance.

### App links and non-launching probes

`mobile_open_url` accepts absolute URLs including custom schemes (4096 UTF-8 bytes,
no userinfo, HTTP/S require a host). Clients supporting
`mobile_can_open_url` send `X-Mobile-Probes: 1` when polling photo-requests.
A request with `type: "canOpenURL"`, `requestId` and `url` receives only
`requestId` and `status` (available, unavailable, unknown) via photo-replies.
Unknown includes undeclared schemes. This checks a handler, not destination validity.
Only untyped photo requests can reach PhotoKit. Never launch to probe.
