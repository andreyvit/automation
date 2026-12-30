import EventKit
import Foundation

enum ReminderRepeat {
    private static func invalid(_ message: String) -> NSError {
        NSError(domain: "Automation.Reminders", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }

    private static func requireTimedDue(_ due: EventKitDateParsing.ParsedInput?) throws -> EventKitDateParsing.ParsedInput {
        guard let due, !due.isDateOnly else {
            throw invalid("A recurring reminder requires a dueDate with both date and time.")
        }
        return due
    }

    private static func checkWeekday(_ due: EventKitDateParsing.ParsedInput, days: [Int]) throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = due.timeZone ?? due.components.timeZone ?? .current
        let weekday = calendar.component(.weekday, from: due.date)
        guard days.contains(weekday) else {
            throw invalid("recurrence.daysOfWeek must include the dueDate weekday \(weekday) (Sunday=1 through Saturday=7).")
        }
    }

    static func rescheduledComponents(_ due: EventKitDateParsing.ParsedInput?, rules: [EKRecurrenceRule]) throws -> DateComponents {
        let due = try requireTimedDue(due)
        for rule in rules where rule.frequency == .weekly {
            if let days = rule.daysOfTheWeek, !days.isEmpty {
                try checkWeekday(due, days: days.map { $0.dayOfTheWeek.rawValue })
            }
        }
        return due.components
    }

    static func makeRule(_ value: JSONValue, due: EventKitDateParsing.ParsedInput?) throws -> EKRecurrenceRule {
        let due = try requireTimedDue(due)
        guard let fields = value.objectValue else { throw invalid("recurrence must be an object.") }
        let unknown = Set(fields.keys).subtracting(["frequency", "interval", "daysOfWeek", "occurrenceCount", "endDate"])
        if let key = unknown.min() { throw invalid("Unknown recurrence field '\(key)'.") }

        let frequency: EKRecurrenceFrequency
        switch fields["frequency"]?.stringValue {
        case "daily": frequency = .daily
        case "weekly": frequency = .weekly
        case "monthly": frequency = .monthly
        case "yearly": frequency = .yearly
        default: throw invalid("recurrence.frequency must be daily, weekly, monthly or yearly.")
        }
        guard case .int(let interval) = fields["interval"] ?? .int(1), (1...Int(Int32.max)).contains(interval) else {
            throw invalid("recurrence.interval must be an integer from 1 to \(Int32.max).")
        }

        var days: [EKRecurrenceDayOfWeek]?
        if let raw = fields["daysOfWeek"] {
            guard frequency == .weekly else { throw invalid("recurrence.daysOfWeek is only valid for weekly repeats.") }
            guard let items = raw.arrayValue, (1...7).contains(items.count) else {
                throw invalid("recurrence.daysOfWeek requires an array of 1 to 7 weekdays.")
            }
            let weekdays = try items.map { item -> EKWeekday in
                guard case .int(let number) = item, (1...7).contains(number),
                      let weekday = EKWeekday(rawValue: number) else {
                    throw invalid("Each recurrence.daysOfWeek entry must be an integer from 1 (Sunday) to 7 (Saturday).")
                }
                return weekday
            }
            guard Set(weekdays).count == weekdays.count else {
                throw invalid("recurrence.daysOfWeek must not contain duplicate weekdays.")
            }
            try checkWeekday(due, days: weekdays.map(\.rawValue))
            days = weekdays.map { EKRecurrenceDayOfWeek($0) }
        }

        var end: EKRecurrenceEnd?
        if let raw = fields["occurrenceCount"] {
            guard fields["endDate"] == nil else {
                throw invalid("Specify only one of recurrence.occurrenceCount and recurrence.endDate.")
            }
            guard case .int(let count) = raw, (1...Int(Int32.max)).contains(count) else {
                throw invalid("recurrence.occurrenceCount must be an integer from 1 to \(Int32.max).")
            }
            end = EKRecurrenceEnd(occurrenceCount: count)
        } else if let raw = fields["endDate"] {
            guard let text = raw.stringValue, let parsed = EventKitDateParsing.parse(text), !parsed.isDateOnly else {
                throw invalid("recurrence.endDate requires a valid timestamp with both date and time.")
            }
            guard parsed.date >= due.date else { throw invalid("recurrence.endDate must be on or after dueDate.") }
            end = EKRecurrenceEnd(end: parsed.date)
        }
        return EKRecurrenceRule(recurrenceWith: frequency, interval: interval, daysOfTheWeek: days,
            daysOfTheMonth: nil, monthsOfTheYear: nil, weeksOfTheYear: nil, daysOfTheYear: nil,
            setPositions: nil, end: end)
    }
}
