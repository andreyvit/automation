import XCTest
@testable import Automation

final class CalendarMeetingTests: XCTestCase {
    func testInviteesExcludeSelfDeclinesAndResourcesAndIncludeMissingOrganizer() {
        let guests = [
            CalendarParticipant(name: "Me", isCurrentUser: true),
            CalendarParticipant(name: "Unavailable", status: .declined),
            CalendarParticipant(name: "Boardroom", type: .room),
            CalendarParticipant(name: "Projector", type: .resource),
            CalendarParticipant(name: "  ", url: URL(string: "https://example.org/invite")),
            CalendarParticipant(name: " Rae ", url: URL(string: "mailto:rae%40example.org?subject=Test"), status: .accepted),
            CalendarParticipant(name: "RAE", url: URL(string: "mailto:RAE@example.org")),
            CalendarParticipant(name: "Pat", status: .tentative),
            CalendarParticipant(name: "guest@example.org", url: URL(string: "MAILTO:guest@example.org"), status: .pending),
        ]
        let host = CalendarParticipant(name: "Host", url: URL(string: "mailto:host@example.org"))
        let expected = [
            CalendarInvitee(name: "Rae", email: "rae@example.org", status: "accepted"),
            CalendarInvitee(name: "Pat", email: nil, status: "tentative"),
            CalendarInvitee(name: nil, email: "guest@example.org", status: "pending"),
            CalendarInvitee(name: "Host", email: "host@example.org", status: "unknown"),
        ]
        XCTAssertEqual(CalendarParticipant.invitees(attendees: guests, organizer: host), expected)
        for organizer in Array(guests.prefix(4)) + [guests[5], CalendarParticipant(name: "Unavailable")] {
            XCTAssertEqual(CalendarParticipant.invitees(attendees: guests, organizer: organizer), Array(expected.dropLast()))
        }
        for organizer in guests.prefix(4) {
            XCTAssertTrue(CalendarParticipant.invitees(attendees: [], organizer: organizer).isEmpty)
        }
    }

    private func event(_ title: String, _ guests: [CalendarInvitee] = []) -> UpcomingCalendarMeeting {
        UpcomingCalendarMeeting(id: UUID().uuidString, title: title, calendarName: "Work",
                                startDate: Date(), endDate: Date() + 3600, provider: .teams,
                                joinURL: URL(string: "https://teams.example.org/meet")!, invitees: guests)
    }

    private func window(_ title: String?) -> DetectedMeeting {
        DetectedMeeting(appName: "Google Chrome", bundleIdentifier: "com.google.Chrome",
                        pid: 42, signal: "mic", title: title, detectedAt: Date())
    }

    @MainActor
    func testCalendarOfferRefreshUpdatesInviteesWithoutShowingAgain() {
        let model = CalendarMeetingPromptModel()
        var offer = event("Review")
        XCTAssertTrue(model.updateAndShouldShow(offer))
        offer.invitees = [CalendarInvitee(name: "Jane", email: nil, status: "accepted")]
        XCTAssertFalse(model.updateAndShouldShow(offer))
        XCTAssertEqual(model.meeting, offer)
        XCTAssertTrue(model.updateAndShouldShow(event("Review")))
        model.meeting = nil
        XCTAssertTrue(model.updateAndShouldShow(offer))
    }

    func testTitlePriorityAndGenericCalendarFallback() {
        for placeholder in ["  ", " Upcoming Meeting ", "Meeting", "Zoom Meeting", "Microsoft Teams Meeting", "Google Meet"] {
            var context = RecordingMeetingContext()
            context.join(event(placeholder))
            context.detect(window("Teams review"))
            XCTAssertEqual(context.title, "Teams review")
            context.detect(window(nil))
            context.detect(window("Meeting"))
            XCTAssertEqual(context.title, "Teams review")
            context.readZoomRoom("Room 12")
            context.detect(window("New window"))
            XCTAssertEqual(context.meeting?.title, "Room 12")
            context.join(event("  Planning  "))
            context.readZoomRoom("Other room")
            context.join(event(placeholder))
            context.detect(window("Late detection"))
            XCTAssertEqual(context.meeting?.title, "Planning")
        }
    }

