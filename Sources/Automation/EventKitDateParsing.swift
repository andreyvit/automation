import Foundation

/// Strict date/time parsing, formatting, and range filtering for Calendar and Reminders MCP tools.
enum EventKitDateParsing {
    struct ParsedInput: Equatable, Sendable {
        var date: Date
        var isDateOnly: Bool
        var components: DateComponents
    }

    static let defaultReadWindowDays = 14

    private static let dateOnlyRegex = try! NSRegularExpression(pattern: #"^(\d{4})-(\d{2})-(\d{2})$"#)
    private static let localDateTimeRegex = try! NSRegularExpression(
        pattern: #"^(\d{4})-(\d{2})-(\d{2})[ T](\d{2}):(\d{2})(?::(\d{2}))?(?:\.(\d{1,6}))?$"#
    )
    private static let tzDateTimeRegex = try! NSRegularExpression(
        pattern: #"^(\d{4})-(\d{2})-(\d{2})[ T](\d{2}):(\d{2})(?::(\d{2}))?(?:\.(\d{1,6}))?(Z|[+-]\d{2}:?\d{2})$"#,
        options: [.caseInsensitive]
    )
    private static let dateOnlyWithTzRegex = try! NSRegularExpression(
        pattern: #"^(\d{4})-(\d{2})-(\d{2})(Z|[+-]\d{2}:?\d{2})$"#,
        options: [.caseInsensitive]
    )

    /// Parses date-only (`YYYY-MM-DD`), local datetime (`YYYY-MM-DD HH:mm[:ss]`), or ISO 8601 with offset/`Z`.
    /// Rejects out-of-range calendar dates (e.g. `2025-02-30`).
    static func parse(_ raw: String, timeZone: TimeZone = .current) -> ParsedInput? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let fullRange = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone

        if let m = dateOnlyRegex.firstMatch(in: trimmed, range: fullRange),
           let y = intGroup(m, 1, in: trimmed),
           let mo = intGroup(m, 2, in: trimmed),
           let d = intGroup(m, 3, in: trimmed)
        {
            guard let date = exactDate(year: y, month: mo, day: d, hour: 0, minute: 0, second: 0, calendar: calendar) else {
                return nil
            }
            var comps = DateComponents()
            comps.calendar = calendar
            comps.timeZone = timeZone
            comps.year = y
            comps.month = mo
            comps.day = d
            return ParsedInput(date: date, isDateOnly: true, components: comps)
        }

        if let m = localDateTimeRegex.firstMatch(in: trimmed, range: fullRange),
           let y = intGroup(m, 1, in: trimmed),
           let mo = intGroup(m, 2, in: trimmed),
           let d = intGroup(m, 3, in: trimmed),
           let h = intGroup(m, 4, in: trimmed),
           let mi = intGroup(m, 5, in: trimmed)
        {
            let s = intGroup(m, 6, in: trimmed) ?? 0
            guard let date = exactDate(year: y, month: mo, day: d, hour: h, minute: mi, second: s, calendar: calendar) else {
                return nil
            }
            var comps = DateComponents()
            comps.calendar = calendar
            comps.timeZone = timeZone
            comps.year = y
            comps.month = mo
            comps.day = d
            comps.hour = h
            comps.minute = mi
            comps.second = s
            return ParsedInput(date: date, isDateOnly: false, components: comps)
        }

        if let m = dateOnlyWithTzRegex.firstMatch(in: trimmed, range: fullRange),
           let y = intGroup(m, 1, in: trimmed),
           let mo = intGroup(m, 2, in: trimmed),
           let d = intGroup(m, 3, in: trimmed),
           let tzStr = stringGroup(m, 4, in: trimmed),
           let parsedTZ = parseTimeZoneOffset(tzStr)
        {
            var tzCal = Calendar(identifier: .gregorian)
            tzCal.timeZone = parsedTZ
            guard let date = exactDate(year: y, month: mo, day: d, hour: 0, minute: 0, second: 0, calendar: tzCal) else {
                return nil
            }
            let localComps = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
            return ParsedInput(date: date, isDateOnly: true, components: localComps)
        }

        if let m = tzDateTimeRegex.firstMatch(in: trimmed, range: fullRange),
           let y = intGroup(m, 1, in: trimmed),
           let mo = intGroup(m, 2, in: trimmed),
           let d = intGroup(m, 3, in: trimmed),
           let h = intGroup(m, 4, in: trimmed),
           let mi = intGroup(m, 5, in: trimmed),
           let tzStr = stringGroup(m, 8, in: trimmed),
           let parsedTZ = parseTimeZoneOffset(tzStr)
        {
            let s = intGroup(m, 6, in: trimmed) ?? 0
            var tzCal = Calendar(identifier: .gregorian)
            tzCal.timeZone = parsedTZ
            guard let date = exactDate(year: y, month: mo, day: d, hour: h, minute: mi, second: s, calendar: tzCal) else {
                return nil
            }
            var localComps = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
            localComps.timeZone = timeZone
            return ParsedInput(date: date, isDateOnly: false, components: localComps)
        }

        return nil
    }

