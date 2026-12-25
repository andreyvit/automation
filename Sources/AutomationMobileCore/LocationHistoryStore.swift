import CoreLocation
import Foundation

public struct LocationHistoryEntry: Identifiable, Sendable, Equatable {
    public let id: UUID
    public let latitude: Double
    public let longitude: Double
    public let horizontalAccuracy: Double
    public let arrival: Date?
    public let departure: Date?
    public let timestamp: Date
}

/// Local to this installation. Use one store for the delegate and the history screen.
public actor LocationHistoryStore {
    private struct Snapshot: Codable {
        var cutoff: Date?
        var visits: [Visit] = []
    }

    private struct Fix: Codable, Equatable {
        let latitude: Double
        let longitude: Double
        let horizontalAccuracy: Double

        func overlaps(_ other: Fix) -> Bool {
            let distance = CLLocation(latitude: latitude, longitude: longitude)
                .distance(from: CLLocation(latitude: other.latitude, longitude: other.longitude))
            // Don't merge distant places even if both measurements are very imprecise.
            return distance <= min(100, horizontalAccuracy + other.horizontalAccuracy)
        }
    }

    private struct Visit: Codable, Equatable {
        let id: UUID
        let arrival: Date?
        let departure: Date?
        // Deletion drops the entire fix. The times still match late callbacks.
        var fix: Fix?

        var first: Date { arrival ?? departure ?? .distantFuture }
        var last: Date { departure ?? arrival ?? .distantPast }

        var entry: LocationHistoryEntry? {
            guard let fix, let timestamp = departure ?? arrival else { return nil }
            return LocationHistoryEntry(id: id, latitude: fix.latitude, longitude: fix.longitude,
                horizontalAccuracy: fix.horizontalAccuracy, arrival: arrival, departure: departure,
                timestamp: timestamp)
        }

        func sharesEndpoint(with other: Visit) -> Bool {
            (arrival != nil && arrival == other.arrival) || (departure != nil && departure == other.departure)
        }
    }

    private let directory: URL
    private var file: URL { directory.appendingPathComponent("visits.json") }

    public init(directory: URL = URL.applicationSupportDirectory.appendingPathComponent("LocationHistory")) {
        self.directory = directory
    }

    public func entries() throws -> [LocationHistoryEntry] {
        try load().visits.compactMap(\.entry).sorted { $0.timestamp > $1.timestamp }
    }

    public func clear(at date: Date = Date()) throws {
        let previous = try load()
        let cutoff = max(previous.cutoff ?? date, date)
        var empty = Snapshot(cutoff: cutoff)
        // A departure with unknown arrival may still close the visit being cleared.
        // Use the cutoff itself as a boundary without retaining the original times.
        if let latest = previous.visits.max(by: { $0.last < $1.last }), latest.departure == nil {
            empty.visits.append(Visit(id: UUID(), arrival: cutoff, departure: nil, fix: nil))
        }
        try save(empty)
    }

    public func delete(id: UUID) throws {
        var snapshot = try load()
        guard let index = snapshot.visits.firstIndex(where: { $0.id == id }) else { return }
        snapshot.visits[index].fix = nil
        try save(snapshot)
    }

    @discardableResult
    public func recordVisit(latitude: Double, longitude: Double, horizontalAccuracy: Double,
                            arrival: Date?, departure: Date?) throws -> Bool {
        let start = arrival == .distantPast ? nil : arrival
        let end = departure == .distantFuture ? nil : departure
        guard (-90...90).contains(latitude), (-180...180).contains(longitude),
              horizontalAccuracy.isFinite, horizontalAccuracy >= 0,
              let first = start ?? end, let last = end ?? start,
              first > .distantPast, last < .distantFuture, first <= last else { return false }

        var snapshot = try load()
        if let cutoff = snapshot.cutoff, first <= cutoff { return false }
        let fix = Fix(latitude: latitude, longitude: longitude, horizontalAccuracy: horizontalAccuracy)
        let incoming = Visit(id: UUID(), arrival: start, departure: end, fix: fix)
        var matches = snapshot.visits.filter { incoming.sharesEndpoint(with: $0) }
        if matches.isEmpty, start == nil || end == nil,
           let neighbor = adjacentVisit(in: snapshot.visits, at: first, backwards: start == nil),
           neighbor.fix?.overlaps(fix) != false {
            matches = [neighbor]
        }

        // A complete report can also link two previously separate partial reports.
        let prior = matches.first
        let deleted = matches.contains { $0.fix == nil }
        let best = matches.compactMap(\.fix).reduce(fix) {
            $1.horizontalAccuracy <= $0.horizontalAccuracy ? $1 : $0
        }
        let merged = Visit(id: prior?.id ?? incoming.id, arrival: start ?? prior?.arrival,
                           departure: end ?? prior?.departure, fix: deleted ? nil : best)
        if matches == [merged] { return false }
        snapshot.visits.removeAll { matches.contains($0) }
        snapshot.visits.append(merged)
        try save(snapshot)
        return !deleted || matches.contains { $0.fix != nil }
    }

    // Without a common timestamp, only join complementary endpoints with no intervening visit.
    private func adjacentVisit(in visits: [Visit], at time: Date, backwards: Bool) -> Visit? {
        if backwards {
            let previous = visits.filter { $0.first <= time }.max { $0.last < $1.last }
            return previous?.departure == nil ? previous : nil
        }
        let next = visits.filter { $0.last >= time }.min { $0.first < $1.first }
        return next?.arrival == nil ? next : nil
    }

    private func load() throws -> Snapshot {
        do { return try JSONDecoder().decode(Snapshot.self, from: Data(contentsOf: file)) }
        catch CocoaError.fileReadNoSuchFile { return Snapshot() }
    }

    private func save(_ snapshot: Snapshot) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        var folder = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
        let data = try JSONEncoder().encode(snapshot)
        try data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}
