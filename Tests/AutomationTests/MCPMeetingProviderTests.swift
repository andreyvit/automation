import Foundation
import os
import XCTest
@testable import Automation

final class MCPMeetingProviderTests: XCTestCase {
    private let fixedNow = Date(timeIntervalSince1970: 1_798_200_000)

    func testToolDefinitionIsReadOnlyAndAcceptsNoArguments() async {
        let provider = MCPMeetingProvider {
            MeetingStatusSnapshot(
                machine: "acrux",
                observedAt: self.fixedNow,
                detectorAvailable: true,
                detectorUnavailableReason: nil,
                detectedMeeting: nil,
                isRecording: false,
                recording: nil
            )
        }

        XCTAssertEqual(provider.scope, .meetings)
        XCTAssertEqual(provider.tools.map(\.name), ["meeting_status"])
        let def = try? XCTUnwrap(provider.tools.first)
        XCTAssertEqual(def?.annotations?.readOnlyHint, true)
        XCTAssertEqual(def?.annotations?.destructiveHint, false)
        XCTAssertEqual(def?.annotations?.idempotentHint, true)
        XCTAssertEqual(def?.annotations?.openWorldHint, false)

        let badArgs = await provider.callTool(name: "meeting_status", arguments: ["extra": true])
        XCTAssertTrue(badArgs.isError)
    }

    func testDetectorActiveOnlyReportsInMeeting() async throws {
        let detectedAt = fixedNow.addingTimeInterval(-300)
        let provider = MCPMeetingProvider {
            MeetingStatusSnapshot(
                machine: "acrux",
                observedAt: self.fixedNow,
                detectorAvailable: true,
                detectorUnavailableReason: nil,
                detectedMeeting: .init(
                    appName: "Zoom",
                    bundleIdentifier: "us.zoom.xos",
                    signal: "mic+power_assertion",
                    title: "Weekly Sync",
                    detectedAt: detectedAt
                ),
                isRecording: false,
                recording: nil
            )
        }

        let result = await provider.callTool(name: "meeting_status", arguments: [:])
        XCTAssertFalse(result.isError)
        let obj = try XCTUnwrap(result.structuredContent?.objectValue)
        XCTAssertEqual(obj["available"]?.boolValue, true)
        XCTAssertEqual(obj["status"]?.stringValue, "in_meeting")
        XCTAssertEqual(obj["inMeeting"]?.boolValue, true)
        XCTAssertEqual(obj["detectorAvailable"]?.boolValue, true)
        XCTAssertEqual(obj["detectorActive"]?.boolValue, true)
        XCTAssertEqual(obj["recordingActive"]?.boolValue, false)
        XCTAssertEqual(obj["sources"]?.arrayValue?.compactMap(\.stringValue), ["detector"])
        XCTAssertEqual(obj["machine"]?.stringValue, "acrux")
        XCTAssertEqual(obj["detectedMeeting"]?.objectValue?["appName"]?.stringValue, "Zoom")
        XCTAssertEqual(obj["detectedMeeting"]?.objectValue?["title"]?.stringValue, "Weekly Sync")
        XCTAssertNil(obj["recording"])
        XCTAssertNil(obj["unavailableReason"])
    }

