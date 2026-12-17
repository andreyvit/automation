import SwiftUI

enum AtlasTopic: String, CaseIterable {
    case all = "All", apps = "Apps", ai = "AI", controls = "Controls", snippets = "Snippets",
         dictation = "Dictation", recordings = "Recordings"

    var shortcut: KeyEquivalent {
        switch self {
        case .all: "1"
        case .apps: "2"
        case .ai: "3"
        case .controls: "4"
        case .snippets: "5"
        case .dictation: "6"
        case .recordings: "7"
        }
    }
}

extension ShortcutSection {
    var topic: AtlasTopic {
        switch title {
        case "App switching": .apps
        case "Dictation": .dictation
        case "Recording": .recordings
        case "AI model", "AI effort", "AI speed": .ai
        case "Date & time", "Form fills", "AI coding", "Commit messages", "Symbols": .snippets
        default: .controls
        }
    }
}

private struct DateFrame: PreferenceKey {
    static let defaultValue = CGRect.zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) { value = nextValue() }
}

struct ShortcutView: View {
    let boardVisible: Bool
    let meetings: MeetingStore
    @Binding var topic: AtlasTopic
    @State private var dateVisible = false
    @State private var sections = ShortcutCatalog.sections
    // Set when snippets or installed apps change while hidden; the next show rebuilds once.
    @State private var stale = false
    @State private var search = ""
    @FocusState private var searching: Bool

    private var matches: [ShortcutSection] {
        let aliases = ["cmd": "⌘", "command": "⌘", "alt": "⌥", "option": "⌥",
                       "opt": "⌥", "ctrl": "⌃", "control": "⌃", "shift": "⇧"]
        let words = search.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        if words.isEmpty { return sections }
        return sections.compactMap { section in
            let rows = section.rows.filter { row in
                let detail = section.title == "Form fills" ? "" : row.detail
                let text = [section.title, section.title == "Dictation" ? "voice speech push-to-talk PTT" : "", row.name, row.keys, detail].joined(separator: " ")
                return words.allSatisfy { word in
                    if section.topic == .snippets && word.hasPrefix(";") {
                        return row.keys.hasPrefix(word)
                    }
                    if let modifier = aliases[word.lowercased()], row.keys.contains(modifier) { return true }
                    if word.count == 1 && word.first?.isLetter == true {
                        return row.keys.localizedCaseInsensitiveContains(word)
                    }
                    return text.localizedStandardContains(word)
                }
            }
            guard !rows.isEmpty else { return nil }
            return ShortcutSection(title: section.title, icon: section.icon, rows: rows)
        }
    }

