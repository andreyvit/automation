import AutomationMobileCore
import Foundation

// Frequent writes, concurrent callbacks and stale lookups cannot postpone a scheduled refresh.
var gate = HealthRefreshGate()
let first = gate.beginLookup()!
precondition(gate.beginLookup() == nil)
precondition(gate.shouldSubmit(first, alreadyPending: false))
for _ in 0..<20 {
    let id = gate.beginLookup()!
    precondition(!gate.shouldSubmit(id, alreadyPending: true))
}
let stale = gate.beginLookup()!
gate.delivered()
let next = gate.beginLookup()!
precondition(!gate.shouldSubmit(stale, alreadyPending: false))
precondition(gate.shouldSubmit(next, alreadyPending: false))

// Mid-pass wakeups survive relaunch, including the local midnight boundary.
let zone = TimeZone(identifier: "Asia/Tbilisi")!
let now = ISO8601DateFormatter().date(from: "2026-12-24T20:01:00Z")!
let today = HealthCalendarDay(date: now, timeZone: zone)
let older = (5...14).map { today.addingDays(-$0, in: zone) }
var state = HealthSyncState(pendingDays: Set(older), lastAttemptedBacklogDay: older[2])
state.enqueueObserverWakeup(now: now, timeZone: zone)
state.enqueueObserverWakeup(now: now, timeZone: zone)
let restored = try JSONDecoder().decode(HealthSyncState.self, from: JSONEncoder().encode(state))
precondition(restored.needsFollowUpPass)
precondition(restored.pendingDays == Set(older + [today, today.addingDays(-1, in: zone)]))
let plan = HealthSyncPlanner.planSyncPass(now: now, timeZone: zone, state: restored)
let order = plan.executionOrder(today: today)
precondition(order.first == today)
precondition(order.count == plan.days.count && Set(order) == Set(plan.days))
precondition(order.filter { plan.backlogDays.contains($0) } == plan.backlogDays)
precondition(plan.hasMoreBacklog)

var retry = HealthUnlockRetry()
retry.beginPass()
precondition(!retry.shouldRetry(locked: true, passesRemaining: 3))
retry.noteUnlock()
precondition(retry.shouldRetry(locked: true, passesRemaining: 3))
precondition(!retry.shouldRetry(locked: true, passesRemaining: 0))
precondition(!retry.shouldRetry(locked: false, passesRemaining: 2))
retry.beginPass()
precondition(!retry.shouldRetry(locked: true, passesRemaining: 2))

let suite = "HealthSyncTests." + UUID().uuidString
let defaults = UserDefaults(suiteName: suite)!
defer { defaults.removePersistentDomain(forName: suite) }
for _ in 0..<70 { HealthSyncTiming.record(.hk_observer, .started, in: defaults) }
HealthSyncTiming.record(.protected_data_unlocked, .uploadedToday, in: defaults)
let events = try JSONSerialization.jsonObject(with: defaults.data(forKey: HealthSyncTiming.key)!) as! [[String: Any]]
precondition(events.count == 64)
precondition(events.allSatisfy { Set($0.keys) == ["trigger", "timestamp", "outcome"] })
precondition(events.last?["outcome"] as? String == "uploadedToday")
print("Health sync scheduling, wakeups, coverage, unlock and timing checks passed")

// An upgrade or failed request cannot silently expand background reads.
let access = RunningHealthAccess(defaults: defaults)
precondition(!access.requested)
do {
    try await access.request { throw CancellationError() }
    fatalError("Cancelled permission request completed")
} catch is CancellationError {}
precondition(!access.requested)
await access.request {}
precondition(RunningHealthAccess(defaults: defaults).requested)

let day = now..<now.addingTimeInterval(86400)
func run(_ offset: Double, active: Double = 60, steps: Double? = 175) -> RunningSegment {
    RunningSegment(start: now.addingTimeInterval(offset), end: now.addingTimeInterval(offset + 90),
                   activeSeconds: active, steps: steps, source: "Synthetic Watch")
}
let legs = [run(90, steps: 160), run(0), run(180, steps: nil), run(270, active: 0),
            run(360, active: 100), run(450, steps: .infinity), run(540, steps: 0),
            run(650), run(655), run(86399), run(86500)]
let cadence = RunningSegment.averages(legs, day: day)
precondition(cadence.map(\.value) == [175, 160, 175])
precondition(cadence.map(\.date) == [now, now.addingTimeInterval(90), now.addingTimeInterval(86399)])
precondition(RunningSegment.averages([run(-10), run(0)], day: day).isEmpty)
print("Running access, pauses, overlapping recordings, missing steps and midnight checks passed")
