import Foundation
import XCTest
@testable import Automation

final class MCPServerTests: XCTestCase {
    // MARK: - MachineProfile

    func testMachineResolutionSeedsDefaultsAndHonorsOverride() {
        let suite = "com.andreyvit.AutomationTests.machine.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let seeded = Machine.resolve(defaults: defaults, hostName: { "Flame.local" })
        XCTAssertEqual(seeded, .flame)
        XCTAssertEqual(defaults.string(forKey: Machine.defaultsKey), "flame")
        XCTAssertEqual(seeded.defaultMCPBindAddresses, ["127.0.0.1", "100.107.51.26"])

        defaults.set("acrux", forKey: Machine.defaultsKey)
        let overridden = Machine.resolve(defaults: defaults, hostName: { "Flame.local" })
        XCTAssertEqual(overridden, .acrux)
        XCTAssertEqual(overridden.defaultMCPBindAddresses, ["127.0.0.1"])
    }

    // MARK: - Config & Auth

    func testBindAddressValidationRejectsWildcards() {
        XCTAssertThrowsError(try MCPServerConfig.validateBindAddresses(["0.0.0.0"]))
        XCTAssertThrowsError(try MCPServerConfig.validateBindAddresses(["::"]))
        XCTAssertThrowsError(try MCPServerConfig.validateBindAddresses(["0:0:0:0:0:0:0:0"]))
        XCTAssertThrowsError(try MCPServerConfig.validateBindAddresses(["localhost"]))
        XCTAssertThrowsError(try MCPServerConfig.validateBindAddresses([]))
        XCTAssertThrowsError(try MCPServerConfig.validateBindAddresses(["127.0.0.1", "0.0.0.0"]))

        XCTAssertEqual(
            try MCPServerConfig.validateBindAddresses(["127.0.0.1", "100.107.51.26", "127.0.0.1"]),
            ["127.0.0.1", "100.107.51.26"]
        )
        XCTAssertEqual(
            try MCPServerConfig.validateBindAddresses(["::1"]),
            ["::1"]
        )
    }

    func testTokenCreationEnforces0600AndSeedsFromLegacyBridge() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("mcp-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let tokenURL = MCPServerConfig.defaultTokenFileURL(homeDirectory: tmp)
        let generated = try MCPServerConfig.loadOrCreateToken(at: tokenURL, homeDirectory: tmp)
        XCTAssertEqual(generated.count, 64)
        let attrs = try FileManager.default.attributesOfItem(atPath: tokenURL.path)
        XCTAssertEqual(attrs[.posixPermissions] as? Int, 0o600)

        // Second call returns the same token.
        let reloaded = try MCPServerConfig.loadOrCreateToken(at: tokenURL, homeDirectory: tmp)
        XCTAssertEqual(reloaded, generated)

        // Fresh home with legacy bridge token seeds from it without rotating.
        let tmp2 = FileManager.default.temporaryDirectory.appendingPathComponent("mcp-test-legacy-\(UUID().uuidString)")
        let legacyDir = tmp2.appendingPathComponent(".local/state/apple-mcp-bridge", isDirectory: true)
        try FileManager.default.createDirectory(at: legacyDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp2) }
        try "legacy-secret-token-123\n".write(to: legacyDir.appendingPathComponent("token"), atomically: true, encoding: .utf8)

