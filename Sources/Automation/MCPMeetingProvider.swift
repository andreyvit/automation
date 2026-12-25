import Foundation

/// Thread-safe snapshot of Mac meeting detection and recording state exposed by `meeting_status`.
struct MeetingStatusSnapshot: Equatable, Sendable {
    struct ActiveMeetingInfo: Equatable, Sendable {
        var appName: String
        var bundleIdentifier: String
        var signal: String
        var title: String?
        var detectedAt: Date
    }

    struct RecordingInfo: Equatable, Sendable {
        var id: String?
        var startedAt: Date?
        var appName: String?
        var bundleIdentifier: String?
        var title: String?
    }

    var machine: String
    var observedAt: Date
    var detectorAvailable: Bool
    var detectorUnavailableReason: String?
    var detectedMeeting: ActiveMeetingInfo?
    var isRecording: Bool
    var recording: RecordingInfo?

    var detectorActive: Bool { detectorAvailable && detectedMeeting != nil }
    var recordingActive: Bool { isRecording }

    /// Status is available when either the detector is healthy OR an active recording
    /// already proves the user is in a meeting.
    var available: Bool {
        detectorAvailable || recordingActive
    }

    /// `true` when detector or recording is active; `false` only when detector is available
    /// and neither is active; `nil` when status cannot be determined.
    var inMeeting: Bool? {
        if detectorActive || recordingActive { return true }
        if detectorAvailable { return false }
        return nil
    }

    var status: String {
        switch inMeeting {
        case true: return "in_meeting"
        case false: return "not_in_meeting"
        case nil: return "unavailable"
        }
    }

    var sources: [String] {
        var result: [String] = []
        if detectorActive { result.append("detector") }
        if recordingActive { result.append("recording") }
        return result
    }

    var unavailableReason: String? {
        available ? nil : (detectorUnavailableReason ?? "Meeting detector is unavailable.")
    }

    func toJSON() -> JSONValue {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]

        var obj: [String: JSONValue] = [
            "available": .bool(available),
            "status": .string(status),
            "inMeeting": inMeeting.map { .bool($0) } ?? .null,
            "detectorAvailable": .bool(detectorAvailable),
            "detectorActive": .bool(detectorActive),
            "recordingActive": .bool(recordingActive),
            "sources": .array(sources.map { .string($0) }),
            "machine": .string(machine),
            "observedAt": .string(formatter.string(from: observedAt)),
        ]

        if let reason = unavailableReason {
            obj["unavailableReason"] = .string(reason)
        }
        if !detectorAvailable, let reason = detectorUnavailableReason {
            obj["detectorUnavailableReason"] = .string(reason)
        }

        if detectorActive, let meeting = detectedMeeting {
            var meetingObj: [String: JSONValue] = [
                "appName": .string(meeting.appName),
                "bundleIdentifier": .string(meeting.bundleIdentifier),
                "signal": .string(meeting.signal),
                "detectedAt": .string(formatter.string(from: meeting.detectedAt)),
            ]
            if let title = meeting.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
                meetingObj["title"] = .string(title)
            }
            obj["detectedMeeting"] = .object(meetingObj)
        }

        if recordingActive {
            var recObj: [String: JSONValue] = [:]
            if let id = recording?.id, !id.isEmpty {
                recObj["id"] = .string(id)
            }
            if let startedAt = recording?.startedAt {
                recObj["startedAt"] = .string(formatter.string(from: startedAt))
            }
            if let appName = recording?.appName, !appName.isEmpty {
                recObj["appName"] = .string(appName)
            }
            if let bundleIdentifier = recording?.bundleIdentifier, !bundleIdentifier.isEmpty {
                recObj["bundleIdentifier"] = .string(bundleIdentifier)
            }
            if let title = recording?.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
                recObj["title"] = .string(title)
            }
            obj["recording"] = .object(recObj)
        }

        return .object(obj)
    }

    func summaryText() -> String {
        switch inMeeting {
        case true:
            var parts: [String] = []
            if detectorActive, let meeting = detectedMeeting {
                parts.append("detector active (\(meeting.appName))")
            } else if !detectorAvailable {
                parts.append("detector unavailable")
            } else {
                parts.append("detector inactive")
            }
            parts.append(recordingActive ? "recording active" : "recording inactive")
            return "Meeting status on \(machine): in_meeting (\(parts.joined(separator: "; ")))."
        case false:
            return "Meeting status on \(machine): not_in_meeting (detector inactive; recording inactive)."
        case nil:
            let reason = unavailableReason ?? "Meeting detector is unavailable."
            return "Meeting status on \(machine): unavailable (\(reason)) Do not treat as not_in_meeting."
        }
    }
}

/// Read-only MCP tool provider exposing live Mac meeting detection and recording state.
final class MCPMeetingProvider: MCPToolProvider, Sendable {
    static let toolName = "meeting_status"

    let scope: MCPToolScope = .meetings

    let tools: [MCPToolDefinition] = [
        MCPToolDefinition(
            name: MCPMeetingProvider.toolName,
            description: "Read-only live meeting status for the Mac running this Automation instance. Returns inMeeting=true if either the meeting detector sees an active call OR a meeting recording is active (including manual recordings when the detector misses a call), inMeeting=false only when the detector is available and neither is active, and status='unavailable' (available=false, inMeeting=null) when status cannot be determined. Never treat unavailable as not in a meeting. Reports only the local Mac named in `machine`.",
            inputSchema: [
                "type": "object",
                "properties": .object([:]),
                "additionalProperties": false,
            ],
            annotations: MCPToolAnnotations(
                readOnlyHint: true,
                destructiveHint: false,
                idempotentHint: true,
                openWorldHint: false
            )
        ),
    ]

    private let snapshotProvider: @Sendable () async -> MeetingStatusSnapshot

    init(snapshotProvider: @escaping @Sendable () async -> MeetingStatusSnapshot) {
        self.snapshotProvider = snapshotProvider
    }

    func callTool(name: String, arguments: [String: JSONValue]) async -> MCPToolResult {
        guard name == Self.toolName else {
            return .error("Unknown tool: \(name)")
        }
        guard arguments.isEmpty else {
            return .error("\(Self.toolName) takes no arguments.")
        }

        let snapshot = await snapshotProvider()
        let structured = snapshot.toJSON()
        let serialized = (try? JSONValue.encodeToString(structured)) ?? "{}"
        return MCPToolResult(
            content: [snapshot.summaryText(), serialized],
            structuredContent: structured,
            isError: false
        )
    }
}