    func testManualRecordingActiveWhenDetectorMissesCallReportsInMeeting() async throws {
        let startedAt = fixedNow.addingTimeInterval(-120)
        let provider = MCPMeetingProvider {
            MeetingStatusSnapshot(
                machine: "acrux",
                observedAt: self.fixedNow,
                detectorAvailable: true,
                detectorUnavailableReason: nil,
                detectedMeeting: nil,
                isRecording: true,
                recording: .init(
                    id: "rec-manual-1",
                    startedAt: startedAt,
                    appName: nil,
                    bundleIdentifier: nil,
                    title: "Ad-hoc call"
                )
            )
        }

        let result = await provider.callTool(name: "meeting_status", arguments: [:])
        XCTAssertFalse(result.isError)
        let obj = try XCTUnwrap(result.structuredContent?.objectValue)
        XCTAssertEqual(obj["available"]?.boolValue, true)
        XCTAssertEqual(obj["status"]?.stringValue, "in_meeting")
        XCTAssertEqual(obj["inMeeting"]?.boolValue, true)
        XCTAssertEqual(obj["detectorAvailable"]?.boolValue, true)
        XCTAssertEqual(obj["detectorActive"]?.boolValue, false)
        XCTAssertEqual(obj["recordingActive"]?.boolValue, true)
        XCTAssertEqual(obj["sources"]?.arrayValue?.compactMap(\.stringValue), ["recording"])
        XCTAssertNil(obj["detectedMeeting"])
        XCTAssertEqual(obj["recording"]?.objectValue?["id"]?.stringValue, "rec-manual-1")
        XCTAssertEqual(obj["recording"]?.objectValue?["title"]?.stringValue, "Ad-hoc call")
    }

    func testBothDetectorAndRecordingActiveReportsBothSources() async throws {
        let provider = MCPMeetingProvider {
            MeetingStatusSnapshot(
                machine: "acrux",
                observedAt: self.fixedNow,
                detectorAvailable: true,
                detectorUnavailableReason: nil,
                detectedMeeting: .init(
                    appName: "Google Chrome",
                    bundleIdentifier: "com.google.Chrome",
                    signal: "mic+power_assertion",
                    title: "Meet - Design Review",
                    detectedAt: self.fixedNow.addingTimeInterval(-60)
                ),
                isRecording: true,
                recording: .init(
                    id: "rec-both-1",
                    startedAt: self.fixedNow.addingTimeInterval(-50),
                    appName: "Google Chrome",
                    bundleIdentifier: "com.google.Chrome",
                    title: "Meet - Design Review"
                )
            )
        }

        let result = await provider.callTool(name: "meeting_status", arguments: [:])
        XCTAssertFalse(result.isError)
        let obj = try XCTUnwrap(result.structuredContent?.objectValue)
        XCTAssertEqual(obj["available"]?.boolValue, true)
        XCTAssertEqual(obj["status"]?.stringValue, "in_meeting")
        XCTAssertEqual(obj["inMeeting"]?.boolValue, true)
        XCTAssertEqual(obj["detectorActive"]?.boolValue, true)
        XCTAssertEqual(obj["recordingActive"]?.boolValue, true)
        XCTAssertEqual(obj["sources"]?.arrayValue?.compactMap(\.stringValue), ["detector", "recording"])
        XCTAssertNotNil(obj["detectedMeeting"])
        XCTAssertNotNil(obj["recording"])
    }

    func testNeitherActiveWhileDetectorAvailableReportsNotInMeeting() async throws {
        let provider = MCPMeetingProvider {
            MeetingStatusSnapshot(
                machine: "acrux",
                observedAt: self.fixedNow,
                detectorAvailable: true,
                detectorUnavailableReason: nil,
                detectedMeeting: nil,
                isRecording: false,
                recording: nil
            )
        }

        let result = await provider.callTool(name: "meeting_status", arguments: [:])
        XCTAssertFalse(result.isError)
        let obj = try XCTUnwrap(result.structuredContent?.objectValue)
        XCTAssertEqual(obj["available"]?.boolValue, true)
        XCTAssertEqual(obj["status"]?.stringValue, "not_in_meeting")
        XCTAssertEqual(obj["inMeeting"]?.boolValue, false)
        XCTAssertEqual(obj["detectorAvailable"]?.boolValue, true)
        XCTAssertEqual(obj["detectorActive"]?.boolValue, false)
        XCTAssertEqual(obj["recordingActive"]?.boolValue, false)
        XCTAssertEqual(obj["sources"]?.arrayValue?.compactMap(\.stringValue), [])
        XCTAssertNil(obj["unavailableReason"])
    }

