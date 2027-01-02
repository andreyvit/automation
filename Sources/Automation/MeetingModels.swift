import Foundation
import SwiftUI

enum MeetingPaths {
    static let defaultMeProjectId = "4b2bed8a-3adb-4323-83e5-5b38794b6f6a"

    static var recordingsRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Transient/MeetingRecordings", isDirectory: true)
    }

    static var liveRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Automation/Live", isDirectory: true)
    }

    static var diagnosticsRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Automation/Diagnostics", isDirectory: true)
    }

    static var meRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs/Me", isDirectory: true)
    }

    static func makeRecordingFolder(startedAt: Date, root: URL = recordingsRoot,
                                    timeZone: TimeZone = .current,
                                    fileManager: FileManager = .default) -> URL {
        let yearFormatter = DateFormatter()
        yearFormatter.locale = Locale(identifier: "en_US_POSIX")
        yearFormatter.timeZone = timeZone
        yearFormatter.dateFormat = "yyyy"

        let stampFormatter = DateFormatter()
        stampFormatter.locale = Locale(identifier: "en_US_POSIX")
        stampFormatter.timeZone = timeZone
        stampFormatter.dateFormat = "yyyy-MM-dd-HHmmss"

        let yearDir = root.appendingPathComponent(yearFormatter.string(from: startedAt), isDirectory: true)
        let baseName = stampFormatter.string(from: startedAt)
        var candidate = yearDir.appendingPathComponent(baseName, isDirectory: true)
        var suffix = 2
        while fileManager.fileExists(atPath: candidate.path) {
            candidate = yearDir.appendingPathComponent("\(baseName)-\(suffix)", isDirectory: true)
            suffix += 1
        }
        return candidate
    }
}

enum MeetingStorage {
    static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    static func writeAtomicJSON<T: Encodable>(_ value: T, to url: URL, fileManager: FileManager = .default) throws {
        let dir = url.deletingLastPathComponent()
        try fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        let data = try encoder().encode(value)
        let temp = dir.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        try data.write(to: temp, options: .atomic)
        if fileManager.fileExists(atPath: url.path) {
            _ = try fileManager.replaceItemAt(url, withItemAt: temp)
        } else {
            try fileManager.moveItem(at: temp, to: url)
        }
    }

    static func readJSON<T: Decodable>(_ type: T.Type, from url: URL) throws -> T {
        let data = try Data(contentsOf: url)
        return try decoder().decode(type, from: data)
    }

    static func loadLatestRecordings(limit: Int = 100, root: URL = MeetingPaths.recordingsRoot,
                                     fileManager: FileManager = .default) -> [RecordingRecord] {
        guard limit > 0, fileManager.fileExists(atPath: root.path) else { return [] }
        guard let years = try? fileManager.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        ) else { return [] }

        let yearDirs = years
            .filter { url in
                let name = url.lastPathComponent
                guard name.count == 4, name.allSatisfy(\.isNumber) else { return false }
                return (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }

        var folders: [URL] = []
        for yearDir in yearDirs {
            guard let children = try? fileManager.contentsOfDirectory(
                at: yearDir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
            ) else { continue }
            let sorted = children
                .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
                .sorted { $0.lastPathComponent > $1.lastPathComponent }
            for folder in sorted {
                let metaURL = folder.appendingPathComponent("metadata.json")
                if fileManager.fileExists(atPath: metaURL.path) {
                    folders.append(folder)
                    if folders.count >= limit { break }
                }
            }
            if folders.count >= limit { break }
        }

        return folders.compactMap { folder -> RecordingRecord? in
            let metaURL = folder.appendingPathComponent("metadata.json")
            guard let metadata = try? readJSON(MeetingMetadata.self, from: metaURL) else { return nil }
            let ingestURL = folder.appendingPathComponent("ingest.json")
            let ingest = try? readJSON(MeetingIngestSidecar.self, from: ingestURL)
            return RecordingRecord(folder: folder, metadata: metadata, ingest: ingest)
        }
        .sorted { $0.metadata.startedAt > $1.metadata.startedAt }
    }
}

