import AppKit
import EventKit
import Foundation
import OSLog

enum CalendarMeetingProvider: String, Equatable, Sendable {
    case zoom
    case googleMeet
    case teams

    var displayName: String {
        switch self {
        case .zoom: "Zoom"
        case .googleMeet: "Google Meet"
        case .teams: "Microsoft Teams"
        }
    }

    var opensInChrome: Bool {
        switch self {
        case .zoom: false
        case .googleMeet, .teams: true
        }
    }
}

struct UpcomingCalendarMeeting: Equatable, Sendable {
    let id: String
    let title: String
    let calendarName: String
    let startDate: Date
    let endDate: Date
    let provider: CalendarMeetingProvider
    let joinURL: URL
    var invitees: [CalendarInvitee] = []
}

/// Snapshot EventKit on its owning queue. Only the filtered invitees leave that queue.
struct CalendarParticipant {
    var name: String?
    var url: URL?
    var isCurrentUser = false
    var status: EKParticipantStatus = .unknown
    var type: EKParticipantType = .person

    static func snapshot(_ participant: EKParticipant) -> Self {
        Self(name: participant.name, url: participant.url, isCurrentUser: participant.isCurrentUser,
             status: participant.participantStatus, type: participant.participantType)
    }

    private var eligible: Bool {
        !isCurrentUser && status != .declined && type != .room && type != .resource
    }

    private var identity: CalendarInvitee {
        let response: String = switch status {
        case .accepted: "accepted"
        case .tentative: "tentative"
        case .pending: "pending"
        default: "unknown"
        }
        let email = url?.scheme?.lowercased() == "mailto" ? url?.path(percentEncoded: false) : nil
        return CalendarInvitee(name: name, email: email, status: response)
    }

    static func invitees(attendees: [Self], organizer: Self?) -> [CalendarInvitee] {
        var people = attendees.filter(\.eligible).map(\.identity)
        // Outlook can omit the organizer. Never re-add an excluded attendee via this fallback.
        if let organizer, organizer.eligible {
            let host = organizer.identity
            if !attendees.contains(where: { $0.identity.matches(host) }) {
                people.append(host)
            }
        }
        return CalendarInvitee.merged([], people)
    }
}

enum CalendarMeetingURL {
    private static let excludedZoomHosts: Set<String> = [
        "docs.zoom.us",
        "integration-gws.zoom.us",
        "support.zoom.us",
        "marketplace.zoom.us",
        "blog.zoom.us",
        "status.zoom.us",
        "explore.zoom.us",
        "developers.zoom.us",
    ]

    private static let linkRegex = try! NSRegularExpression(
        pattern: #"https?://[^\s<>\"'\)\]]+"#,
        options: [.caseInsensitive]
    )

    static func extract(url: URL?, location: String?, notes: String?) -> (provider: CalendarMeetingProvider, url: URL)? {
        if let url, let match = classify(url) {
            return match
        }
        for field in [location, notes].compactMap({ $0 }) where !field.isEmpty {
            for candidate in urlsInText(field) {
                if let match = classify(candidate) {
                    return match
                }
            }
        }
        return nil
    }

    static func urlsInText(_ raw: String) -> [URL] {
        let normalized = raw.replacingOccurrences(of: "&amp;", with: "&")
        let ns = normalized as NSString
        let range = NSRange(location: 0, length: ns.length)
        var results: [URL] = []
        for match in linkRegex.matches(in: normalized, options: [], range: range) {
            var token = ns.substring(with: match.range)
            while let last = token.last, ".,;)>]\"'".contains(last) {
                token.removeLast()
            }
            guard let url = URL(string: token) else { continue }
            if let unwrapped = unwrapGoogleRedirect(url) {
                results.append(unwrapped)
            } else {
                results.append(url)
            }
        }
        return results
    }