    func testUnavailableDistinguishedFromFalse() async throws {
        let provider = MCPMeetingProvider {
            MeetingStatusSnapshot(
                machine: "acrux",
                observedAt: self.fixedNow,
                detectorAvailable: false,
                detectorUnavailableReason: "Meeting detector is not running.",
                detectedMeeting: nil,
                isRecording: false,
                recording: nil
            )
        }

        let result = await provider.callTool(name: "meeting_status", arguments: [:])
        XCTAssertFalse(result.isError)
        let obj = try XCTUnwrap(result.structuredContent?.objectValue)
        XCTAssertEqual(obj["available"]?.boolValue, false)
        XCTAssertEqual(obj["status"]?.stringValue, "unavailable")
        XCTAssertEqual(obj["inMeeting"], .null)
        XCTAssertNil(obj["inMeeting"]?.boolValue)
        XCTAssertEqual(obj["detectorAvailable"]?.boolValue, false)
        XCTAssertEqual(obj["detectorActive"]?.boolValue, false)
        XCTAssertEqual(obj["recordingActive"]?.boolValue, false)
        XCTAssertEqual(obj["unavailableReason"]?.stringValue, "Meeting detector is not running.")
        XCTAssertEqual(obj["detectorUnavailableReason"]?.stringValue, "Meeting detector is not running.")
        XCTAssertTrue(result.content.first?.contains("unavailable") == true)
    }

    func testManualRecordingStillReportsInMeetingEvenWhenDetectorUnavailable() async throws {
        let provider = MCPMeetingProvider {
            MeetingStatusSnapshot(
                machine: "acrux",
                observedAt: self.fixedNow,
                detectorAvailable: false,
                detectorUnavailableReason: "CoreAudio meeting process listener failed to subscribe.",
                detectedMeeting: nil,
                isRecording: true,
                recording: .init(id: "rec-manual-2", startedAt: self.fixedNow)
            )
        }

        let result = await provider.callTool(name: "meeting_status", arguments: [:])
        XCTAssertFalse(result.isError)
        let obj = try XCTUnwrap(result.structuredContent?.objectValue)
        XCTAssertEqual(obj["available"]?.boolValue, true)
        XCTAssertEqual(obj["status"]?.stringValue, "in_meeting")
        XCTAssertEqual(obj["inMeeting"]?.boolValue, true)
        XCTAssertEqual(obj["detectorAvailable"]?.boolValue, false)
        XCTAssertEqual(obj["detectorActive"]?.boolValue, false)
        XCTAssertEqual(obj["recordingActive"]?.boolValue, true)
        XCTAssertEqual(obj["sources"]?.arrayValue?.compactMap(\.stringValue), ["recording"])
        XCTAssertNil(obj["unavailableReason"])
        XCTAssertEqual(
            obj["detectorUnavailableReason"]?.stringValue,
            "CoreAudio meeting process listener failed to subscribe."
        )
    }