enum MeetingTrigger: String, Codable, Equatable, Sendable {
    case manual
    case auto
}

enum WindowTitleEvidence: Int, Codable, Sendable {
    case generic, callWindow, activeMediaRecordingBrowserTab

    static func isGeneric(_ title: String) -> Bool {
        ZoomNameFilter.isGenericMeetingTitle(title) || [
            "upcoming meeting", "microsoft teams", "microsoft teams meeting", "teams meeting",
            "google meet", "google meet meeting", "webex meeting", "untitled"
        ].contains(title.lowercased())
    }
}

struct DetectedMeeting: Codable, Equatable, Sendable {
    var appName: String
    var bundleIdentifier: String
    var pid: Int32
    var signal: String
    var title: String?
    var detectedAt: Date
    var titleEvidence: WindowTitleEvidence?

    var key: String { "\(bundleIdentifier):\(pid)" }
}

/// A calendar title can exist before the detector has a process or a window.
struct RecordingMeetingInfo: Equatable, Sendable {
    let detected: DetectedMeeting?
    let title: String?

    var displayMeeting: DetectedMeeting? {
        guard var meeting = detected else { return nil }
        meeting.title = title
        return meeting
    }
}

struct TrackCaptureInfo: Codable, Equatable, Sendable {
    var filename: String
    var frameCount: Int64
    var sampleRate: Int
    var durationSeconds: Double
    var peakLevel: Float
    var hadAudio: Bool
    var warning: String?
}

struct CalendarInvitee: Codable, Equatable, Sendable {
    var name: String?
    var email: String?
    var status: String

    init(name: String?, email: String?, status: String) {
        let name = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let email = email?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.email = email == "" ? nil : email
        self.name = name == "" || name?.lowercased() == email?.lowercased() ? nil : name
        self.status = status
    }

    func matches(_ other: Self) -> Bool {
        if let email, let otherEmail = other.email {
            return email.caseInsensitiveCompare(otherEmail) == .orderedSame
        }
        guard let name, let otherName = other.name else { return false }
        return name.caseInsensitiveCompare(otherName) == .orderedSame
    }

    static func merged(_ existing: [Self], _ incoming: [Self]) -> [Self] {
        var result: [Self] = []
        for person in existing + incoming where person.name != nil || person.email != nil {
            guard let i = result.firstIndex(where: { $0.matches(person) }) else {
                result.append(person)
                continue
            }
            // A full identity can link two earlier rows (name only and email only).
            // A name alone must never collapse people with different addresses.
            if person.name != nil, person.email != nil,
               let j = result.indices.dropFirst(i + 1).first(where: { result[$0].matches(person) }) {
                let other = result.remove(at: j)
                result[i].name = result[i].name ?? other.name
                result[i].email = result[i].email ?? other.email
                if other.status != "unknown" { result[i].status = other.status }
            }
            result[i].name = result[i].name ?? person.name
            result[i].email = result[i].email ?? person.email
            if person.status != "unknown" { result[i].status = person.status }
        }
        return result
    }
}

struct MeetingMetadata: Codable, Equatable, Sendable {
    var id: String
    var startedAt: Date
    var endedAt: Date?
    var durationSeconds: Double?
    var trigger: MeetingTrigger
    var appName: String?
    var bundleIdentifier: String?
    var meetingTitle: String?
    var speakers: [String]
    var calendarInvitees: [CalendarInvitee]?
    /// Diagnostic only: audio files already include leading silence from recording start.
    var micDelaySeconds: Double?
    var micTrack: TrackCaptureInfo?
    var remoteTrack: TrackCaptureInfo?
    var rawTranscriptFile: String?
    var t3ThreadId: String?
    var t3ClientRequestId: String?
    var t3LaunchedAt: Date?
    var warnings: [String]
    var lastError: String?

