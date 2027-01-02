import AppKit
import CoreServices
import SwiftUI

// MARK: Model

enum RecordingTab: String, CaseIterable {
    case summary = "Summary", files = "Files", transcript = "Transcript"
}

enum RecordingStatus: Equatable {
    case summary, transcript, error, audioOnly

    var label: String {
        switch self {
        case .summary: "Summary ready"
        case .transcript: "Transcript ready"
        case .error: "Error"
        case .audioOnly: "Audio only"
        }
    }

    var symbol: String {
        switch self {
        case .summary: "doc.text.fill"
        case .transcript: "text.quote"
        case .error: "exclamationmark.triangle.fill"
        case .audioOnly: "waveform"
        }
    }
}

struct RecordingFile: Identifiable, Equatable {
    enum Kind: String, CaseIterable {
        case folder = "Recording folder"
        case mic = "Microphone audio"
        case remote = "System audio"
        case rawTranscript = "Raw transcript"
        case lifeBaseTranscript = "LifeBase transcript"
        case lifeBaseSummary = "LifeBase summary"
    }

    var id: Kind { kind }
    let kind: Kind
    let url: URL?
    let missing: String

    var symbol: String {
        switch kind {
        case .folder: "folder"
        case .mic: "mic"
        case .remote: "speaker.wave.2"
        case .rawTranscript: "text.quote"
        case .lifeBaseTranscript: "doc.plaintext"
        case .lifeBaseSummary: "doc.text"
        }
    }
}

/// One recording folder with every file location resolved, so drawing a row never touches the disk.
struct RecordingItem: Identifiable, Equatable, Sendable {
    let record: RecordingRecord
    let summaryURL: URL?
    let rawTranscriptURL: URL?
    let ingestedTranscriptURL: URL?
    let micURL: URL?
    let remoteURL: URL?
    /// Changes when the transcript or summary is rewritten in place, so open text reloads.
    let textStamp: Date?

    /// Folder path, not metadata id: a copied folder must not collide in lists.
    var id: String { record.folder.path }
    var metadata: MeetingMetadata { record.metadata }
    var transcriptURL: URL? { ingestedTranscriptURL ?? rawTranscriptURL }

    init(_ record: RecordingRecord) {
        self.record = record
        summaryURL = record.resolvedSummaryURL
        rawTranscriptURL = record.rawTranscriptURL
        ingestedTranscriptURL = record.ingestedTranscriptURL
        micURL = record.micAudioURL
        remoteURL = record.remoteAudioURL
        textStamp = [summaryURL, ingestedTranscriptURL, rawTranscriptURL].compactMap { url in
            url.flatMap { try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate }
        }.max()
    }

    var status: RecordingStatus {
        if summaryURL != nil { return .summary }
        if let error = metadata.lastError, !error.isEmpty { return .error }
        if transcriptURL != nil { return .transcript }
        return .audioOnly
    }

    var defaultTab: RecordingTab { summaryURL != nil ? .summary : .transcript }

    var files: [RecordingFile] {
        [
            RecordingFile(kind: .folder, url: record.folder, missing: ""),
            RecordingFile(kind: .mic, url: micURL, missing: "mic.flac not written yet"),
            RecordingFile(kind: .remote, url: remoteURL, missing: "remote.flac not written yet"),
            RecordingFile(kind: .rawTranscript, url: rawTranscriptURL,
                          missing: (metadata.rawTranscriptFile ?? "transcript.md") + " not written yet"),
            RecordingFile(kind: .lifeBaseTranscript, url: ingestedTranscriptURL, missing: "Not ingested yet"),
            RecordingFile(kind: .lifeBaseSummary, url: summaryURL, missing: "Not ingested yet"),
        ]
    }