    static func formatWallClock(_ date: Date, timeZone: TimeZone = .current, dateOnly: Bool = false) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = dateOnly ? "yyyy-MM-dd" : "yyyy-MM-dd HH:mm:ss"
        return formatter.string(from: date)
    }

    static func formatDateComponents(_ components: DateComponents?) -> String? {
        guard let c = components, let y = c.year, let mo = c.month, let d = c.day else { return nil }
        if let h = c.hour, let mi = c.minute, h != NSDateComponentUndefined, mi != NSDateComponentUndefined {
            let s = (c.second != nil && c.second != NSDateComponentUndefined) ? c.second! : 0
            return String(format: "%04d-%02d-%02d %02d:%02d:%02d", y, mo, d, h, mi, s)
        }
        return String(format: "%04d-%02d-%02d", y, mo, d)
    }

    static func formatUTCISO8601(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    /// Resolves calendar query bounds, matching `calendarRepository.js` semantics:
    /// - Neither bound: `[today 00:00, today + 14 days 00:00)`
    /// - Date-only or non-midnight `endDate`: inclusive of that day (advances to next day 00:00)
    /// - Midnight `endDate` (e.g. `2026-05-02T00:00:00`): treated as exclusive bound.
    static func resolveCalendarReadRange(
        startDate: String?,
        endDate: String?,
        now: Date = Date(),
        calendar: Calendar = .current
    ) throws -> (start: Date, end: Date) {
        let todayStart = calendar.startOfDay(for: now)

        func parseBound(_ value: String, isEnd: Bool) throws -> Date {
            guard let parsed = parse(value, timeZone: calendar.timeZone) else {
                throw NSError(domain: "EventKitDateParsing", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: "Invalid date format: '\(value)'. Use YYYY-MM-DD, YYYY-MM-DD HH:mm:ss, or ISO 8601."
                ])
            }
            if !isEnd {
                return parsed.date
            }
            if parsed.isDateOnly {
                return calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: parsed.date)) ?? parsed.date
            }
            // Non-midnight end timestamps name a moment to include; keep exact timestamp if caller gave explicit time,
            // except midnight date-time stays exclusive.
            let comps = calendar.dateComponents([.hour, .minute, .second], from: parsed.date)
            if comps.hour == 0 && comps.minute == 0 && comps.second == 0 {
                return parsed.date
            }
            return parsed.date
        }

        if let s = startDate, let e = endDate {
            return (try parseBound(s, isEnd: false), try parseBound(e, isEnd: true))
        }
        if let s = startDate {
            let start = try parseBound(s, isEnd: false)
            let end = calendar.date(byAdding: .day, value: defaultReadWindowDays, to: start) ?? start.addingTimeInterval(Double(defaultReadWindowDays) * 86400)
            return (start, end)
        }
        if let e = endDate {
            let end = try parseBound(e, isEnd: true)
            let start = calendar.date(byAdding: .day, value: -defaultReadWindowDays, to: end) ?? end.addingTimeInterval(-Double(defaultReadWindowDays) * 86400)
            return (start, end)
        }
        let end = calendar.date(byAdding: .day, value: defaultReadWindowDays, to: todayStart) ?? todayStart.addingTimeInterval(Double(defaultReadWindowDays) * 86400)
        return (todayStart, end)
    }

    static func matchesDueWithin(
        dueDate: Date?,
        filter: String,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> Bool {
        if filter == "no-date" {
            return dueDate == nil
        }
        guard let dueDate else { return false }
        let today = calendar.startOfDay(for: now)
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: today)!
        let dayAfterTomorrow = calendar.date(byAdding: .day, value: 2, to: today)!
        let weekInterval = calendar.dateInterval(of: .weekOfYear, for: today)
        let weekStart = weekInterval?.start ?? today
        let weekEnd = weekInterval?.end ?? calendar.date(byAdding: .day, value: 7, to: weekStart)!

        switch filter {
        case "overdue":
            return dueDate < today
        case "today":
            return dueDate >= today && dueDate < tomorrow
        case "tomorrow":
            return dueDate >= tomorrow && dueDate < dayAfterTomorrow
        case "this-week":
            return dueDate >= weekStart && dueDate < weekEnd
        default:
            return true
        }
    }

    // MARK: - Private helpers

    private static func exactDate(
        year: Int,
        month: Int,
        day: Int,
        hour: Int,
        minute: Int,
        second: Int,
        calendar: Calendar
    ) -> Date? {
        guard (1...12).contains(month), (1...31).contains(day),
              (0...23).contains(hour), (0...59).contains(minute), (0...59).contains(second)
        else { return nil }
        var comps = DateComponents()
        comps.calendar = calendar
        comps.timeZone = calendar.timeZone
        comps.year = year
        comps.month = month
        comps.day = day
        comps.hour = hour
        comps.minute = minute
        comps.second = second
        guard let date = calendar.date(from: comps) else { return nil }
        let back = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        guard back.year == year, back.month == month, back.day == day,
              back.hour == hour, back.minute == minute, back.second == second
        else { return nil }
        return date
    }

    private static func parseTimeZoneOffset(_ raw: String) -> TimeZone? {
        let upper = raw.uppercased()
        if upper == "Z" { return TimeZone(secondsFromGMT: 0) }
        let sign = upper.hasPrefix("-") ? -1 : 1
        let digits = upper.dropFirst().replacingOccurrences(of: ":", with: "")
        guard digits.count == 4,
              let h = Int(digits.prefix(2)),
              let m = Int(digits.suffix(2)),
              (0...23).contains(h), (0...59).contains(m)
        else { return nil }
        return TimeZone(secondsFromGMT: sign * (h * 3600 + m * 60))
    }

    private static func stringGroup(_ match: NSTextCheckingResult, _ idx: Int, in text: String) -> String? {
        let range = match.range(at: idx)
        guard range.location != NSNotFound, let swiftRange = Range(range, in: text) else { return nil }
        return String(text[swiftRange])
    }

    private static func intGroup(_ match: NSTextCheckingResult, _ idx: Int, in text: String) -> Int? {
        stringGroup(match, idx, in: text).flatMap(Int.init)
    }
}