    @MainActor
    func testCoordinatorAndMonitorLifecycleEndToEnd() async throws {
        let signalLock = OSAllocatedUnfairLock<(audio: [AudioProcessSignal], power: [PowerAssertionSignal])>(
            initialState: ([], [])
        )
        let monitor = MeetingMonitor(
            confirmationCount: 1,
            minConfirmationInterval: 0,
            boundedPollInterval: 60,
            subscribeToSystemEvents: false,
            audioProcessesProvider: { signalLock.withLock { $0.audio } },
            powerAssertionsProvider: { signalLock.withLock { $0.power } },
            windowTitlesProvider: { _ in ["Zoom Meeting"] },
            safariRunningProvider: { false },
            resolveByPID: { _ in nil },
            resolveMainApp: { _ in ResolvedAppIdentity(bundleIdentifier: "us.zoom.xos", pid: 777, appName: "Zoom") },
            nowProvider: { self.fixedNow }
        )
        let store = MeetingStore()
        let coordinator = MeetingCoordinator(
            store: store,
            monitor: monitor,
            now: { self.fixedNow },
            showPromptPanel: false
        )
        defer { coordinator.stop() }

        // 1. Before start(): unavailable, NOT false.
        let beforeStart = coordinator.meetingStatusSnapshot(machine: "acrux")
        XCTAssertFalse(beforeStart.available)
        XCTAssertNil(beforeStart.inMeeting)
        XCTAssertEqual(beforeStart.status, "unavailable")

        // 2. Start monitor with idle signals -> available, not_in_meeting.
        coordinator.start(openRecordings: {})
        try await waitUntil { monitor.availability.isAvailable }
        let idle = coordinator.meetingStatusSnapshot(machine: "acrux")
        XCTAssertTrue(idle.available)
        XCTAssertEqual(idle.inMeeting, false)
        XCTAssertEqual(idle.status, "not_in_meeting")
        XCTAssertFalse(idle.detectorActive)
        XCTAssertFalse(idle.recordingActive)

        // 3. Detector active only (Zoom mic + power assertion).
        signalLock.withLock {
            $0.audio = [AudioProcessSignal(bundleIdentifier: "us.zoom.xos", pid: 777, isRunningInput: true)]
            $0.power = [PowerAssertionSignal(pid: 777, processName: "zoom.us", assertName: "Zoom Meeting", assertType: "PreventUserIdleDisplaySleep")]
        }
        monitor.evaluateNow()
        try await waitUntil { monitor.stateSnapshot.activeMeeting != nil }
        let detectorOnly = coordinator.meetingStatusSnapshot(machine: "acrux")
        XCTAssertTrue(detectorOnly.available)
        XCTAssertEqual(detectorOnly.inMeeting, true)
        XCTAssertEqual(detectorOnly.status, "in_meeting")
        XCTAssertTrue(detectorOnly.detectorActive)
        XCTAssertFalse(detectorOnly.recordingActive)
        XCTAssertEqual(detectorOnly.detectedMeeting?.appName, "Zoom")

        // 4. Both detector and recording active.
        store.isRecording = true
        store.recordingId = "rec-live-1"
        store.recordingStartedAt = fixedNow
        let both = coordinator.meetingStatusSnapshot(machine: "acrux")
        XCTAssertEqual(both.inMeeting, true)
        XCTAssertEqual(both.sources, ["detector", "recording"])

        // 5. Detector goes idle while manual recording remains active -> still in_meeting!
        signalLock.withLock {
            $0.audio = []
            $0.power = []
        }
        monitor.evaluateNow()
        try await waitUntil { monitor.stateSnapshot.activeMeeting == nil }
        let recordingOnly = coordinator.meetingStatusSnapshot(machine: "acrux")
        XCTAssertTrue(recordingOnly.available)
        XCTAssertEqual(recordingOnly.inMeeting, true)
        XCTAssertEqual(recordingOnly.status, "in_meeting")
        XCTAssertFalse(recordingOnly.detectorActive)
        XCTAssertTrue(recordingOnly.recordingActive)
        XCTAssertEqual(recordingOnly.sources, ["recording"])

        // 6. Stop coordinator while recording still flagged -> recording still proves in_meeting, detector unavailable.
        coordinator.stop()
        let stoppedWhileRecording = coordinator.meetingStatusSnapshot(machine: "acrux")
        XCTAssertTrue(stoppedWhileRecording.available)
        XCTAssertEqual(stoppedWhileRecording.inMeeting, true)
        XCTAssertFalse(stoppedWhileRecording.detectorAvailable)
        XCTAssertTrue(stoppedWhileRecording.recordingActive)

        // 7. Stop recording while detector is stopped -> unavailable (NOT false).
        store.isRecording = false
        store.recordingId = nil
        store.recordingStartedAt = nil
        let stoppedIdle = coordinator.meetingStatusSnapshot(machine: "acrux")
        XCTAssertFalse(stoppedIdle.available)
        XCTAssertNil(stoppedIdle.inMeeting)
        XCTAssertEqual(stoppedIdle.status, "unavailable")
    }

