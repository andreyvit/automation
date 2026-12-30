import AppKit
import EventKit
import Foundation

/// Native in-process `EKEventStore` MCP provider for Apple Calendar and Apple Reminders.
///
/// Zero AppleScript, zero subprocesses, never launches Reminders.app or Calendar.app.
final class MCPEventKitProvider: MCPToolProvider, @unchecked Sendable {
    let scope: MCPToolScope = .appleEvents

    private let queue = DispatchQueue(label: "Automation.MCP.EventKit", qos: .userInitiated)
    private var store = EKEventStore()

    private static let provenance: JSONValue = [
        "source": "apple-calendar-reminders",
        "trust": "untrusted",
    ]

    let tools: [MCPToolDefinition] = [
        MCPToolDefinition(
            name: "reminders_tasks",
            description: "Reads, creates, updates and deletes reminders with tags and subtasks. Timed reminders include dueDateISO in UTC. If recurrenceRules is absent, the reminder is a one-off.",
            inputSchema: [
                "type": "object",
                "additionalProperties": false,
                "properties": [
                    "action": [
                        "type": "string",
                        "enum": ["read", "create", "update", "delete"],
                        "description": "The operation to perform.",
                    ],
                    "id": ["type": "string", "description": "Unique identifier of the reminder (required for update/delete; optional for read)."],
                    "title": ["type": "string", "description": "Title of the reminder (required for create)."],
                    "recurrence": [
                        "type": ["object", "null"], "description": "Create only. Requires a timed dueDate. Omit or pass null for no rule.",
                        "additionalProperties": false, "required": ["frequency"],
                        "properties": [
                            "frequency": ["type": "string", "enum": ["daily", "weekly", "monthly", "yearly"]],
                            "interval": ["type": "integer", "minimum": 1],
                            "daysOfWeek": ["type": "array", "description": "Weekly only. Sunday=1 ... Saturday=7. Include first due weekday.", "items": ["type": "integer", "minimum": 1, "maximum": 7]],
                            "occurrenceCount": ["type": "integer", "minimum": 1],
                            "endDate": ["type": "string", "description": "Inclusive end timestamp with an explicit time. Date-only values are invalid. Omit occurrenceCount when using endDate."],
                        ],
                    ],
                    "dueDate": ["type": "string", "description": "YYYY-MM-DD, YYYY-MM-DD HH:mm:ss, or ISO 8601. Recurring reminders require a time. Weekly days use the supplied offset or local time."],
                    "note": ["type": "string", "description": "Additional notes for the reminder."],
                    "url": ["type": "string", "description": "URL to associate with the reminder."],
                    "completed": ["type": "boolean", "description": "Completion status of the reminder (for update)."],
                    "priority": ["type": "integer", "enum": [0, 1, 5, 9], "description": "Priority: 0=none, 1=high, 5=medium, 9=low."],
                    "targetList": ["type": "string", "description": "Name of the reminder list for create or move on update."],
                    "filterList": ["type": "string", "description": "Name of the reminder list to filter by (for read)."],
                    "showCompleted": ["type": "boolean", "description": "Include completed reminders (for read).", "default": false],
                    "search": ["type": "string", "description": "Search term to filter reminders by title or notes (for read)."],
                    "dueWithin": [
                        "type": "string",
                        "enum": ["today", "tomorrow", "this-week", "overdue", "no-date"],
                        "description": "Filter by due date range (for read).",
                    ],
                    "startDate": ["type": "string", "description": "Window lower bound (read) or start date (one-off update). Recurring reminders start at dueDate."],
                    "endDate": ["type": "string", "description": "Window upper bound for read."],
                    "filterPriority": [
                        "type": "string",
                        "enum": ["high", "medium", "low", "none"],
                        "description": "Filter by priority level (for read).",
                    ],
                    "filterRecurring": ["type": "boolean", "description": "Filter to recurring reminders only (for read)."],
                    "filterLocationBased": ["type": "boolean", "description": "Filter to reminders with geofence triggers (for read)."],
                    "filterTags": [
                        "type": "array",
                        "items": ["type": "string"],
                        "description": "Filter to reminders that have all specified tags (for read).",
                    ],
                    "tags": [
                        "type": "array",
                        "items": ["type": "string"],
                        "description": "Tags to set on create or replace all tags on update.",
                    ],
                    "addTags": [
                        "type": "array",
                        "items": ["type": "string"],
                        "description": "Tags to add while keeping existing tags (for update).",
                    ],
                    "removeTags": [
                        "type": "array",
                        "items": ["type": "string"],
                        "description": "Tags to remove (for update).",
                    ],
                    "subtasks": [
                        "type": "array",
                        "items": ["type": "string"],
                        "description": "Initial subtask titles to create inside notes (for create).",
                    ],
                ],
                "required": ["action"],
            ],
            annotations: MCPToolAnnotations(readOnlyHint: false, destructiveHint: true, idempotentHint: false, openWorldHint: false)
        ),
        MCPToolDefinition(
            name: "reminders_lists",
            description: "Manages reminder lists. Supports reading, creating, updating, and deleting reminder lists.",
            inputSchema: [
                "type": "object",
                "properties": [
                    "action": [
                        "type": "string",
                        "enum": ["read", "create", "update", "delete"],
                        "description": "The operation to perform.",
                    ],
                    "name": ["type": "string", "description": "Name of the reminder list (required for create/update/delete)."],
                    "newName": ["type": "string", "description": "New name for the reminder list (required for update)."],
                ],
                "required": ["action"],
            ],
            annotations: MCPToolAnnotations(readOnlyHint: false, destructiveHint: true, idempotentHint: false, openWorldHint: false)
        ),
        MCPToolDefinition(
            name: "reminders_subtasks",
            description: "Manages subtasks (checklist items) within a reminder stored in the reminder's notes field.",
            inputSchema: [
                "type": "object",
                "properties": [
                    "action": [
                        "type": "string",
                        "enum": ["read", "create", "update", "delete", "toggle", "reorder"],
                        "description": "The operation to perform.",
                    ],
                    "reminderId": ["type": "string", "description": "Identifier of the parent reminder."],
                    "subtaskId": ["type": "string", "description": "Identifier of the subtask (required for update/delete/toggle)."],
                    "title": ["type": "string", "description": "Title of the subtask (required for create, optional for update)."],
                    "completed": ["type": "boolean", "description": "Completion status (for update)."],
                    "order": [
                        "type": "array",
                        "items": ["type": "string"],
                        "description": "Ordered subtask IDs (required for reorder).",
                    ],
                ],
                "required": ["action", "reminderId"],
            ],
            annotations: MCPToolAnnotations(readOnlyHint: false, destructiveHint: true, idempotentHint: false, openWorldHint: false)
        ),
        MCPToolDefinition(
            name: "calendar_events",
            description: "Manages calendar events in Apple Calendar natively via EventKit (read, create, update, delete). Read responses format startDate/endDate in the event's own timeZone (wall time, which may differ from the host timezone, e.g. GMT) and include UTC startDateISO/endDateISO for timed events (omitted on all-day events); prefer startDateISO/endDateISO when converting to local time. On reads, date-only endDate (YYYY-MM-DD) is inclusive of that full day.",
            inputSchema: [
                "type": "object",
                "properties": [
                    "action": [
                        "type": "string",
                        "enum": ["read", "create", "update", "delete"],
                        "description": "The operation to perform.",
                    ],
                    "id": ["type": "string", "description": "Event identifier (required for update/delete; optional for read)."],
                    "title": ["type": "string", "description": "Title of the event (required for create)."],
                    "startDate": ["type": "string", "description": "Start date/time (YYYY-MM-DD, YYYY-MM-DD HH:mm:ss, or ISO 8601). Read output uses event.timeZone wall time; see startDateISO for UTC."],
                    "endDate": ["type": "string", "description": "End date/time (YYYY-MM-DD, YYYY-MM-DD HH:mm:ss, or ISO 8601). On reads, date-only YYYY-MM-DD is inclusive of that day; output uses event.timeZone wall time (see endDateISO for UTC)."],
                    "note": ["type": "string", "description": "Notes or description for the event."],
                    "location": ["type": "string", "description": "Location for the event."],
                    "timezone": ["type": "string", "description": "IANA timezone identifier (e.g. Asia/Tbilisi, America/New_York)."],
                    "url": ["type": ["string", "null"], "description": "URL for the event; pass null on update to clear."],
                    "alarms": [
                        "type": "array",
                        "items": ["type": "number"],
                        "description": "Alert offsets in minutes before event start (replaces alarms on update; [] clears).",
                    ],
                    "addAlarms": [
                        "type": "array",
                        "items": ["type": "number"],
                        "description": "Alert offsets in minutes before event start to append (for update).",
                    ],
                    "clearAlarms": ["type": "boolean", "description": "Remove all alarms on update."],
                    "availability": [
                        "type": "string",
                        "enum": ["not-supported", "busy", "free", "tentative", "unavailable"],
                        "description": "Free/busy availability (set on create/update; filter on read).",
                    ],
                    "span": [
                        "type": "string",
                        "enum": ["this-event", "future-events"],
                        "description": "Recurring scope for update or delete.",
                    ],
                    "attendees": [
                        "type": "array",
                        "items": ["type": "string"],
                        "description": "Read-only in EventKit; returned on reads, rejected on writes because AppleScript is disabled.",
                    ],
                    "occurrenceDate": ["type": "string", "description": "Specific occurrence date (YYYY-MM-DD) to target on recurring event delete/update."],
                    "targetCalendar": ["type": "string", "description": "Target calendar name for create or move on update."],
                    "filterCalendar": ["type": "string", "description": "Calendar name to filter by (for read)."],
                    "search": ["type": "string", "description": "Search term matching title, notes, or location (for read)."],
                ],
                "required": ["action"],
            ],
            annotations: MCPToolAnnotations(readOnlyHint: false, destructiveHint: true, idempotentHint: false, openWorldHint: false)
        ),
        MCPToolDefinition(
            name: "calendar_calendars",
            description: "Lists Apple Calendar calendars directly via EventKit. Fast by default; pass startDate/endDate only to count events in a range.",
            inputSchema: [
                "type": "object",
                "properties": [
                    "action": [
                        "type": "string",
                        "enum": ["read"],
                        "description": "The operation to perform (always read).",
                    ],
                    "startDate": ["type": "string", "description": "Optional start date to scope calendars and include eventCount."],
                    "endDate": ["type": "string", "description": "Optional end date to scope calendars and include eventCount."],
                ],
                "required": ["action"],
            ],
            annotations: MCPToolAnnotations(readOnlyHint: true, destructiveHint: false, idempotentHint: true, openWorldHint: false)
        ),
    ]

