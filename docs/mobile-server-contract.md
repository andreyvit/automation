# Automation Mobile ↔ Automation Server HTTP Contract

Status: **Proposed for co-signing** with Automation Server (`automation/server/`).

> **Implementation status:** `automation/server/` is **not implemented on `main` yet**. Automation Mobile M1 client requests, error handling, and conflict reconciliation have been verified against `URLProtocol` / in-memory transport stubs only; end-to-end live server verification remains pending until `automation/server/` lands.

This contract defines the HTTP interface between **Automation Mobile** (iOS) and **Automation Server** (running on a tailnet VPS) for:

1. Health probe / reachability check (`GET /healthz`)
2. APNs device token registration (`PUT /v1/mobile/devices/{installationID}`)
3. Bot-triggered urgent Time Sensitive push alerts (`POST /v1/mobile/alerts`)
4. Daily Apple Health snapshot uploads (`PUT /v1/health/days/{YYYY-MM-DD}`)

---

## 1. Transport, Base URL & Authentication

- **Transport:** Tailnet-only **HTTPS** (`https://<automation-server-host>`). Plain `http://` is rejected by clients. Do not expose these endpoints on the public internet.
- **Content-Type:** `application/json; charset=utf-8` on all JSON request and response bodies.
- **Timestamps:**
  - Control-plane metadata (`updatedAt`, `exportedAt`, `queriedThrough`, `metricLastSampleAt.*`, `acceptedAt`, `registeredAt`, `currentExportedAt`) uses **RFC 3339** (`YYYY-MM-DDTHH:MM:SSZ` or explicit offset, e.g. `2026-12-18T20:15:00Z`).
  - Health sample timestamps inside `data.metrics[].data[]` use the legacy `HealthAutoExport` local layout **`yyyy-MM-dd HH:mm:ss Z`** (e.g. `2026-12-18 08:30:00 -0800`) for strict backwards compatibility with LifeBase.
- **Separate Bearer auth scopes:**
  - `Authorization: Bearer <token>` is REQUIRED (non-empty) on every authenticated route.
  - **Device token (`mobile:device` scope):** held by the iPhone (in iOS Keychain). Authorized ONLY for:
    - `PUT /v1/mobile/devices/{installationID}`
    - `PUT /v1/health/days/{YYYY-MM-DD}`
    - `GET /healthz`
  - **Bot alert token (`mobile:alerts` scope):** held by trusted T3 bots / alert CLI on your tailnet hosts. Authorized ONLY for:
    - `POST /v1/mobile/alerts`
    - `GET /healthz`
  - Keeping scopes separate ensures a compromised phone token cannot forge urgent alerts and a compromised bot token cannot overwrite Health data or hijack APNs device registration.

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
| `202 Accepted` | Alert accepted for APNs dispatch (see §4). | Inspect per-device APNs result. |
| `401 Unauthorized` | Missing, invalid, or expired Bearer token. | Permanent auth error: surface in Settings; stop hot-retrying until token is updated. |
| `403 Forbidden` | Valid Bearer token that lacks the required scope (`mobile:device` vs `mobile:alerts`). | Permanent config error: surface in Settings; do not retry. |
| `409 Conflict` | Monotonic write rejected (stale `exportedAt`, `dayComplete: true → false` downgrade, or empty/partial drop). MUST include server state metadata (`currentExportedAt`, `currentDayComplete` on Health routes). | Validate JSON body; reconcile local state from server's `currentExportedAt` / `currentDayComplete` (never blindly mark rejected local state as accepted). |
| `422 Unprocessable Entity` | Schema, date key, unit, or field validation failed. | Permanent payload error: surface error; do not retry identical payload. |
| `429 Too Many Requests` / `5xx` | Transient overload or server failure. | Keep day/registration pending; retry with backoff. |

---

## 2. Health Probe — `GET /healthz`