    @MainActor
    func testCalendarJoinsDuringStartupAndCaptureUpdateTheSameRecordingAndBothFiles() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("destination")
        let liveRoot = root.appendingPathComponent("Live")
        let coordinator = MeetingCoordinator(showPromptPanel: false)
        defer { coordinator.stop() }
        let first = CalendarInvitee(name: "First", email: "one@example.org", status: "accepted")
        let second = CalendarInvitee(name: "Second", email: nil, status: "tentative")
        let third = CalendarInvitee(name: "Third", email: nil, status: "pending")
        let manifest = coordinator.prepareRecording(trigger: .manual, calendarMeeting: event("Initial", [first]),
                                                    startedAt: Date(), destination: folder)
        let metadataURL = folder.appendingPathComponent("metadata.json")
        let liveURL = liveRoot.appendingPathComponent(manifest.id).appendingPathComponent("live.json")
        XCTAssertEqual(manifest.initialMetadata.meetingTitle, "Initial")
        XCTAssertEqual(manifest.initialMetadata.calendarInvitees, [first])
        coordinator.joinAndRecord(event("Pending", [second]))
        try MeetingStorage.writeAtomicJSON(manifest.initialMetadata, to: metadataURL)
        try MeetingStorage.writeAtomicJSON(manifest, to: liveURL)
        coordinator.recordingStarted(manifest, liveRoot: liveRoot)
        XCTAssertNil(coordinator.store.activeMeeting)
        XCTAssertEqual(coordinator.store.recordingMeeting?.title, "Pending")
        XCTAssertNil(coordinator.store.recordingMeeting?.detected)
        XCTAssertEqual(coordinator.meetingStatusSnapshot(machine: "test").recording?.title, "Pending")
        coordinator.handleMeetingChange(window("EPOSNOW and Bubblehouse"))
        coordinator.updateZoomRoomTitle("Zoom Room")
        XCTAssertEqual(coordinator.store.recordingMeeting?.title, "Pending")
        XCTAssertEqual(try MeetingStorage.readJSON(LiveRecordingManifest.self, from: liveURL).calendarInvitees,
                       [first, second])
        coordinator.joinAndRecord(event("Next", [first, third]))
        coordinator.joinAndRecord(event("Upcoming Meeting"))
        coordinator.handleMeetingChange(window("Other window"))
        coordinator.updateZoomRoomTitle("Other room")
        XCTAssertEqual(coordinator.store.recordingId, manifest.id)
        XCTAssertEqual(coordinator.store.recordingMeeting?.title, "Next")
        let metadata = try MeetingStorage.readJSON(MeetingMetadata.self, from: metadataURL)
        let live = try MeetingStorage.readJSON(LiveRecordingManifest.self, from: liveURL)
        XCTAssertEqual(metadata.meetingTitle, "Next")
        XCTAssertEqual(live.meetingTitle, "Next")
        XCTAssertEqual(metadata.calendarInvitees, [first, second, third])
        XCTAssertEqual(live.calendarInvitees, metadata.calendarInvitees)
        XCTAssertEqual(metadata.speakers, [])
        XCTAssertEqual(live.speakers, [])
    }

    @MainActor
    func testManualAndDetectedStartsHaveNoCalendarContext() {
        for trigger in [MeetingTrigger.manual, .auto] {
            let coordinator = MeetingCoordinator(showPromptPanel: false)
            coordinator.store.activeMeeting = window("Detected")
            let manifest = coordinator.prepareRecording(trigger: trigger, calendarMeeting: nil,
                                                        startedAt: Date(), destination: FileManager.default.temporaryDirectory)
            XCTAssertNil(manifest.calendarInvitees)
            XCTAssertNil(manifest.initialMetadata.calendarInvitees)
            XCTAssertEqual(manifest.meetingTitle, "Detected")
        }
    }

    func testExtractsZoomLinksAndSkipsNonJoinZoomURLs() {
        let notes = """
        Agenda: https://docs.zoom.us/agenda/doc/35165b17-3a7f-4bec-b0b5-10612f038ed2?from=chext
        Detail: https://www.google.com/url?q=https://integration-gws.zoom.us/gsuite/invitation/detail?meetingUuid%3Dabc&amp;sa=D
        Join: https://www.google.com/url?q=https://lixil.zoom.us/j/92445339748?pwd%3D2Fg5HECelZpI7TWt9kR25sdL7CkNLw.1%26jst%3D2&amp;sa=D
        """
        let extracted = CalendarMeetingURL.extract(url: nil, location: nil, notes: notes)
        XCTAssertEqual(extracted?.provider, .zoom)
        XCTAssertEqual(
            extracted?.url.absoluteString,
            "https://lixil.zoom.us/j/92445339748?pwd=2Fg5HECelZpI7TWt9kR25sdL7CkNLw.1&jst=2"
        )
        XCTAssertEqual(extracted?.provider.opensInChrome, false)

        let direct = CalendarMeetingURL.zoomDirectURL(from: extracted!.url)
        XCTAssertEqual(
            direct?.absoluteString,
            "zoommtg://lixil.zoom.us/join?action=join&confno=92445339748&pwd=2Fg5HECelZpI7TWt9kR25sdL7CkNLw.1"
        )
    }

    func testExtractsGoogleMeetAndTeamsLinksForChrome() {
        let meet = CalendarMeetingURL.extract(
            url: nil,
            location: nil,
            notes: "Join with Google Meet: https://meet.google.com/sfm-hcev-uyq."
        )
        XCTAssertEqual(meet?.provider, .googleMeet)
        XCTAssertEqual(meet?.url.absoluteString, "https://meet.google.com/sfm-hcev-uyq")
        XCTAssertEqual(meet?.provider.opensInChrome, true)

        let teams = CalendarMeetingURL.extract(
            url: nil,
            location: "https://teams.microsoft.com/l/meetup-join/19%3ameeting_abc/0?context=%7b%7d",
            notes: nil
        )
        XCTAssertEqual(teams?.provider, .teams)
        XCTAssertEqual(teams?.provider.opensInChrome, true)

        let teamsLive = CalendarMeetingURL.extract(
            url: URL(string: "https://teams.live.com/meet/93847123456"),
            location: nil,
            notes: nil
        )
        XCTAssertEqual(teamsLive?.provider, .teams)

        // Reject non-join pages.
        XCTAssertNil(CalendarMeetingURL.extract(url: URL(string: "https://meet.google.com/about"), location: nil, notes: nil))
        XCTAssertNil(CalendarMeetingURL.extract(url: URL(string: "https://docs.zoom.us/agenda/doc/123"), location: nil, notes: nil))
    }

    func testSchedulePlannerTriggersOneMinuteBeforeAndKeepsOpenUntilEnd() {
        let start = Date(timeIntervalSince1970: 1_700_003_600)
        let end = start.addingTimeInterval(3600)
        let meeting = UpcomingCalendarMeeting(
            id: "evt-1@\(Int(start.timeIntervalSince1970))",
            title: "Tech Call",
            calendarName: "andrey@bubblehouse.com",
            startDate: start,
            endDate: end,
            provider: .zoom,
            joinURL: URL(string: "https://us02web.zoom.us/j/82300260614")!
        )

        // 5 minutes before -> not due yet; schedules exact wake at start - 60s.
        let pEarly = CalendarMeetingSchedulePlanner.plan(
            events: [meeting],
            dismissedIDs: [],
            currentlyShownID: nil,
            now: start.addingTimeInterval(-300)
        )
        XCTAssertNil(pEarly.dueNow)
        XCTAssertEqual(pEarly.nextWakeAt, start.addingTimeInterval(-60))

        // Exactly 60s before -> due now, next wake at endDate.
        let pDue = CalendarMeetingSchedulePlanner.plan(
            events: [meeting],
            dismissedIDs: [],
            currentlyShownID: nil,
            now: start.addingTimeInterval(-60)
        )
        XCTAssertEqual(pDue.dueNow, meeting)
        XCTAssertEqual(pDue.nextWakeAt, end)

        // 10 minutes into the call, if ALREADY shown -> stays visible until endDate (no auto-dismiss timer).
        let pStillShown = CalendarMeetingSchedulePlanner.plan(
            events: [meeting],
            dismissedIDs: [],
            currentlyShownID: meeting.id,
            now: start.addingTimeInterval(600)
        )
        XCTAssertEqual(pStillShown.dueNow, meeting)

        // 10 minutes into the call, if NOT shown yet (e.g. fresh app launch) -> don't pop late.
        let pTooLate = CalendarMeetingSchedulePlanner.plan(
            events: [meeting],
            dismissedIDs: [],
            currentlyShownID: nil,
            now: start.addingTimeInterval(600)
        )
        XCTAssertNil(pTooLate.dueNow)

        // Dismissed -> skipped cleanly.
        let pDismissed = CalendarMeetingSchedulePlanner.plan(
            events: [meeting],
            dismissedIDs: [meeting.id],
            currentlyShownID: nil,
            now: start.addingTimeInterval(-30)
        )
        XCTAssertNil(pDismissed.dueNow)

        // At endDate -> clears cleanly.
        let pEnded = CalendarMeetingSchedulePlanner.plan(
            events: [meeting],
            dismissedIDs: [],
            currentlyShownID: meeting.id,
            now: end
        )
        XCTAssertNil(pEnded.dueNow)
    }

    func testZoomNoAudioConnectedAndShareStatusbarCleanups() {
        XCTAssertEqual(
            ZoomNameFilter.sanitize("read.ai meeting notes, No audio connected"),
            "read.ai meeting notes"
        )
        XCTAssertTrue(ZoomNameFilter.isGenericMeetingTitle("zoom share statusbar window"))
        XCTAssertFalse(ZoomNameFilter.isZoomMeetingWindow(title: "zoom share statusbar window"))
        XCTAssertNil(
            MeetingWindowTitlePicker.pickTitle(
                from: ["zoom share statusbar window"],
                appName: "Zoom",
                bundleIdentifier: "us.zoom.xos"
            )
        )
    }
}
