import SwiftUI

enum AtlasTopic: String, CaseIterable {
    case controls = "Controls"
    case snippets = "Snippets"
    case dictation = "Dictation"
    case recordings = "Recordings"
    case clipboard = "Clipboard"

    /// Letter shown on the tab: ⌘K, ⌘S, ⌘D, ⌘R, ⌘B.
    var letterShortcut: String {
        switch self {
        case .controls: "K"
        case .snippets: "S"
        case .dictation: "D"
        case .recordings: "R"
        case .clipboard: "B"
        }
    }

    /// Silent ⌘1–⌘5 alias for people with a number row.
    var shortcut: KeyEquivalent {
        KeyEquivalent(Character(String((Self.allCases.firstIndex(of: self) ?? 0) + 1)))
    }

    var icon: String {
        switch self {
        case .controls: "command"
        case .snippets: "text.quote"
        case .dictation: "waveform"
        case .recordings: "record.circle"
        case .clipboard: "doc.on.clipboard"
        }
    }

    /// Matches ⌘ plus a hardware key, so the shortcuts work on any keyboard layout.
    init?(commandKeyCode code: UInt16) {
        switch code {
        case 40, 18: self = .controls // K, 1
        case 1, 19: self = .snippets // S, 2
        case 2, 20: self = .dictation // D, 3
        case 15, 21: self = .recordings // R, 4
        case 11, 23: self = .clipboard // B, 5
        default: return nil
        }
    }

    /// Whether this tab lists the card. The Recording shortcuts live on Controls.
    func shows(_ section: ShortcutSection) -> Bool {
        switch self {
        case .controls: section.topic == .controls || section.topic == .recordings
        case .snippets: section.topic == .snippets
        case .dictation: section.topic == .dictation
        case .recordings, .clipboard: false
        }
    }
}

