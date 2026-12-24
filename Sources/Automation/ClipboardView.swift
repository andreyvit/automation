import AppKit
import Combine
import SwiftUI

/// What the Clipboard asks the window to do with a stack.
enum ClipboardStackRequest {
    /// The top of history down to this clip. Only when no search filters the list.
    case oldestSeq(Int64)
    /// Exactly these clips, in paste order.
    case clips([ClipboardClip])
}

/// The selected clip's text, ready for the preview pane.
struct ClipboardPreview {
    let summary: ClipboardClipSummary
    let bounded: ClipboardBoundedText
    let monospace: Bool
    /// Nil while only the stored row preview is known.
    let characterCount: Int?
    var isPlaceholder: Bool { characterCount == nil }
}

// MARK: - Model

@MainActor
final class ClipboardViewModel: ObservableObject {
    static let pageSize = 80

    @Published private(set) var items: [ClipboardClipSummary] = []
    @Published private(set) var loaded = false
    /// The other-layout query, only when it actually found something.
    @Published private(set) var translatedQuery: String?
    @Published private(set) var selection = ClipboardSelection()
    @Published private(set) var deleteArm = ClipboardDeleteArm()
    @Published private(set) var preview: ClipboardPreview?
    @Published private(set) var clipCount: Int?
    /// Bumped on every keyboard move so the list scrolls the cursor into view.
    @Published private(set) var scrollTick = 0

    let store: ClipboardStore
    let monitor: ClipboardMonitor

    var onPaste: (String, Data?) -> Void = { _, _ in }
    var onStack: (ClipboardStackRequest) -> Void = { _ in }
    var onCopy: (String, Data) -> Void = { _, _ in }
    var onClose: () -> Void = {}
    /// True when the search field has selected text, so ⌘C copies that instead of the clip.
    var searchHasSelection: () -> Bool = { false }

    private(set) var query = ""
    private var active = false
    private var exhausted = false
    private var loadingMore = false
    private var generation = 0
    private var loadTask: Task<Void, Never>?
    private var previewTask: Task<Void, Never>?
    private var disarmTask: Task<Void, Never>?
    private var fullBody: (hash: Data, body: String)?
    private var seenRevision: Int
    private var monitorObservation: AnyCancellable?

