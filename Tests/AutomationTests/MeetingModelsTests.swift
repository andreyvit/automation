import XCTest
@testable import Automation

final class MeetingModelsTests: XCTestCase {
    func testOldRecordingFilesDecodeWithoutInvitees() throws {
        let metadata = #"{"id":"old","startedAt":"2026-12-31T09:00:00Z","trigger":"manual","speakers":["Seen"],"warnings":[]}"#
        let live = #"{"id":"old","startedAt":"2026-12-31T09:00:00Z","trigger":"manual","speakers":[],"sampleRate":16000,"destinationFolder":"old"}"#
        let decoder = MeetingStorage.decoder()
        XCTAssertNil(try decoder.decode(MeetingMetadata.self, from: Data(metadata.utf8)).calendarInvitees)
        XCTAssertNil(try decoder.decode(LiveRecordingManifest.self, from: Data(live.utf8)).calendarInvitees)
    }

    func testMergeCalendarInviteesEnrichesNamesAndKeepsDifferentAddresses() {
        var metadata = MeetingMetadata(startedAt: Date(), speakers: ["Observed"])
        metadata.mergeCalendarInvitees([
            CalendarInvitee(name: "  Alex ", email: " ", status: "unknown"),
            CalendarInvitee(name: nil, email: "one@example.org", status: "pending"),
        ])
        metadata.mergeCalendarInvitees([
            CalendarInvitee(name: "ALEX", email: "alex@example.org", status: "accepted"),
            CalendarInvitee(name: "Pat", email: " ONE@example.org ", status: "tentative"),
            CalendarInvitee(name: "Pat", email: "two@example.org", status: "pending"),
        ])
        XCTAssertEqual(metadata.calendarInvitees, [
            CalendarInvitee(name: "Alex", email: "alex@example.org", status: "accepted"),
            CalendarInvitee(name: "Pat", email: "one@example.org", status: "tentative"),
            CalendarInvitee(name: "Pat", email: "two@example.org", status: "pending"),
        ])
        XCTAssertEqual(metadata.speakers, ["Observed"])
    }

    func testFullInviteeReconcilesPartialRowsInEitherOrder() throws {
        let name = CalendarInvitee(name: "Jane", email: nil, status: "unknown")
        let email = CalendarInvitee(name: nil, email: "jane@example.org", status: "pending")
        let full = CalendarInvitee(name: "JANE", email: "JANE@example.org", status: "accepted")
        let other = CalendarInvitee(name: "Jane", email: "other@example.org", status: "tentative")
        for partials in [[name, email], [email, name]] {
            var metadata = MeetingMetadata(startedAt: Date())
            metadata.mergeCalendarInvitees(partials)
            metadata.mergeCalendarInvitees([full, other, full])
            let people = try XCTUnwrap(metadata.calendarInvitees)
            XCTAssertEqual(people, [CalendarInvitee(name: "Jane", email: "jane@example.org", status: "accepted"), other])
            XCTAssertEqual(Set(people.compactMap { $0.email?.lowercased() }).count, people.count)
            XCTAssertEqual(CalendarInvitee.merged([], partials + [full, other]), people)
        }
    }

    func testOrphanRecoveryKeepsInviteesWithOrWithoutPriorMetadata() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let liveRoot = root.appendingPathComponent("Live")
        let guest = CalendarInvitee(name: "Guest", email: "guest@example.org", status: "accepted")
        let prior = CalendarInvitee(name: "Prior", email: nil, status: "tentative")
        for existing in [false, true] {
            let id = UUID().uuidString
            let live = liveRoot.appendingPathComponent(id)
            let folder = root.appendingPathComponent(id)
            let metadataURL = folder.appendingPathComponent("metadata.json")
            let manifest = LiveRecordingManifest(id: id, startedAt: Date(), destinationFolder: folder.path,
                                                 sampleRate: 16000, trigger: .manual, meetingTitle: "Review",
                                                 speakers: ["Observed"], calendarInvitees: [guest])
            try MeetingStorage.writeAtomicJSON(manifest, to: live.appendingPathComponent("live.json"))
            try Data(repeating: 1, count: 3200).write(to: live.appendingPathComponent("mic.pcm"))
            if existing {
                let metadata = MeetingMetadata(id: id, startedAt: manifest.startedAt, calendarInvitees: [prior])
                try MeetingStorage.writeAtomicJSON(metadata, to: metadataURL)
            }
            XCTAssertEqual(MeetingRecorder.recoverOrphanedLiveSessions(liveRoot: liveRoot).map(\.id), [id])
            let result = try MeetingStorage.readJSON(MeetingMetadata.self, from: metadataURL)
            XCTAssertEqual(result.calendarInvitees, existing ? [prior, guest] : [guest])
            XCTAssertEqual(result.meetingTitle, "Review")
            XCTAssertEqual(result.speakers, ["Observed"])
        }
    }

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