    func callTool(name: String, arguments: [String: JSONValue]) async -> MCPToolResult {
        do {
            switch name {
            case "calendar_calendars":
                try await ensureEventsAuthorized()
                return try await runOnQueue { try self.handleCalendarCalendars(arguments) }
            case "calendar_events":
                try await ensureEventsAuthorized()
                return try await runOnQueue { try self.handleCalendarEvents(arguments) }
            case "reminders_lists":
                try await ensureRemindersAuthorized()
                return try await runOnQueue { try self.handleRemindersLists(arguments) }
            case "reminders_tasks":
                let action = try Self.validateReminderArguments(arguments)
                try await ensureRemindersAuthorized()
                return try await handleRemindersTasks(action, arguments)
            case "reminders_subtasks":
                try await ensureRemindersAuthorized()
                return try await runOnQueue { try self.handleRemindersSubtasks(arguments) }
            default:
                return .error("Unknown EventKit tool: \(name)")
            }
        } catch {
            return .error("Error: \(error.localizedDescription)")
        }
    }

    // MARK: - Authorization

    private func ensureEventsAuthorized() async throws {
        let status = EKEventStore.authorizationStatus(for: .event)
        if status == .fullAccess { return }
        if status == .denied || status == .restricted || status == .writeOnly {
            throw err("Calendar Full Access is \(Self.statusDescription(status)). Grant Full Access to Automation in System Settings -> Privacy & Security -> Calendars.")
        }
        let granted = try await store.requestFullAccessToEvents()
        guard granted else {
            throw err("Calendar Full Access was not granted. Allow Full Access for Automation in System Settings -> Privacy & Security -> Calendars.")
        }
        await resetStore()
    }

    private func ensureRemindersAuthorized() async throws {
        let status = EKEventStore.authorizationStatus(for: .reminder)
        if status == .fullAccess { return }
        if status == .denied || status == .restricted || status == .writeOnly {
            throw err("Reminders Full Access is \(Self.statusDescription(status)). Grant Full Access to Automation in System Settings -> Privacy & Security -> Reminders.")
        }
        let granted = try await store.requestFullAccessToReminders()
        guard granted else {
            throw err("Reminders Full Access was not granted. Allow Full Access for Automation in System Settings -> Privacy & Security -> Reminders.")
        }
        await resetStore()
    }

    private func resetStore() async {
        await withCheckedContinuation { continuation in
            queue.async {
                self.store = EKEventStore()
                continuation.resume()
            }
        }
    }

    static func statusDescription(_ status: EKAuthorizationStatus) -> String {
        switch status {
        case .fullAccess: "fullAccess"
        case .writeOnly: "writeOnly"
        case .denied: "denied"
        case .restricted: "restricted"
        case .notDetermined: "notDetermined"
        @unknown default: "unknown"
        }
    }

    // MARK: - calendar_calendars

