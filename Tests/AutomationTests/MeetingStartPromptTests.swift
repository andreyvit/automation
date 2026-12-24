import XCTest
@testable import Automation

final class MeetingStartPromptTests: XCTestCase {
    private let zoomMeeting = DetectedMeeting(
        appName: "Zoom",
        bundleIdentifier: "us.zoom.xos",
        pid: 28901,
        signal: "mic+power_assertion",
        title: "Zoom Meeting",
        detectedAt: Date(timeIntervalSince1970: 1_700_000_000)
    )

    func testStartPromptAutoRecordsAfter60Seconds() {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        var sm = MeetingStartPromptStateMachine()

        XCTAssertEqual(
            sm.meetingDetected(zoomMeeting, isRecording: false, ignoredMeetingKey: nil, at: t0),
            .showPrompt(meeting: zoomMeeting, remainingSeconds: 60)
        )
        XCTAssertTrue(sm.isPromptOpen)

        for sec in 1...59 {
            XCTAssertEqual(
                sm.tickCountdown(at: t0.addingTimeInterval(TimeInterval(sec))),
                .updatePrompt(meeting: zoomMeeting, remainingSeconds: 60 - sec)
            )
        }

        XCTAssertEqual(sm.tickCountdown(at: t0.addingTimeInterval(60)), .startRecording)
        XCTAssertFalse(sm.isPromptOpen)
    }

    func testMeetingEndingBefore60SecondsCancelsPromptWithoutRecording() {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        var sm = MeetingStartPromptStateMachine()

        _ = sm.meetingDetected(zoomMeeting, isRecording: false, ignoredMeetingKey: nil, at: t0)
        XCTAssertEqual(
            sm.tickCountdown(at: t0.addingTimeInterval(25)),
            .updatePrompt(meeting: zoomMeeting, remainingSeconds: 35)
        )

        // Short/spurious call disappears at 25s -> prompt dismisses cleanly and never auto-records.
        XCTAssertEqual(sm.meetingEnded(), .dismissPrompt)
        XCTAssertFalse(sm.isPromptOpen)
        XCTAssertEqual(sm.tickCountdown(at: t0.addingTimeInterval(65)), .none)
    }

    func testIgnoreAndIgnoredKeySuppressPromptUntilNewMeeting() {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        var sm = MeetingStartPromptStateMachine()

        _ = sm.meetingDetected(zoomMeeting, isRecording: false, ignoredMeetingKey: nil, at: t0)
        XCTAssertEqual(sm.ignore(), .dismissPrompt)
        XCTAssertFalse(sm.isPromptOpen)

        // Same meeting key while ignored does not re-open prompt.
        XCTAssertEqual(
            sm.meetingDetected(zoomMeeting, isRecording: false, ignoredMeetingKey: zoomMeeting.key, at: t0.addingTimeInterval(10)),
            .none
        )

        // Different meeting (or cleared ignoredMeetingKey after call ended) prompts fresh 60s countdown.
        let nextCall = DetectedMeeting(
            appName: "Zoom",
            bundleIdentifier: "us.zoom.xos",
            pid: 28901,
            signal: "mic+power_assertion",
            title: "Bubbleroom",
            detectedAt: t0.addingTimeInterval(300)
        )
        XCTAssertEqual(
            sm.meetingDetected(nextCall, isRecording: false, ignoredMeetingKey: nil, at: t0.addingTimeInterval(300)),
            .showPrompt(meeting: nextCall, remainingSeconds: 60)
        )
    }

    func testSameMeetingTitleUpdatePreservesCountdownAndRecordNowStartsImmediately() {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        var sm = MeetingStartPromptStateMachine()

        _ = sm.meetingDetected(zoomMeeting, isRecording: false, ignoredMeetingKey: nil, at: t0)
        _ = sm.tickCountdown(at: t0.addingTimeInterval(15))
        XCTAssertEqual(sm.remainingSeconds, 45)

        var renamed = zoomMeeting
        renamed.title = "Bubble house discussion"
        XCTAssertEqual(
            sm.meetingDetected(renamed, isRecording: false, ignoredMeetingKey: nil, at: t0.addingTimeInterval(16)),
            .updatePrompt(meeting: renamed, remainingSeconds: 45)
        )

        XCTAssertEqual(sm.recordNow(), .startRecording)
        XCTAssertFalse(sm.isPromptOpen)
    }

    func testManualStartOrAlreadyRecordingDismissesPrompt() {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        var sm = MeetingStartPromptStateMachine()

        XCTAssertEqual(
            sm.meetingDetected(zoomMeeting, isRecording: true, ignoredMeetingKey: nil, at: t0),
            .none
        )

        _ = sm.meetingDetected(zoomMeeting, isRecording: false, ignoredMeetingKey: nil, at: t0)
        XCTAssertEqual(sm.recordingStarted(), .dismissPrompt)
        XCTAssertFalse(sm.isPromptOpen)
    }

    func testSpeakerReaderContinuesSamplingUpTo20Minutes() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("zoom-ax-20m-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let lock = NSLock()
        var tick = 0
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        var currentTime = baseDate

        let reader = MeetingSpeakerReader(
            initialDelay: 0.01,
            repeatInterval: 0.03,
            reader: { _, _ in
                lock.lock()
                defer { lock.unlock() }
                tick += 1
                switch tick {
                case 1:
                    currentTime = baseDate.addingTimeInterval(5)
                    return (["Andrey"], "Zoom Meeting", "# start\n")
                case 2:
                    currentTime = baseDate.addingTimeInterval(900) // 15 minutes late joiner!
                    return (["Andrey", "Late Joiner"], "Zoom Meeting", "# 15m\n")
                default:
                    currentTime = baseDate.addingTimeInterval(1205) // 20 minutes -> stops after this
                    return (["Andrey", "Late Joiner"], "Zoom Meeting", "# 20m\n")
                }
            },
            processAliveCheck: { _ in true },
            nowProvider: {
                lock.lock()
                defer { lock.unlock() }
                return currentTime
            }
        )

        let lateJoinExp = expectation(description: "captured 15m late joiner")
        reader.startSampling(recordingId: "rec-20m", pid: 999, diagnosticsRoot: tmp) { speakers in
            if speakers == ["Andrey", "Late Joiner"] {
                lateJoinExp.fulfill()
            }
        }
        wait(for: [lateJoinExp], timeout: 2.0)

        let dump20mExp = expectation(description: "20m dump written")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { dump20mExp.fulfill() }
        wait(for: [dump20mExp], timeout: 2.0)
        reader.stopSampling()

        XCTAssertEqual(try String(contentsOf: tmp.appendingPathComponent("rec-20m-zoom-ax-20m.txt")), "# 20m\n")
    }
}
