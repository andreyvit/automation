import XCTest
@testable import Automation

final class MeetingModelsTests: XCTestCase {
    func testRecordingShortcutsAreNonToggleAndExactModifiers() {
        let chord: CGEventFlags = [.maskControl, .maskAlternate, .maskCommand]
        XCTAssertTrue(Keyboard.startsRecording(15, chord))
        XCTAssertFalse(Keyboard.stopsRecording(15, chord))
        XCTAssertTrue(Keyboard.stopsRecording(1, chord))
        XCTAssertFalse(Keyboard.startsRecording(1, chord))

        XCTAssertFalse(Keyboard.startsRecording(15, [.maskAlternate]))
        XCTAssertFalse(Keyboard.stopsRecording(1, [.maskAlternate]))
        XCTAssertFalse(Keyboard.startsRecording(15, [.maskControl, .maskAlternate, .maskCommand, .maskShift]))
    }

    func testMakeRecordingFolderIncludesSecondsAndHandlesCollisions() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("meeting-models-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let tz = TimeZone(secondsFromGMT: 4 * 3600)!
        var comps = DateComponents()
        comps.year = 2026; comps.month = 12; comps.day = 17; comps.hour = 12; comps.minute = 5; comps.second = 9
        comps.timeZone = tz
        let date = Calendar(identifier: .gregorian).date(from: comps)!

        let first = MeetingPaths.makeRecordingFolder(startedAt: date, root: tmp, timeZone: tz)
        XCTAssertEqual(first.deletingLastPathComponent().lastPathComponent, "2026")
        XCTAssertEqual(first.lastPathComponent, "2026-12-17-120509")

        try FileManager.default.createDirectory(at: first, withIntermediateDirectories: true)
        let second = MeetingPaths.makeRecordingFolder(startedAt: date, root: tmp, timeZone: tz)
        XCTAssertEqual(second.lastPathComponent, "2026-12-17-120509-2")
    }

    func testAtomicMetadataAndIngestLoadLatest() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("meeting-scan-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let older = tmp.appendingPathComponent("2026/2026-12-16-100000", isDirectory: true)
        let newer = tmp.appendingPathComponent("2026/2026-12-17-120000", isDirectory: true)

        var m1 = MeetingMetadata(id: "old", startedAt: Date(timeIntervalSince1970: 1_700_000_000), trigger: .manual, appName: "Zoom")
        m1.mergeSpeakers(["Alex", "alex ", "  "])
        XCTAssertEqual(m1.speakers, ["Alex"])

        let m2 = MeetingMetadata(id: "new", startedAt: Date(timeIntervalSince1970: 1_700_100_000), trigger: .auto, appName: "Zoom", meetingTitle: "Therapy")
        let ingest = MeetingIngestSidecar(recordingId: "new", category: "Therapy", title: "Therapy Session", transcript: nil, summary: nil, ingestedAt: "2026-12-17T13:00:00Z")

        try MeetingStorage.writeAtomicJSON(m1, to: older.appendingPathComponent("metadata.json"))
        try MeetingStorage.writeAtomicJSON(m2, to: newer.appendingPathComponent("metadata.json"))
        try MeetingStorage.writeAtomicJSON(ingest, to: newer.appendingPathComponent("ingest.json"))

        let loaded = MeetingStorage.loadLatestRecordings(limit: 10, root: tmp)
        XCTAssertEqual(loaded.map(\.id), ["new", "old"])
        XCTAssertEqual(loaded.first?.displayTitle, "Therapy Session")
    }

    @MainActor
    func testPillStatePriority() {
        let store = MeetingStore()
        XCTAssertEqual(store.pillState, .hidden)

        let meeting = DetectedMeeting(appName: "Zoom", bundleIdentifier: "us.zoom.xos", pid: 10, signal: "mic", title: "Zoom Meeting", detectedAt: Date())
        store.activeMeeting = meeting
        XCTAssertEqual(store.pillState, .meetingNotRecording(meeting))

        store.ignoredMeetingKey = meeting.key
        XCTAssertEqual(store.pillState, .hidden)

        let start = Date()
        store.isRecording = true
        store.recordingStartedAt = start
        XCTAssertEqual(store.pillState, .recording(startedAt: start, meeting: meeting, health: .idle))

        store.proposeStop = true
        XCTAssertEqual(store.pillState, .proposeStop(startedAt: start, health: .idle))
    }
}
