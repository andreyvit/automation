import XCTest
@testable import Automation

final class MeetingStopPromptTests: XCTestCase {
    @MainActor
    func testEndPromptAppearsInSameCallbackAndRearmsAfterIgnore() {
        let store = MeetingStore()
        let coordinator = MeetingCoordinator(store: store, showPromptPanel: false)
        defer { coordinator.stop() }
        let meeting = DetectedMeeting(appName: "Chrome", bundleIdentifier: "com.google.Chrome",
                                      pid: 42, signal: "mic", title: "Review", detectedAt: Date())
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let manifest = coordinator.prepareRecording(trigger: .manual, calendarMeeting: nil,
                                                    startedAt: Date(), destination: root)
        coordinator.recordingStarted(manifest, liveRoot: root)
        XCTAssertEqual(MeetingStopPromptModel().headline, "End recording?")
        coordinator.handleMeetingChange(meeting)
        coordinator.handleMeetingChange(nil)
        XCTAssertTrue(store.proposeStop)
        coordinator.handleMeetingChange(meeting)
        XCTAssertFalse(store.proposeStop)
        coordinator.handleMeetingChange(nil)
        XCTAssertTrue(store.proposeStop)
        store.onKeepRecording()
        coordinator.handleMeetingChange(nil)
        XCTAssertFalse(store.proposeStop)
        coordinator.handleMeetingChange(meeting)
        coordinator.handleMeetingChange(nil)
        XCTAssertTrue(store.proposeStop)
    }

