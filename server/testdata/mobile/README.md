# Mobile request bodies

These synthetic JSON files came from Swift's SkirosAPIClient at 76a5cc6.
Keep the original bytes when testing the server.

- Send health-day-2026-06-15.json to PUT /v1/health/days/2026-06-15.
  The Los Angeles day contains 21 metrics. LifeBase reads the same bytes
  as HealthAutoExport-2026-06-15.json and reports 42.75 steps, 2 standing
  hours, 1 exercise minute, 18.4 kcal and about 79.56 kg.
- Send device-registration.json to PUT /v1/mobile/devices/550e8400-e29b-41d4-a716-446655440000.
  The original capture used inst-synthetic-001. The contract requires a
  UUID in the path. The body has no installation ID. Never send the
  synthetic token to APNs.

The enrollment request and expected enrollment and config responses
come from the Mobile contract at 467c94d. The Go tests substitute the
newly issued credential when checking both synthetic responses.