Lightweight reachability endpoint used by Automation Mobile's voice engine (with an explicit **3-second client timeout**) to distinguish **"T3 host asleep"** (Automation Server reachable, T3 host unreachable) from **"Tailscale / network offline"** (neither reachable).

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
  "bundleId": "com.andreyvit.AutomationMobile",
  "deviceName": "User iPhone",
  "appVersion": "0.1.0",
  "updatedAt": "2026-12-18T20:15:00Z"
}
```

- **Field validation (`422` on violation):**
  - `deviceToken`: lowercase hex APNs token (64–200 hex chars, non-empty).
  - `apnsEnvironment`: `"sandbox"` or `"production"`.
  - `bundleId`: non-empty reverse-DNS bundle identifier (e.g. `com.andreyvit.AutomationMobile`).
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

## 4. Urgent Bot Alert — `POST /v1/mobile/alerts`

Dispatches an urgent Time Sensitive APNs notification to registered Automation Mobile devices.

- **Auth scope:** `mobile:alerts`
- **Request body:**

```json
{
  "alertId": "alt_01JFK7Q8Z3M2N5P9R1T4V6W8X0",
  "botId": "ops-bot",
  "environmentId": "env-example-1",
  "threadId": "thread-example-1",
  "title": "Ops Bot",
  "body": "Deployment check stalled on database migration. Tap to hear summary.",
  "ttlSeconds": 3600,
  "interruptionLevel": "time-sensitive"
}
```

- **Field validation (`422` on violation):**
  - `alertId`: non-empty client-supplied **idempotency key** (recommended UUID or ULID). Re-sending the same `alertId` within the deduplication window (>= 24h) MUST NOT send a duplicate APNs push and returns the original dispatch summary.
  - `botId`, `environmentId`, `threadId`: non-empty identifiers used by iOS to open `automationmobile://bot/<botId>?alert=<alertId>` straight into the alerting bot (e.g. `ops-bot`, `assistant-1`, `daily-coach`).
  - `title`, `body`: non-empty strings (server may truncate `body` cleanly if needed for APNs 4 KB payload limits).
  - `ttlSeconds`: integer `1...86400` (mapped to APNs `apns-expiration = now + ttlSeconds`).
  - `interruptionLevel`: MUST be `"time-sensitive"` in M1 (`422` for unsupported values such as `"critical"`).
- **APNs payload sent by server:**
  - Header `apns-push-type: alert`, `apns-priority: 10`, `apns-topic: <bundleId>`, `apns-expiration: <unix_epoch>`, `apns-collapse-id: <alertId>`.
  - JSON body:
    ```json
    {
      "aps": {
        "alert": { "title": "...", "body": "..." },
        "sound": "default",
        "interruption-level": "time-sensitive",
        "category": "URGENT_BOT_ALERT"
      },
      "alertId": "alt_01JFK7Q8Z3M2N5P9R1T4V6W8X0",
      "botId": "ops-bot",
      "environmentId": "env-example-1",
      "threadId": "thread-example-1",
      "deepLink": "automationmobile://bot/ops-bot?alert=alt_01JFK7Q8Z3M2N5P9R1T4V6W8X0"
    }
    ```
- **Response (`202 Accepted` or `200 OK` on idempotent replay):**
  Explicitly distinguishes **APNs gateway acceptance** from **end-user device delivery** (APNs does not guarantee delivery or confirm when the phone displays an alert).

```json
{
  "alertId": "alt_01JFK7Q8Z3M2N5P9R1T4V6W8X0",
  "deduplicated": false,
  "acceptedByApnsCount": 1,
  "failedCount": 0,
  "deliveryNote": "apns_accepted_not_delivery_confirmed",
  "results": [
    {
      "installationID": "550e8400-e29b-41d4-a716-446655440000",
      "apnsEnvironment": "production",
      "status": "accepted_by_apns",
      "apnsId": "8f2a9c40-1b6d-4e92-9e14-2c8a4b7d9f01",
      "acceptedAt": "2026-12-18T20:15:02Z"
    }
  ]
}
```

Possible per-device `status` values: `"accepted_by_apns"`, `"unregistered_token"`, `"apns_rejected"`, `"apns_unreachable"`. If no active devices are registered, return `200 OK` with `acceptedByApnsCount: 0` and `results: []` (not `5xx`).

---

## 5. Daily Apple Health Upload — `PUT /v1/health/days/{YYYY-MM-DD}`

Idempotently uploads one local calendar day's `HealthAutoExport`-compatible JSON snapshot from the iPhone.

- **Auth scope:** `mobile:device`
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

### Supported Metrics & Wire Units (21 Exported Metrics)

Metrics with zero samples for a day are omitted from `data.metrics[]`.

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