    var body: some View {
        let results = matches
        let visible = results.filter { topic == .all || $0.topic == topic }
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                brand
                Spacer(minLength: 0)
                // Tabs and search claim width first; the brand name gives way at narrow widths.
                filters(results).layoutPriority(1)
                Spacer(minLength: 0)
                searchField.layoutPriority(1)
            }
            .padding(.leading, 84)
            .padding(.trailing, 16)
            .frame(height: 56)
            Divider()
            GeometryReader { geometry in
                Group {
                    if topic == .recordings {
                        RecordingsView(meetings: meetings, search: search, boardVisible: boardVisible)
                            .padding(14)
                    } else if topic == .dictation {
                        HStack(alignment: .top, spacing: 12) {
                            if let shortcuts = visible.first {
                                AtlasCard(section: shortcuts, lanes: 1)
                                    .frame(width: 340)
                            }
                            VoiceHistoryView(search: search, boardVisible: boardVisible)
                        }
                        .padding(14)
                    } else if visible.isEmpty {
                        ContentUnavailableView {
                            Label("No matching shortcuts", systemImage: "magnifyingglass")
                        } actions: {
                            Button("Show all shortcuts") {
                                topic = .all
                                search = ""
                            }
                        }
                    } else {
                        ScrollView {
                            AtlasBoard(sections: visible, topic: topic, filtering: !search.isEmpty,
                                       count: geometry.size.width >= 1130 ? 4 : 3)
                                .padding(14)
                        }
                        .coordinateSpace(name: "boardViewport")
                        .id([topic.rawValue, search])
                    }
                }
                .onPreferenceChange(DateFrame.self) { frame in
                    dateVisible = !frame.isEmpty && CGRect(origin: .zero, size: geometry.size).intersects(frame)
                }
            }
            .background {
                RadialGradient(colors: [Atlas.blue.opacity(0.065), .clear],
                               center: .topLeading, startRadius: 0, endRadius: 680)
                    .background(Color.black.opacity(0.17))
            }
        }
        .task(id: boardVisible && dateVisible) {
            guard boardVisible && dateVisible else { return }
            while !Task.isCancelled {
                if let index = sections.firstIndex(where: { $0.title == "Date & time" }) {
                    sections[index] = Snippets.dateSection
                }
                let remaining = 60 - Date().timeIntervalSince1970.truncatingRemainder(dividingBy: 60)
                do { try await Task.sleep(for: .seconds(remaining)) } catch { return }
            }
        }
        .onChange(of: boardVisible) { _, visible in
            if visible && stale { rebuild() }
        }
        .onReceive(NotificationCenter.default.publisher(for: Snippets.changed)) { _ in invalidate() }
        .onReceive(NotificationCenter.default.publisher(for: AppLookupCache.changed)) { _ in invalidate() }
        .onExitCommand {
            if !search.isEmpty { search = "" }
            else if topic != .all { topic = .all }
            else { NSApp.keyWindow?.performClose(nil) }
        }
    }

    private func invalidate() {
        if boardVisible { rebuild() } else { stale = true }
    }

    private func rebuild() {
        sections = ShortcutCatalog.sections
        stale = false
    }

    private var brand: some View {
        HStack(spacing: 9) {
            Image(systemName: "bolt.fill")
                .font(.system(size: 17, weight: .heavy))
                .foregroundStyle(Color(red: 0.05, green: 0.13, blue: 0.23))
                .frame(width: 29, height: 29)
                .background(LinearGradient(colors: [.mint, Atlas.blue], startPoint: .topLeading,
                                           endPoint: .bottomTrailing), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.white.opacity(0.28)))
                .shadow(color: Atlas.blue.opacity(0.2), radius: 8, y: 2)
                .accessibilityHidden(true)
            ViewThatFits(in: .horizontal) {
                Text("Automation").font(.system(size: 17, weight: .bold)).fixedSize()
                Color.clear.frame(width: 0, height: 1)
            }
        }
    }

    private func filters(_ results: [ShortcutSection]) -> some View {
        // Seven tabs with counts overflow at the 870 px minimum width; drop counts before truncating names.
        ViewThatFits(in: .horizontal) {
            filterBar(results, counts: true)
            filterBar(results, counts: false)
        }
    }

    private func filterBar(_ results: [ShortcutSection], counts: Bool) -> some View {
        HStack(spacing: 2) {
            ForEach(AtlasTopic.allCases, id: \.self) { item in
                let count = results.filter { item == .all || item == $0.topic }
                    .reduce(0) { $0 + $1.rows.count }
                Button {
                    topic = item
                } label: {
                    HStack(spacing: 5) {
                        Text(item.rawValue).font(.system(size: 12.5, weight: .semibold))
                        if counts {
                            Text("\(count)").monospacedDigit().font(.system(size: 11, weight: .medium))
                                .opacity(topic == item ? 0.9 : 0.72)
                        }
                    }
                    .foregroundStyle(topic == item ? Atlas.blue : Atlas.secondary)
                    .padding(.horizontal, counts ? 10 : 9)
                    .frame(height: 27)
                    .background(topic == item ? Atlas.blue.opacity(0.16) : .clear, in: Capsule())
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .keyboardShortcut(item.shortcut)
                .accessibilityAddTraits(topic == item ? .isSelected : [])
                .help("\(item.rawValue)  ⌘\(String(item.shortcut.character))")
            }
        }
        .fixedSize()
        .padding(3)
        .background(.black.opacity(0.24), in: Capsule())
        .overlay(Capsule().strokeBorder(.white.opacity(0.065)))
    }

    private var searchPlaceholder: String {
        switch topic {
        case .dictation: "Search dictations"
        case .recordings: "Search recordings"
        default: "Search shortcuts"
        }
    }

    private var searchHelp: String {
        switch topic {
        case .dictation: "Find dictations or shortcuts"
        case .recordings: "Find recordings"
        default: "Find shortcuts"
        }
    }

    private var searchField: some View {
        HStack(spacing: 7) {
            Button {
                searching = true
                NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: nil)
            } label: {
                Label(searchHelp, systemImage: "magnifyingglass").labelStyle(.iconOnly)
            }
            .keyboardShortcut("f")
            .buttonStyle(.plain)
            TextField(searchPlaceholder, text: $search)
                .textFieldStyle(.plain)
                .focused($searching)
                .foregroundStyle(Atlas.ink)
                .font(.system(size: 13))
            if !search.isEmpty {
                Button("Clear search", systemImage: "xmark.circle.fill") {
                    search = ""
                    searching = true
                }
                .labelStyle(.iconOnly).buttonStyle(.plain)
            } else {
                Text("⌘F").font(.system(size: 11, weight: .medium)).accessibilityHidden(true)
            }
        }
        .foregroundStyle(Atlas.secondary)
        .padding(.horizontal, 10)
        .frame(minWidth: 142, idealWidth: 218, maxWidth: 238, minHeight: 31)
        .background(.black.opacity(0.22), in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9)
            .strokeBorder(searching ? Atlas.blue.opacity(0.76) : .white.opacity(0.12)))
    }
}