    var warnings: [String] {
        var result = metadata.warnings
        for track in [metadata.micTrack, metadata.remoteTrack].compactMap({ $0 }) {
            if let warning = track.warning, !warning.isEmpty { result.append("\(track.filename): \(warning)") }
        }
        var seen = Set<String>()
        return result.filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    var invited: [String] {
        (metadata.calendarInvitees ?? []).compactMap { $0.name ?? $0.email }
    }

    var searchText: String {
        [record.displayTitle, metadata.appName ?? "", metadata.meetingTitle ?? "",
         metadata.speakers.joined(separator: " "), invited.joined(separator: " "), record.ingest?.category ?? "",
         RecordingFormat.day(metadata.startedAt), record.folder.lastPathComponent].joined(separator: " ")
    }

    func matches(_ search: String) -> Bool {
        let words = search.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        let text = searchText
        return words.allSatisfy { text.localizedStandardContains($0) }
    }

    func isProcessing(_ job: MeetingProcessingProgress) -> Bool {
        job.recordingId == metadata.id || job.folder.standardizedFileURL.path == record.folder.standardizedFileURL.path
    }
}

enum RecordingFormat {
    static func duration(_ seconds: Double?) -> String {
        guard let seconds, seconds.isFinite, seconds >= 0 else { return "—" }
        let total = Int(seconds.rounded())
        if total < 60 { return "\(total)s" }
        let minutes = total / 60
        if minutes < 60 { return "\(minutes)m" }
        return String(format: "%dh %02dm", minutes / 60, minutes % 60)
    }

    static func day(_ date: Date) -> String {
        date.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())
    }

    static func shortDay(_ date: Date) -> String {
        date.formatted(.dateTime.month(.abbreviated).day())
    }

    static func time(_ date: Date) -> String {
        date.formatted(date: .omitted, time: .shortened)
    }

    static func duration(of metadata: MeetingMetadata) -> Double? {
        metadata.durationSeconds ?? metadata.endedAt.map { $0.timeIntervalSince(metadata.startedAt) }
    }
}

// MARK: Library

/// Loads the latest recordings off the main thread and watches the folder only while the tab is on screen.
@MainActor
final class RecordingsLibrary: ObservableObject {
    @Published private(set) var items: [RecordingItem]?
    private let root: URL
    private var events: FileEvents?
    private var generation = 0
    private var pending: Task<Void, Never>?
    private var active = false

    init(root: URL = MeetingPaths.recordingsRoot) {
        self.root = root
    }

    func setActive(_ active: Bool) {
        guard active != self.active else { return }
        self.active = active
        if active {
            watch()
            reload()
        } else {
            events = nil
            pending?.cancel()
            pending = nil
        }
    }

    func reload() {
        guard active else { return }
        generation += 1
        let generation = generation
        let root = root
        Task {
            let items = await Task.detached(priority: .utility) {
                MeetingStorage.loadLatestRecordings(limit: 100, root: root).map(RecordingItem.init)
            }.value
            guard generation == self.generation, self.active, self.items != items else { return }
            self.items = items
        }
    }

    /// FLAC finalizing and transcript writes fire bursts of events; reload at most twice a second.
    private func scheduleReload() {
        guard pending == nil else { return }
        pending = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard let self, !Task.isCancelled else { return }
            self.pending = nil
            self.reload()
        }
    }

    /// Watch the nearest existing ancestor so the very first recording, which creates the folder, still shows up.
    private func watch() {
        events = nil
        var dir = root
        var missing: [String] = []
        while !FileManager.default.fileExists(atPath: dir.path), dir.pathComponents.count > 1 {
            missing.insert(dir.lastPathComponent, at: 0)
            dir = dir.deletingLastPathComponent()
        }
        guard let buffer = realpath(dir.path, nil) else { return }
        let watched = String(cString: buffer)
        free(buffer)
        let prefix = ([watched] + missing).joined(separator: "/")
        let reset = UInt32(kFSEventStreamEventFlagRootChanged | kFSEventStreamEventFlagMustScanSubDirs)
        events = FileEvents(paths: [watched], since: FSEventsGetCurrentEventId(), queue: .main) { [weak self] path, flags in
            MainActor.assumeIsolated {
                guard let self, self.active else { return }
                if flags & reset != 0 || (!missing.isEmpty && path == prefix) {
                    self.watch()
                    self.reload()
                } else if path == prefix || path.hasPrefix(prefix + "/") {
                    self.scheduleReload()
                }
            }
        }
    }
}