    @MainActor
    func testMeetingEndingDuringStartupPromptsSynchronouslyWhenReady() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let meeting = DetectedMeeting(appName: "Google Chrome", bundleIdentifier: "com.google.Chrome",
                                      pid: 42, signal: "mic", title: "Weekly", detectedAt: Date())
        for alreadyDetected in [true, false] {
            let coordinator = MeetingCoordinator(showPromptPanel: false)
            defer { coordinator.stop() }
            if alreadyDetected { coordinator.store.activeMeeting = meeting }
            let manifest = coordinator.prepareRecording(trigger: .manual, calendarMeeting: nil,
                                                        startedAt: Date(), destination: root)
            if !alreadyDetected { coordinator.handleMeetingChange(meeting) }
            coordinator.handleMeetingChange(nil)
            coordinator.handleMeetingChange(nil)
            XCTAssertFalse(coordinator.store.proposeStop)
            coordinator.recordingStarted(manifest, liveRoot: root)
            XCTAssertTrue(coordinator.store.proposeStop)
            XCTAssertEqual(coordinator.store.recordingMeeting?.title, "Weekly")
            coordinator.store.onKeepRecording()
            XCTAssertFalse(coordinator.store.proposeStop)
        }
    }

    @MainActor
    func testStartupEndDoesNotPromptAfterReconnectOrCancelOrWithoutDetection() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let meeting = DetectedMeeting(appName: "Google Chrome", bundleIdentifier: "com.google.Chrome",
                                      pid: 42, signal: "mic", title: "Weekly", detectedAt: Date())
        for action in ["reconnect", "cancel", "no call"] {
            let coordinator = MeetingCoordinator(showPromptPanel: false)
            defer { coordinator.stop() }
            if action != "no call" { coordinator.store.activeMeeting = meeting }
            let manifest = coordinator.prepareRecording(trigger: .manual, calendarMeeting: nil,
                                                        startedAt: Date(), destination: root)
            coordinator.handleMeetingChange(nil)
            if action == "reconnect" { coordinator.handleMeetingChange(meeting) }
            if action == "cancel" { coordinator.stopRecording() }
            coordinator.recordingStarted(manifest, liveRoot: root)
            XCTAssertFalse(coordinator.store.proposeStop, action)
            if action == "reconnect" {
                coordinator.handleMeetingChange(nil)
                XCTAssertTrue(coordinator.store.proposeStop)
            }
        }
    }

    @MainActor
    func testSubtitleNamesTheCallThatEnded() {
        let model = MeetingStopPromptModel()
        model.reasons = [.meetingEnded]
        model.meetingAppName = "Google Chrome"
        XCTAssertEqual(model.subtitle(now: model.recordingStartedAt + 60),
                       "The call in Google Chrome appears to have ended · Recording 1m")
        model.meetingAppName = nil
        XCTAssertEqual(model.subtitle(now: model.recordingStartedAt + 60), "Meeting appears to have ended · Recording 1m")
    }

    func testBeepScheduleMatchesLastMinuteCadence() {
        let beeps = (0...300).reversed().filter { MeetingStopPromptStateMachine.shouldBeep(remainingSeconds: $0) }
        XCTAssertEqual(beeps, [60, 55, 50, 45, 40, 35, 30, 25, 20, 15, 10, 9, 8, 7, 6, 5, 4, 3, 2, 1])
    }

    func testFormattingHelpers() {
        XCTAssertEqual(MeetingStopPromptStateMachine.formatCountdown(300), "5:00")
        XCTAssertEqual(MeetingStopPromptStateMachine.formatCountdown(299), "4:59")
        XCTAssertEqual(MeetingStopPromptStateMachine.formatCountdown(60), "1:00")
        XCTAssertEqual(MeetingStopPromptStateMachine.formatCountdown(9), "0:09")
        XCTAssertEqual(MeetingStopPromptStateMachine.formatCountdown(0), "0:00")
        XCTAssertEqual(MeetingStopPromptStateMachine.formatCountdown(-5), "0:00")

        XCTAssertEqual(MeetingStopPromptStateMachine.formatElapsed(5206), "1h 26m")
        XCTAssertEqual(MeetingStopPromptStateMachine.formatElapsed(7200), "2h")
        XCTAssertEqual(MeetingStopPromptStateMachine.formatElapsed(900), "15m")
    }

    func testTwoHourTimeoutAutoFinishesAndBeepsAtExactSeconds() {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        var sm = MeetingStopPromptStateMachine()
        sm.startRecording(at: t0, hasActiveMeeting: false)

        XCTAssertEqual(sm.nextTimeoutAt, t0.addingTimeInterval(7200))
        XCTAssertFalse(sm.isPromptOpen)

        let t2h = t0.addingTimeInterval(7200)
        let opened = sm.timeoutReached(at: t2h)
        XCTAssertEqual(opened, .showPrompt(reasons: [.continuousTimeout], remainingSeconds: 300))
        XCTAssertTrue(sm.isPromptOpen)
        XCTAssertNil(sm.nextTimeoutAt)

        var beepedAt: [Int] = []
        var finished = false
        for sec in 1...300 {
            let action = sm.tickCountdown(at: t2h.addingTimeInterval(TimeInterval(sec)))
            switch action {
            case .updatePrompt(_, let remaining, let shouldBeep):
                if shouldBeep { beepedAt.append(remaining) }
            case .finishRecording:
                finished = true
                XCTAssertEqual(sec, 300)
            default:
                XCTFail("Unexpected action at second \(sec): \(action)")
            }
        }

        XCTAssertTrue(finished)
        XCTAssertEqual(beepedAt, [60, 55, 50, 45, 40, 35, 30, 25, 20, 15, 10, 9, 8, 7, 6, 5, 4, 3, 2, 1])
        XCTAssertFalse(sm.isPromptOpen)
    }

    func testTimeoutIgnoreSnoozesForOneHourAndPreservesActiveMeetingTracking() {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        var sm = MeetingStopPromptStateMachine()
        sm.startRecording(at: t0, hasActiveMeeting: true)

        let t2h = t0.addingTimeInterval(7200)
        XCTAssertEqual(sm.timeoutReached(at: t2h), .showPrompt(reasons: [.continuousTimeout], remainingSeconds: 300))

        let tIgnore = t2h.addingTimeInterval(45)
        XCTAssertEqual(sm.ignore(at: tIgnore, hasActiveMeeting: true), .dismissPrompt)
        XCTAssertFalse(sm.isPromptOpen)
        XCTAssertEqual(sm.nextTimeoutAt, tIgnore.addingTimeInterval(3600))
        XCTAssertTrue(sm.recordingSawMeeting)

        // Meeting actually ends 10 minutes after Ignore -> event-based detection still fires!
        let tEnd = tIgnore.addingTimeInterval(600)
        XCTAssertEqual(sm.meetingEnded(at: tEnd), .showPrompt(reasons: [.meetingEnded], remainingSeconds: 300))
    }

    func testEventBasedIgnoreSnoozesUntilNextMeetingStartsAndEnds() {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        var sm = MeetingStopPromptStateMachine()
        sm.startRecording(at: t0, hasActiveMeeting: true)

        // Meeting 1 ends -> prompt opens with 300s countdown.
        let tEnd1 = t0.addingTimeInterval(1800)
        XCTAssertEqual(sm.meetingEnded(at: tEnd1), .showPrompt(reasons: [.meetingEnded], remainingSeconds: 300))

        // Press Ignore -> prompt dismisses, event detection disarms, 2h timeout stays untouched.
        let tIgnore = tEnd1.addingTimeInterval(20)
        XCTAssertEqual(sm.ignore(at: tIgnore, hasActiveMeeting: false), .dismissPrompt)
        XCTAssertFalse(sm.recordingSawMeeting)
        XCTAssertEqual(sm.nextTimeoutAt, t0.addingTimeInterval(7200))

        // Spurious end event without a new meeting does not re-open prompt.
        XCTAssertEqual(sm.meetingEnded(at: tIgnore.addingTimeInterval(30)), .none)

        // Meeting 2 starts -> re-arms event detection.
        XCTAssertEqual(sm.meetingDetected(), .none)
        XCTAssertTrue(sm.recordingSawMeeting)

        // Meeting 2 ends -> prompt opens again with a fresh 300s countdown.
        let tEnd2 = tIgnore.addingTimeInterval(1200)
        XCTAssertEqual(sm.meetingEnded(at: tEnd2), .showPrompt(reasons: [.meetingEnded], remainingSeconds: 300))
    }

    func testNewMeetingDismissesEventOnlyPromptButKeepsTimeoutPrompt() {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        var sm = MeetingStopPromptStateMachine()
        sm.startRecording(at: t0, hasActiveMeeting: true)

        // Event-only prompt dismisses if a meeting starts again.
        _ = sm.meetingEnded(at: t0.addingTimeInterval(600))
        XCTAssertEqual(sm.meetingDetected(), .dismissPrompt)
        XCTAssertFalse(sm.isPromptOpen)
        XCTAssertTrue(sm.recordingSawMeeting)

        // Timeout prompt stays open even if a meeting is detected/updated.
        _ = sm.timeoutReached(at: t0.addingTimeInterval(7200))
        XCTAssertEqual(sm.meetingDetected(), .none)
        XCTAssertTrue(sm.isPromptOpen)
    }

    func testTimeoutDuringEventPromptMergesReasonAndSnoozesBothOnIgnore() {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        var sm = MeetingStopPromptStateMachine()
        sm.startRecording(at: t0, hasActiveMeeting: true)

        let tEnd = t0.addingTimeInterval(7150)
        XCTAssertEqual(sm.meetingEnded(at: tEnd), .showPrompt(reasons: [.meetingEnded], remainingSeconds: 300))

        // Advance 50s -> 250s left, then 2h timeout arrives while prompt is already open.
        let t2h = t0.addingTimeInterval(7200)
        _ = sm.tickCountdown(at: t2h)
        XCTAssertEqual(sm.remainingSeconds, 250)

        let merged = sm.timeoutReached(at: t2h)
        XCTAssertEqual(merged, .updatePrompt(reasons: [.meetingEnded, .continuousTimeout], remainingSeconds: 250, shouldBeep: false))
        XCTAssertEqual(sm.remainingSeconds, 250)

        // Pressing Ignore snoozes BOTH event detection and the 1h timeout.
        XCTAssertEqual(sm.ignore(at: t2h.addingTimeInterval(5), hasActiveMeeting: false), .dismissPrompt)
        XCTAssertFalse(sm.recordingSawMeeting)
        XCTAssertEqual(sm.nextTimeoutAt, t2h.addingTimeInterval(3605))
    }

    func testJitterAcrossBeepBoundaryStillBeepsAndSleepPastDeadlineAutoFinishes() {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        var sm = MeetingStopPromptStateMachine()
        sm.startRecording(at: t0, hasActiveMeeting: false)
        _ = sm.timeoutReached(at: t0)

        // Jump to 61s left, then jitter directly to 59s left (skipping exact 60.0s tick).
        XCTAssertEqual(sm.tickCountdown(at: t0.addingTimeInterval(239)),
                       .updatePrompt(reasons: [.continuousTimeout], remainingSeconds: 61, shouldBeep: false))
        XCTAssertEqual(sm.tickCountdown(at: t0.addingTimeInterval(241)),
                       .updatePrompt(reasons: [.continuousTimeout], remainingSeconds: 59, shouldBeep: true))

        // Wake up after a long sleep past the 300s deadline -> immediate auto-finish.
        XCTAssertEqual(sm.tickCountdown(at: t0.addingTimeInterval(900)), .finishRecording)
        XCTAssertFalse(sm.isPromptOpen)
    }

    func testStopRecordingDismissesOpenPromptAndResetsState() {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        var sm = MeetingStopPromptStateMachine()
        sm.startRecording(at: t0, hasActiveMeeting: true)
        _ = sm.meetingEnded(at: t0.addingTimeInterval(300))

        XCTAssertEqual(sm.stopRecording(), .dismissPrompt)
        XCTAssertFalse(sm.isRecording)
        XCTAssertFalse(sm.isPromptOpen)
        XCTAssertNil(sm.nextTimeoutAt)
        XCTAssertEqual(sm.stopRecording(), .none)
    }
}
