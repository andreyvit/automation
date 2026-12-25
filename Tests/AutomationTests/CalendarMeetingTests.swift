import XCTest
@testable import Automation

final class CalendarMeetingTests: XCTestCase {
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