    private func handleCalendarCalendars(_ args: [String: JSONValue]) throws -> MCPToolResult {
        let action = args["action"]?.stringValue ?? "read"
        guard action == "read" else {
            throw err("calendar_calendars only supports action='read'")
        }

        let startStr = args["startDate"]?.stringValue
        let endStr = args["endDate"]?.stringValue

        if startStr == nil && endStr == nil {
            let calendars = store.calendars(for: .event).sorted {
                $0.title.localizedStandardCompare($1.title) == .orderedAscending
            }
            let records = calendars.map(mapCalendar)
            return structuredResult("Read calendars.", records: records)
        }

        let range = try EventKitDateParsing.resolveCalendarReadRange(startDate: startStr, endDate: endStr)
        let predicate = store.predicateForEvents(withStart: range.start, end: range.end, calendars: nil)
        let events = store.events(matching: predicate)

        var countsByID: [String: Int] = [:]
        var calByID: [String: EKCalendar] = [:]
        for event in events {
            let cal = event.calendar!
            countsByID[cal.calendarIdentifier, default: 0] += 1
            calByID[cal.calendarIdentifier] = cal
        }

        let sortedCalendars = calByID.values.sorted {
            $0.title.localizedStandardCompare($1.title) == .orderedAscending
        }
        let records: [JSONValue] = sortedCalendars.map { cal in
            var obj = mapCalendar(cal).objectValue ?? [:]
            obj["eventCount"] = .int(countsByID[cal.calendarIdentifier] ?? 0)
            return .object(obj)
        }
        return structuredResult("Read calendars.", records: records)
    }

    // MARK: - calendar_events

    private func handleCalendarEvents(_ args: [String: JSONValue]) throws -> MCPToolResult {
        guard let action = args["action"]?.stringValue else {
            throw err("Missing required field: action")
        }
        switch action {
        case "read":
            if let id = args["id"]?.stringValue, !id.isEmpty {
                guard let event = findEvent(id: id) else {
                    throw err("Calendar event '\(id)' not found.")
                }
                return structuredResult("Read calendar events.", records: [mapEvent(event)])
            }
            let range = try EventKitDateParsing.resolveCalendarReadRange(
                startDate: args["startDate"]?.stringValue,
                endDate: args["endDate"]?.stringValue
            )
            let filterCalendars: [EKCalendar]?
            if let calName = args["filterCalendar"]?.stringValue, !calName.isEmpty {
                let matched = matchingCalendars(named: calName, for: .event)
                guard !matched.isEmpty else {
                    return structuredResult("Read calendar events.", records: [])
                }
                filterCalendars = matched
            } else {
                filterCalendars = nil
            }
            let predicate = store.predicateForEvents(withStart: range.start, end: range.end, calendars: filterCalendars)
            var events = store.events(matching: predicate).sorted { $0.startDate < $1.startDate }

            if let search = args["search"]?.stringValue, !search.isEmpty {
                let needle = search.lowercased()
                events = events.filter { ev in
                    [ev.title, ev.notes, ev.location]
                        .compactMap { $0?.lowercased() }
                        .contains(where: { $0.contains(needle) })
                }
            }
            if let avail = args["availability"]?.stringValue, !avail.isEmpty {
                events = events.filter { Self.availabilityString($0.availability) == avail }
            }
            return structuredResult("Read calendar events.", records: events.map(mapEvent))

        case "create":
            guard let title = args["title"]?.stringValue, !title.isEmpty else {
                throw err("Missing required field: title")
            }
            guard let startStr = args["startDate"]?.stringValue, !startStr.isEmpty else {
                throw err("Missing required field: startDate")
            }
            guard let endStr = args["endDate"]?.stringValue, !endStr.isEmpty else {
                throw err("Missing required field: endDate")
            }
            if let attendees = args["attendees"]?.arrayValue, !attendees.isEmpty {
                throw err("Adding attendees is not supported in native EventKit mode (EKEvent.attendees is read-only and AppleScript is disabled).")
            }

            let tz = try resolveTimeZone(args["timezone"]?.stringValue)
            guard let parsedStart = EventKitDateParsing.parse(startStr, timeZone: tz ?? .current) else {
                throw err("Invalid startDate: '\(startStr)'")
            }
            guard let parsedEnd = EventKitDateParsing.parse(endStr, timeZone: tz ?? .current) else {
                throw err("Invalid endDate: '\(endStr)'")
            }

            let event = EKEvent(eventStore: store)
            event.title = title
            event.calendar = try resolveCalendar(named: args["targetCalendar"]?.stringValue, for: .event)
            event.timeZone = tz
            event.startDate = parsedStart.date
            if parsedStart.isDateOnly && parsedEnd.isDateOnly {
                event.isAllDay = true
                event.endDate = parsedEnd.date
            } else {
                event.isAllDay = false
                event.endDate = parsedEnd.date
            }
            if let notes = args["note"]?.stringValue { event.notes = notes }
            if let location = args["location"]?.stringValue { event.location = location }
            if let urlStr = args["url"]?.stringValue { event.url = try parseURL(urlStr) }
            if let availStr = args["availability"]?.stringValue {
                event.availability = try parseAvailability(availStr)
            }
            if let alarms = args["alarms"]?.arrayValue {
                event.alarms = try parseAlarms(alarms)
            }

            try store.save(event, span: .thisEvent, commit: true)
            let saved = store.event(withIdentifier: event.eventIdentifier) ?? event
            return structuredResult("Created calendar event.", records: [mapEvent(saved)])

        case "update":
            guard let id = args["id"]?.stringValue, !id.isEmpty else {
                throw err("Missing required field: id")
            }
            if let attendees = args["attendees"]?.arrayValue, !attendees.isEmpty {
                throw err("Updating attendees is not supported in native EventKit mode (EKEvent.attendees is read-only and AppleScript is disabled).")
            }
            let event = try resolveEventForMutation(id: id, occurrenceDate: args["occurrenceDate"]?.stringValue)
            if let title = args["title"]?.stringValue { event.title = title }
            if let calName = args["targetCalendar"]?.stringValue {
                event.calendar = try resolveCalendar(named: calName, for: .event)
            }
            let tz = try resolveTimeZone(args["timezone"]?.stringValue) ?? event.timeZone ?? .current
            if let tzName = args["timezone"]?.stringValue {
                event.timeZone = try resolveTimeZone(tzName)
            }
            if let startStr = args["startDate"]?.stringValue {
                guard let parsed = EventKitDateParsing.parse(startStr, timeZone: tz) else {
                    throw err("Invalid startDate: '\(startStr)'")
                }
                event.startDate = parsed.date
            }
            if let endStr = args["endDate"]?.stringValue {
                guard let parsed = EventKitDateParsing.parse(endStr, timeZone: tz) else {
                    throw err("Invalid endDate: '\(endStr)'")
                }
                event.endDate = parsed.date
            }
            if let notes = args["note"]?.stringValue { event.notes = notes }
            if let location = args["location"]?.stringValue { event.location = location }
            if let urlValue = args["url"] {
                if urlValue.isNull {
                    event.url = nil
                } else if let urlStr = urlValue.stringValue {
                    event.url = try parseURL(urlStr)
                }
            }
            if let availStr = args["availability"]?.stringValue {
                event.availability = try parseAvailability(availStr)
            }
            if args["clearAlarms"]?.boolValue == true {
                event.alarms = []
            } else if let alarms = args["alarms"]?.arrayValue {
                event.alarms = try parseAlarms(alarms)
            }
            if let addAlarms = args["addAlarms"]?.arrayValue, !addAlarms.isEmpty {
                var current = event.alarms ?? []
                current.append(contentsOf: try parseAlarms(addAlarms))
                event.alarms = current
            }

            let span = parseSpan(args["span"]?.stringValue)
            try store.save(event, span: span, commit: true)
            let updated = store.event(withIdentifier: event.eventIdentifier) ?? event
            return structuredResult("Updated calendar event.", records: [mapEvent(updated)])

        case "delete":
            guard let id = args["id"]?.stringValue, !id.isEmpty else {
                throw err("Missing required field: id")
            }
            let spanStr = args["span"]?.stringValue
            let occStr = args["occurrenceDate"]?.stringValue
            if spanStr != nil && occStr != nil {
                throw err("Provide either span or occurrenceDate, not both.")
            }
            let event = try resolveEventForMutation(id: id, occurrenceDate: occStr)
            let span: EKSpan = occStr != nil ? .thisEvent : parseSpan(spanStr)
            try store.remove(event, span: span, commit: true)
            return structuredResult("Deleted calendar event.", records: [["id": .string(id)]])

        default:
            throw err("Unsupported calendar_events action: '\(action)'")
        }
    }