extension ShortcutSection {
    /// The card's home topic.
    var topic: AtlasTopic {
        switch title {
        case "Dictation": .dictation
        case "Recording": .recordings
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
    @ObservedObject var state: Setup
    @State private var dateVisible = false
    @State private var sections = ShortcutCatalog.sections
    // Set when snippets or installed apps change while hidden; the next show rebuilds once.
    @State private var stale = false
    @FocusState private var searching: Bool

    private var topic: AtlasTopic { state.topic }
    private var search: String { state.search }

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
        VStack(spacing: 0) {
            header
            Rectangle().fill(.white.opacity(0.07)).frame(height: 1)
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background {
                    RadialGradient(colors: [Atlas.blue.opacity(0.065), .clear],
                                   center: .topLeading, startRadius: 0, endRadius: 680)
                        .background(Color.black.opacity(0.17))
                }
        }
        .task(id: state.boardVisible && dateVisible) {
            guard state.boardVisible && dateVisible else { return }
            while !Task.isCancelled {
                if let index = sections.firstIndex(where: { $0.title == "Date & time" }) {
                    sections[index] = Snippets.dateSection
                }
                let remaining = 60 - Date().timeIntervalSince1970.truncatingRemainder(dividingBy: 60)
                do { try await Task.sleep(for: .seconds(remaining)) } catch { return }
            }
        }
        .onChange(of: state.boardVisible) { _, visible in
            if visible && stale { rebuild() }
        }
        .onChange(of: state.searchFocusRequest) { _, _ in searching = true }
        .onAppear { searching = true }
        .onReceive(NotificationCenter.default.publisher(for: Snippets.changed)) { _ in invalidate() }
        .onReceive(NotificationCenter.default.publisher(for: AppLookupCache.changed)) { _ in invalidate() }
    }

    private func invalidate() {
        if state.boardVisible { rebuild() } else { stale = true }
    }

    private func rebuild() {
        sections = ShortcutCatalog.sections
        stale = false
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(searching ? Atlas.ink.opacity(0.85) : Atlas.secondary)
                .accessibilityHidden(true)
            TextField("Search", text: $state.search)
                .textFieldStyle(.plain)
                .font(.system(size: 16))
                .foregroundStyle(Atlas.ink)
                .focused($searching)
                .frame(minWidth: 110)
            if !search.isEmpty {
                Button {
                    state.search = ""
                    searching = true
                } label: {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 13))
                }
                .buttonStyle(.plain)
                .foregroundStyle(Atlas.secondary)
                .help("Clear search")
                .accessibilityLabel("Clear search")
            }
            if topic == .clipboard, let model = state.clipboard {
                ClipboardLayoutBadge(model: model)
            }
            tabs.layoutPriority(1)
        }
        .padding(.leading, 18)
        .padding(.trailing, 10)
        .frame(height: 48)
    }

    private var tabs: some View {
        // Shortcut hints go first, then names; icons alone at the narrowest Clipboard width.
        ViewThatFits(in: .horizontal) {
            tabBar(names: true, keys: true)
            tabBar(names: true, keys: false)
            tabBar(names: false, keys: true)
            tabBar(names: false, keys: false)
        }
    }

    private func tabBar(names: Bool, keys: Bool) -> some View {
        HStack(spacing: 2) {
            ForEach(AtlasTopic.allCases, id: \.self) { item in
                let selected = topic == item
                Button {
                    state.topic = item
                } label: {
                    HStack(spacing: 5) {
                        if names {
                            Text(item.rawValue).font(.system(size: 12, weight: .semibold))
                        } else {
                            Image(systemName: item.icon).font(.system(size: 12, weight: .semibold))
                        }
                        if keys {
                            Text("⌘" + item.letterShortcut)
                                .font(.system(size: 10, weight: .medium, design: .monospaced))
                                .opacity(selected ? 0.75 : 0.55)
                        }
                    }
                    .foregroundStyle(selected ? Atlas.blue : Atlas.secondary)
                    .padding(.horizontal, names ? 9 : 8)
                    .frame(height: 26)
                    .background(selected ? Atlas.blue.opacity(0.16) : .clear, in: Capsule())
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(item.rawValue)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .help("\(item.rawValue)  ⌘\(item.letterShortcut)")
            }
        }
        .fixedSize()
        .padding(3)
        .background(.black.opacity(0.24), in: Capsule())
        .overlay(Capsule().strokeBorder(.white.opacity(0.065)))
    }

    // MARK: Content

    @ViewBuilder private var content: some View {
        switch topic {
        case .clipboard:
            if let model = state.clipboard, let monitor = state.clipboardMonitor {
                ClipboardView(model: model, monitor: monitor, enableHistory: { state.enableClipboardHistory() })
            } else {
                ContentUnavailableView("Clipboard history is unavailable", systemImage: "doc.on.clipboard",
                                       description: Text(state.error ?? "The clipboard database could not open."))
            }
        case .recordings:
            RecordingsView(meetings: state.meetings, search: search, boardVisible: state.boardVisible)
                .padding(14)
        case .dictation:
            dictation
        case .controls, .snippets:
            board
        }
    }

    private var dictation: some View {
        HStack(alignment: .top, spacing: 12) {
            ScrollView(.vertical) {
                VStack(spacing: 12) {
                    if let shortcuts = matches.first(where: { $0.topic == .dictation }) {
                        AtlasCard(section: shortcuts, lanes: 1)
                    }
                    DictationSettingsCard()
                }
            }
            .scrollIndicators(.never)
            .frame(width: 340)
            VoiceHistoryView(search: search, boardVisible: state.boardVisible)
        }
        .padding(14)
    }

    private var board: some View {
        let visible = matches.filter { topic.shows($0) }
        return GeometryReader { geometry in
            Group {
                if visible.isEmpty {
                    ContentUnavailableView {
                        Label("No matching shortcuts", systemImage: "magnifyingglass")
                    } actions: {
                        Button("Clear search") { state.search = "" }
                    }
                } else {
                    ScrollView {
                        AtlasBoard(sections: visible, topic: topic, filtering: !search.isEmpty,
                                   wide: geometry.size.width >= 1080)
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
    }
}

// MARK: - Board

private struct AtlasBoard: View {
    let sections: [ShortcutSection]
    let topic: AtlasTopic
    let filtering: Bool
    let wide: Bool

    private var count: Int { wide ? 4 : 3 }

    private func named(_ titles: [String]) -> [ShortcutSection] {
        titles.compactMap { title in sections.first { $0.title == title } }
    }

    var body: some View {
        if topic == .controls && !filtering {
            controls
        } else {
            columns(distributed(sections, into: count))
        }
    }

    /// Apps across the top, everyday keys, then AI, then the hardware at the bottom.
    private var controls: some View {
        let apps = named(["App switching"])
        let keys = named(["Clipboard", "Workflowy", "Apple Music", "Recording"])
        let ai = named(["AI model", "AI effort", "AI speed"])
        let hardware = named(["Foot pedals", "AJAZZ"])
        let placed = Set((apps + keys + ai + hardware).map(\.title))
        let rest = sections.filter { !placed.contains($0.title) }
        return VStack(spacing: 12) {
            ForEach(apps, id: \.title) { section in
                AtlasCard(section: section, lanes: min(count, max(1, (section.rows.count + 6) / 7)))
            }
            if !keys.isEmpty {
                columns(distributed(keys, into: wide ? 4 : 2))
            }
            if !ai.isEmpty {
                columns(ai.map { [$0] })
            }
            if !hardware.isEmpty {
                columns(hardware.map { [$0] })
            }
            if !rest.isEmpty {
                columns(distributed(rest, into: count))
            }
        }
    }

    /// Fill columns tallest card first, always into the shortest column.
    private func distributed(_ sections: [ShortcutSection], into count: Int) -> [[ShortcutSection]] {
        var groups = Array(repeating: [ShortcutSection](), count: max(1, min(count, sections.count)))
        var heights = Array(repeating: 0, count: groups.count)
        for section in sections.sorted(by: { $0.rows.count > $1.rows.count }) {
            guard let index = heights.indices.min(by: { heights[$0] < heights[$1] }) else { break }
            groups[index].append(section)
            heights[index] += section.rows.count + 2
        }
        return groups
    }

    private func columns(_ groups: [[ShortcutSection]]) -> some View {
        HStack(alignment: .top, spacing: 12) {
            ForEach(groups.indices, id: \.self) { index in
                VStack(spacing: 12) {
                    ForEach(groups[index], id: \.title) { section in
                        AtlasCard(section: section, lanes: 1)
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
        .frame(maxWidth: groups.count == 1 ? 440 : .infinity)
    }
}

// MARK: - Dictation settings

/// The Raw, Transcript and Polished choices, styled like the shortcut cards.
private struct DictationSettingsCard: View {
    @AppStorage("RawProvider") private var rawProvider = "Function"
    @AppStorage("TranscriptMode") private var transcriptMode = TranscriptMode.selected()
    @AppStorage("PolishProvider") private var polishProvider = PolishProvider.function
    @AppStorage("ComparePolish") private var comparePolish = false
    @AppStorage("CompareMessengerRaw") private var compareMessengerRaw = false
    @AppStorage("CompareRaw") private var compareRaw = false

    private let accent = Color(red: 0.42, green: 1, blue: 0.79)

    private var selectedModel: String {
        (VoiceProvider(rawValue: rawProvider) ?? .elevenLabs).modelName
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(accent)
                    .frame(width: 24, height: 24)
                    .background(accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 7))
                Text("Dictation settings").font(.system(size: 14, weight: .semibold))
                Spacer(minLength: 2)
            }
            .frame(height: 39)
            .padding(.horizontal, 12)
            .accessibilityAddTraits(.isHeader)

            VStack(spacing: 2) {
                setting("Raw", icon: "waveform",
                        help: "Insert " + selectedModel + (compareRaw ? " and compare all raw providers" : " only")) {
                    Menu {
                        Picker("Insert raw text from", selection: $rawProvider) {
                            ForEach(VoiceProvider.allCases, id: \.rawValue) { provider in
                                Text(provider.modelName).tag(provider.rawValue)
                            }
                        }.pickerStyle(.inline)
                        Divider()
                        Toggle("Run all for comparison", isOn: $compareRaw)
                        Divider()
                        Toggle("Compare Function and Aqua in Russian-enabled chats", isOn: $compareMessengerRaw)
                    } label: {
                        Text(selectedModel + (compareRaw ? " + all" : ""))
                    }
                }
                setting("Transcript", icon: "captions.bubble", help: "Live transcript when Zoom or ElevenLabs is the primary provider") {
                    Menu {
                        Picker("Transcript", selection: $transcriptMode) {
                            ForEach(TranscriptMode.allCases, id: \.self) { mode in
                                Text(mode.rawValue).tag(mode)
                            }
                        }.pickerStyle(.inline)
                    } label: {
                        Text(transcriptMode.rawValue)
                    }
                }
                setting("Polished", icon: "sparkles",
                        help: "Insert " + polishProvider.rawValue + (comparePolish ? " and compare both in Dictation history" : "") + ". Function keeps the raw transcript.") {
                    Menu {
                        Picker("Insert polished text from", selection: $polishProvider) {
                            ForEach(PolishProvider.allCases, id: \.self) { provider in
                                Text(provider.rawValue).tag(provider)
                            }
                        }.pickerStyle(.inline)
                        Divider()
                        Toggle("Run all for comparison", isOn: $comparePolish)
                    } label: {
                        Text(polishProvider.rawValue + (comparePolish ? " + all" : ""))
                    }
                }
            }
            .padding(.horizontal, 6)
        }
        .padding(.bottom, 8)
        .foregroundStyle(Atlas.ink)
        .background {
            shape.fill(Color(red: 0.138, green: 0.142, blue: 0.158))
                .overlay(shape.fill(LinearGradient(colors: [accent.opacity(0.065), .clear],
                                                   startPoint: .topLeading, endPoint: .init(x: 0.75, y: 0.52))))
                .overlay(shape.strokeBorder(LinearGradient(colors: [.white.opacity(0.15), .white.opacity(0.065)],
                                                          startPoint: .top, endPoint: .bottom)))
                .shadow(color: .black.opacity(0.17), radius: 4, y: 2)
        }
    }

    private func setting<Control: View>(_ name: String, icon: String, help: String,
                                        @ViewBuilder control: () -> Control) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(Atlas.secondary)
                .frame(width: 18)
            Text(name).font(.system(size: 12.5, weight: .medium))
            Spacer(minLength: 6)
            control()
                .menuStyle(.borderlessButton)
                .fixedSize()
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Atlas.blue)
        }
        .frame(height: 30)
        .padding(.horizontal, 7)
        .background(.black.opacity(0.13), in: RoundedRectangle(cornerRadius: 7))
        .help(help)
    }
}