    init(store: ClipboardStore, monitor: ClipboardMonitor) {
        self.store = store
        self.monitor = monitor
        seenRevision = monitor.revision
        // objectWillChange fires before the change lands; hop once to read the new revision.
        monitorObservation = monitor.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.monitorChanged() }
    }

    var selectedItem: ClipboardClipSummary? { items.indices.contains(selection.cursor) ? items[selection.cursor] : nil }
    var isActive: Bool { active }

    // MARK: Lifecycle

    func activate(query: String) {
        active = true
        self.query = query
        selection = ClipboardSelection()
        deleteArm.disarm()
        reload(keeping: nil)
        refreshCount()
    }

    func deactivate() {
        active = false
        loadTask?.cancel()
        previewTask?.cancel()
        deleteArm.disarm()
    }

    func setQuery(_ query: String) {
        guard query != self.query else { return }
        self.query = query
        selection = ClipboardSelection()
        deleteArm.disarm()
        guard active else { return }
        // A new keystroke makes the running search worthless.
        store.cancelReads()
        reload(keeping: nil)
    }

    private func monitorChanged() {
        guard monitor.revision != seenRevision else { return }
        seenRevision = monitor.revision
        refreshCount()
        guard active else { return }
        reload(keeping: selectedItem?.contentHash)
    }

    private func refreshCount() {
        Task { [store] in
            if let count = try? await store.totalClipCount() { self.clipCount = count }
        }
    }

    // MARK: Loading

    private func reload(keeping hash: Data?) {
        generation += 1
        let current = generation
        let query = query
        loadTask?.cancel()
        loadTask = Task { [store] in
            do {
                let page: [ClipboardClipSummary]
                var translated: String?
                if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    page = try await store.recent(limit: Self.pageSize)
                } else {
                    let result = try await store.search(query: query, limit: Self.pageSize)
                    page = result.items
                    translated = result.usedLayoutFallback ? result.translatedQuery : nil
                }
                guard current == self.generation, !Task.isCancelled else { return }
                self.items = page
                self.translatedQuery = translated
                self.exhausted = page.count < Self.pageSize
                self.loaded = true
                if let hash, let index = page.firstIndex(where: { $0.contentHash == hash }) {
                    // New copies push rows down; keep the cursor on the same clip.
                    let shift = index - self.selection.cursor
                    if shift != 0 { self.selection.move(by: shift, extend: false, itemCount: page.count) }
                } else {
                    self.selection.clamp(itemCount: page.count)
                }
                self.loadPreview()
            } catch {
                // Cancelled or interrupted by a newer query.
            }
        }
    }

    func rowAppeared(_ index: Int) {
        guard index >= items.count - 15 else { return }
        loadMore()
    }

    private func loadMore() {
        guard active, loaded, !exhausted, !loadingMore, let last = items.last else { return }
        loadingMore = true
        let current = generation
        let query = query
        Task { [store] in
            defer { self.loadingMore = false }
            do {
                let page: [ClipboardClipSummary]
                if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    page = try await store.recent(limit: Self.pageSize, beforeSeq: last.id)
                } else {
                    page = try await store.search(query: query, limit: Self.pageSize, beforeSeq: last.id).items
                }
                guard current == self.generation else { return }
                let known = Set(self.items.map(\.contentHash))
                self.items += page.filter { !known.contains($0.contentHash) }
                self.exhausted = page.count < Self.pageSize
            } catch {}
        }
    }

    private func loadPreview() {
        guard let item = selectedItem else {
            preview = nil
            return
        }
        let hash = item.contentHash
        if let fullBody, fullBody.hash == hash {
            setPreview(item, body: fullBody.body)
            return
        }
        if preview?.summary.contentHash != hash {
            // Show the stored row preview at once; the full text follows in a moment.
            let placeholder = item.preview
            preview = ClipboardPreview(summary: item,
                                       bounded: ClipboardRowFormatting.boundedPreviewText(placeholder),
                                       monospace: ClipboardRowFormatting.prefersMonospace(placeholder),
                                       characterCount: nil)
        }
        previewTask?.cancel()
        previewTask = Task { [store] in
            guard let body = try? await store.fetchBody(contentHash: hash), !Task.isCancelled,
                  self.selectedItem?.contentHash == hash else { return }
            self.fullBody = (hash, body)
            self.setPreview(item, body: body)
        }
    }

    private func setPreview(_ item: ClipboardClipSummary, body: String) {
        preview = ClipboardPreview(summary: item, bounded: ClipboardRowFormatting.boundedPreviewText(body),
                                   monospace: ClipboardRowFormatting.prefersMonospace(body),
                                   characterCount: body.count)
    }

    private func body(of item: ClipboardClipSummary) async -> String? {
        if let fullBody, fullBody.hash == item.contentHash { return fullBody.body }
        return try? await store.fetchBody(contentHash: item.contentHash)
    }

    private func clips(_ indices: [Int]) async -> [ClipboardClip] {
        var result: [ClipboardClip] = []
        for index in indices where items.indices.contains(index) {
            let item = items[index]
            if let body = await body(of: item) { result.append((item, body)) }
        }
        return result
    }

    // MARK: Selection

    private func selectionChanged(scroll: Bool) {
        deleteArm.disarm()
        if scroll { scrollTick += 1 }
        loadPreview()
        rowAppeared(selection.cursor)
    }

    func move(by delta: Int, extend: Bool) {
        selection.move(by: delta, extend: extend, itemCount: items.count)
        selectionChanged(scroll: true)
    }

    func extendSelection(to index: Int) {
        guard items.indices.contains(index) else { return }
        selection.extend(to: index)
        selectionChanged(scroll: false)
    }

    func select(_ index: Int) {
        guard items.indices.contains(index) else { return }
        selection.select(index)
        selectionChanged(scroll: false)
    }

    // MARK: Actions

    /// Handles one key. Returns false to let the search field have it.
    func handle(_ command: ClipboardKeyCommand, isRepeat: Bool) -> Bool {
        switch command {
        case .up: move(by: -1, extend: false)
        case .down: move(by: 1, extend: false)
        case .extendUp: move(by: -1, extend: true)
        case .extendDown: move(by: 1, extend: true)
        case .paste:
            guard !isRepeat else { return true }
            if selection.isMulti { stack(selection.stackOrder) } else { paste(index: selection.cursor) }
        case .stackFromHere:
            guard !isRepeat else { return true }
            if selection.isMulti { stack(selection.stackOrder) } else { stackFromHere(index: selection.cursor) }
        case .pasteAll:
            guard !isRepeat else { return true }
            pasteAll()
        case .reverse:
            selection.toggleReverse()
        case .delete:
            guard !isRepeat else { return true }
            pressDelete()
        case .close:
            onClose()
        case .copy:
            if searchHasSelection() { return false }
            copy(index: selection.cursor)
        }
        return true
    }

    func paste(index: Int) {
        guard items.indices.contains(index) else { return }
        let item = items[index]
        Task {
            guard let body = await body(of: item) else { return }
            onPaste(body, item.contentHash)
        }
    }

    func stackFromHere(index: Int) {
        guard items.indices.contains(index) else { return }
        if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            onStack(.oldestSeq(items[index].id))
        } else {
            // A filtered list is not a prefix of history: stack exactly the rows on screen.
            stack(Array((0...index).reversed()))
        }
    }

    private func stack(_ order: [Int]) {
        Task {
            let clips = await clips(order)
            guard !clips.isEmpty else { return }
            onStack(.clips(clips))
        }
    }

    private func pasteAll() {
        let order = selection.isMulti ? selection.stackOrder : selection.prefixOrder
        Task {
            let clips = await clips(order)
            guard !clips.isEmpty else { return }
            onPaste(ClipboardRowFormatting.joinForPasteAll(clips.map(\.body)), clips.count == 1 ? clips[0].summary.contentHash : nil)
        }
    }

    func copy(index: Int) {
        guard items.indices.contains(index) else { return }
        let item = items[index]
        Task {
            guard let body = await body(of: item) else { return }
            onCopy(body, item.contentHash)
        }
    }

    private func pressDelete() {
        guard let item = selectedItem else { return }
        let now = Date()
        if deleteArm.press(item.contentHash, now: now) {
            delete(item.contentHash)
        } else {
            disarmTask?.cancel()
            disarmTask = Task {
                try? await Task.sleep(for: .seconds(ClipboardDeleteArm.window))
                guard !Task.isCancelled, self.deleteArm.armedAt == now else { return }
                self.deleteArm.disarm()
            }
        }
    }

    /// Context menu delete: an explicit choice, so no second press.
    func delete(index: Int) {
        guard items.indices.contains(index) else { return }
        delete(items[index].contentHash)
    }

    private func delete(_ hash: Data) {
        deleteArm.disarm()
        monitor.deletePermanently(contentHash: hash)
        if fullBody?.hash == hash { fullBody = nil }
        items.removeAll { $0.contentHash == hash }
        if let clipCount { self.clipCount = max(0, clipCount - 1) }
        selection.clamp(itemCount: items.count)
        if selection.isMulti { selection.select(selection.cursor) }
        loadPreview()
    }

    func isArmed(_ item: ClipboardClipSummary) -> Bool {
        deleteArm.isArmed(item.contentHash, now: Date())
    }
}