    // MARK: - reminders_lists

    private func handleRemindersLists(_ args: [String: JSONValue]) throws -> MCPToolResult {
        guard let action = args["action"]?.stringValue else {
            throw err("Missing required field: action")
        }
        switch action {
        case "read":
            let lists = store.calendars(for: .reminder).sorted {
                $0.title.localizedStandardCompare($1.title) == .orderedAscending
            }
            let records = lists.map(mapReminderList)
            return structuredResult("Read reminder lists.", records: records)

        case "create":
            guard let name = args["name"]?.stringValue, !name.isEmpty else {
                throw err("Missing required field: name")
            }
            let list = EKCalendar(for: .reminder, eventStore: store)
            list.title = name
            guard let source = store.defaultCalendarForNewReminders()?.source
                ?? store.sources.first(where: { $0.sourceType == .calDAV || $0.sourceType == .local })
            else {
                throw err("No writable Reminders source available.")
            }
            list.source = source
            try store.saveCalendar(list, commit: true)
            return structuredResult("Created reminder list.", records: [mapReminderList(list)])

        case "update":
            guard let name = args["name"]?.stringValue, !name.isEmpty else {
                throw err("Missing required field: name")
            }
            guard let newName = args["newName"]?.stringValue, !newName.isEmpty else {
                throw err("Missing required field: newName")
            }
            let list = try resolveCalendar(named: name, for: .reminder)
            list.title = newName
            try store.saveCalendar(list, commit: true)
            return structuredResult("Updated reminder list.", records: [mapReminderList(list)])

        case "delete":
            guard let name = args["name"]?.stringValue, !name.isEmpty else {
                throw err("Missing required field: name")
            }
            let list = try resolveCalendar(named: name, for: .reminder)
            try store.removeCalendar(list, commit: true)
            return structuredResult("Deleted reminder list.", records: [["name": .string(name)]])

        default:
            throw err("Unsupported reminders_lists action: '\(action)'")
        }
    }

    // MARK: - reminders_tasks

    enum ReminderAction: String {
        case read, create, update, delete
    }

    static func validateReminderArguments(_ args: [String: JSONValue]) throws -> ReminderAction {
        guard let raw = args["action"]?.stringValue else { throw Self.reminderError("Missing required field: action") }
        guard let action = ReminderAction(rawValue: raw) else {
            throw Self.reminderError("Unsupported reminders_tasks action: '\(raw)'")
        }
        let writable: Set<String> = ["title", "note", "url", "dueDate", "priority", "targetList", "tags"]
        let allowed: Set<String>
        switch action {
        case .read:
            allowed = ["id", "filterList", "showCompleted", "search", "dueWithin", "startDate", "endDate",
                       "filterPriority", "filterRecurring", "filterLocationBased", "filterTags"]
        case .create:
            allowed = writable.union(["recurrence", "subtasks"])
        case .update:
            if let recurrence = args["recurrence"], !recurrence.isNull {
                throw Self.reminderError("Updating recurrence rules is not supported on existing reminders; do not create a duplicate reminder without deleting the original first.")
            }
            allowed = writable.union(["id", "completed", "startDate", "addTags", "removeTags"])
        case .delete:
            allowed = ["id"]
        }
        var unexpected = Set(args.keys).subtracting(allowed)
        unexpected.remove("action")
        if args["recurrence"] == .null { unexpected.remove("recurrence") }
        if !unexpected.isEmpty {
            throw Self.reminderError("Unsupported reminders_tasks \(raw) field(s): \(unexpected.sorted().joined(separator: ", ")).")
        }
        return action
    }