        let migratedURL = MCPServerConfig.defaultTokenFileURL(homeDirectory: tmp2)
        let migrated = try MCPServerConfig.loadOrCreateToken(at: migratedURL, homeDirectory: tmp2)
        XCTAssertEqual(migrated, "legacy-secret-token-123")
        let migratedAttrs = try FileManager.default.attributesOfItem(atPath: migratedURL.path)
        XCTAssertEqual(migratedAttrs[.posixPermissions] as? Int, 0o600)
    }

    func testConstantTimeBearerAuth() {
        XCTAssertTrue(MCPServerConfig.isAuthorized(authorizationHeader: "Bearer abc123", expectedToken: "abc123"))
        XCTAssertTrue(MCPServerConfig.isAuthorized(authorizationHeader: "bearer abc123", expectedToken: "abc123"))
        XCTAssertFalse(MCPServerConfig.isAuthorized(authorizationHeader: nil, expectedToken: "abc123"))
        XCTAssertFalse(MCPServerConfig.isAuthorized(authorizationHeader: "Basic abc123", expectedToken: "abc123"))
        XCTAssertFalse(MCPServerConfig.isAuthorized(authorizationHeader: "Bearer abc124", expectedToken: "abc123"))
        XCTAssertFalse(MCPServerConfig.isAuthorized(authorizationHeader: "Bearer abc1234", expectedToken: "abc123"))
        XCTAssertFalse(MCPServerConfig.isAuthorized(authorizationHeader: "Bearer ", expectedToken: "abc123"))
    }

    // MARK: - Reminder Notes Format

    func testReminderTagsExtractionAndMutation() {
        let notes = "[#urgent] [#work] Follow up with #finance team"
        XCTAssertEqual(ReminderNotesFormat.extractTags(from: notes), ["urgent", "work", "finance"])
        XCTAssertTrue(ReminderNotesFormat.hasAllTags(["urgent", "work"], required: ["#WORK", "urgent"]))
        XCTAssertFalse(ReminderNotesFormat.hasAllTags(["urgent"], required: ["urgent", "missing"]))

        let added = ReminderNotesFormat.addTags(["personal", "work"], to: notes)
        XCTAssertEqual(ReminderNotesFormat.extractTags(from: added), ["urgent", "work", "finance", "personal"])

        let removed = ReminderNotesFormat.removeTags(["finance", "urgent"], from: added)
        XCTAssertEqual(ReminderNotesFormat.extractTags(from: removed), ["work", "personal"])
        XCTAssertTrue(removed.contains("Follow up with"))
    }

    func testReminderSubtasksRoundTripAndMutations() throws {
        let initial = ReminderNotesFormat.createSubtasks(from: ["Buy milk", "Send email"])
        XCTAssertEqual(initial.count, 2)
        let notes = ReminderNotesFormat.combineSubtasks(initial, with: "[#home]\nWeekly errands")

        // Tags inside notes must still parse cleanly without subtask noise.
        XCTAssertEqual(ReminderNotesFormat.extractTags(from: notes), ["home"])
        let parsed = ReminderNotesFormat.parseSubtasks(from: notes)
        XCTAssertEqual(parsed, initial)

        let toggled = try ReminderNotesFormat.toggleSubtask(id: initial[0].id, in: notes)
        XCTAssertTrue(toggled.subtask.isCompleted)
        let progress = ReminderNotesFormat.progress(for: ReminderNotesFormat.parseSubtasks(from: toggled.notes))
        XCTAssertEqual(progress, ReminderSubtaskProgress(completed: 1, total: 2, percentage: 50))

        let updated = try ReminderNotesFormat.updateSubtask(id: initial[1].id, title: "Send invoice", isCompleted: nil, in: toggled.notes)
        XCTAssertEqual(updated.subtask.title, "Send invoice")

        let reordered = try ReminderNotesFormat.reorderSubtasks(order: [initial[1].id, initial[0].id], in: updated.notes)
        XCTAssertEqual(ReminderNotesFormat.parseSubtasks(from: reordered).map(\.id), [initial[1].id, initial[0].id])

        // Rebuilding notes on reminder update preserves subtasks and existing tags.
        let rebuilt = ReminderNotesFormat.rebuildNotesForUpdate(
            currentNotes: reordered,
            newNote: "Updated body",
            tags: nil,
            addTags: ["errand"],
            removeTags: nil
        )
        XCTAssertEqual(ReminderNotesFormat.extractTags(from: rebuilt), ["home", "errand"])
        XCTAssertTrue(rebuilt.contains("Updated body"))
        XCTAssertEqual(ReminderNotesFormat.parseSubtasks(from: rebuilt).count, 2)

        let deleted = try ReminderNotesFormat.removeSubtask(id: initial[0].id, from: rebuilt)
        XCTAssertEqual(ReminderNotesFormat.parseSubtasks(from: deleted).map(\.id), [initial[1].id])
    }

    // MARK: - Date Parsing & Filtering

    func testStrictDateParsingRejectsInvalidCalendarDates() {
        let tz = TimeZone(identifier: "Asia/Tbilisi")!
        XCTAssertNotNil(EventKitDateParsing.parse("2026-12-19", timeZone: tz))
        XCTAssertTrue(EventKitDateParsing.parse("2026-12-19", timeZone: tz)!.isDateOnly)
        XCTAssertNotNil(EventKitDateParsing.parse("2026-12-19 14:30:00", timeZone: tz))
        XCTAssertFalse(EventKitDateParsing.parse("2026-12-19 14:30:00", timeZone: tz)!.isDateOnly)
        XCTAssertNotNil(EventKitDateParsing.parse("2026-12-19T10:30:00Z", timeZone: tz))
        XCTAssertNotNil(EventKitDateParsing.parse("2026-12-19T14:30:00+04:00", timeZone: tz))

        // Invalid calendar dates must not roll over silently.
        XCTAssertNil(EventKitDateParsing.parse("2025-02-30", timeZone: tz))
        XCTAssertNil(EventKitDateParsing.parse("2026-13-01", timeZone: tz))
        XCTAssertNil(EventKitDateParsing.parse("not-a-date", timeZone: tz))
    }

    func testCalendarReadRangeBounds() throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = EventKitDateParsing.parse("2026-12-19T12:00:00Z", timeZone: cal.timeZone)!.date

        // Date-only endDate is inclusive (advances to next day midnight).
        let range = try EventKitDateParsing.resolveCalendarReadRange(
            startDate: "2026-12-19",
            endDate: "2026-12-20",
            now: now,
            calendar: cal
        )
        XCTAssertEqual(EventKitDateParsing.formatWallClock(range.start, timeZone: cal.timeZone), "2026-12-19 00:00:00")
        XCTAssertEqual(EventKitDateParsing.formatWallClock(range.end, timeZone: cal.timeZone), "2026-12-21 00:00:00")

        // Explicit midnight endDate remains exclusive.
        let exclusive = try EventKitDateParsing.resolveCalendarReadRange(
            startDate: "2026-12-19",
            endDate: "2026-12-20 00:00:00",
            now: now,
            calendar: cal
        )
        XCTAssertEqual(EventKitDateParsing.formatWallClock(exclusive.end, timeZone: cal.timeZone), "2026-12-20 00:00:00")
    }

    func testDueWithinFiltering() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = EventKitDateParsing.parse("2026-12-19T12:00:00Z", timeZone: cal.timeZone)!.date
        let yesterday = EventKitDateParsing.parse("2026-12-18T10:00:00Z", timeZone: cal.timeZone)!.date
        let today = EventKitDateParsing.parse("2026-12-19T18:00:00Z", timeZone: cal.timeZone)!.date
        let tomorrow = EventKitDateParsing.parse("2026-12-20T09:00:00Z", timeZone: cal.timeZone)!.date

        XCTAssertTrue(EventKitDateParsing.matchesDueWithin(dueDate: nil, filter: "no-date", now: now, calendar: cal))
        XCTAssertFalse(EventKitDateParsing.matchesDueWithin(dueDate: today, filter: "no-date", now: now, calendar: cal))
        XCTAssertTrue(EventKitDateParsing.matchesDueWithin(dueDate: yesterday, filter: "overdue", now: now, calendar: cal))
        XCTAssertTrue(EventKitDateParsing.matchesDueWithin(dueDate: today, filter: "today", now: now, calendar: cal))
        XCTAssertTrue(EventKitDateParsing.matchesDueWithin(dueDate: tomorrow, filter: "tomorrow", now: now, calendar: cal))
    }

    // MARK: - Live Loopback HTTP Server & Scoped Routing

    private struct StubProvider: MCPToolProvider {
        let scope: MCPToolScope
        let tools: [MCPToolDefinition]

        func callTool(name: String, arguments: [String: JSONValue]) async -> MCPToolResult {
            .text("called:\(name):\(arguments["echo"]?.stringValue ?? "")")
        }
    }

    func testHTTPServerAuthRoutingAndJSONRPC() async throws {
        let eventsStub = StubProvider(scope: .appleEvents, tools: [
            MCPToolDefinition(name: "calendar_calendars", description: "cal", inputSchema: ["type": "object"], annotations: nil),
            MCPToolDefinition(name: "reminders_tasks", description: "rem", inputSchema: ["type": "object"], annotations: nil),
        ])
        let contactsStub = StubProvider(scope: .appleContacts, tools: [
            MCPToolDefinition(name: "contacts_search", description: "con", inputSchema: ["type": "object"], annotations: nil),
        ])
        let router = MCPRouter(providers: [eventsStub, contactsStub])
        let token = "test-secret-token-value-123456"
        let config = MCPServerConfig(
            machine: .acrux,
            port: 0,
            bindAddresses: ["127.0.0.1"],
            tokenFileURL: URL(fileURLWithPath: "/tmp/unused"),
            bearerToken: token
        )
        let server = MCPHTTPServer(config: config, router: router)
        try server.start()
        defer { server.stop() }

        let port = try XCTUnwrap(server.boundEndpoints.first?.port)
        XCTAssertGreaterThan(port, 0)
        let base = "http://127.0.0.1:\(port)"
        let session = URLSession(configuration: .ephemeral)

        // 1. Missing or wrong Bearer token returns 401 on every endpoint.
        for path in ["/health", "/mcp", "/apple-events", "/apple-contacts", "/unknown"] {
            var req = URLRequest(url: URL(string: base + path)!)
            req.httpMethod = path == "/health" ? "GET" : "POST"
            req.httpBody = path == "/health" ? nil : Data("{}".utf8)
            let (_, resp) = try await session.data(for: req)
            XCTAssertEqual((resp as? HTTPURLResponse)?.statusCode, 401, "Expected 401 without auth on \(path)")

            req.setValue("Bearer wrong-token", forHTTPHeaderField: "Authorization")
            let (_, resp2) = try await session.data(for: req)
            XCTAssertEqual((resp2 as? HTTPURLResponse)?.statusCode, 401, "Expected 401 with bad auth on \(path)")
        }

        // 2. Authorized GET /health returns ok + tools.
        var healthReq = URLRequest(url: URL(string: base + "/health")!)
        healthReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (healthData, healthResp) = try await session.data(for: healthReq)
        XCTAssertEqual((healthResp as? HTTPURLResponse)?.statusCode, 200)
        let healthJSON = try JSONDecoder().decode(JSONValue.self, from: healthData)
        XCTAssertEqual(healthJSON.objectValue?["ok"]?.boolValue, true)
        XCTAssertEqual(healthJSON.objectValue?["machine"]?.stringValue, "acrux")

        // 3. Initialize + notifications/initialized + tools/list scoping.
        func postMCP(_ path: String, payload: JSONValue) async throws -> (Int, JSONValue?) {
            var req = URLRequest(url: URL(string: base + path)!)
            req.httpMethod = "POST"
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = Data(try JSONValue.encodeToString(payload).utf8)
            let (data, resp) = try await session.data(for: req)
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let json: JSONValue? = data.isEmpty ? .none : try JSONDecoder().decode(JSONValue.self, from: data)
            return (status, json)
        }

        let (initStatus, initBody) = try await postMCP("/mcp", payload: [
            "jsonrpc": "2.0",
            "id": 1,
            "method": "initialize",
            "params": ["protocolVersion": "2025-03-26"],
        ])
        XCTAssertEqual(initStatus, 200)
        XCTAssertEqual(initBody?.objectValue?["result"]?.objectValue?["protocolVersion"]?.stringValue, "2025-03-26")

        let (notifStatus, notifBody) = try await postMCP("/mcp", payload: [
            "jsonrpc": "2.0",
            "method": "notifications/initialized",
        ])
        XCTAssertEqual(notifStatus, 202)
        XCTAssertNil(notifBody)

        let (_, allToolsBody) = try await postMCP("/mcp", payload: ["jsonrpc": "2.0", "id": 2, "method": "tools/list"])
        let allNames = allToolsBody?.objectValue?["result"]?.objectValue?["tools"]?.arrayValue?
            .compactMap { $0.objectValue?["name"]?.stringValue } ?? []
        XCTAssertEqual(allNames, ["calendar_calendars", "reminders_tasks", "contacts_search"])

        let (_, eventsToolsBody) = try await postMCP("/apple-events", payload: ["jsonrpc": "2.0", "id": 3, "method": "tools/list"])
        let eventNames = eventsToolsBody?.objectValue?["result"]?.objectValue?["tools"]?.arrayValue?
            .compactMap { $0.objectValue?["name"]?.stringValue } ?? []
        XCTAssertEqual(eventNames, ["calendar_calendars", "reminders_tasks"])

        let (_, contactsToolsBody) = try await postMCP("/apple-contacts", payload: ["jsonrpc": "2.0", "id": 4, "method": "tools/list"])
        let contactNames = contactsToolsBody?.objectValue?["result"]?.objectValue?["tools"]?.arrayValue?
            .compactMap { $0.objectValue?["name"]?.stringValue } ?? []
        XCTAssertEqual(contactNames, ["contacts_search"])

        // 4. Scoped tools/call succeeds on matching route and rejects cross-scope tool.
        let (_, callOK) = try await postMCP("/apple-contacts", payload: [
            "jsonrpc": "2.0",
            "id": 5,
            "method": "tools/call",
            "params": ["name": "contacts_search", "arguments": ["echo": "hi"]],
        ])
        let text = callOK?.objectValue?["result"]?.objectValue?["content"]?.arrayValue?.first?.objectValue?["text"]?.stringValue
        XCTAssertEqual(text, "called:contacts_search:hi")

        let (_, callCrossScope) = try await postMCP("/apple-contacts", payload: [
            "jsonrpc": "2.0",
            "id": 6,
            "method": "tools/call",
            "params": ["name": "calendar_calendars", "arguments": [:]],
        ])
        XCTAssertEqual(callCrossScope?.objectValue?["error"]?.objectValue?["code"]?.intValue, -32602)
    }

    func testRealProvidersExposeExpectedToolCounts() {
        let events = MCPEventKitProvider()
        let contacts = MCPContactsProvider()
        XCTAssertEqual(
            events.tools.map(\.name),
            ["reminders_tasks", "reminders_lists", "reminders_subtasks", "calendar_events", "calendar_calendars"]
        )
        XCTAssertEqual(
            contacts.tools.map(\.name),
            ["contacts_search", "contacts_list", "contacts_get", "contacts_groups", "contacts_group_members", "contacts_create", "contacts_update", "contacts_delete"]
        )
    }
}