    static func classify(_ rawURL: URL) -> (provider: CalendarMeetingProvider, url: URL)? {
        let url = unwrapGoogleRedirect(rawURL) ?? rawURL
        guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = url.host?.lowercased() else {
            return nil
        }
        let path = url.path
        let pathLower = path.lowercased()

        // 1. Zoom join links (*.zoom.us/j/..., /wc/join/..., /s/..., /my/..., /w/...)
        if (host == "zoom.us" || host.hasSuffix(".zoom.us")) && !excludedZoomHosts.contains(host) {
            let validPrefixes = ["/j/", "/wc/join/", "/s/", "/my/", "/w/"]
            if validPrefixes.contains(where: { pathLower.hasPrefix($0) }),
               path.count > 3 {
                return (.zoom, url)
            }
        }

        // 2. Google Meet join links (meet.google.com/abc-defg-hij or /lookup/...)
        if host == "meet.google.com" {
            let trimmed = pathLower.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if !trimmed.isEmpty, !["about", "new", "landing", "calling"].contains(trimmed) {
                return (.googleMeet, url)
            }
        }

        // 3. Microsoft Teams join links
        if host == "teams.microsoft.com" && (pathLower.hasPrefix("/l/meetup-join/") || pathLower.hasPrefix("/meet/")) {
            return (.teams, url)
        }
        if host == "teams.live.com" && pathLower.hasPrefix("/meet/") {
            return (.teams, url)
        }

        return nil
    }

    /// Converts an HTTPS Zoom `/j/<id>` (or `/s/<id>`, `/wc/join/<id>`) URL into a `zoommtg://`
    /// deep link so Zoom Workplace opens immediately without bouncing through a browser tab.
    static func zoomDirectURL(from url: URL) -> URL? {
        guard let host = url.host?.lowercased(),
              host == "zoom.us" || host.hasSuffix(".zoom.us"),
              !excludedZoomHosts.contains(host) else {
            return nil
        }
        let segments = url.path.split(separator: "/").map(String.init)
        let meetingID: String?
        if segments.count >= 2 && (segments[0].lowercased() == "j" || segments[0].lowercased() == "s") {
            meetingID = segments[1]
        } else if segments.count >= 3 && segments[0].lowercased() == "wc" && segments[1].lowercased() == "join" {
            meetingID = segments[2]
        } else {
            meetingID = nil
        }
        guard let id = meetingID, !id.isEmpty, id.allSatisfy(\.isNumber) else {
            return nil
        }

        var components = URLComponents()
        components.scheme = "zoommtg"
        components.host = host
        components.path = "/join"
        var items = [
            URLQueryItem(name: "action", value: "join"),
            URLQueryItem(name: "confno", value: id),
        ]
        if let queryItems = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
           let pwd = queryItems.first(where: { $0.name.lowercased() == "pwd" })?.value,
           !pwd.isEmpty {
            items.append(URLQueryItem(name: "pwd", value: pwd))
        }
        components.queryItems = items
        return components.url
    }

    @MainActor
    static func open(provider: CalendarMeetingProvider, url: URL) {
        switch provider {
        case .zoom:
            if let direct = zoomDirectURL(from: url),
               NSWorkspace.shared.urlForApplication(toOpen: direct) != nil {
                NSWorkspace.shared.open(direct)
            } else {
                NSWorkspace.shared.open(url)
            }
        case .googleMeet, .teams:
            if let chromeURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.google.Chrome") {
                NSWorkspace.shared.open(
                    [url],
                    withApplicationAt: chromeURL,
                    configuration: NSWorkspace.OpenConfiguration()
                )
            } else {
                NSWorkspace.shared.open(url)
            }
        }
    }

    private static func unwrapGoogleRedirect(_ url: URL) -> URL? {
        guard let host = url.host?.lowercased(),
              host == "www.google.com" || host == "google.com",
              url.path == "/url",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              let q = items.first(where: { $0.name == "q" })?.value,
              let inner = URL(string: q) else {
            return nil
        }
        return inner
    }
}

struct CalendarMeetingPlan: Equatable, Sendable {
    var dueNow: UpcomingCalendarMeeting?
    var nextWakeAt: Date?
}

/// Pure, deterministic scheduler for upcoming calendar meeting join prompts.
/// Pops 60s before start; keeps an already-shown prompt open until `endDate`; zero polling.
enum CalendarMeetingSchedulePlanner {
    static let defaultLeadTime: TimeInterval = 60
    static let defaultLateJoinGrace: TimeInterval = 180