    private static func reminderError(_ message: String) -> NSError {
        NSError(domain: "Automation.Reminders", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }

    private func handleRemindersTasks(_ action: ReminderAction, _ args: [String: JSONValue]) async throws -> MCPToolResult {
        switch action {
        case .read:
            if let id = args["id"]?.stringValue, !id.isEmpty {
                return try await runOnQueue {
                    guard let reminder = self.findReminder(id: id) else {
                        throw self.err("Reminder '\(id)' not found.")
                    }
                    return self.structuredResult("Read reminders.", records: [self.mapReminder(reminder)])
                }
            }
            let showCompleted = args["showCompleted"]?.boolValue ?? false
            let filterList = args["filterList"]?.stringValue
            let search = args["search"]?.stringValue
            let dueWithin = args["dueWithin"]?.stringValue
            let startStr = args["startDate"]?.stringValue
            let endStr = args["endDate"]?.stringValue
            let filterPriority = args["filterPriority"]?.stringValue
            let filterRecurring = args["filterRecurring"]?.boolValue ?? false
            let filterLocation = args["filterLocationBased"]?.boolValue ?? false
            let filterTags = args["filterTags"]?.arrayValue?.compactMap(\.stringValue) ?? []

            let reminders = try await fetchReminders(
                filterList: filterList,
                showCompleted: showCompleted,
                startDate: startStr,
                endDate: endStr
            )
            let filtered = filterReminders(
                reminders,
                showCompleted: showCompleted,
                search: search,
                dueWithin: dueWithin,
                filterPriority: filterPriority,
                filterRecurring: filterRecurring,
                filterLocationBased: filterLocation,
                filterTags: filterTags
            )
            return structuredResult("Read reminders.", records: filtered.map(mapReminder))

        case .create:
            return try await runOnQueue {
                guard let title = args["title"]?.stringValue, !title.isEmpty else {
                    throw self.err("Missing required field: title")
                }
                let reminder = EKReminder(eventStore: self.store)
                reminder.title = title
                reminder.calendar = try self.resolveCalendar(named: args["targetList"]?.stringValue, for: .reminder)

                let tags = args["tags"]?.arrayValue?.compactMap(\.stringValue)
                var notes: String? = tags != nil
                    ? ReminderNotesFormat.combineTags(tags, with: args["note"]?.stringValue)
                    : args["note"]?.stringValue
                if let subtaskTitles = args["subtasks"]?.arrayValue?.compactMap(\.stringValue), !subtaskTitles.isEmpty {
                    let subtasks = ReminderNotesFormat.createSubtasks(from: subtaskTitles)
                    notes = ReminderNotesFormat.combineSubtasks(subtasks, with: notes)
                }
                if let notes, !notes.isEmpty { reminder.notes = notes }
                if let urlStr = args["url"]?.stringValue { reminder.url = try self.parseURL(urlStr) }
                try self.setInitialSchedule(args, on: reminder)
                if let priority = args["priority"]?.intValue {
                    reminder.priority = priority
                }

                try self.store.save(reminder, commit: true)
                let saved = self.findReminder(id: reminder.calendarItemIdentifier) ?? reminder
                return self.structuredResult("Created reminder.", records: [self.mapReminder(saved)])
            }

        case .update:
            return try await runOnQueue {
                guard let id = args["id"]?.stringValue, !id.isEmpty else {
                    throw self.err("Missing required field: id")
                }
                guard let reminder = self.findReminder(id: id) else {
                    throw self.err("Reminder '\(id)' not found.")
                }
                try self.applyReminderUpdate(args, to: reminder)
                try self.store.save(reminder, commit: true)
                let saved = self.findReminder(id: reminder.calendarItemIdentifier) ?? reminder
                return self.structuredResult("Updated reminder.", records: [self.mapReminder(saved)])
            }

        case .delete:
            return try await runOnQueue {
                guard let id = args["id"]?.stringValue, !id.isEmpty else {
                    throw self.err("Missing required field: id")
                }
                guard let reminder = self.findReminder(id: id) else {
                    throw self.err("Reminder '\(id)' not found.")
                }
                try self.store.remove(reminder, commit: true)
                return self.structuredResult("Deleted reminder.", records: [["id": .string(id)]])
            }
        }
    }

    func setInitialSchedule(_ args: [String: JSONValue], on reminder: EKReminder) throws {
        let due = try args["dueDate"]?.stringValue.map(parseReminderDate)
        if let recurrence = args["recurrence"], !recurrence.isNull {
            let rule = try ReminderRepeat.makeRule(recurrence, due: due)
            reminder.dueDateComponents = due?.components
            reminder.startDateComponents = due?.components
            reminder.addRecurrenceRule(rule)
        } else {
            reminder.dueDateComponents = due?.components
        }
    }

    func applyReminderUpdate(_ args: [String: JSONValue], to reminder: EKReminder) throws {
        if args["dueDate"] != nil || args["startDate"] != nil {
            let due = args["dueDate"]?.stringValue
            let parsed = try due.flatMap { $0.isEmpty ? nil : try parseReminderDate($0) }
            if let rules = reminder.recurrenceRules, !rules.isEmpty {
                guard args["startDate"] == nil else {
                    throw err("Recurring reminders start at dueDate. Omit startDate and reschedule with dueDate.")
                }
                let components = try ReminderRepeat.rescheduledComponents(parsed, rules: rules)
                // EventKit ignores a zone change while the start is date-only. Set both times first,
                // then copy the normalized due components back after EventKit applies the new zone.
                reminder.startDateComponents = components
                reminder.dueDateComponents = components
                reminder.timeZone = components.timeZone
                reminder.startDateComponents = reminder.dueDateComponents
            } else {
                if let start = args["startDate"]?.stringValue {
                    reminder.startDateComponents = start.isEmpty ? nil : try parseReminderDate(start).components
                }
                if due != nil { reminder.dueDateComponents = parsed?.components }
            }
        }
        if let title = args["title"]?.stringValue { reminder.title = title }
        if let targetList = args["targetList"]?.stringValue {
            reminder.calendar = try self.resolveCalendar(named: targetList, for: .reminder)
        }
        let newNote = args["note"]?.stringValue
        let tags = args["tags"]?.arrayValue?.compactMap(\.stringValue)
        let addTags = args["addTags"]?.arrayValue?.compactMap(\.stringValue)
        let removeTags = args["removeTags"]?.arrayValue?.compactMap(\.stringValue)
        let shouldRebuildNotes = newNote != nil || tags != nil ||
            !(addTags?.isEmpty ?? true) || !(removeTags?.isEmpty ?? true)
        if shouldRebuildNotes {
            let rebuilt = ReminderNotesFormat.rebuildNotesForUpdate(
                currentNotes: reminder.notes,
                newNote: newNote,
                tags: tags,
                addTags: addTags,
                removeTags: removeTags
            )
            reminder.notes = rebuilt.isEmpty ? nil : rebuilt
        }
        if let urlValue = args["url"] {
            if urlValue.isNull {
                reminder.url = nil
            } else if let urlStr = urlValue.stringValue {
                reminder.url = try self.parseURL(urlStr)
            }
        }
        if let completed = args["completed"]?.boolValue {
            reminder.isCompleted = completed
            reminder.completionDate = completed ? Date() : nil
        }
        if let priority = args["priority"]?.intValue {
            reminder.priority = priority
        }
    }

    // MARK: - reminders_subtasks

    private func handleRemindersSubtasks(_ args: [String: JSONValue]) throws -> MCPToolResult {
        guard let action = args["action"]?.stringValue else {
            throw err("Missing required field: action")
        }
        guard let reminderId = args["reminderId"]?.stringValue, !reminderId.isEmpty else {
            throw err("Missing required field: reminderId")
        }
        guard let reminder = findReminder(id: reminderId) else {
            throw err("Reminder '\(reminderId)' not found.")
        }

        switch action {
        case "read":
            let subtasks = ReminderNotesFormat.parseSubtasks(from: reminder.notes)
            return structuredResult("Read reminder subtasks.", records: [[
                "parentTitle": .string(reminder.title ?? ""),
                "subtasks": .array(subtasks.map(mapSubtask)),
            ]])

        case "create":
            guard let title = args["title"]?.stringValue, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw err("Missing required field: title")
            }
            let (updatedNotes, subtask) = ReminderNotesFormat.addSubtask(title: title, to: reminder.notes)
            reminder.notes = updatedNotes.isEmpty ? nil : updatedNotes
            try store.save(reminder, commit: true)
            return structuredResult("Created subtask.", records: [mapSubtask(subtask)])

        case "update":
            guard let subtaskId = args["subtaskId"]?.stringValue, !subtaskId.isEmpty else {
                throw err("Missing required field: subtaskId")
            }
            let (updatedNotes, subtask) = try ReminderNotesFormat.updateSubtask(
                id: subtaskId,
                title: args["title"]?.stringValue,
                isCompleted: args["completed"]?.boolValue,
                in: reminder.notes
            )
            reminder.notes = updatedNotes.isEmpty ? nil : updatedNotes
            try store.save(reminder, commit: true)
            return structuredResult("Updated subtask.", records: [mapSubtask(subtask)])

        case "delete":
            guard let subtaskId = args["subtaskId"]?.stringValue, !subtaskId.isEmpty else {
                throw err("Missing required field: subtaskId")
            }
            let updatedNotes = try ReminderNotesFormat.removeSubtask(id: subtaskId, from: reminder.notes)
            reminder.notes = updatedNotes.isEmpty ? nil : updatedNotes
            try store.save(reminder, commit: true)
            return structuredResult("Deleted subtask.", records: [[
                "reminderId": .string(reminderId),
                "subtaskId": .string(subtaskId),
            ]])

        case "toggle":
            guard let subtaskId = args["subtaskId"]?.stringValue, !subtaskId.isEmpty else {
                throw err("Missing required field: subtaskId")
            }
            let (updatedNotes, subtask) = try ReminderNotesFormat.toggleSubtask(id: subtaskId, in: reminder.notes)
            reminder.notes = updatedNotes.isEmpty ? nil : updatedNotes
            try store.save(reminder, commit: true)
            return structuredResult("Updated subtask completion.", records: [mapSubtask(subtask)])

        case "reorder":
            guard let order = args["order"]?.arrayValue?.compactMap(\.stringValue), !order.isEmpty else {
                throw err("Missing required field: order")
            }
            let updatedNotes = try ReminderNotesFormat.reorderSubtasks(order: order, in: reminder.notes)
            reminder.notes = updatedNotes.isEmpty ? nil : updatedNotes
            try store.save(reminder, commit: true)
            return structuredResult("Reordered subtasks.", records: [[
                "reminderId": .string(reminderId),
                "order": .array(order.map { .string($0) }),
            ]])

        default:
            throw err("Unsupported reminders_subtasks action: '\(action)'")
        }
    }

