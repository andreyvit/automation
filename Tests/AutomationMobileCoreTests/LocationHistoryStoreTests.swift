import Foundation
import XCTest
@testable import AutomationMobileCore

final class LocationHistoryStoreTests: XCTestCase {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let start = Date(timeIntervalSinceReferenceDate: 10_000)
    private let end = Date(timeIntervalSinceReferenceDate: 11_000)

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
    }

    @discardableResult
    private func record(_ arrival: Date?, _ departure: Date?, lat: Double = 1, lon: Double = 2,
                        accuracy: Double = 10) async throws -> Bool {
        try await LocationHistoryStore(directory: directory).recordVisit(latitude: lat, longitude: lon,
            horizontalAccuracy: accuracy, arrival: arrival, departure: departure)
    }

    func testCompletionPreservesIdentityAndBestFixAcrossRelaunch() async throws {
        let store = LocationHistoryStore(directory: directory)
        try await record(start, .distantFuture)
        let initial = try await store.entries()
        XCTAssertNil(initial.first?.departure)
        try await record(start, end, lat: 1.001, accuracy: 5)
        let duplicate = try await record(start, nil)
        XCTAssertFalse(duplicate)
        let completed = try await store.entries()
        XCTAssertEqual(completed.count, 1)
        XCTAssertEqual(completed.first?.id, initial.first?.id)
        XCTAssertEqual(completed.first?.timestamp, end)
        XCTAssertEqual(completed.first?.latitude, 1.001)
        let folder = try directory.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(folder.isExcludedFromBackup, true)
    }

    func testReverseOrderUnknownArrivalAndRepeatVisits() async throws {
        let store = LocationHistoryStore(directory: directory)
        try await record(.distantPast, end)
        try await record(start, nil)
        try await record(end.addingTimeInterval(10), nil)
        try await record(start.addingTimeInterval(-100), nil, lat: 20)
        let rows = try await store.entries()
        XCTAssertEqual(rows.map(\.timestamp), [end.addingTimeInterval(10), end, start.addingTimeInterval(-100)])
        XCTAssertEqual(rows[1].arrival, start)
        XCTAssertEqual(rows[1].departure, end)
    }

    func testDistantPartialsStaySeparateUntilLinkedByCompleteVisit() async throws {
        let store = LocationHistoryStore(directory: directory)
        try await record(start, nil)
        try await record(nil, end, lat: 30)
        let partials = try await store.entries()
        XCTAssertEqual(partials.count, 2)
        try await record(start, end)
        let rows = try await store.entries()
        XCTAssertEqual(rows.count, 1)
    }

    func testDeleteSuppressesLaterDepartureAndReplayWithoutRetainingFix() async throws {
        let store = LocationHistoryStore(directory: directory)
        try await record(start, nil)
        let initial = try await store.entries()
        let id = try XCTUnwrap(initial.first?.id)
        try await store.delete(id: id)
        try await store.delete(id: id)
        try await record(nil, end)
        try await record(start, end)
        try await record(start, nil)
        let rows = try await store.entries()
        XCTAssertTrue(rows.isEmpty)
        let contents = try String(contentsOf: directory.appendingPathComponent("visits.json"), encoding: .utf8)
        XCTAssertFalse(contents.contains("latitude"))
        XCTAssertFalse(contents.contains("longitude"))
        try await record(end.addingTimeInterval(1), nil)
        let later = try await store.entries()
        XCTAssertEqual(later.count, 1)
    }

    func testClearRejectsStaleAndStraddlingCallbacksAfterRestart() async throws {
        let store = LocationHistoryStore(directory: directory)
        try await record(start, nil)
        try await store.clear(at: end)
        try await store.clear(at: start)
        try await record(start, nil)
        try await record(start, end.addingTimeInterval(60))
        try await record(nil, end)
        try await record(nil, end.addingTimeInterval(0.5))
        try await record(end.addingTimeInterval(1), nil)
        let rows = try await store.entries()
        XCTAssertEqual(rows.map(\.timestamp), [end.addingTimeInterval(1)])
    }

    func testDeletionOfOpenVisitSuppressesCompleteReportButPreservesLaterVisit() async throws {
        let store = LocationHistoryStore(directory: directory)
        try await record(start, nil)
        let rows = try await store.entries()
        try await store.delete(id: XCTUnwrap(rows.first?.id))
        try await record(end.addingTimeInterval(5), nil)
        try await record(start, end)
        try await record(nil, end)
        let remaining = try await store.entries()
        XCTAssertEqual(remaining.map(\.timestamp), [end.addingTimeInterval(5)])
    }

    func testRejectsUnusableReports() async throws {
        for (lat, lon, accuracy) in [(91.0, 2.0, 1.0), (0, -181, 1), (.nan, 0, 0),
                                     (0, .infinity, 1), (0, 0, -1), (0, 0, .nan), (0, 0, .infinity)] {
            try await record(start, end, lat: lat, lon: lon, accuracy: accuracy)
        }
        try await record(.distantPast, .distantFuture)
        try await record(nil, nil)
        try await record(end, start)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }
}