    init(
        id: String = UUID().uuidString,
        startedAt: Date,
        endedAt: Date? = nil,
        durationSeconds: Double? = nil,
        trigger: MeetingTrigger = .manual,
        appName: String? = nil,
        bundleIdentifier: String? = nil,
        meetingTitle: String? = nil,
        speakers: [String] = [],
        calendarInvitees: [CalendarInvitee]? = nil,
        micDelaySeconds: Double? = nil,
        micTrack: TrackCaptureInfo? = nil,
        remoteTrack: TrackCaptureInfo? = nil,
        rawTranscriptFile: String? = nil,
        t3ThreadId: String? = nil,
        t3ClientRequestId: String? = nil,
        t3LaunchedAt: Date? = nil,
        warnings: [String] = [],
        lastError: String? = nil
    ) {
        self.id = id
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.durationSeconds = durationSeconds
        self.trigger = trigger
        self.appName = appName
        self.bundleIdentifier = bundleIdentifier
        self.meetingTitle = meetingTitle
        self.speakers = speakers
        self.calendarInvitees = calendarInvitees
        self.micDelaySeconds = micDelaySeconds
        self.micTrack = micTrack
        self.remoteTrack = remoteTrack
        self.rawTranscriptFile = rawTranscriptFile
        self.t3ThreadId = t3ThreadId
        self.t3ClientRequestId = t3ClientRequestId
        self.t3LaunchedAt = t3LaunchedAt
        self.warnings = warnings
        self.lastError = lastError
    }

    mutating func mergeCalendarInvitees(_ incoming: [CalendarInvitee]) {
        calendarInvitees = CalendarInvitee.merged(calendarInvitees ?? [], incoming)
    }

    mutating func mergeSpeakers(_ incoming: [String]) {
        var seen = Set(speakers.map { $0.lowercased() })
        for raw in incoming {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let key = trimmed.lowercased()
            if seen.insert(key).inserted {
                speakers.append(trimmed)
            }
        }
    }
}

struct LiveRecordingManifest: Codable, Equatable, Sendable {
    var id: String
    var startedAt: Date
    var destinationFolder: String
    var sampleRate: Int
    var trigger: MeetingTrigger
    var appName: String?
    var bundleIdentifier: String?
    var meetingTitle: String?
    var speakers: [String]
    var calendarInvitees: [CalendarInvitee]?

    var initialMetadata: MeetingMetadata {
        MeetingMetadata(id: id, startedAt: startedAt, trigger: trigger, appName: appName,
                        bundleIdentifier: bundleIdentifier, meetingTitle: meetingTitle,
                        speakers: speakers, calendarInvitees: calendarInvitees)
    }
}

struct MeetingIngestSidecar: Codable, Equatable, Sendable {
    var recordingId: String?
    var category: String?
    var title: String?
    var transcript: String?
    var summary: String?
    var ingestedAt: String?
}

struct RecordingRecord: Identifiable, Equatable, Sendable {
    var id: String { metadata.id }
    let folder: URL
    let metadata: MeetingMetadata
    let ingest: MeetingIngestSidecar?

    var displayTitle: String {
        if let t = ingest?.title?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty { return t }
        if let t = metadata.meetingTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty { return t }
        if let app = metadata.appName, !app.isEmpty { return "\(app) Recording" }
        return folder.lastPathComponent
    }