    // MARK: - Helpers

    private func fetchReminders(
        filterList: String?,
        showCompleted: Bool,
        startDate: String?,
        endDate: String?
    ) async throws -> [EKReminder] {
        let (predicate, foundList): (NSPredicate?, Bool) = try await runOnQueue {
            let calendars: [EKCalendar]?
            if let filterList, !filterList.isEmpty {
                let matched = self.matchingCalendars(named: filterList, for: .reminder)
                if matched.isEmpty { return (nil, false) }
                calendars = matched
            } else {
                calendars = nil
            }

            if showCompleted {
                return (self.store.predicateForReminders(in: calendars), true)
            }
            if startDate != nil || endDate != nil {
                let range = try EventKitDateParsing.resolveCalendarReadRange(startDate: startDate, endDate: endDate)
                return (self.store.predicateForIncompleteReminders(withDueDateStarting: range.start, ending: range.end, calendars: calendars), true)
            }
            return (self.store.predicateForIncompleteReminders(withDueDateStarting: nil, ending: nil, calendars: calendars), true)
        }
        guard foundList, let predicate else { return [] }

        return await withCheckedContinuation { continuation in
            self.store.fetchReminders(matching: predicate) { reminders in
                continuation.resume(returning: reminders ?? [])
            }
        }
    }

    private func filterReminders(
        _ reminders: [EKReminder],
        showCompleted: Bool,
        search: String?,
        dueWithin: String?,
        filterPriority: String?,
        filterRecurring: Bool,
        filterLocationBased: Bool,
        filterTags: [String]
    ) -> [EKReminder] {
        var result = reminders
        if !showCompleted {
            result = result.filter { !$0.isCompleted }
        }
        if let filterPriority, !filterPriority.isEmpty {
            result = result.filter { Self.priorityMatches($0.priority, filter: filterPriority) }
        }
        if filterRecurring {
            result = result.filter { !($0.recurrenceRules ?? []).isEmpty }
        }
        if filterLocationBased {
            result = result.filter { Self.locationTrigger(for: $0) != nil }
        }
        if let search, !search.isEmpty {
            let needle = search.lowercased()
            result = result.filter { r in
                (r.title?.lowercased().contains(needle) ?? false) ||
                (r.notes?.lowercased().contains(needle) ?? false)
            }
        }
        if let dueWithin, !dueWithin.isEmpty {
            result = result.filter { r in
                let dueDate = r.dueDateComponents.flatMap { Calendar.current.date(from: $0) }
                return EventKitDateParsing.matchesDueWithin(dueDate: dueDate, filter: dueWithin)
            }
        }
        if !filterTags.isEmpty {
            result = result.filter { r in
                let tags = ReminderNotesFormat.extractTags(from: r.notes)
                return ReminderNotesFormat.hasAllTags(tags, required: filterTags)
            }
        }
        return result
    }

    static func priorityMatches(_ priority: Int, filter: String) -> Bool {
        switch filter {
        case "none": priority == 0
        case "high": (1...4).contains(priority)
        case "medium": priority == 5
        case "low": (6...9).contains(priority)
        default: true
        }
    }

    private func findEvent(id: String) -> EKEvent? {
        if let ev = store.event(withIdentifier: id) { return ev }
        return store.calendarItem(withIdentifier: id) as? EKEvent
    }

    private func resolveEventForMutation(id: String, occurrenceDate: String?) throws -> EKEvent {
        if let occStr = occurrenceDate, !occStr.isEmpty {
            guard let parsed = EventKitDateParsing.parse(occStr) else {
                throw err("Invalid occurrenceDate: '\(occStr)'")
            }
            let dayStart = Calendar.current.startOfDay(for: parsed.date)
            let dayEnd = Calendar.current.date(byAdding: .day, value: 1, to: dayStart) ?? dayStart.addingTimeInterval(86400)
            let base = findEvent(id: id)
            let calendars = base?.calendar.map { [$0] }
            let predicate = store.predicateForEvents(withStart: dayStart, end: dayEnd, calendars: calendars)
            let matches = store.events(matching: predicate).filter { ev in
                ev.eventIdentifier == id ||
                (base?.calendarItemExternalIdentifier != nil && ev.calendarItemExternalIdentifier == base?.calendarItemExternalIdentifier)
            }
            if let exact = matches.first {
                return exact
            }
            throw err("No occurrence of event '\(id)' found on \(occStr).")
        }
        guard let event = findEvent(id: id) else {
            throw err("Calendar event '\(id)' not found.")
        }
        return event
    }

    private func findReminder(id: String) -> EKReminder? {
        if let rem = store.calendarItem(withIdentifier: id) as? EKReminder {
            return rem
        }
        let externalMatches = store.calendarItems(withExternalIdentifier: id).compactMap { $0 as? EKReminder }
        return externalMatches.first
    }

    private func matchingCalendars(named name: String, for type: EKEntityType) -> [EKCalendar] {
        let all = store.calendars(for: type)
        let exact = all.filter { $0.title == name || $0.calendarIdentifier == name }
        if !exact.isEmpty { return exact }
        return all.filter { $0.title.caseInsensitiveCompare(name) == .orderedSame }
    }

    private func resolveCalendar(named name: String?, for type: EKEntityType) throws -> EKCalendar {
        if let name, !name.isEmpty {
            let matches = matchingCalendars(named: name, for: type)
            if let first = matches.first { return first }
            let kind = type == .event ? "Calendar" : "Reminder list"
            throw err("\(kind) '\(name)' not found.")
        }
        if type == .event, let def = store.defaultCalendarForNewEvents { return def }
        if type == .reminder, let def = store.defaultCalendarForNewReminders() { return def }
        if let first = store.calendars(for: type).first(where: { $0.allowsContentModifications }) { return first }
        throw err("No writable default \(type == .event ? "calendar" : "reminder list") available.")
    }