// MARK: - App icons

/// Real app icons for clip sources, resolved off the main thread and cached by bundle ID.
@MainActor
final class ClipboardAppIcons: ObservableObject {
    static let shared = ClipboardAppIcons()

    @Published private var icons: [String: NSImage] = [:]
    private var pending = Set<String>()
    private var missing = Set<String>()
    private let queue = DispatchQueue(label: "Automation.clipboardIcons", qos: .userInitiated)

    func icon(for bundleID: String?) -> NSImage? {
        guard let bundleID else { return nil }
        if let icon = icons[bundleID] { return icon }
        guard !pending.contains(bundleID), !missing.contains(bundleID) else { return nil }
        pending.insert(bundleID)
        queue.async {
            let icon = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
                .map { NSWorkspace.shared.icon(forFile: $0.path) }
            icon?.size = NSSize(width: 32, height: 32)
            DispatchQueue.main.async {
                self.pending.remove(bundleID)
                if let icon { self.icons[bundleID] = icon } else { self.missing.insert(bundleID) }
            }
        }
        return nil
    }
}

struct ClipboardAppIcon: View {
    let bundleID: String?
    let appName: String?
    @ObservedObject var icons = ClipboardAppIcons.shared

    var body: some View {
        if let image = icons.icon(for: bundleID) {
            Image(nsImage: image).resizable().interpolation(.high).frame(width: 16, height: 16)
        } else {
            let letter = (appName ?? bundleID?.split(separator: ".").last.map(String.init) ?? "?").prefix(1).uppercased()
            Text(letter)
                .font(.system(size: 9, weight: .bold, design: .rounded))
                .foregroundStyle(Atlas.secondary)
                .frame(width: 16, height: 16)
                .background(.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
        }
    }
}

// MARK: - View

struct ClipboardView: View {
    @ObservedObject var model: ClipboardViewModel
    @ObservedObject var monitor: ClipboardMonitor
    let enableHistory: () -> Void
    @State private var dismissedNotice: String?

