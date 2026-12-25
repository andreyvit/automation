import AutomationMobileCore
import CoreLocation
import Observation
import UIKit

@MainActor @Observable
final class VisitMonitor: NSObject, @preconcurrency CLLocationManagerDelegate {
    static let shared = VisitMonitor()
    private let defaults: UserDefaults
    private let makeManager: () -> CLLocationManager
    private let startKey = "mobile.visitHistory.enabledSince"
    private let upgradeKey = "mobile.visitHistory.requestedAlways"
    private var manager: CLLocationManager?
    private var enabledSince: Date?
    private var monitoring = false
    let store: LocationHistoryStore
    private(set) var authorization: CLAuthorizationStatus = .notDetermined
    private(set) var accuracy: CLAccuracyAuthorization = .reducedAccuracy
    private(set) var requestedAlways: Bool
    private(set) var revision = 0
    private(set) var problem: String?

    var enabled: Bool { enabledSince != nil }

    init(defaults: UserDefaults = .standard, store: LocationHistoryStore = LocationHistoryStore(),
         makeManager: @escaping () -> CLLocationManager = { CLLocationManager() }) {
        self.defaults = defaults
        self.store = store
        self.makeManager = makeManager
        enabledSince = defaults.object(forKey: startKey) as? Date
        requestedAlways = defaults.bool(forKey: upgradeKey)
        super.init()
    }

    func resume() {
        guard enabled else { return }
        if manager == nil {
            let source = makeManager()
            manager = source
            source.delegate = self
        }
        refresh()
    }

    func refresh() {
        let source = manager ?? makeManager()
        authorization = source.authorizationStatus
        accuracy = source.accuracyAuthorization
        guard enabled, source === manager else { return }
        let allowed = authorization == .authorizedAlways || authorization == .authorizedWhenInUse
        if allowed && !monitoring {
            monitoring = true
            source.startMonitoringVisits()
        } else if !allowed && monitoring {
            monitoring = false
            source.stopMonitoringVisits()
        }
    }

    func setEnabled(_ on: Bool) {
        guard enabled != on else { return }
        problem = nil
        enabledSince = on ? Date() : nil
        defaults.set(enabledSince, forKey: startKey)
        if on {
            resume()
            if authorization == .notDetermined { requestAccess() }
        } else {
            monitoring = false
            manager?.delegate = nil
            manager?.stopMonitoringVisits()
            manager = nil
        }
    }

    // Only run from a user action. Never ask for Always on launch or in a delegate callback.
    func requestAccess() {
        guard enabled, let manager else { return }
        switch manager.authorizationStatus {
        case .notDetermined:
            manager.requestWhenInUseAuthorization()
        case .authorizedWhenInUse where !requestedAlways:
            requestedAlways = true
            defaults.set(true, forKey: upgradeKey)
            manager.requestAlwaysAuthorization()
        default: break
        }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        if manager === self.manager { refresh() }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        guard manager === self.manager, enabled else { return }
        problem = "iOS couldn’t report a visit. Some stops may be missing."
    }

    func locationManager(_ manager: CLLocationManager, didVisit visit: CLVisit) {
        guard accepts(manager, arrival: visit.arrivalDate, departure: visit.departureDate) else { return }
        let background = UIApplication.shared.beginBackgroundTask(withName: "Save visit")
        Task {
            defer { if background != .invalid { UIApplication.shared.endBackgroundTask(background) } }
            guard accepts(manager, arrival: visit.arrivalDate, departure: visit.departureDate) else { return }
            do {
                try await store.recordVisit(latitude: visit.coordinate.latitude, longitude: visit.coordinate.longitude,
                                            horizontalAccuracy: visit.horizontalAccuracy,
                                            arrival: visit.arrivalDate, departure: visit.departureDate)
                revision += 1
                problem = nil
            } catch {
                problem = "Couldn’t save a visit on this iPhone. Some stops may be missing."
            }
        }
    }

    // Stopping is asynchronous. A new manager rejects old callbacks, and the time
    // boundary also rejects old events that iOS delivers through the new manager.
    func accepts(_ source: CLLocationManager, arrival: Date, departure: Date) -> Bool {
        guard source === manager, monitoring, let enabledSince,
              source.authorizationStatus == .authorizedAlways || source.authorizationStatus == .authorizedWhenInUse
        else { return false }
        let first = arrival == .distantPast ? departure : arrival
        return first >= enabledSince && first < .distantFuture
    }
}
