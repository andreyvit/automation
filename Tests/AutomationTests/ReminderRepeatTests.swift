import EventKit
import XCTest
@testable import Automation

final class ReminderRepeatTests: XCTestCase {
    private let provider = MCPEventKitProvider()
    private let store = EKEventStore()
    private let monday = "2026-12-21T00:30:00+09:00"
    private let weekly: JSONValue = ["frequency": "weekly", "interval": 2, "daysOfWeek": [2, 4], "occurrenceCount": 5]

    private func assertError<T>(_ expected: String, _ expression: @autoclosure () throws -> T,
                                file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try expression(), file: file, line: line) { error in
            XCTAssertTrue(error.localizedDescription.contains(expected),
                          "Expected '\(expected)' in '\(error.localizedDescription)'", file: file, line: line)
        }
    }

    private func recurringReminder() throws -> EKReminder {
        let reminder = EKReminder(eventStore: store)
        try provider.setInitialSchedule(["dueDate": .string(monday), "recurrence": weekly], on: reminder)
        return reminder
    }

    func testWriteKeysAreActionSpecific() {
        let common = ["recurrenceRules", "repeat", "occurrenceCount", "endDate", "filterList", "filterPriority",
                      "filterRecurring", "filterLocationBased", "filterTags", "showCompleted", "search", "dueWithin"]
        for key in common + ["startDate", "addTags", "removeTags", "completed", "id"] {
            assertError(key, try MCPEventKitProvider.validateReminderArguments(["action": "create", "title": "Test", key: true]))
        }
        for key in common + ["subtasks"] {
            assertError(key, try MCPEventKitProvider.validateReminderArguments(["action": "update", "id": "test", key: true]))
        }
        for action in ["read", "delete"] {
            assertError("recurrence", try MCPEventKitProvider.validateReminderArguments([
                "action": .string(action), "id": "test", "recurrence": weekly,
            ]))
        }
    }

    func testNullRecurrenceIsOmittedForEveryAction() throws {
        let inputs: [[String: JSONValue]] = [
            ["action": "read", "filterRecurring": true, "endDate": "2026-12-21"],
            ["action": "create", "title": "Test", "subtasks": ["A"]],
            ["action": "update", "id": "test", "completed": true, "addTags": ["work"]],
            ["action": "delete", "id": "test"],
        ]
        for var args in inputs {
            let action = try MCPEventKitProvider.validateReminderArguments(args)
            args["recurrence"] = .null
            XCTAssertEqual(try MCPEventKitProvider.validateReminderArguments(args), action)
        }
        let reminder = EKReminder(eventStore: store)
        try provider.setInitialSchedule(["recurrence": .null], on: reminder)
        XCTAssertTrue(reminder.recurrenceRules?.isEmpty ?? true)
    }

    func testUpdateRejectsRecurrenceWithDuplicateWarning() {
        XCTAssertThrowsError(try MCPEventKitProvider.validateReminderArguments([
            "action": "update", "id": "test", "recurrence": weekly,
        ])) { error in
            XCTAssertEqual(error.localizedDescription, "Updating recurrence rules is not supported on existing reminders; do not create a duplicate reminder without deleting the original first.")
        }
    }

    func testSchemaRejectsUnknownKeysAndAcceptsNullRecurrence() throws {
        let tool = try XCTUnwrap(provider.tools.first { $0.name == "reminders_tasks" })
        let schema = try XCTUnwrap(tool.inputSchema.objectValue)
        XCTAssertEqual(schema["additionalProperties"], false)
        let recurrence = try XCTUnwrap(schema["properties"]?.objectValue?["recurrence"]?.objectValue)
        XCTAssertEqual(recurrence["type"], ["object", "null"])
        XCTAssertEqual(recurrence["additionalProperties"], false)
    }

    func testOffsetDeterminesFirstWeekdayAndComponents() throws {
        let tbilisi = try XCTUnwrap(TimeZone(identifier: "Asia/Tbilisi"))
        let due = try XCTUnwrap(EventKitDateParsing.parse(monday, timeZone: tbilisi))
        XCTAssertEqual(due.timeZone, TimeZone(secondsFromGMT: 9 * 3600))
        XCTAssertEqual(EventKitDateParsing.formatWallClock(due.date, timeZone: tbilisi), "2026-12-20 19:30:00")
        XCTAssertNoThrow(try ReminderRepeat.makeRule(["frequency": "weekly", "daysOfWeek": [2]], due: due))
        assertError("weekday 2", try ReminderRepeat.makeRule(["frequency": "weekly", "daysOfWeek": [1]], due: due))
        let reminder = try recurringReminder()
        XCTAssertEqual(reminder.dueDateComponents?.timeZone, due.timeZone)
        XCTAssertEqual(reminder.dueDateComponents?.hour, 0)
        XCTAssertEqual(reminder.startDateComponents, reminder.dueDateComponents)
    }

    func testLocalAndExplicitOffsets() throws {
        let tbilisi = try XCTUnwrap(TimeZone(identifier: "Asia/Tbilisi"))
        let local = try XCTUnwrap(EventKitDateParsing.parse("2026-12-21 00:30:00.123456", timeZone: tbilisi))
        XCTAssertNil(local.timeZone)
        XCTAssertEqual(local.components.timeZone, tbilisi)
        XCTAssertEqual(local.components.nanosecond, 123456000)
        let utc = try XCTUnwrap(EventKitDateParsing.parse("2026-12-20T20:30:00.123456Z"))
        let west = try XCTUnwrap(EventKitDateParsing.parse("2026-12-20T15:30:00.123456-05:00"))
        XCTAssertEqual(utc.timeZone, TimeZone(secondsFromGMT: 0))
        XCTAssertEqual(west.timeZone, TimeZone(secondsFromGMT: -5 * 3600))
        XCTAssertEqual(local.date, utc.date)
        XCTAssertEqual(west.date, utc.date)
        XCTAssertNil(EventKitDateParsing.parse("2026-12-21T00:30:00+09:60"))
    }

    func testEndComparesFractionalSecondsBeforeEventKitConversion() throws {
        let due = try XCTUnwrap(EventKitDateParsing.parse("2026-12-21T09:00:00.900Z"))
        assertError("on or after dueDate", try ReminderRepeat.makeRule([
            "frequency": "daily", "endDate": "2026-12-21T09:00:00.100Z",
        ], due: due))
        // EKRecurrenceEnd stores whole seconds. Validate the original instants before constructing it.
        XCTAssertEqual(due.components.nanosecond, 900_000_000)
        XCTAssertNoThrow(try ReminderRepeat.makeRule([
            "frequency": "daily", "endDate": "2026-12-21T10:00:00.900+01:00",
        ], due: due))
    }

    func testFrequenciesAndIntervals() throws {
        let due = try XCTUnwrap(EventKitDateParsing.parse(monday))
        let frequencies: [String: EKRecurrenceFrequency] = [
            "daily": .daily, "weekly": .weekly, "monthly": .monthly, "yearly": .yearly,
        ]
        for (name, frequency) in frequencies {
            let rule = try ReminderRepeat.makeRule(["frequency": .string(name), "interval": 3], due: due)
            XCTAssertEqual(rule.frequency, frequency)
            XCTAssertEqual(rule.interval, 3)
            XCTAssertNil(rule.recurrenceEnd)
        }
        let rule = try ReminderRepeat.makeRule(weekly, due: due)
        XCTAssertEqual(rule.interval, 2)
        XCTAssertEqual(rule.daysOfTheWeek?.map { $0.dayOfTheWeek.rawValue }, [2, 4])
        XCTAssertEqual(rule.recurrenceEnd?.occurrenceCount, 5)
    }

    func testInvalidRecurrenceExplainsField() throws {
        let due = try XCTUnwrap(EventKitDateParsing.parse(monday))
        let invalid: [(JSONValue, String)] = [
            ("weekly", "object"),
            (["frequency": "hourly"], "frequency"),
            (["frequency": "daily", "interval": 0], "interval"),
            (["frequency": "daily", "interval": 1.5], "interval"),
            (["frequency": "daily", "daysOfWeek": [2]], "weekly"),
            (["frequency": "weekly", "daysOfWeek": []], "array"),
            (["frequency": "weekly", "daysOfWeek": [2, 8]], "1 (Sunday)"),
            (["frequency": "weekly", "daysOfWeek": [0]], "1 (Sunday)"),
            (["frequency": "weekly", "daysOfWeek": [2, 2]], "duplicate"),
            (["frequency": "daily", "occurrenceCount": 0], "occurrenceCount"),
            (["frequency": "daily", "occurrenceCount": 5, "endDate": "2027-01-01 10:00"], "only one"),
            (["frequency": "daily", "endDate": "2027-01-01"], "date and time"),
            (["frequency": "daily", "endDate": "invalid"], "endDate"),
            (["frequency": "daily", "until": "2027-01-01"], "until"),
        ]
        for (value, reason) in invalid {
            assertError(reason, try ReminderRepeat.makeRule(value, due: due))
        }
        assertError("dueDate", try ReminderRepeat.makeRule(weekly, due: nil))
        for text in ["2026-12-21", "2026-12-21+09:00"] {
            assertError("dueDate", try ReminderRepeat.makeRule(weekly, due: EventKitDateParsing.parse(text)))
        }
    }

    func testTimedReadBackIncludesUTCAndWeeklyRule() throws {
        let reminder = try recurringReminder()
        let record = try XCTUnwrap(provider.mapReminder(reminder).objectValue)
        XCTAssertEqual(record["dueDate"], "2026-12-21 00:30:00")
        XCTAssertEqual(record["dueDateISO"], "2026-12-20T15:30:00.000Z")
        XCTAssertEqual(record["recurrenceRules"], .array([weekly]))
    }

    func testReadBackIncludesEndTimestampAndDefaultInterval() throws {
        let reminder = EKReminder(eventStore: store)
        try provider.setInitialSchedule([
            "dueDate": .string(monday), "recurrence": ["frequency": "monthly", "endDate": "2027-03-21T00:30:00+09:00"],
        ], on: reminder)
        let record = try XCTUnwrap(provider.mapReminder(reminder).objectValue)
        XCTAssertEqual(record["recurrenceRules"], [["frequency": "monthly", "interval": 1, "endDate": "2027-03-20T15:30:00.000Z"]])
    }

    func testOneOffReadBackAndIndependentStartDate() throws {
        let reminder = EKReminder(eventStore: store)
        try provider.setInitialSchedule(["dueDate": "2026-12-21", "recurrence": .null], on: reminder)
        let record = try XCTUnwrap(provider.mapReminder(reminder).objectValue)
        XCTAssertEqual(record["dueDate"], "2026-12-21")
        XCTAssertNil(record["dueDateISO"])
        XCTAssertNil(record["recurrenceRules"])
        try provider.applyReminderUpdate(["dueDate": .string(monday), "startDate": "2026-12-20T01:00-05:00"], to: reminder)
        XCTAssertEqual(reminder.startDateComponents?.timeZone, TimeZone(secondsFromGMT: -5 * 3600))
        XCTAssertEqual(provider.mapReminder(reminder).objectValue?["dueDateISO"], "2026-12-20T15:30:00.000Z")
        try provider.applyReminderUpdate(["dueDate": "", "startDate": ""], to: reminder)
        XCTAssertNil(reminder.dueDateComponents)
        XCTAssertNil(reminder.startDateComponents)
    }

    func testRescheduleValidatesWeekdayAndSyncsStart() throws {
        let reminder = EKReminder(eventStore: store)
        try provider.setInitialSchedule(["dueDate": "2026-12-21T09:00:00+04:00", "recurrence": weekly], on: reminder)
        let original = reminder.dueDateComponents
        for date in ["", "2026-12-23"] {
            assertError("dueDate", try provider.applyReminderUpdate(["dueDate": .string(date)], to: reminder))
        }
        assertError("weekday 3", try provider.applyReminderUpdate(["dueDate": "2026-12-22T00:30:00+09:00"], to: reminder))
        assertError("startDate", try provider.applyReminderUpdate(["startDate": "2027-01-01"], to: reminder))
        XCTAssertEqual(reminder.startDateComponents, original)
        XCTAssertEqual(reminder.dueDateComponents, original)
        try provider.applyReminderUpdate(["dueDate": "2026-12-23T00:30:00+09:00"], to: reminder)
        XCTAssertEqual(reminder.dueDateComponents?.day, 23)
        XCTAssertEqual(reminder.dueDateComponents?.timeZone, TimeZone(secondsFromGMT: 9 * 3600))
        XCTAssertEqual(reminder.startDateComponents, reminder.dueDateComponents)
        XCTAssertEqual(provider.mapReminder(reminder).objectValue?["recurrenceRules"], .array([weekly]))
    }

    func testRescheduleExistingAllDayRepeatToEarlierTimedDate() throws {
        let reminder = EKReminder(eventStore: store)
        reminder.dueDateComponents = EventKitDateParsing.parse("2026-12-23")?.components
        reminder.addRecurrenceRule(EKRecurrenceRule(recurrenceWith: .daily, interval: 1, end: nil))
        try provider.applyReminderUpdate(["dueDate": .string(monday)], to: reminder)
        XCTAssertEqual(reminder.startDateComponents, reminder.dueDateComponents)
        XCTAssertEqual(reminder.dueDateComponents?.timeZone, TimeZone(secondsFromGMT: 9 * 3600))
        XCTAssertEqual(reminder.recurrenceRules?.first?.frequency, .daily)
        XCTAssertEqual(provider.mapReminder(reminder).objectValue?["dueDateISO"], "2026-12-20T15:30:00.000Z")
    }

    func testTitleUpdatePreservesExistingStartAndRule() throws {
        let reminder = try recurringReminder()
        reminder.startDateComponents = EventKitDateParsing.parse("2026-12-07T00:30:00+09:00")?.components
        let start = reminder.startDateComponents
        let due = reminder.dueDateComponents
        try provider.applyReminderUpdate(["title": "New title", "recurrence": .null], to: reminder)
        XCTAssertEqual(reminder.title, "New title")
        XCTAssertEqual(reminder.startDateComponents, start)
        XCTAssertEqual(reminder.dueDateComponents, due)
        XCTAssertEqual(provider.mapReminder(reminder).objectValue?["recurrenceRules"], .array([weekly]))
    }
}