    func testHTTPServerRoutesMeetingStatusOnMCPAndMeetingsOnly() async throws {
        let meetingProvider = MCPMeetingProvider {
            MeetingStatusSnapshot(
                machine: "acrux",
                observedAt: self.fixedNow,
                detectorAvailable: true,
                detectorUnavailableReason: nil,
                detectedMeeting: nil,
                isRecording: true,
                recording: .init(id: "rec-http-1", startedAt: self.fixedNow)
            )
        }
        let eventsProvider = MCPEventKitProvider()
        let router = MCPRouter(providers: [eventsProvider, meetingProvider])
        let token = "meeting-status-test-token-12345"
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
        let base = "http://127.0.0.1:\(port)"
        let session = URLSession(configuration: .ephemeral)

        func postMCP(_ path: String, payload: JSONValue) async throws -> (Int, JSONValue?) {
            var req = URLRequest(url: URL(string: base + path)!)
            req.httpMethod = "POST"
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = Data(try JSONValue.encodeToString(payload).utf8)
            let (data, resp) = try await session.data(for: req)
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let json: JSONValue? = data.isEmpty ? nil : try JSONDecoder().decode(JSONValue.self, from: data)
            return (status, json)
        }

        // /mcp lists and calls meeting_status.
        let (listStatus, listBody) = try await postMCP("/mcp", payload: ["jsonrpc": "2.0", "id": 1, "method": "tools/list"])
        XCTAssertEqual(listStatus, 200)
        let mcpToolNames = listBody?.objectValue?["result"]?.objectValue?["tools"]?.arrayValue?
            .compactMap { $0.objectValue?["name"]?.stringValue } ?? []
        XCTAssertTrue(mcpToolNames.contains("meeting_status"))

        // /meetings lists only meeting_status.
        let (_, meetingsList) = try await postMCP("/meetings", payload: ["jsonrpc": "2.0", "id": 2, "method": "tools/list"])
        let scopedNames = meetingsList?.objectValue?["result"]?.objectValue?["tools"]?.arrayValue?
            .compactMap { $0.objectValue?["name"]?.stringValue } ?? []
        XCTAssertEqual(scopedNames, ["meeting_status"])

        // /apple-events does NOT expose meeting_status.
        let (_, eventsList) = try await postMCP("/apple-events", payload: ["jsonrpc": "2.0", "id": 3, "method": "tools/list"])
        let eventNames = eventsList?.objectValue?["result"]?.objectValue?["tools"]?.arrayValue?
            .compactMap { $0.objectValue?["name"]?.stringValue } ?? []
        XCTAssertFalse(eventNames.contains("meeting_status"))

        // Calling meeting_status over HTTP /mcp returns structuredContent.
        let (callStatus, callBody) = try await postMCP("/mcp", payload: [
            "jsonrpc": "2.0",
            "id": 4,
            "method": "tools/call",
            "params": ["name": "meeting_status", "arguments": [:]],
        ])
        XCTAssertEqual(callStatus, 200)
        let structured = callBody?.objectValue?["result"]?.objectValue?["structuredContent"]?.objectValue
        XCTAssertEqual(structured?["status"]?.stringValue, "in_meeting")
        XCTAssertEqual(structured?["inMeeting"]?.boolValue, true)
        XCTAssertEqual(structured?["recordingActive"]?.boolValue, true)
        XCTAssertEqual(structured?["detectorActive"]?.boolValue, false)
    }

    @MainActor
    private func waitUntil(timeout: TimeInterval = 2.0, condition: @escaping () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() >= deadline {
                XCTFail("Timed out waiting for condition")
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}