    static func plan(
        events: [UpcomingCalendarMeeting],
        dismissedIDs: Set<String>,
        currentlyShownID: String?,
        now: Date,
        leadTime: TimeInterval = defaultLeadTime,
        lateJoinGrace: TimeInterval = defaultLateJoinGrace
    ) -> CalendarMeetingPlan {
        let sorted = events
            .filter { !dismissedIDs.contains($0.id) && $0.endDate > now }
            .sorted { lhs, rhs in
                if lhs.startDate != rhs.startDate { return lhs.startDate < rhs.startDate }
                return lhs.id < rhs.id
            }

        // If the currently shown prompt is still ongoing and not dismissed, keep it up until endDate.
        if let shownID = currentlyShownID,
           let stillOpen = sorted.first(where: { $0.id == shownID && $0.startDate.addingTimeInterval(-leadTime) <= now }) {
            let nextOtherTrigger = sorted
                .first(where: { $0.id != shownID && $0.startDate.addingTimeInterval(-leadTime) > now })?
                .startDate.addingTimeInterval(-leadTime)
            let wakeAt = [stillOpen.endDate, nextOtherTrigger].compactMap { $0 }.min()
            return CalendarMeetingPlan(dueNow: stillOpen, nextWakeAt: wakeAt)
        }

        // Otherwise, find the earliest event currently inside [startDate - leadTime, min(endDate, startDate + lateJoinGrace)).
        if let due = sorted.first(where: { event in
            let triggerAt = event.startDate.addingTimeInterval(-leadTime)
            let cutoff = min(event.endDate, event.startDate.addingTimeInterval(lateJoinGrace))
            return triggerAt <= now && now < cutoff
        }) {
            let nextOtherTrigger = sorted
                .first(where: { $0.id != due.id && $0.startDate.addingTimeInterval(-leadTime) > now })?
                .startDate.addingTimeInterval(-leadTime)
            let wakeAt = [due.endDate, nextOtherTrigger].compactMap { $0 }.min()
            return CalendarMeetingPlan(dueNow: due, nextWakeAt: wakeAt)
        }

        // No event due right now -> wake cleanly at the next event's (startDate - leadTime).
        let nextWake = sorted
            .map { $0.startDate.addingTimeInterval(-leadTime) }
            .first(where: { $0 > now })
        return CalendarMeetingPlan(dueNow: nil, nextWakeAt: nextWake)
    }
}

/// Event-driven macOS EventKit calendar watcher (all configured calendars including Google Calendar).
/// Zero polling: wakes only on EKEventStoreChanged, system wake/clock changes, and a single exact
/// one-shot timer scheduled for the next meeting's (startDate - 60s).
final class CalendarMeetingMonitor {
    private let log = Logger(subsystem: "com.andreyvit.Automation", category: "CalendarMonitor")
    private let queue = DispatchQueue(label: "Automation.CalendarMeetingMonitor", qos: .utility)
    private let callbackLock = NSLock()
    private var _onChange: ((UpcomingCalendarMeeting?) -> Void)?

    var onChange: ((UpcomingCalendarMeeting?) -> Void)? {
        get { callbackLock.lock(); defer { callbackLock.unlock() }; return _onChange }
        set { callbackLock.lock(); defer { callbackLock.unlock() }; _onChange = newValue }
    }

    private let store = EKEventStore()
    private let leadTime: TimeInterval
    private let nowProvider: () -> Date
    private var isRunning = false
    private var observers: [NSObjectProtocol] = []
    private var wakeTimer: DispatchSourceTimer?
    private var dismissedIDs: Set<String> = []
    private var lastEmitted: UpcomingCalendarMeeting?

    init(
        leadTime: TimeInterval = CalendarMeetingSchedulePlanner.defaultLeadTime,
        nowProvider: @escaping () -> Date = Date.init
    ) {
        self.leadTime = leadTime
        self.nowProvider = nowProvider
    }

    deinit {
        stopSync()
    }

    func start() {
        queue.async { [weak self] in
            self?.startLocked()
        }
    }

    func stop() {
        queue.async { [weak self] in
            self?.stopLocked()
        }
    }

    func dismiss(meetingID: String) {
        queue.async { [weak self] in
            guard let self else { return }
            self.dismissedIDs.insert(meetingID)
            if self.lastEmitted?.id == meetingID {
                self.emitIfChangedLocked(nil)
            }
            if self.isRunning {
                self.refreshLocked()
            }
        }
    }

