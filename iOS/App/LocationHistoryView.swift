import AutomationMobileCore
import CoreLocation
import SwiftUI

struct LocationHistoryView: View {
    @Environment(\.scenePhase) private var phase
    let monitor = VisitMonitor.shared
    @State private var entries: [LocationHistoryEntry]?
    @State private var limit = 50
    @State private var confirmClear = false
    @State private var mutatingHistory = false
    @State private var error: String?

    var body: some View {
        List {
            Section {
                Toggle("Save Visits", isOn: Binding(get: { monitor.enabled }, set: { monitor.setEnabled($0) }))
            } footer: {
                Text("iOS reports stops, not your route. Visits stay on this iPhone until you delete them. Turning this off keeps your history. It isn’t backed up, so deleting the app or replacing the phone loses it.")
            }

            Section {
                LabeledContent("Location access", value: permission)
                if monitor.authorization == .authorizedAlways || monitor.authorization == .authorizedWhenInUse {
                    LabeledContent("Accuracy", value: monitor.accuracy == .fullAccuracy ? "Precise" : "Approximate")
                }
                if monitor.enabled {
                    if monitor.authorization == .notDetermined {
                        Button("Allow While Using App") { monitor.requestAccess() }
                    }
                    if monitor.authorization == .authorizedWhenInUse && !monitor.requestedAlways {
                        Button("Request Always Access") { monitor.requestAccess() }
                    }
                    Link("Open iPhone Settings", destination: URL(string: UIApplication.openSettingsURLString)!)
                }
            } footer: {
                if monitor.enabled {
                    Text(permissionNote)
                }
            }

            if let problem = monitor.problem {
                Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }
            if let error {
                Text(error).foregroundStyle(.red)
                Button("Reload History") { Task { await load() } }
            }
            if let entries {
                Section {
                    if entries.isEmpty {
                        ContentUnavailableView("No visits yet", systemImage: "mappin.and.ellipse",
                            description: Text("iOS can report visits late or miss brief stops."))
                    } else {
                        ForEach(entries.prefix(limit)) { entry in
                            VisitRow(entry: entry)
                                .swipeActions {
                                    Button("Delete", role: .destructive) { remove(entry.id) }
                                }
                        }
                        if limit < entries.count {
                            Button("Show More") { limit += 50 }
                        }
                    }
                } header: {
                    Text("Visits · \(min(limit, entries.count)) of \(entries.count)")
                } footer: {
                    if !entries.isEmpty {
                        Text("iOS can report visits late or miss brief stops. Times use your current time zone. Swipe left to delete a visit.")
                    }
                }
                .disabled(mutatingHistory)

                Section {
                    Button("Clear All Visits", role: .destructive) { confirmClear = true }
                        .disabled(mutatingHistory)
                        .confirmationDialog("Permanently delete all saved visits?", isPresented: $confirmClear,
                                            titleVisibility: .visible) {
                            Button("Clear All Visits", role: .destructive) { remove(nil) }
                        }
                } footer: {
                    Text("Deleting one visit removes its coordinates. Its times stay on this phone to block late reports. Clear All removes those times too.")
                }
            } else if error == nil {
                ProgressView("Loading visits…")
            }
        }
        .navigationTitle("Location History")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: monitor.revision) { await load() }
        .onChange(of: phase, initial: true) { _, phase in
            if phase == .active { monitor.refresh() }
        }
    }

    private var permission: String {
        switch monitor.authorization {
        case .notDetermined: "Not requested"
        case .denied: "Denied"
        case .restricted: "Restricted"
        case .authorizedWhenInUse: "While Using"
        case .authorizedAlways: "Always"
        @unknown default: "Unknown"
        }
    }

    private var permissionNote: String {
        switch monitor.authorization {
        case .authorizedWhenInUse:
            "Visits can be missed when the app is closed. Choose Always for background visits. If no prompt appears, open iPhone Settings and choose Location → Always."
        case .authorizedAlways:
            "iOS can report visits even when Automation is closed."
        case .restricted:
            "This iPhone restricts location access. Visits aren’t being saved."
        case .denied:
            "Visits aren’t being saved. Check Location Services and allow Automation to use your location."
        default:
            "Visits aren’t being saved. Allow access while using the app first. Then you can choose Always for background visits."
        }
    }

    private func load() async {
        do {
            let visits = try await monitor.store.entries()
            guard !Task.isCancelled else { return }
            entries = visits
            error = nil
        } catch {
            if !Task.isCancelled { self.error = "Couldn’t read visits. Unlock your iPhone and try again." }
        }
    }

    private func remove(_ id: UUID?) {
        guard !mutatingHistory else { return }
        mutatingHistory = true
        Task {
            defer { mutatingHistory = false }
            do {
                if let id { try await monitor.store.delete(id: id) }
                else { try await monitor.store.clear(); limit = 50 }
                await load()
            } catch {
                self.error = "Couldn’t delete visits. Try again."
            }
        }
    }
}

private struct VisitRow: View {
    let entry: LocationHistoryEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let arrival = entry.arrival {
                Text("Arrived \(arrival.formatted(date: .abbreviated, time: .shortened))")
            } else {
                Text("Arrival unknown")
            }
            if let departure = entry.departure {
                Text("Left \(departure.formatted(date: .abbreviated, time: .shortened))")
            } else {
                Text("Departure not reported")
            }
            Text(String(format: "%.5f, %.5f  ·  ±%.0f m", entry.latitude, entry.longitude, entry.horizontalAccuracy))
                .monospacedDigit().font(.footnote).foregroundStyle(.secondary)
        }
        .privacySensitive()
    }
}