    var body: some View {
        VStack(spacing: 0) {
            if monitor.accessStatus != .ready {
                ClipboardAccessBanner(status: monitor.accessStatus, enable: enableHistory)
                    .padding(.horizontal, 12)
                    .padding(.top, 10)
            }
            if let notice = monitor.lastNotice, notice != dismissedNotice {
                HStack(spacing: 7) {
                    Image(systemName: "info.circle")
                    Text(notice).lineLimit(1).truncationMode(.tail)
                    Button {
                        dismissedNotice = notice
                    } label: {
                        Image(systemName: "xmark").font(.system(size: 9, weight: .bold))
                    }
                    .buttonStyle(.plain)
                    .help("Dismiss")
                }
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(Atlas.secondary)
                .padding(.horizontal, 10)
                .frame(height: 24)
                .background(.white.opacity(0.06), in: Capsule())
                .padding(.top, 8)
            }
            GeometryReader { geometry in
                VStack(spacing: 0) {
                    ClipboardList(model: model)
                        .frame(height: max(120, (geometry.size.height * 0.6).rounded()))
                    Rectangle().fill(.white.opacity(0.08)).frame(height: 1)
                    ClipboardPreviewPane(model: model)
                }
            }
        }
    }
}

private struct ClipboardAccessBanner: View {
    let status: ClipboardMonitor.AccessStatus
    let enable: () -> Void

    var body: some View {
        HStack(spacing: 11) {
            Image(systemName: status == .needsConsent ? "doc.on.clipboard" : "lock.shield")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Atlas.apricot)
                .frame(width: 28, height: 28)
                .background(Atlas.apricot.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(Atlas.ink)
                Text(detail).font(.system(size: 11.5)).foregroundStyle(Atlas.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            if status == .needsConsent {
                Button("Enable Clipboard History", action: enable)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            } else {
                Button("Open System Settings…") {
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Pasteboard")!)
                }
                .controlSize(.small)
            }
        }
        .padding(10)
        .background(Atlas.apricot.opacity(0.07), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(Atlas.apricot.opacity(0.22)))
    }

    private var title: String {
        switch status {
        case .needsConsent: "Clipboard history is off"
        case .askEveryTime: "macOS asks before every clipboard read"
        case .denied: "Clipboard access is denied"
        case .ready: ""
        }
    }

    private var detail: String {
        switch status {
        case .needsConsent: "Automation keeps plain text you copy, on this Mac only. Passwords and concealed copies are skipped."
        case .askEveryTime, .denied: "Set Automation to Allow under Privacy & Security → Paste from Other Apps."
        case .ready: ""
        }
    }
}

private struct ClipboardList: View {
    @ObservedObject var model: ClipboardViewModel