    private func startLocked() {
        guard !isRunning else { return }
        isRunning = true

        let storeObs = NotificationCenter.default.addObserver(
            forName: .EKEventStoreChanged,
            object: store,
            queue: nil
        ) { [weak self] _ in
            self?.queue.async { [weak self] in self?.refreshLocked() }
        }
        let clockObs = NotificationCenter.default.addObserver(
            forName: .NSSystemClockDidChange,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.queue.async { [weak self] in self?.refreshLocked() }
        }
        let wakeObs = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.queue.async { [weak self] in self?.refreshLocked() }
        }
        observers = [storeObs, clockObs, wakeObs]
        refreshLocked()
    }

    private func stopLocked() {
        guard isRunning else { return }
        isRunning = false
        stopSync()
        lastEmitted = nil
    }

    private func stopSync() {
        wakeTimer?.cancel()
        wakeTimer = nil
        for obs in observers {
            NotificationCenter.default.removeObserver(obs)
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
        }
        observers.removeAll()
    }

    private func refreshLocked() {
        guard isRunning else { return }
        let now = nowProvider()
        let events = fetchUpcomingMeetingEvents(around: now)

        // Prune dismissed IDs from older events so the set stays tiny.
        let liveIDs = Set(events.map(\.id))
        dismissedIDs = dismissedIDs.intersection(liveIDs)

        let plan = CalendarMeetingSchedulePlanner.plan(
            events: events,
            dismissedIDs: dismissedIDs,
            currentlyShownID: lastEmitted?.id,
            now: now,
            leadTime: leadTime
        )

        emitIfChangedLocked(plan.dueNow)

        // Schedule one exact wake timer (capped at 6 hours so midnight/day rollovers stay fresh).
        let fallbackRefresh = now.addingTimeInterval(6 * 3600)
        let wakeDate = min(plan.nextWakeAt ?? fallbackRefresh, fallbackRefresh)
        scheduleWakeTimerLocked(for: wakeDate, now: now)
    }

    private func fetchUpcomingMeetingEvents(around now: Date) -> [UpcomingCalendarMeeting] {
        let status = EKEventStore.authorizationStatus(for: .event)
        guard status == .fullAccess else {
            return []
        }

        let calendars = store.calendars(for: .event)
        guard !calendars.isEmpty else { return [] }

        let windowStart = now.addingTimeInterval(-3600)
        let windowEnd = now.addingTimeInterval(24 * 3600)
        let predicate = store.predicateForEvents(withStart: windowStart, end: windowEnd, calendars: calendars)
        let ekEvents = store.events(matching: predicate)

        var upcoming: [UpcomingCalendarMeeting] = []
        var seenIDs = Set<String>()

        for event in ekEvents {
            guard !event.isAllDay,
                  event.status != .canceled,
                  let start = event.startDate,
                  let end = event.endDate,
                  end > now else {
                continue
            }
            if let selfAttendee = event.attendees?.first(where: { $0.isCurrentUser }),
               selfAttendee.participantStatus == .declined {
                continue
            }
            guard let extracted = CalendarMeetingURL.extract(
                url: event.url,
                location: event.location,
                notes: event.notes
            ) else {
                continue
            }
            let baseID = event.eventIdentifier ?? "\(event.title ?? "")"
            let occurrenceID = "\(baseID)@\(Int(start.timeIntervalSince1970))"
            guard seenIDs.insert(occurrenceID).inserted else { continue }

            let title = (event.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            upcoming.append(UpcomingCalendarMeeting(
                id: occurrenceID,
                title: title.isEmpty ? "Upcoming Meeting" : title,
                calendarName: event.calendar?.title ?? "",
                startDate: start,
                endDate: end,
                provider: extracted.provider,
                joinURL: extracted.url,
                invitees: CalendarParticipant.invitees(
                    attendees: (event.attendees ?? []).map(CalendarParticipant.snapshot),
                    organizer: event.organizer.map(CalendarParticipant.snapshot)
                )
            ))
        }
        return upcoming
    }

    private func scheduleWakeTimerLocked(for target: Date, now: Date) {
        wakeTimer?.cancel()
        let delay = max(1.0, target.timeIntervalSince(now))
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + delay, leeway: .seconds(1))
        timer.setEventHandler { [weak self] in
            self?.refreshLocked()
        }
        wakeTimer = timer
        timer.activate()
    }

    private func emitIfChangedLocked(_ next: UpcomingCalendarMeeting?) {
        guard lastEmitted != next else { return }
        lastEmitted = next
        if let next {
            log.notice("Upcoming calendar meeting due (\(next.provider.displayName, privacy: .public))")
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.callbackLock.lock()
            let handler = self._onChange
            self.callbackLock.unlock()
            handler?(next)
        }
    }
}