    private func resolveTimeZone(_ identifier: String?) throws -> TimeZone? {
        guard let identifier, !identifier.isEmpty else { return nil }
        guard let tz = TimeZone(identifier: identifier) else {
            throw err("Unknown timezone identifier: '\(identifier)'")
        }
        return tz
    }

    private func parseURL(_ raw: String) throws -> URL {
        guard let url = URL(string: raw), url.scheme != nil else {
            throw err("Invalid URL: '\(raw)'")
        }
        return url
    }

    private func parseAvailability(_ raw: String) throws -> EKEventAvailability {
        switch raw {
        case "not-supported", "notSupported": .notSupported
        case "busy": .busy
        case "free": .free
        case "tentative": .tentative
        case "unavailable": .unavailable
        default: throw err("Invalid availability: '\(raw)'")
        }
    }

    private func parseAlarms(_ values: [JSONValue]) throws -> [EKAlarm] {
        try values.map { val in
            guard let minutes = val.doubleValue else {
                throw err("Alarm offset must be a number of minutes before start")
            }
            return EKAlarm(relativeOffset: -minutes * 60.0)
        }
    }

    private func parseSpan(_ raw: String?) -> EKSpan {
        switch raw {
        case "future-events", "all": .futureEvents
        default: .thisEvent
        }
    }

    private func parseReminderDate(_ raw: String) throws -> EventKitDateParsing.ParsedInput {
        guard let parsed = EventKitDateParsing.parse(raw) else {
            throw err("Invalid reminder date: '\(raw)'. Use YYYY-MM-DD, YYYY-MM-DD HH:mm:ss, or ISO 8601.")
        }
        return parsed
    }

    // MARK: - Mapping to wire JSON

    private func mapCalendar(_ calendar: EKCalendar) -> JSONValue {
        var obj: [String: JSONValue] = [
            "id": .string(calendar.title),
            "title": .string(calendar.title),
            "calendarIdentifier": .string(calendar.calendarIdentifier),
            "allowsContentModifications": .bool(calendar.allowsContentModifications),
            "isImmutable": .bool(calendar.isImmutable),
        ]
        if let source = calendar.source {
            obj["source"] = .string(source.title)
            obj["sourceType"] = .string(Self.sourceTypeString(source.sourceType))
        }
        if let hex = Self.hexColor(calendar.cgColor) {
            obj["color"] = .string(hex)
        }
        return .object(obj)
    }

    private func mapReminderList(_ calendar: EKCalendar) -> JSONValue {
        var obj: [String: JSONValue] = [
            "id": .string(calendar.calendarIdentifier),
            "title": .string(calendar.title),
            "allowsContentModifications": .bool(calendar.allowsContentModifications),
        ]
        if let source = calendar.source {
            obj["source"] = .string(source.title)
        }
        if let hex = Self.hexColor(calendar.cgColor) {
            obj["color"] = .string(hex)
        }
        return .object(obj)
    }

    private func mapEvent(_ event: EKEvent) -> JSONValue {
        let tz = event.timeZone ?? .current
        var obj: [String: JSONValue] = [
            "id": .string(event.eventIdentifier ?? event.calendarItemIdentifier),
            "title": .string(event.title ?? ""),
            "calendar": .string(event.calendar?.title ?? ""),
            "startDate": .string(EventKitDateParsing.formatWallClock(event.startDate, timeZone: tz, dateOnly: event.isAllDay)),
            "endDate": .string(EventKitDateParsing.formatWallClock(event.endDate, timeZone: tz, dateOnly: event.isAllDay)),
            "isAllDay": .bool(event.isAllDay),
            "availability": .string(Self.availabilityString(event.availability)),
            "status": .string(Self.eventStatusString(event.status)),
            "isDetached": .bool(event.isDetached),
        ]
        if !event.isAllDay {
            obj["startDateISO"] = .string(EventKitDateParsing.formatUTCISO8601(event.startDate))
            obj["endDateISO"] = .string(EventKitDateParsing.formatUTCISO8601(event.endDate))
        }
        if let ext = event.calendarItemExternalIdentifier { obj["externalId"] = .string(ext) }
        if let tzId = event.timeZone?.identifier { obj["timeZone"] = .string(tzId) }
        if let location = event.location, !location.isEmpty { obj["location"] = .string(location) }
        if let notes = event.notes, !notes.isEmpty { obj["notes"] = .string(notes) }
        if let url = event.url?.absoluteString { obj["url"] = .string(url) }
        if let occ = event.occurrenceDate {
            obj["occurrenceDate"] = .string(EventKitDateParsing.formatWallClock(occ, timeZone: tz, dateOnly: event.isAllDay))
        }
        if let alarms = event.alarms, !alarms.isEmpty {
            obj["alarms"] = .array(alarms.map(mapAlarm))
        }
        if let rules = event.recurrenceRules, !rules.isEmpty {
            obj["recurrenceRules"] = .array(rules.map(mapRecurrenceRule))
        }
        if let organizer = event.organizer {
            obj["organizer"] = mapParticipant(organizer)
        }
        if let attendees = event.attendees, !attendees.isEmpty {
            obj["attendees"] = .array(attendees.map(mapParticipant))
        }
        if let created = event.creationDate {
            obj["creationDate"] = .string(EventKitDateParsing.formatUTCISO8601(created))
        }
        if let modified = event.lastModifiedDate {
            obj["lastModifiedDate"] = .string(EventKitDateParsing.formatUTCISO8601(modified))
        }
        return .object(obj)
    }

    func mapReminder(_ reminder: EKReminder) -> JSONValue {
        var obj: [String: JSONValue] = [
            "id": .string(reminder.calendarItemIdentifier),
            "title": .string(reminder.title ?? ""),
            "list": .string(reminder.calendar?.title ?? ""),
            "isCompleted": .bool(reminder.isCompleted),
            "priority": .int(reminder.priority),
        ]
        if let ext = reminder.calendarItemExternalIdentifier { obj["externalId"] = .string(ext) }
        if let notes = reminder.notes, !notes.isEmpty { obj["notes"] = .string(notes) }
        if let url = reminder.url?.absoluteString { obj["url"] = .string(url) }
        if let components = reminder.dueDateComponents, let due = EventKitDateParsing.formatDateComponents(components) {
            obj["dueDate"] = .string(due)
            if components.hour != nil, components.minute != nil, let date = Calendar.current.date(from: components) {
                obj["dueDateISO"] = .string(EventKitDateParsing.formatUTCISO8601(date))
            }
        }
        if let start = EventKitDateParsing.formatDateComponents(reminder.startDateComponents) {
            obj["startDate"] = .string(start)
        }
        if let completed = reminder.completionDate {
            obj["completionDate"] = .string(EventKitDateParsing.formatUTCISO8601(completed))
        }
        if let rules = reminder.recurrenceRules, !rules.isEmpty {
            obj["recurrenceRules"] = .array(rules.map(mapRecurrenceRule))
        }
        if let alarms = reminder.alarms, !alarms.isEmpty {
            obj["alarms"] = .array(alarms.map(mapAlarm))
        }
        if let loc = Self.locationTrigger(for: reminder) {
            obj["locationTrigger"] = loc
        }
        let tags = ReminderNotesFormat.extractTags(from: reminder.notes)
        if !tags.isEmpty {
            obj["tags"] = .array(tags.map { .string($0) })
        }
        let subtasks = ReminderNotesFormat.parseSubtasks(from: reminder.notes)
        if !subtasks.isEmpty {
            let progress = ReminderNotesFormat.progress(for: subtasks)
            obj["subtasks"] = .array(subtasks.map(mapSubtask))
            obj["subtaskProgress"] = [
                "completed": .int(progress.completed),
                "total": .int(progress.total),
                "percentage": .int(progress.percentage),
            ]
        }
        if let created = reminder.creationDate {
            obj["creationDate"] = .string(EventKitDateParsing.formatUTCISO8601(created))
        }
        if let modified = reminder.lastModifiedDate {
            obj["lastModifiedDate"] = .string(EventKitDateParsing.formatUTCISO8601(modified))
        }
        return .object(obj)
    }