    var body: some View {
        if model.loaded && model.items.isEmpty {
            VStack(spacing: 6) {
                Image(systemName: model.query.isEmpty ? "doc.on.clipboard" : "magnifyingglass")
                    .font(.system(size: 22, weight: .light))
                    .foregroundStyle(Atlas.secondary.opacity(0.7))
                Text(model.query.isEmpty ? "Nothing copied yet" : "No matching clips")
                    .font(.system(size: 13, weight: .semibold))
                Text(model.query.isEmpty ? "Copy any text and it shows up here." : "Try fewer letters, or the other keyboard layout.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(Atlas.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollViewReader { proxy in
                ScrollView(.vertical) {
                    TimelineView(.everyMinute) { context in
                        LazyVStack(spacing: 1) {
                            ForEach(Array(model.items.enumerated()), id: \.element.contentHash) { index, item in
                                row(index, item, now: context.date)
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                    }
                }
                .onChange(of: model.scrollTick) { _, _ in
                    guard let hash = model.selectedItem?.contentHash else { return }
                    withAnimation(.easeOut(duration: 0.12)) { proxy.scrollTo(hash) }
                }
                .onChange(of: model.query) { _, _ in
                    if let first = model.items.first?.contentHash { proxy.scrollTo(first, anchor: .top) }
                }
            }
        }
    }

    private func row(_ index: Int, _ item: ClipboardClipSummary, now: Date) -> some View {
        ClipboardRow(item: item, selected: model.selection.cursor == index || model.selection.range?.contains(index) == true,
                     cursor: model.selection.cursor == index, armed: model.isArmed(item),
                     order: model.selection.order(of: index), now: now)
            .id(item.contentHash)
            .contentShape(Rectangle())
            .onTapGesture {
                if NSEvent.modifierFlags.contains(.shift) {
                    model.extendSelection(to: index)
                } else {
                    model.select(index)
                    model.paste(index: index)
                }
            }
            .contextMenu {
                Button("Paste") { model.paste(index: index) }
                Button("Copy") { model.copy(index: index) }
                Button("Start Stack from here") { model.stackFromHere(index: index) }
                Divider()
                Button("Delete permanently", role: .destructive) { model.delete(index: index) }
            }
            .onAppear { model.rowAppeared(index) }
    }
}

private struct ClipboardRow: View {
    let item: ClipboardClipSummary
    let selected: Bool
    let cursor: Bool
    let armed: Bool
    let order: Int?
    let now: Date
    @State private var hovered = false

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            leading.padding(.top, 1)
            content
                .font(.system(size: 12.5))
                .foregroundStyle(Atlas.ink)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(ClipboardRowFormatting.relativeTime(ms: item.lastCopiedAtMs, now: now))
                .font(.system(size: 11, weight: .medium).monospacedDigit())
                .foregroundStyle(Atlas.secondary.opacity(0.75))
                .padding(.top, 1)
                .fixedSize()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(background)
        .onHover { hovered = $0 }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(cursor ? .isSelected : [])
    }

    @ViewBuilder private var leading: some View {
        if let order {
            Text("\(order)")
                .font(.system(size: 9.5, weight: .bold, design: .rounded).monospacedDigit())
                .foregroundStyle(Color(red: 0.04, green: 0.16, blue: 0.13))
                .frame(width: 16, height: 16)
                .background(Color.mint, in: Circle())
        } else {
            ClipboardAppIcon(bundleID: item.sourceBundleID, appName: item.sourceAppName)
        }
    }

    @ViewBuilder private var content: some View {
        let newline = item.endsWithNewline ? Text(" ⏎").foregroundColor(Atlas.secondary.opacity(0.45)) : Text("")
        switch ClipboardRowFormatting.rowContent(for: item) {
        case .url(let host, let path):
            HStack(spacing: 0) {
                Text(verbatim: host).foregroundStyle(Atlas.secondary.opacity(0.78)).layoutPriority(1)
                Text(verbatim: path).truncationMode(.middle)
                newline.fixedSize()
            }
            .lineLimit(1)
        case .token(let token):
            HStack(spacing: 0) {
                Text(verbatim: token).truncationMode(.middle)
                newline.fixedSize()
            }
            .lineLimit(1)
        case .text(let text):
            (Text(verbatim: text) + newline)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var background: some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        return shape
            .fill(armed ? Color.red.opacity(0.2) : selected ? Atlas.blue.opacity(0.16) : hovered ? .white.opacity(0.045) : .clear)
            .overlay(shape.strokeBorder(armed ? Color.red.opacity(0.55) : cursor && selected ? Atlas.blue.opacity(0.22) : .clear))
    }
}

private struct ClipboardPreviewPane: View {
    @ObservedObject var model: ClipboardViewModel

    var body: some View {
        VStack(spacing: 0) {
            if let preview = model.preview {
                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(verbatim: preview.bounded.text)
                            .font(preview.monospace ? .system(size: 12, design: .monospaced) : .system(size: 13))
                            .lineSpacing(preview.monospace ? 1.5 : 2.5)
                            .foregroundStyle(Atlas.ink.opacity(preview.isPlaceholder ? 0.7 : 1))
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if !preview.isPlaceholder, let note = ClipboardRowFormatting.truncationNote(preview.bounded) {
                            Label(note, systemImage: "text.append")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(Atlas.secondary)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                }
                .id(preview.summary.contentHash)
                ClipboardMetadataStrip(preview: preview, copy: { model.copy(index: model.selection.cursor) })
            } else {
                Text(model.loaded ? "" : "Loading…")
                    .font(.system(size: 12))
                    .foregroundStyle(Atlas.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.opacity(0.14))
    }
}

private struct ClipboardMetadataStrip: View {
    let preview: ClipboardPreview
    let copy: () -> Void

    var body: some View {
        let summary = preview.summary
        let lines = summary.lineCount
        HStack(spacing: 6) {
            ClipboardAppIcon(bundleID: summary.sourceBundleID, appName: summary.sourceAppName)
            Text(summary.sourceAppName ?? "Unknown app").foregroundStyle(Atlas.ink.opacity(0.85))
            dot
            Text(ClipboardRowFormatting.absoluteTime(ms: summary.lastCopiedAtMs, now: Date()))
            dot
            Text((preview.characterCount.map { "\($0.formatted()) chars" } ?? "…") + " · \(lines.formatted()) \(lines == 1 ? "line" : "lines")")
                .monospacedDigit()
            Spacer(minLength: 8)
            Button(action: copy) {
                Label("Copy", systemImage: "doc.on.doc").font(.system(size: 11.5, weight: .medium))
            }
            .buttonStyle(.plain)
            .foregroundStyle(Atlas.blue)
            .help("Copy this clip to the clipboard (⌘C)")
        }
        .font(.system(size: 11.5))
        .foregroundStyle(Atlas.secondary)
        .lineLimit(1)
        .padding(.horizontal, 14)
        .frame(height: 30)
        .overlay(alignment: .top) { Rectangle().fill(.white.opacity(0.06)).frame(height: 1) }
    }

    private var dot: some View {
        Text("·").foregroundStyle(Atlas.secondary.opacity(0.6))
    }
}

// MARK: - Window chrome pieces

/// Bottom-bar hints for the Clipboard tab.
struct ClipboardHints: View {
    @ObservedObject var model: ClipboardViewModel

    var body: some View {
        HStack(spacing: 0) {
            if let item = model.selectedItem, model.isArmed(item) {
                Label("Press ⌃⌫ again to permanently delete", systemImage: "trash")
                    .foregroundStyle(Color(red: 1, green: 0.45, blue: 0.43))
            } else if model.selection.isMulti {
                hint("↩", "Start Stack (\(model.selection.count))")
                separator
                hint("Tab", model.selection.reversed ? "Oldest first" : "Reverse")
                separator
                hint("⌘⇧↩", "Paste All")
            } else {
                hint("↩", "Paste")
                separator
                hint("⌘↩", "Stack from here")
                separator
                hint("⌃⌫", "Delete")
            }
        }
        .lineLimit(1)
    }

    private func hint(_ keys: String, _ label: String) -> some View {
        HStack(spacing: 5) {
            Text(keys).foregroundStyle(Atlas.ink.opacity(0.78))
            Text(label)
        }
    }

    private var separator: some View {
        Text("·").padding(.horizontal, 8).foregroundStyle(Atlas.secondary.opacity(0.5))
    }
}

/// Violet badge in the search bar when RU↔EN layout fallback found the matches.
struct ClipboardLayoutBadge: View {
    @ObservedObject var model: ClipboardViewModel

    var body: some View {
        if let translated = model.translatedQuery {
            Label(translated, systemImage: "globe")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Atlas.violet)
                .lineLimit(1)
                .padding(.horizontal, 8)
                .frame(height: 22)
                .background(Atlas.violet.opacity(0.14), in: Capsule())
                .help("Also matched as typed on the other keyboard layout")
                .fixedSize()
        }
    }
}