private struct AtlasBoard: View {
    let sections: [ShortcutSection]
    let topic: AtlasTopic
    let filtering: Bool
    let count: Int

    var body: some View {
        if topic == .all && !filtering {
            // Keep related controls together and align the break before the longer snippet tables.
            let primary = [
                ["App switching"],
                ["AI model", "AI effort", "AI speed", "Workflowy"],
                ["Dictation", "Recording", "AJAZZ", "Foot pedals"],
                ["Date & time", "AI coding"],
            ]
            let titles = primary.prefix(count).flatMap { $0 }
            VStack(spacing: 16) {
                columns(primary.prefix(count).map { names in
                    names.compactMap { title in sections.first { $0.title == title } }
                })
                let rest = sections.filter { !titles.contains($0.title) }
                if rest.count > count {
                    columns([Array(rest.dropLast(2))] + rest.suffix(2).map { [$0] })
                } else if !rest.isEmpty {
                    columns(rest.map { [$0] }, wide: rest.count == 2)
                }
            }
        } else if topic == .apps, let apps = sections.first {
            AtlasCard(section: apps, lanes: min(count, max(1, (apps.rows.count + 6) / 7)))
                .frame(maxWidth: apps.rows.count < 8 ? 440 : .infinity)
        } else {
            columns(distributed)
        }
    }

    private var distributed: [[ShortcutSection]] {
        var groups = Array(repeating: [ShortcutSection](), count: min(count, sections.count))
        var heights = Array(repeating: 0, count: groups.count)
        for section in sections.sorted(by: { $0.rows.count > $1.rows.count }) {
            guard let index = heights.indices.min(by: { heights[$0] < heights[$1] }) else { break }
            groups[index].append(section)
            heights[index] += section.rows.count + 2
        }
        return groups
    }

    private func columns(_ groups: [[ShortcutSection]], wide: Bool = false) -> some View {
        HStack(alignment: .top, spacing: 12) {
            ForEach(groups.indices, id: \.self) { index in
                VStack(spacing: 12) {
                    ForEach(groups[index], id: \.title) { section in
                        AtlasCard(section: section, lanes: wide ? 2 : 1)
                            .background {
                                if section.title == "Date & time" {
                                    GeometryReader { proxy in
                                        Color.clear.preference(key: DateFrame.self,
                                            value: proxy.frame(in: .named("boardViewport")))
                                    }
                                }
                            }
                    }
                }
                .frame(maxWidth: .infinity)
            }
        }
        .frame(maxWidth: groups.count == 1 ? 440 : groups.count == 2 && !wide ? 860 : .infinity)
    }
}
