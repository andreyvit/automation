import SwiftUI

struct VoiceHistoryView: View {
    let search: String
    let boardVisible: Bool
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
                        || $0.polished?.localizedStandardContains(word) == true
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
                                HistoryEntryRow(entry: entry, width: geometry.size.width - 28,
                                                searching: !search.isEmpty)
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
        .task(id: boardVisible ? revision : nil) {
            guard boardVisible else { return }
            let recent = await Task.detached(priority: .utility) { VoiceArchive().recent(limit: 100) }.value
            guard !Task.isCancelled else { return }
            entries = recent
        }
        .onReceive(NotificationCenter.default.publisher(for: .voiceArchiveChanged)) { _ in
            if boardVisible { revision += 1 }
        }
    }
}

private extension VoiceHistoryTranscript {
    var tint: Color {
        switch label {
        case "Zoom", "Aqua Voice": Atlas.blue
        case "Function": Atlas.violet
        case "ElevenLabs": Atlas.apricot
        default: Atlas.secondary
        }
    }
}

private struct HistoryEntryRow: View {
    let entry: VoiceHistoryEntry
    let width: CGFloat
    let searching: Bool
    @State private var selection: String?

    var body: some View {
        let all = entry.transcripts
        let hasPolish = all.contains { $0.polished != nil }
        let compact = width < CGFloat(all.count) * 202 && all.count > 1
        let selected = selection ?? all.first(where: { $0.polishPrimary })?.label ?? all.first(where: { $0.primary })?.label ?? all.first?.label
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: entry.timestamp)
                .font(.system(size: 11, weight: .semibold).monospacedDigit())
                .foregroundStyle(Atlas.secondary)
                .accessibilityAddTraits(.isHeader)
            if !hasPolish, all.count > 1, Set(all.map(\.text)).count == 1, let first = all.first {
                row([.init(label: all.map(\.label).joined(separator: " = "), text: first.text)],
                    polished: false, showMode: false)
            } else if compact && searching {
                // Keep a matching secondary transcript visible while searching.
                ForEach(all, id: \.label) { item in
                    rows([item], hasPolish: item.polished != nil)
                }
            } else {
                if compact {
                    Picker("Provider", selection: Binding(get: { selected }, set: { selection = $0 })) {
                        ForEach(all, id: \.label) { Text($0.label).tag(Optional($0.label)) }
                    }
                    .labelsHidden().pickerStyle(.segmented).controlSize(.small)
                }
                rows(compact ? all.filter { $0.label == selected } : all, hasPolish: hasPolish)
            }
        }
        .padding(.vertical, 12)
    }

    @ViewBuilder
    private func rows(_ columns: [VoiceHistoryTranscript], hasPolish: Bool) -> some View {
        let raw = columns.filter { !$0.text.isEmpty }
        if !raw.isEmpty { row(raw, polished: false, showMode: hasPolish) }
        if hasPolish {
            row(columns.filter { $0.polished != nil }, polished: true, showMode: true)
        }
    }

    private func row(_ columns: [VoiceHistoryTranscript], polished: Bool, showMode: Bool) -> some View {
        HStack(alignment: .top, spacing: 22) {
            ForEach(columns, id: \.label) { item in
                TranscriptCell(item: item, polished: polished, showMode: showMode,
                               showPrimary: entry.transcripts.count > 1, baseline: baseline(for: item, polished: polished))
            }
        }
    }

    private func baseline(for item: VoiceHistoryTranscript, polished: Bool) -> String? {
        if polished, let peer = entry.transcripts.first(where: { $0.label != item.label && $0.polished != nil }) {
            return peer.polished
        }
        if polished, item.text.isEmpty {
            return entry.transcripts.first(where: { $0.primary })?.text
        }
        if !polished, item.polished != nil,
           let peer = entry.transcripts.first(where: { $0.label != item.label && !$0.text.isEmpty }) {
            return peer.text
        }
        if item.polished != nil {
            guard let clean = item.polished, !clean.isEmpty, !item.text.isEmpty else { return nil }
            return polished ? item.text : clean
        }
        let candidates = entry.transcripts.filter { cell in
            cell.label != item.label && (polished ? cell.polished?.isEmpty == false : !cell.text.isEmpty)
        }
        // A two-way diff is symmetric. With more providers the selected
        // transcript is the reference, so don't compare it to an arbitrary peer.
        if candidates.count > 1 && (polished ? item.polishPrimary : item.primary) { return nil }
        let other = candidates.first { polished ? $0.polishPrimary : $0.primary } ?? candidates.first
        return polished ? other?.polished : other?.text
    }
}

private struct TranscriptCell: View {
    let item: VoiceHistoryTranscript
    let polished: Bool
    let showMode: Bool
    let showPrimary: Bool
    let baseline: String?
    @State private var copied = false

    var body: some View {
        let text = polished ? item.polished ?? "" : item.text
        let accent = item.tint
        let primary = polished ? item.polishPrimary : item.primary
        let mode = polished ? "Polished" : "Raw"
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                if showMode {
                    Image(systemName: polished ? "sparkles" : "waveform")
                        .help(mode)
                        .accessibilityLabel(mode)
                }
                Text(verbatim: showMode ? item.label + (polished ? " · Polished" : " · Raw") : item.label)
                    .lineLimit(1)
                if primary && !text.isEmpty && showPrimary {
                    Text("· Primary")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Atlas.secondary)
                }
                Spacer(minLength: 0)
                if !text.isEmpty {
                    Button {
                        let board = NSPasteboard.general
                        board.clearContents()
                        copied = board.setString(text, forType: .string)
                    } label: {
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                            .frame(width: 24, height: 20)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(copied ? "Copied" : "Copy \(item.label) · \(mode)")
                    .accessibilityLabel("Copy \(item.label) \(mode) transcript")
                    .task(id: copied) {
                        guard copied else { return }
                        do { try await Task.sleep(for: .seconds(1.4)) } catch { return }
                        copied = false
                    }
                }
            }
            .font(.system(size: 11.5, weight: .semibold))
            .frame(height: 20)
            .foregroundStyle(text.isEmpty ? Atlas.secondary.opacity(0.5) : accent)
            if text.isEmpty {
                Text("—").foregroundStyle(Atlas.secondary.opacity(0.5))
            } else {
                Text(VoiceDiff.highlight(text, comparedTo: baseline, accent: accent))
                    .font(.system(size: 13))
                    .foregroundStyle(Atlas.ink)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .privacySensitive()
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }
}