    var rawTranscriptURL: URL? {
        let name = metadata.rawTranscriptFile ?? "transcript.md"
        let url = folder.appendingPathComponent(name)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    var ingestedTranscriptURL: URL? {
        guard let path = ingest?.transcript, !path.isEmpty else { return nil }
        let url = URL(fileURLWithPath: path)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    var resolvedTranscriptURL: URL? {
        ingestedTranscriptURL ?? rawTranscriptURL
    }

    var resolvedSummaryURL: URL? {
        guard let path = ingest?.summary, !path.isEmpty else { return nil }
        let url = URL(fileURLWithPath: path)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    var micAudioURL: URL? {
        if let name = metadata.micTrack?.filename {
            let url = folder.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        for name in ["mic.flac", "mic.pcm"] {
            let url = folder.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        return nil
    }

    var remoteAudioURL: URL? {
        if let name = metadata.remoteTrack?.filename {
            let url = folder.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        for name in ["remote.flac", "remote.pcm"] {
            let url = folder.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        return nil
    }
}

struct TrackHealth: Equatable, Sendable {
    var active: Bool
    var callbacks: Int
    var hasNonZeroAudio: Bool
    var peakLevel: Float
    var warning: String?

    static let idle = TrackHealth(active: false, callbacks: 0, hasNonZeroAudio: false, peakLevel: 0, warning: nil)
}

struct RecordingHealth: Equatable, Sendable {
    var mic: TrackHealth
    var remote: TrackHealth

    static let idle = RecordingHealth(mic: .idle, remote: .idle)
}

enum MeetingCaptureEvent: Sendable {
    case health(RecordingHealth)
    case warning(String)
}

struct MeetingCaptureResult: Sendable {
    var id: String
    var destinationFolder: URL
    var endedAt: Date
    var durationSeconds: Double
    var micDelaySeconds: Double?
    var micTrack: TrackCaptureInfo?
    var remoteTrack: TrackCaptureInfo?
    var warnings: [String]
}

enum MeetingProcessingStage: Equatable, Sendable {
    case finalizingAudio
    case transcribing
    case launchingT3
    case failed(String)

    var label: String {
        switch self {
        case .finalizingAudio: return "Finalizing audio…"
        case .transcribing: return "Transcribing with Scribe v3…"
        case .launchingT3: return "Launching T3 thread…"
        case .failed(let message): return "Failed: \(message)"
        }
    }

    var isFailure: Bool {
        if case .failed = self { return true }
        return false
    }
}

struct MeetingProcessingProgress: Identifiable, Equatable, Sendable {
    var id: String { recordingId }
    var recordingId: String
    var folder: URL
    var stage: MeetingProcessingStage
}

enum T3ConnectionStatus: Equatable, Sendable {
    case connected
    case needsAuthorization
    case unavailable(String)
}

enum MeetingStatusPillState: Equatable {
    case hidden
    case meetingNotRecording(DetectedMeeting)
    case recording(startedAt: Date, meeting: DetectedMeeting?, health: RecordingHealth)
    case proposeStop(startedAt: Date, health: RecordingHealth)
    case processing(MeetingProcessingProgress)
}

@MainActor
final class MeetingStore: ObservableObject {
    @Published var activeMeeting: DetectedMeeting?
    @Published var ignoredMeetingKey: String?
    @Published var isRecording = false
    @Published var recordingStartedAt: Date?
    @Published var recordingId: String?
    @Published var recordingHealth: RecordingHealth = .idle
    @Published var recordingMeeting: RecordingMeetingInfo?
    @Published var recordingSpeakers: [String] = []
    @Published var proposeStop = false
    @Published var activeProcessing: [MeetingProcessingProgress] = []
    @Published var lastProcessingFailure: MeetingProcessingProgress?
    @Published var t3Status: T3ConnectionStatus = .needsAuthorization
    @Published var revision = 0

    var onStartRecording: () -> Void = {}
    var onStopRecording: () -> Void = {}
    var onKeepRecording: () -> Void = {}
    var onIgnoreMeeting: () -> Void = {}
    var onRetryProcessing: (URL) -> Void = { _ in }
    var onRetryT3: (URL) -> Void = { _ in }
    var onConnectT3: () -> Void = {}
    var onRefreshT3Status: () -> Void = {}
    var onOpenRecordings: () -> Void = {}

    var pillState: MeetingStatusPillState {
        if isRecording, let startedAt = recordingStartedAt {
            if proposeStop {
                return .proposeStop(startedAt: startedAt, health: recordingHealth)
            }
            return .recording(startedAt: startedAt, meeting: recordingMeeting?.displayMeeting ?? activeMeeting, health: recordingHealth)
        }
        if let meeting = activeMeeting, ignoredMeetingKey != meeting.key {
            return .meetingNotRecording(meeting)
        }
        if let job = activeProcessing.first {
            return .processing(job)
        }
        if let failure = lastProcessingFailure {
            return .processing(failure)
        }
        return .hidden
    }

    func bumpRevision() {
        revision &+= 1
    }
}
