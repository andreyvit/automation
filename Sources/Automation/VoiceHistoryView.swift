import SwiftUI

struct VoiceHistoryView: View {
    let search: String
    @State private var entries: [VoiceHistoryEntry]?
    @State private var revision = 0
    @State private var folderError = false

    private var matches: [VoiceHistoryEntry] {
        let words = search.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard let entries, !words.isEmpty else { return entries ?? [] }
        return entries.filter { entry in
            words.allSatisfy { word in
                entry.timestamp.localizedStandardContains(word) || entry.transcripts.contains {
                    $0.label.localizedStandardContains(word) || $0.text.localizedStandardContains(word)
                }
            }
        }
    }

    var body: some View {
        let results = matches
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Atlas.blue)
                    .frame(width: 24, height: 24)
                    .background(Atlas.blue.opacity(0.12), in: RoundedRectangle(cornerRadius: 7))
                Text("Dictation history").font(.system(size: 14, weight: .semibold))
                if let entries {
                    Text(search.isEmpty ? "Latest \(entries.count)" : "\(results.count) of \(entries.count)")
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                        .foregroundStyle(Atlas.secondary)
                }
                Spacer()
                Button("Open folder", systemImage: "folder") {
                    folderError = !NSWorkspace.shared.open(VoiceArchive().folder)
                }
                .buttonStyle(.plain)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Atlas.blue)
                .help("Browse older transcripts in Finder")
                .alert("Couldn’t open the dictation folder", isPresented: $folderError) {
                    Button("OK", role: .cancel) {}
                } message: {
                    Text(VoiceArchive().folder.path)
                }
            }
            .frame(height: 42)
            .padding(.horizontal, 14)
            Divider()
            if entries == nil {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if results.isEmpty {
                ContentUnavailableView(search.isEmpty ? "No dictations yet" : "No matching dictations",
                                       systemImage: search.isEmpty ? "waveform" : "magnifyingglass")
            } else {
                GeometryReader { geometry in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(results) { entry in
                                HistoryEntryRow(entry: entry, wide: geometry.size.width >= 610)
                                Divider()
                            }
                        }
                        .padding(.horizontal, 14)
                    }
                    .id(search)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background {
            let shape = RoundedRectangle(cornerRadius: 14)
            shape.fill(Color(red: 0.12, green: 0.125, blue: 0.14))
                .overlay(shape.fill(LinearGradient(colors: [Atlas.blue.opacity(0.06), .clear],
                                                   startPoint: .topLeading, endPoint: .center)))
                .overlay(shape.strokeBorder(.white.opacity(0.11)))
        }
        .task(id: revision) {
            let recent = await Task.detached(priority: .utility) { VoiceArchive().recent(limit: 100) }.value
            guard !Task.isCancelled else { return }
            entries = recent
        }
        .onReceive(NotificationCenter.default.publisher(for: .voiceArchiveChanged)) { _ in
            revision += 1
        }
    }
}

private struct HistoryEntryRow: View {
    let entry: VoiceHistoryEntry
    let wide: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: entry.timestamp)
                .font(.system(size: 11, weight: .semibold).monospacedDigit())
                .foregroundStyle(Atlas.secondary)
                .accessibilityAddTraits(.isHeader)
            if entry.transcripts.count == 2 {
                let first = entry.transcripts[0]
                let second = entry.transcripts[1]
                if first.text == second.text {
                    HistoryTranscriptRow(transcript: .init(label: "\(first.label) = \(second.label)", text: first.text))
                } else if wide {
                    HStack(alignment: .top, spacing: 14) {
                        HistoryTranscriptRow(transcript: first, otherText: second.text)
                        Divider()
                        HistoryTranscriptRow(transcript: second, otherText: first.text)
                    }
                } else {
                    HistoryTranscriptRow(transcript: first, otherText: second.text)
                    Divider().opacity(0.5).padding(.vertical, 3)
                    HistoryTranscriptRow(transcript: second, otherText: first.text)
                }
            } else if let single = entry.transcripts.first {
                HistoryTranscriptRow(transcript: single)
            }
        }
        .padding(.vertical, 12)
    }
}

private struct HistoryTranscriptRow: View {
    let transcript: VoiceHistoryTranscript
    var otherText: String? = nil
    @State private var copied = false

    var body: some View {
        let accent = transcript.label == "Function" ? Atlas.violet : Atlas.blue
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Circle().fill(accent).frame(width: 6, height: 6)
                Text(verbatim: transcript.label)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(accent)
                Spacer()
                Button {
                    let board = NSPasteboard.general
                    board.clearContents()
                    copied = board.setString(transcript.text, forType: .string)
                } label: {
                    Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 11.5, weight: .medium))
                        .padding(.horizontal, 8)
                        .frame(height: 22)
                        .background(accent.opacity(0.10), in: Capsule())
                }
                .buttonStyle(.plain)
                .foregroundStyle(accent)
                .disabled(transcript.text.isEmpty)
                .accessibilityLabel("Copy \(transcript.label) transcript")
                .task(id: copied) {
                    guard copied else { return }
                    do { try await Task.sleep(for: .seconds(1.4)) } catch { return }
                    copied = false
                }
            }
            Text(VoiceDiff.highlight(transcript.text, comparedTo: otherText, accent: accent))
                .font(.system(size: 13.5))
                .foregroundStyle(Atlas.ink)
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .privacySensitive()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