// MARK: Views

struct RecordingsView: View {
    let meetings: MeetingStore
    let search: String
    let boardVisible: Bool
    @StateObject private var library: RecordingsLibrary
    @State private var selection: String?

    init(meetings: MeetingStore, search: String, boardVisible: Bool, root: URL = MeetingPaths.recordingsRoot) {
        self.meetings = meetings
        self.search = search
        self.boardVisible = boardVisible
        _library = StateObject(wrappedValue: RecordingsLibrary(root: root))
    }

    var body: some View {
        let all = library.items ?? []
        let results = search.isEmpty ? all : all.filter { $0.matches(search) }
        VStack(spacing: 12) {
            RecordingStatusBar(meetings: meetings)
            HStack(alignment: .top, spacing: 12) {
                list(results, total: all.count)
                    .frame(width: 290)
                    .frame(maxHeight: .infinity)
                    .atlasPanel()
                Group {
                    if let item = results.first(where: { $0.id == selection }) ?? results.first {
                        RecordingDetail(item: item, meetings: meetings)
                            .id(item.id)
                    } else {
                        Color.clear
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .atlasPanel()
            }
        }
        .onAppear {
            library.setActive(boardVisible)
            if boardVisible { meetings.onRefreshT3Status() }
        }
        .onDisappear { library.setActive(false) }
        .onChange(of: boardVisible) { _, visible in
            library.setActive(visible)
            if visible { meetings.onRefreshT3Status() }
        }
        .onReceive(meetings.$revision.removeDuplicates().dropFirst()) { _ in library.reload() }
    }

    @ViewBuilder private func list(_ results: [RecordingItem], total: Int) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "record.circle")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Atlas.rose)
                    .frame(width: 24, height: 24)
                    .background(Atlas.rose.opacity(0.12), in: RoundedRectangle(cornerRadius: 7))
                Text("Recordings").font(.system(size: 14, weight: .semibold))
                if library.items != nil {
                    Text(search.isEmpty ? "Latest \(total)" : "\(results.count) of \(total)")
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                        .foregroundStyle(Atlas.secondary)
                }
                Spacer()
                Button("Open folder", systemImage: "folder") {
                    let root = MeetingPaths.recordingsRoot
                    NSWorkspace.shared.open(FileManager.default.fileExists(atPath: root.path)
                                            ? root : root.deletingLastPathComponent())
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.plain)
                .foregroundStyle(Atlas.blue)
                .help(MeetingPaths.recordingsRoot.path)
            }
            .frame(height: 42)
            .padding(.horizontal, 12)
            Divider()
            if library.items == nil {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if results.isEmpty {
                ContentUnavailableView {
                    Label(total == 0 ? "No recordings yet" : "No matching recordings",
                          systemImage: total == 0 ? "record.circle" : "magnifyingglass")
                } description: {
                    if total == 0 { Text("Press \(ShortcutCatalog.startRecordingKeys) to record a meeting.") }
                }
            } else {
                List(selection: Binding(get: { selection ?? results.first?.id }, set: { selection = $0 })) {
                    ForEach(results) { item in
                        RecordingRow(item: item).tag(item.id)
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

private struct RecordingRow: View {
    let item: RecordingItem

    var body: some View {
        let status = item.status
        HStack(spacing: 9) {
            Image(systemName: status.symbol)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(status.tint)
                .frame(width: 16)
                .help(status.label)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: item.record.displayTitle)
                    .font(.system(size: 12.5, weight: .semibold))
                    .lineLimit(1)
                Text(verbatim: "\(RecordingFormat.shortDay(item.metadata.startedAt)) · \(RecordingFormat.time(item.metadata.startedAt)) · \(RecordingFormat.duration(RecordingFormat.duration(of: item.metadata)))")
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(Atlas.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            if let app = item.metadata.appName, !app.isEmpty {
                Badge(text: app, tint: Atlas.blue)
                    .frame(maxWidth: 88, alignment: .trailing)
                    .layoutPriority(-1)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
        .accessibilityValue(status.label)
    }
}

private extension RecordingStatus {
    var tint: Color {
        switch self {
        case .summary: .mint
        case .transcript: Atlas.blue
        case .error: .orange
        case .audioOnly: Atlas.secondary
        }
    }
}

private struct Badge: View {
    let text: String
    let tint: Color

    var body: some View {
        Text(verbatim: text)
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(tint)
            .lineLimit(1)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(tint.opacity(0.13), in: Capsule())
    }
}

/// Current meeting state with the one action that makes sense right now.
private struct RecordingStatusBar: View {
    @ObservedObject var meetings: MeetingStore

    var body: some View {
        let state = meetings.pillState
        Group {
            // Tick only while recording, on whole elapsed minutes.
            if case .recording(let startedAt, _, _) = state {
                TimelineView(.periodic(from: startedAt, by: 60)) { context in row(state, now: context.date) }
            } else if case .proposeStop(let startedAt, _) = state {
                TimelineView(.periodic(from: startedAt, by: 60)) { context in row(state, now: context.date) }
            } else {
                row(state, now: Date())
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 14)
        .frame(height: 54)
        .atlasPanel()
    }

    private func row(_ state: MeetingStatusPillState, now: Date) -> some View {
        HStack(spacing: 12) { content(state, now: now) }
    }

    @ViewBuilder private func content(_ state: MeetingStatusPillState, now: Date) -> some View {
        let presentation = MeetingStatusPresentation.make(state: state, t3Status: meetings.t3Status,
                                                          speakers: meetings.recordingSpeakers,
                                                          processingJobs: meetings.activeProcessing.count, now: now)
        indicator(presentation.badge)
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: headline(state, now: now)).font(.system(size: 13.5, weight: .semibold)).lineLimit(1)
            let details = detail(presentation)
            if !details.isEmpty {
                details.enumerated().reduce(Text("")) { line, part in
                    line + Text(verbatim: (part.offset > 0 ? "  ·  " : "") + part.element.text)
                        .foregroundColor(part.element.warning ? .orange : Atlas.secondary)
                }
                .font(.system(size: 11.5))
                .lineLimit(1)
            }
        }
        Spacer(minLength: 8)
        if meetings.t3Status == .needsAuthorization {
            Button("Connect T3 MCP", systemImage: "link") { meetings.onConnectT3() }
                .controlSize(.small)
                .help("Authorize Automation to launch T3 threads for transcripts")
        }
        if case .processing(let job) = state, job.stage.isFailure {
            Button("Retry", systemImage: "arrow.clockwise") { meetings.onRetryProcessing(job.folder) }
                .controlSize(.small)
        }
        if case .proposeStop = state {
            Button("Keep Recording") { meetings.onKeepRecording() }
                .controlSize(.small)
        }
        if meetings.isRecording {
            ShortcutButton(title: "Stop Recording", keys: ShortcutCatalog.stopRecordingKeys, prominent: true) {
                meetings.onStopRecording()
            }
        } else {
            ShortcutButton(title: "Start Recording", keys: ShortcutCatalog.startRecordingKeys, prominent: false) {
                meetings.onStartRecording()
            }
        }
    }

    @ViewBuilder private func indicator(_ badge: MeetingBadge) -> some View {
        let (symbol, tint): (String, Color) = switch badge {
        case .recording: ("record.circle.fill", .red)
        case .notRecording, .proposeStop: ("record.circle", .orange)
        case .processing: ("waveform", Atlas.secondary)
        case .failed: ("exclamationmark.triangle.fill", .orange)
        case .hidden: ("record.circle", Atlas.secondary)
        }
        Image(systemName: symbol)
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(tint)
            .frame(width: 30, height: 30)
            .background(tint.opacity(0.13), in: RoundedRectangle(cornerRadius: 8))
    }

    private func headline(_ state: MeetingStatusPillState, now: Date) -> String {
        switch state {
        case .hidden: "Not recording"
        case .meetingNotRecording(let meeting):
            "Not recording · \(MeetingStatusPresentation.meetingLine(meeting))"
        case .recording(let startedAt, _, _):
            "Recording · \(MeetingStatusPresentation.minutes(since: startedAt, now: now))m"
        case .proposeStop(let startedAt, _):
            "Meeting appears to have ended · \(MeetingStatusPresentation.minutes(since: startedAt, now: now))m"
        case .processing(let job): job.stage.label
        }
    }

    /// Meeting, health and queue lines from the menu, on one line.
    private func detail(_ presentation: MeetingStatusPresentation) -> [(text: String, warning: Bool)] {
        if presentation.badge == .hidden { return [("No meeting detected", false)] }
        if presentation.badge == .notRecording { return [("Meeting detected", false)] }
        return presentation.entries.dropFirst().compactMap { entry in
            switch entry {
            case .info(let text) where text.hasPrefix("Recording ·") || text.hasPrefix("Meeting appears"): nil
            case .info(let text): (text, false)
            case .warning(let text): (text, true)
            default: nil
            }
        }
    }
}

private struct ShortcutButton: View {
    let title: String
    let keys: String
    let prominent: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Text(title).font(.system(size: 12.5, weight: .semibold))
                Text(verbatim: keys).font(.system(size: 11.5, weight: .medium, design: .rounded)).opacity(0.75)
            }
            .padding(.horizontal, 4)
        }
        .buttonStyle(.borderedProminent)
        .tint(prominent ? .red : Atlas.blue.opacity(0.85))
        .help("\(title)  \(keys)")
    }
}

private struct RecordingDetail: View {
    let item: RecordingItem
    @ObservedObject var meetings: MeetingStore
    @State private var tab: RecordingTab

    init(item: RecordingItem, meetings: MeetingStore) {
        self.item = item
        self.meetings = meetings
        _tab = State(initialValue: item.defaultTab)
    }

    private var job: MeetingProcessingProgress? {
        meetings.activeProcessing.first(where: item.isProcessing)
            ?? meetings.lastProcessingFailure.flatMap { item.isProcessing($0) ? $0 : nil }
    }

    private var processing: Bool { job.map { !$0.stage.isFailure } ?? false }
    private var ingested: Bool { item.summaryURL != nil || item.ingestedTranscriptURL != nil }
    private var canRetry: Bool {
        !processing && (item.rawTranscriptURL == nil || !(item.metadata.lastError ?? "").isEmpty || job?.stage.isFailure == true)
    }
    private var canSend: Bool { !processing && item.transcriptURL != nil && !ingested }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .padding(14)
            HStack {
                Picker("View", selection: $tab) {
                    ForEach(RecordingTab.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 10)
            Divider()
            Group {
                switch tab {
                case .summary: summary
                case .files: files
                case .transcript: transcript
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var header: some View {
        let meta = item.metadata
        return VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(verbatim: item.record.displayTitle)
                    .font(.system(size: 16, weight: .bold))
                    .lineLimit(1)
                    .textSelection(.enabled)
                Badge(text: meta.trigger == .auto ? "Auto" : "Manual", tint: meta.trigger == .auto ? Atlas.violet : Atlas.apricot)
                if let app = meta.appName, !app.isEmpty { Badge(text: app, tint: Atlas.blue) }
                if let job { Badge(text: job.stage.label, tint: job.stage.isFailure ? .orange : Atlas.secondary) }
                Spacer(minLength: 8)
                actions
            }
            Text(verbatim: "\(RecordingFormat.day(meta.startedAt)), \(RecordingFormat.time(meta.startedAt)) · \(RecordingFormat.duration(RecordingFormat.duration(of: meta)))")
                .font(.system(size: 12).monospacedDigit())
                .foregroundStyle(Atlas.secondary)
            if let title = meta.meetingTitle, !title.isEmpty, title != item.record.displayTitle {
                fact("Meeting", title)
            }
            if !meta.speakers.isEmpty {
                fact("Speakers", meta.speakers.joined(separator: ", "))
            }
            if !item.invited.isEmpty {
                fact("Invited", item.invited.joined(separator: ", "))
            }
            ForEach(item.warnings, id: \.self) { warning in
                Label(warning, systemImage: "exclamationmark.triangle")
                    .font(.system(size: 11.5)).foregroundStyle(.orange).lineLimit(2)
                    .textSelection(.enabled)
            }
            if let error = meta.lastError, !error.isEmpty {
                Label(error, systemImage: "xmark.octagon")
                    .font(.system(size: 11.5)).foregroundStyle(.red).lineLimit(3)
                    .textSelection(.enabled)
            }
        }
    }

    private func fact(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(label).foregroundStyle(Atlas.secondary)
            Text(verbatim: value).lineLimit(2).textSelection(.enabled)
        }
        .font(.system(size: 12))
    }

    @ViewBuilder private var actions: some View {
        if canRetry {
            Button("Retry Transcription", systemImage: "arrow.clockwise") {
                meetings.onRetryProcessing(item.record.folder)
            }
            .controlSize(.small)
        }
        if canSend { sendButton }
    }

    @ViewBuilder private var sendButton: some View {
        if meetings.t3Status == .needsAuthorization {
            Button("Connect T3 MCP", systemImage: "link") { meetings.onConnectT3() }
                .controlSize(.small)
        } else {
            Button("Send to T3", systemImage: "paperplane") { meetings.onRetryT3(item.record.folder) }
                .controlSize(.small)
                .help(item.metadata.t3ThreadId.map { "Already sent as thread \($0). Send again." } ?? "Start a T3 thread to ingest this transcript")
        }
    }

    @ViewBuilder private var summary: some View {
        if let url = item.summaryURL {
            TextFileView(url: url, stamp: item.textStamp)
        } else {
            VStack(spacing: 10) {
                Image(systemName: "doc.text").font(.system(size: 26)).foregroundStyle(Atlas.secondary)
                Text(summaryStatus).font(.system(size: 13, weight: .medium)).foregroundStyle(Atlas.secondary)
                    .multilineTextAlignment(.center)
                if canSend { sendButton }
            }
            .padding(20)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var summaryStatus: String {
        if let job { return job.stage.label }
        if item.transcriptURL == nil { return "No transcript yet" }
        if let launched = item.metadata.t3LaunchedAt {
            return "Waiting for T3 ingestion… (sent \(RecordingFormat.time(launched)))"
        }
        if item.metadata.t3ThreadId != nil { return "Waiting for T3 ingestion…" }
        return "Not yet ingested"
    }

    @ViewBuilder private var transcript: some View {
        if let url = item.transcriptURL {
            TextFileView(url: url, stamp: item.textStamp)
        } else {
            VStack(spacing: 10) {
                Image(systemName: "text.quote").font(.system(size: 26)).foregroundStyle(Atlas.secondary)
                Text(job?.stage.label ?? "No transcript yet")
                    .font(.system(size: 13, weight: .medium)).foregroundStyle(Atlas.secondary)
                if canRetry {
                    Button("Retry Transcription", systemImage: "arrow.clockwise") {
                        meetings.onRetryProcessing(item.record.folder)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var files: some View {
        ScrollView {
            VStack(spacing: 0) {
                ForEach(item.files) { file in
                    FileRow(file: file)
                    if file.kind != RecordingFile.Kind.allCases.last { Divider().padding(.leading, 42) }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
        }
    }
}

private struct FileRow: View {
    let file: RecordingFile

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: file.symbol)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(file.url == nil ? Atlas.secondary : Atlas.blue)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(file.kind.rawValue).font(.system(size: 12.5, weight: .semibold))
                Text(verbatim: file.url.map { ($0.path as NSString).abbreviatingWithTildeInPath } ?? file.missing)
                    .font(.system(size: 11, design: file.url == nil ? .default : .monospaced))
                    .foregroundStyle(Atlas.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }
            Spacer(minLength: 8)
            Button("Reveal") {
                if let url = file.url { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            }
            .disabled(file.url == nil)
            Button("Open") {
                if let url = file.url { NSWorkspace.shared.open(url) }
            }
            .disabled(file.url == nil)
        }
        .controlSize(.small)
        .padding(.vertical, 8)
    }
}

/// Plain text plus a lightly styled copy: `**bold**` speaker labels and `#` headings, built off the main thread.
struct RecordingText: @unchecked Sendable {
    let raw: String
    let styled: NSAttributedString

    init(_ raw: String) {
        self.raw = raw
        let body = NSFont.systemFont(ofSize: 13)
        let bold = NSFont.systemFont(ofSize: 13, weight: .semibold)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 2.5
        let base: [NSAttributedString.Key: Any] = [.font: body, .foregroundColor: NSColor.labelColor, .paragraphStyle: paragraph]
        let result = NSMutableAttributedString()
        var lines = raw.components(separatedBy: "\n")[...]
        while let line = lines.popFirst() {
            let newline = lines.isEmpty ? "" : "\n"
            if line.hasPrefix("#") {
                let title = line.drop { $0 == "#" }.trimmingCharacters(in: .whitespaces)
                var attrs = base
                attrs[.font] = NSFont.systemFont(ofSize: 15, weight: .bold)
                result.append(NSAttributedString(string: title + newline, attributes: attrs))
                continue
            }
            // Alternate plain and bold segments between ** markers.
            for (index, part) in line.components(separatedBy: "**").enumerated() where !part.isEmpty {
                var attrs = base
                if index % 2 == 1 { attrs[.font] = bold }
                result.append(NSAttributedString(string: part, attributes: attrs))
            }
            result.append(NSAttributedString(string: newline, attributes: base))
        }
        styled = result
    }
}

/// Loads a text file off the main thread and shows it in a native text view.
private struct TextFileView: View {
    let url: URL
    let stamp: Date?
    @State private var text: RecordingText?
    @State private var copied = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(verbatim: url.lastPathComponent)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(Atlas.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(url.path)
                Spacer()
                Button(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc") {
                    guard let text else { return }
                    copied = PasteboardCoordinator.shared.copyPlainText(text.raw)
                }
                .controlSize(.small)
                .disabled(text == nil)
                .help("Copy the Markdown text")
            }
            .padding(.horizontal, 14)
            .frame(height: 34)
            Divider()
            if let text {
                ReadOnlyTextView(text: text)
            } else {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(1.5))
            copied = false
        }
        .task(id: [url.path, stamp?.description ?? ""]) {
            let url = url
            let loaded = await Task.detached(priority: .userInitiated) {
                RecordingText((try? String(contentsOf: url, encoding: .utf8)) ?? "Couldn’t read \(url.path)")
            }.value
            guard !Task.isCancelled else { return }
            text = loaded
        }
    }
}

/// NSTextView instead of SwiftUI Text: long transcripts lay out lazily and scroll smoothly.
struct ReadOnlyTextView: NSViewRepresentable {
    let text: RecordingText

    final class Coordinator {
        var shown: NSAttributedString?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        if let view = scroll.documentView as? NSTextView {
            view.isEditable = false
            view.isSelectable = true
            view.isRichText = false
            view.drawsBackground = false
            view.usesFindBar = true
            view.isIncrementalSearchingEnabled = true
            view.textContainerInset = NSSize(width: 12, height: 12)
        }
        apply(to: scroll, context: context)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        apply(to: scroll, context: context)
    }

    private func apply(to scroll: NSScrollView, context: Context) {
        guard context.coordinator.shown !== text.styled, let view = scroll.documentView as? NSTextView else { return }
        context.coordinator.shown = text.styled
        view.textStorage?.setAttributedString(text.styled)
        view.scroll(.zero)
    }
}

private extension View {
    func atlasPanel() -> some View {
        background {
            let shape = RoundedRectangle(cornerRadius: 14)
            shape.fill(Color(red: 0.12, green: 0.125, blue: 0.14))
                .overlay(shape.fill(LinearGradient(colors: [Atlas.blue.opacity(0.05), .clear],
                                                   startPoint: .topLeading, endPoint: .center)))
                .overlay(shape.strokeBorder(.white.opacity(0.11)))
        }
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }
}
