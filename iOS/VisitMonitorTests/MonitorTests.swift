import AutomationMobileCore
import CoreLocation
import Foundation

final class FakeManager: CLLocationManager {
    var status = CLAuthorizationStatus.notDetermined
    var starts = 0, stops = 0, foregroundRequests = 0, backgroundRequests = 0
    override var authorizationStatus: CLAuthorizationStatus { status }
    override var accuracyAuthorization: CLAccuracyAuthorization { .reducedAccuracy }
    override func startMonitoringVisits() { starts += 1 }
    override func stopMonitoringVisits() { stops += 1 }
    override func requestWhenInUseAuthorization() { foregroundRequests += 1 }
    override func requestAlwaysAuthorization() { backgroundRequests += 1 }
}

@main struct MonitorTests {
    @MainActor static func main() async throws {
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("visits")
        let store = LocationHistoryStore(directory: directory)
        let old = FakeManager(), new = FakeManager()
        var sources = [old, new]
        let monitor = VisitMonitor(defaults: defaults, store: store) { sources.removeFirst() }
        monitor.resume()
        precondition(!monitor.enabled && sources.count == 2)
        let before = Date().addingTimeInterval(-60)
        monitor.setEnabled(true)
        precondition(old.foregroundRequests == 1 && old.starts == 0)
        old.status = .authorizedWhenInUse
        monitor.locationManagerDidChangeAuthorization(old)
        precondition(old.starts == 1 && old.backgroundRequests == 0 && monitor.accuracy == .reducedAccuracy)
        monitor.requestAccess()
        monitor.requestAccess()
        precondition(old.backgroundRequests == 1)
        old.status = .authorizedAlways
        monitor.refresh()
        precondition(old.starts == 1 && monitor.accepts(old, arrival: Date(), departure: .distantFuture))
        monitor.setEnabled(false)
        precondition(old.stops == 1 && !monitor.accepts(old, arrival: Date(), departure: .distantFuture))
        new.status = .authorizedAlways
        monitor.setEnabled(true)
        precondition(!monitor.accepts(old, arrival: Date(), departure: .distantFuture))
        precondition(!monitor.accepts(new, arrival: before, departure: Date()))
        precondition(!monitor.accepts(new, arrival: .distantPast, departure: before))
        precondition(monitor.accepts(new, arrival: .distantPast, departure: Date()))
        let cold = FakeManager()
        cold.status = .authorizedAlways
        let relaunched = VisitMonitor(defaults: defaults, store: store) { cold }
        relaunched.resume()
        precondition(cold.starts == 1 && cold.foregroundRequests == 0 && cold.backgroundRequests == 0)
        cold.status = .denied
        relaunched.locationManagerDidChangeAuthorization(cold)
        precondition(cold.stops == 1 && !relaunched.accepts(cold, arrival: Date(), departure: .distantFuture))

        let start = Date(timeIntervalSinceReferenceDate: 123456789)
        let end = start.addingTimeInterval(600)
        try await store.recordVisit(latitude: 1, longitude: 2, horizontalAccuracy: 45, arrival: start, departure: end)
        let entries = try await store.entries()
        try await store.delete(id: entries[0].id)
        let file = directory.appendingPathComponent("visits.json")
        let deleted = try String(contentsOf: file, encoding: .utf8)
        precondition(deleted.contains("123456789") && deleted.contains("123457389") && !deleted.contains("latitude") && !deleted.contains("longitude"))
        try await store.recordVisit(latitude: 3, longitude: 4, horizontalAccuracy: 20, arrival: end.addingTimeInterval(100), departure: nil)
        try await store.clear(at: end.addingTimeInterval(200))
        let cleared = try String(contentsOf: file, encoding: .utf8)
        precondition(!cleared.contains("123456789") && !cleared.contains("123457389") && !cleared.contains("123457489"))
        let remaining = try await store.entries()
        precondition(remaining.isEmpty)
        print("Verified opt-in, permission steps, cold launch, revocation, stale events and deletion boundaries")
    }
}