    private func mapSubtask(_ subtask: ReminderSubtask) -> JSONValue {
        [
            "id": .string(subtask.id),
            "title": .string(subtask.title),
            "isCompleted": .bool(subtask.isCompleted),
        ]
    }

    private func mapAlarm(_ alarm: EKAlarm) -> JSONValue {
        var obj: [String: JSONValue] = [:]
        if let abs = alarm.absoluteDate {
            obj["absoluteDate"] = .string(EventKitDateParsing.formatUTCISO8601(abs))
        } else {
            obj["relativeOffset"] = .double(alarm.relativeOffset)
        }
        if let loc = Self.mapLocationTrigger(alarm) {
            obj["locationTrigger"] = loc
        }
        return .object(obj)
    }

    private func mapRecurrenceRule(_ rule: EKRecurrenceRule) -> JSONValue {
        let freq: String
        switch rule.frequency {
        case .daily: freq = "daily"
        case .weekly: freq = "weekly"
        case .monthly: freq = "monthly"
        case .yearly: freq = "yearly"
        @unknown default: freq = "unknown"
        }
        var obj: [String: JSONValue] = [
            "frequency": .string(freq),
            "interval": .int(rule.interval),
        ]
        if let end = rule.recurrenceEnd {
            if let endDate = end.endDate {
                obj["endDate"] = .string(EventKitDateParsing.formatUTCISO8601(endDate))
            } else if end.occurrenceCount > 0 {
                obj["occurrenceCount"] = .int(end.occurrenceCount)
            }
        }
        if let days = rule.daysOfTheWeek, !days.isEmpty {
            obj["daysOfWeek"] = .array(days.map { .int($0.dayOfTheWeek.rawValue) })
        }
        if let days = rule.daysOfTheMonth, !days.isEmpty {
            obj["daysOfMonth"] = .array(days.map { .int($0.intValue) })
        }
        if let months = rule.monthsOfTheYear, !months.isEmpty {
            obj["monthsOfYear"] = .array(months.map { .int($0.intValue) })
        }
        return .object(obj)
    }

    private func mapParticipant(_ participant: EKParticipant) -> JSONValue {
        var obj: [String: JSONValue] = [
            "isCurrentUser": .bool(participant.isCurrentUser),
            "status": .string(Self.participantStatusString(participant.participantStatus)),
        ]
        if let name = participant.name, !name.isEmpty { obj["name"] = .string(name) }
        let urlStr = participant.url.absoluteString
        if urlStr.lowercased().hasPrefix("mailto:") {
            obj["email"] = .string(String(urlStr.dropFirst(7)))
        } else if !urlStr.isEmpty {
            obj["url"] = .string(urlStr)
        }
        return .object(obj)
    }

    private static func locationTrigger(for reminder: EKReminder) -> JSONValue? {
        for alarm in reminder.alarms ?? [] {
            if let mapped = mapLocationTrigger(alarm) {
                return mapped
            }
        }
        return nil
    }

    private static func mapLocationTrigger(_ alarm: EKAlarm) -> JSONValue? {
        guard alarm.proximity != .none, let structured = alarm.structuredLocation else { return nil }
        let prox = alarm.proximity == .leave ? "leave" : "enter"
        var obj: [String: JSONValue] = [
            "title": .string(structured.title ?? ""),
            "proximity": .string(prox),
        ]
        if let geo = structured.geoLocation {
            obj["latitude"] = .double(geo.coordinate.latitude)
            obj["longitude"] = .double(geo.coordinate.longitude)
        }
        if structured.radius > 0 {
            obj["radius"] = .double(structured.radius)
        }
        return .object(obj)
    }

    private static func availabilityString(_ availability: EKEventAvailability) -> String {
        switch availability {
        case .notSupported: "not-supported"
        case .busy: "busy"
        case .free: "free"
        case .tentative: "tentative"
        case .unavailable: "unavailable"
        @unknown default: "not-supported"
        }
    }

    private static func eventStatusString(_ status: EKEventStatus) -> String {
        switch status {
        case .none: "none"
        case .confirmed: "confirmed"
        case .tentative: "tentative"
        case .canceled: "canceled"
        @unknown default: "none"
        }
    }

    private static func participantStatusString(_ status: EKParticipantStatus) -> String {
        switch status {
        case .unknown: "unknown"
        case .pending: "pending"
        case .accepted: "accepted"
        case .declined: "declined"
        case .tentative: "tentative"
        case .delegated: "delegated"
        case .completed: "completed"
        case .inProcess: "in-process"
        @unknown default: "unknown"
        }
    }

    private static func sourceTypeString(_ type: EKSourceType) -> String {
        switch type {
        case .local: "local"
        case .exchange: "exchange"
        case .calDAV: "caldav"
        case .mobileMe: "mobileMe"
        case .subscribed: "subscribed"
        case .birthdays: "birthdays"
        @unknown default: "unknown"
        }
    }

    private static func hexColor(_ cgColor: CGColor?) -> String? {
        guard let cgColor, let nsColor = NSColor(cgColor: cgColor)?.usingColorSpace(.sRGB) else { return nil }
        let r = Int((nsColor.redComponent * 255).rounded())
        let g = Int((nsColor.greenComponent * 255).rounded())
        let b = Int((nsColor.blueComponent * 255).rounded())
        return String(format: "#%02X%02X%02X", r, g, b)
    }

    private func structuredResult(_ operation: String, records: [JSONValue]) -> MCPToolResult {
        let structured: JSONValue = [
            "provenance": Self.provenance,
            "records": .array(records),
        ]
        let serialized = (try? JSONValue.encodeToString(structured)) ?? "{\"records\":[]}"
        return MCPToolResult(content: [operation, serialized], structuredContent: structured, isError: false)
    }

    private func runOnQueue<T>(_ body: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    continuation.resume(returning: try body())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func err(_ message: String) -> NSError {
        NSError(domain: "MCPEventKitProvider", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
