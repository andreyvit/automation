import AppKit
import XCTest
@testable import Automation

final class RecordingsUITests: XCTestCase {
    func testInvitedRowAndSearchKeepGuestsSeparateFromSpeakers() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try makeRecording(root: root, startedAt: Date(), files: []) { metadata in
            metadata.calendarInvitees = [
                CalendarInvitee(name: "Pat Guest", email: "pat@example.org", status: "tentative"),
                CalendarInvitee(name: nil, email: "other@example.org", status: "pending"),
            ]
        }
        let item = try XCTUnwrap(MeetingStorage.loadLatestRecordings(root: root).map(RecordingItem.init).first)
        XCTAssertEqual(item.invited, ["Pat Guest", "other@example.org"])
        XCTAssertTrue(item.matches("guest zoom"))
        XCTAssertTrue(item.matches("OTHER@example.org"))
        XCTAssertEqual(item.metadata.speakers, ["Alice"])
    }

    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private let zoom = DetectedMeeting(appName: "Zoom", bundleIdentifier: "us.zoom.xos", pid: 42, signal: "audio",
                                       title: "Therapy", detectedAt: Date(timeIntervalSince1970: 1_800_000_000))

    // MARK: Catalog and tabs

    func testRecordingShortcutsInCatalog() {
        let cards = ShortcutCatalog.sections.filter { $0.topic == .recordings }
        XCTAssertEqual(cards.map(\.title), ["Recording"])
        XCTAssertEqual(cards.first?.rows.map(\.keys), ["⌃⌥⌘R", "⌃⌥⌘S"])
        XCTAssertEqual(cards.first?.rows.map(\.name), ["Start meeting recording", "Stop meeting recording"])
        XCTAssertEqual(ShortcutCatalog.startRecordingKeys, "⌃⌥⌘R")
        XCTAssertEqual(ShortcutCatalog.stopRecordingKeys, "⌃⌥⌘S")
        XCTAssertFalse(ShortcutCatalog.sections.contains { $0.title == "Voice" })
    }

    func testChordUsesAppleModifierOrder() {
        XCTAssertEqual(ShortcutCatalog.chord(15, [.maskCommand, .maskAlternate, .maskControl]), "⌃⌥⌘R")
        XCTAssertEqual(ShortcutCatalog.chord(1, [.maskCommand, .maskShift, .maskControl]), "⌃⇧⌘S")
        XCTAssertEqual(ShortcutCatalog.chord(38, .maskAlternate), "⌥J")
    }

    func testFiveTabs() {
        XCTAssertEqual(AtlasTopic.allCases.map(\.rawValue),
                       ["Controls", "Snippets", "Dictation", "Recordings", "Clipboard"])
        XCTAssertEqual(AtlasTopic.allCases.map { String($0.shortcut.character) }, ["1", "2", "3", "4", "5"])
        XCTAssertEqual(AtlasTopic.recordings.shortcut, "4")
        XCTAssertEqual(AtlasTopic.recordings.letterShortcut, "R")
    }

    // MARK: App lookup cache

    func testAppLookupCacheResolvesOnceOffMainAndReusesIcons() {
        let apps = [
            AppShortcut(0, .maskAlternate, "Present", "com.example.present"),
            AppShortcut(1, .maskAlternate, "Missing", "com.example.missing"),
            AppShortcut(3, .maskAlternate, "No ID", ""),
        ]
        let lock = NSLock()
        var urlCalls = 0, iconCalls = 0, onMain = false
        let resolver = AppLookupCache.Resolver(
            identifier: { $0.bundle.isEmpty ? nil : $0.bundle },
            url: { id in
                lock.withLock { urlCalls += 1; onMain = onMain || Thread.isMainThread }
                return id == "com.example.present" ? URL(fileURLWithPath: "/Applications/Present.app") : nil
            },
            icon: { _ in
                lock.withLock { iconCalls += 1; onMain = onMain || Thread.isMainThread }
                return NSImage(size: NSSize(width: 16, height: 16))
            })
        var notified = expectation(description: "first pass")
        let cache = AppLookupCache(apps: apps, resolver: resolver) { notified.fulfill() }

        XCTAssertFalse(cache.isLoaded)
        XCTAssertNil(cache.lookup("Present"))
        cache.refresh()
        wait(for: [notified], timeout: 2)

        XCTAssertTrue(cache.isLoaded)
        XCTAssertEqual(cache.lookup("Present")?.installed, true)
        XCTAssertEqual(cache.lookup("Missing")?.installed, false)
        XCTAssertEqual(cache.lookup("No ID"), AppLookup(identifier: nil, url: nil))
        XCTAssertNotNil(cache.icon("Present"))
        XCTAssertNil(cache.icon("Missing"))
        lock.withLock {
            XCTAssertEqual(urlCalls, 2, "One LaunchServices lookup per app with an identifier")
            XCTAssertEqual(iconCalls, 1)
            XCTAssertFalse(onMain)
        }

        // Nothing changed: no notification, and the icon is not loaded again.
        notified = expectation(description: "no change")
        notified.isInverted = true
        cache.refresh()
        wait(for: [notified], timeout: 0.4)
        lock.withLock {
            XCTAssertEqual(urlCalls, 4)
            XCTAssertEqual(iconCalls, 1)
        }
    }

    func testCatalogUsesCachedLookups() {
        let apps = AppShortcut.all
        let present = apps[0].name
        let resolver = AppLookupCache.Resolver(
            identifier: { $0.bundle.isEmpty ? nil : $0.bundle },
            url: { $0 == apps[0].bundle ? URL(fileURLWithPath: "/Applications/\(present).app") : nil },
            icon: { _ in NSImage(size: NSSize(width: 16, height: 16)) })
        let loaded = expectation(description: "loaded")
        let cache = AppLookupCache(apps: apps, resolver: resolver) { loaded.fulfill() }

        // Before the first pass the board shows every app as installed instead of blocking.
        var rows = ShortcutCatalog.sections(apps: cache)[0].rows
        XCTAssertFalse(rows.contains { $0.detail == "Not installed" })
        XCTAssertTrue(rows.allSatisfy { $0.icon == nil })

        cache.refresh()
        wait(for: [loaded], timeout: 2)
        rows = ShortcutCatalog.sections(apps: cache)[0].rows
        XCTAssertEqual(rows.count, 26)
        XCTAssertEqual(rows.first { $0.name == present }?.detail, "Hide")
        XCTAssertNotNil(rows.first { $0.name == present }?.icon)
        XCTAssertEqual(rows.filter { $0.detail == "Not installed" }.count, 25)
    }

    // MARK: Status presentation

    func testElapsedMinutes() {
        XCTAssertEqual(MeetingStatusPresentation.minutes(since: start, now: start), 0)
        XCTAssertEqual(MeetingStatusPresentation.minutes(since: start, now: start + 59), 0)
        XCTAssertEqual(MeetingStatusPresentation.minutes(since: start, now: start + 60), 1)
        XCTAssertEqual(MeetingStatusPresentation.minutes(since: start, now: start + 3725), 62)
        XCTAssertEqual(MeetingStatusPresentation.minutes(since: start, now: start - 5), 0)
    }

    func testHiddenState() {
        let p = MeetingStatusPresentation.make(state: .hidden, now: start)
        XCTAssertEqual(p.badge, .hidden)
        XCTAssertNil(p.badge.text)
        XCTAssertEqual(p.actions, [.openRecordings])
    }

    func testMeetingNotRecording() {
        let p = MeetingStatusPresentation.make(state: .meetingNotRecording(zoom), now: start)
        XCTAssertEqual(p.badge, .notRecording)
        XCTAssertEqual(p.badge.text, "Not recording")
        XCTAssertEqual(p.entries.first, .info("Meeting detected: Zoom (Therapy)"))
        XCTAssertEqual(p.actions, [.startRecording, .ignoreMeeting, .openRecordings])
        XCTAssertEqual(MeetingMenuAction.startRecording.keyEquivalent, "r")

        var untitled = zoom
        untitled.title = "  "
        XCTAssertEqual(MeetingStatusPresentation.meetingLine(untitled), "Zoom")
    }

    func testRecordingShowsMinutesHealthAndStop() {
        let good = TrackHealth(active: true, callbacks: 100, hasNonZeroAudio: true, peakLevel: 0.3, warning: nil)
        let silent = TrackHealth(active: true, callbacks: 100, hasNonZeroAudio: false, peakLevel: 0, warning: nil)
        let health = RecordingHealth(mic: good, remote: silent)

        // Within the grace period a silent track is just starting.
        var p = MeetingStatusPresentation.make(state: .recording(startedAt: start, meeting: zoom, health: health),
                                               speakers: ["Alice", " ", "Bob"], now: start + 2)
        XCTAssertEqual(p.badge, .recording(minutes: 0, warning: false))
        XCTAssertEqual(p.badge.text, "0m")
        XCTAssertTrue(p.entries.contains(.info("Call audio: starting…")))

        p = MeetingStatusPresentation.make(state: .recording(startedAt: start, meeting: zoom, health: health),
                                           speakers: ["Alice", " ", "Bob"], processingJobs: 1, now: start + 12 * 60 + 5)
        XCTAssertEqual(p.badge, .recording(minutes: 12, warning: true))
        XCTAssertEqual(p.badge.text, "12m ⚠︎")
        XCTAssertEqual(Array(p.entries.prefix(3)), [.info("Recording · 12m"), .info("Zoom (Therapy)"),
                                                     .info("Speakers: Alice, Bob")])
        XCTAssertTrue(p.entries.contains(.info("Microphone: OK")))
        XCTAssertTrue(p.entries.contains(.warning("⚠️ Call audio: no sound yet")))
        XCTAssertTrue(p.entries.contains(.info("Processing 1 earlier recording")))
        XCTAssertEqual(p.actions, [.stopRecording, .openRecordings])
        XCTAssertEqual(MeetingMenuAction.stopRecording.keyEquivalent, "s")
    }

    func testTrackWarnings() {
        let late: TimeInterval = 10
        let explicit = TrackHealth(active: true, callbacks: 5, hasNonZeroAudio: true, peakLevel: 1, warning: "Device lost")
        XCTAssertEqual(MeetingStatusPresentation.trackLine("Microphone", explicit, elapsed: 1),
                       .warning("⚠️ Microphone: Device lost"))
        XCTAssertEqual(MeetingStatusPresentation.trackLine("Call audio", .idle, elapsed: late),
                       .warning("⚠️ Call audio: not capturing"))
        XCTAssertEqual(MeetingStatusPresentation.trackLine("Call audio", .idle, elapsed: 1),
                       .info("Call audio: starting…"))
    }

    func testProposeStop() {
        let p = MeetingStatusPresentation.make(state: .proposeStop(startedAt: start, health: .idle), now: start + 34 * 60)
        XCTAssertEqual(p.badge, .proposeStop(minutes: 34))
        XCTAssertEqual(p.badge.text, "Stop? 34m")
        XCTAssertEqual(p.entries.first, .info("Meeting appears to have ended"))
        XCTAssertEqual(p.actions, [.stopRecording, .keepRecording, .openRecordings])
    }

    func testProcessingAndFailure() {
        let folder = URL(fileURLWithPath: "/tmp/2026/2026-12-17-120000")
        let job = MeetingProcessingProgress(recordingId: "a", folder: folder, stage: .transcribing)
        var p = MeetingStatusPresentation.make(state: .processing(job), t3Status: .needsAuthorization,
                                               processingJobs: 3, now: start)
        XCTAssertEqual(p.badge, .processing)
        XCTAssertEqual(p.entries.first, .info("Transcribing with Scribe v3…"))
        XCTAssertTrue(p.entries.contains(.info("+2 more queued")))
        XCTAssertEqual(p.actions, [.connectT3, .openRecordings])

        let failed = MeetingProcessingProgress(recordingId: "a", folder: folder, stage: .failed("HTTP 500"))
        p = MeetingStatusPresentation.make(state: .processing(failed), t3Status: .connected, now: start)
        XCTAssertEqual(p.badge, .failed)
        XCTAssertEqual(p.entries.first, .warning("⚠️ Failed: HTTP 500"))
        XCTAssertEqual(p.actions, [.retry(folder), .dismissFailure, .openRecordings])

        p = MeetingStatusPresentation.make(state: .processing(job), t3Status: .unavailable("offline"), now: start)
        XCTAssertTrue(p.entries.contains(.warning("⚠️ T3 unavailable: offline")))
        XCTAssertEqual(p.actions, [.openRecordings])
    }

    @MainActor func testStorePillStatesDriveBadges() {
        let store = MeetingStore()
        func badge() -> MeetingBadge {
            MeetingStatusPresentation.make(state: store.pillState, now: start + 125).badge
        }
        XCTAssertEqual(badge(), .hidden)
        store.activeMeeting = zoom
        XCTAssertEqual(badge(), .notRecording)
        store.ignoredMeetingKey = zoom.key
        XCTAssertEqual(badge(), .hidden)
        store.isRecording = true
        store.recordingStartedAt = start
        XCTAssertEqual(badge(), .recording(minutes: 2, warning: true))
        store.proposeStop = true
        XCTAssertEqual(badge(), .proposeStop(minutes: 2))
        store.isRecording = false
        store.activeProcessing = [MeetingProcessingProgress(recordingId: "a", folder: URL(fileURLWithPath: "/tmp/a"),
                                                            stage: .finalizingAudio)]
        XCTAssertEqual(badge(), .processing)
    }

    @MainActor func testPillImageIsCrispAndSized() {
        let pill = StatusBarController.pill("Not recording", fill: .systemOrange)
        XCTAssertEqual(pill.size.height, 17)
        XCTAssertGreaterThan(pill.size.width, 60)
        XCTAssertFalse(pill.isTemplate)
        XCTAssertFalse(StatusBarController.dot(.systemRed).isTemplate)
    }

    // MARK: Recordings tab

    func testDurationFormat() {
        XCTAssertEqual(RecordingFormat.duration(nil), "—")
        XCTAssertEqual(RecordingFormat.duration(42.4), "42s")
        XCTAssertEqual(RecordingFormat.duration(12 * 60 + 5), "12m")
        XCTAssertEqual(RecordingFormat.duration(65 * 60), "1h 05m")
    }

    func testRecordingItemResolvesFilesAndTabs() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = try makeRecording(root: root, startedAt: start, files: ["mic.flac", "transcript.md"])

        var item = try XCTUnwrap(MeetingStorage.loadLatestRecordings(root: root).map(RecordingItem.init).first)
        XCTAssertEqual(item.id, folder.path)
        XCTAssertEqual(item.status, .transcript)
        XCTAssertEqual(item.defaultTab, .transcript)
        XCTAssertEqual(item.files.map(\.kind), RecordingFile.Kind.allCases)
        XCTAssertEqual(item.files.map { $0.url?.lastPathComponent },
                       [folder.lastPathComponent, "mic.flac", nil, "transcript.md", nil, nil])
        XCTAssertTrue(item.matches("zoom therapy"))
        XCTAssertFalse(item.matches("standup"))

        let summary = root.appendingPathComponent("summary.md")
        try "Summary".write(to: summary, atomically: true, encoding: .utf8)
        try MeetingStorage.writeAtomicJSON(MeetingIngestSidecar(recordingId: item.metadata.id, category: "Therapy",
                                                                title: "Session", transcript: nil,
                                                                summary: summary.path, ingestedAt: nil),
                                           to: folder.appendingPathComponent("ingest.json"))
        item = try XCTUnwrap(MeetingStorage.loadLatestRecordings(root: root).map(RecordingItem.init).first)
        XCTAssertEqual(item.status, .summary)
        XCTAssertEqual(item.defaultTab, .summary)
        XCTAssertEqual(item.files.last?.url, summary)
        XCTAssertTrue(item.matches("therapy session"))
    }

    func testRecordingItemErrorStatusAndWarnings() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try makeRecording(root: root, startedAt: start, files: ["mic.flac"]) { meta in
            meta.lastError = "Scribe failed"
            meta.warnings = ["System audio silent", "System audio silent"]
            meta.remoteTrack = TrackCaptureInfo(filename: "remote.flac", frameCount: 0, sampleRate: 16000,
                                                durationSeconds: 0, peakLevel: 0, hadAudio: false, warning: "No audio")
        }
        let item = try XCTUnwrap(MeetingStorage.loadLatestRecordings(root: root).map(RecordingItem.init).first)
        XCTAssertEqual(item.status, .error)
        XCTAssertEqual(item.defaultTab, .transcript)
        XCTAssertEqual(item.warnings, ["System audio silent", "remote.flac: No audio"])
    }

    func testTranscriptStylingKeepsRawMarkdownForCopy() {
        let raw = "# Therapy\n\n**Andrey** [00:01]: Hi\n**Remote 1** [00:02]: Hello"
        let text = RecordingText(raw)
        XCTAssertEqual(text.raw, raw)
        XCTAssertEqual(text.styled.string, "Therapy\n\nAndrey [00:01]: Hi\nRemote 1 [00:02]: Hello")
        let speaker = (text.styled.string as NSString).range(of: "Andrey")
        let font = text.styled.attribute(.font, at: speaker.location, effectiveRange: nil) as? NSFont
        XCTAssertEqual(font?.fontDescriptor.symbolicTraits.contains(.bold), true)
    }

    @MainActor func testLibraryLoadsAndWatchesFolder() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try makeRecording(root: root, startedAt: start, files: [])

        let library = RecordingsLibrary(root: root)
        library.setActive(true)
        try await waitUntil { library.items?.count == 1 }

        _ = try makeRecording(root: root, startedAt: start + 3600, files: ["transcript.md"])
        try await waitUntil { library.items?.count == 2 }
        XCTAssertEqual(library.items?.first?.metadata.startedAt, start + 3600)

        // Hidden: no watching, no reloads.
        library.setActive(false)
        _ = try makeRecording(root: root, startedAt: start + 7200, files: [])
        try await Task.sleep(for: .milliseconds(900))
        XCTAssertEqual(library.items?.count, 2)
    }

    // MARK: Helpers

    private func temporaryRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("recordings-ui-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        // Canonical path (/private/var, not /var) so folder paths compare equal to what the loader lists.
        let real = try XCTUnwrap(realpath(root.path, nil))
        defer { free(real) }
        return URL(fileURLWithPath: String(cString: real), isDirectory: true)
    }

    private func makeRecording(root: URL, startedAt: Date, files: [String],
                               edit: (inout MeetingMetadata) -> Void = { _ in }) throws -> URL {
        let folder = MeetingPaths.makeRecordingFolder(startedAt: startedAt, root: root)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for name in files {
            try Data("x".utf8).write(to: folder.appendingPathComponent(name))
        }
        var meta = MeetingMetadata(startedAt: startedAt, durationSeconds: 3000, appName: "Zoom",
                                   bundleIdentifier: "us.zoom.xos", meetingTitle: "Therapy", speakers: ["Alice"])
        edit(&meta)
        try MeetingStorage.writeAtomicJSON(meta, to: folder.appendingPathComponent("metadata.json"))
        return folder
    }

    @MainActor private func waitUntil(timeout: TimeInterval = 5, _ condition: () -> Bool) async throws {
        let deadline = Date() + timeout
        while !condition() {
            if Date() > deadline { XCTFail("Timed out"); return }
            try await Task.sleep(for: .milliseconds(50))
        }
    }
}
