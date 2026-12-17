import AppKit
import Combine

@MainActor
final class PasteStackController: ObservableObject {
    struct StackItem: Identifiable, Equatable {
        let id: Int64
        let contentHash: Data
        let preview: String
        let body: String
    }

    @Published private(set) var items: [StackItem] = []
    @Published private(set) var nextIndex: Int = 0
    @Published private(set) var isDoneFlash: Bool = false
    var isActive: Bool { !items.isEmpty }

    private let store: ClipboardStore
    private let coordinator: PasteboardCoordinator
    private let monitor: ClipboardMonitor
    private let showHUD: Bool
    private var hud: PasteStackHUD?
    private var armedClipboardGeneration: Int?
    private var generation = 0
    private var advancing = false
    private var advanceTask: Task<Void, Never>?
    private var dismissal: Task<Void, Never>?
    private var lookup: Task<Void, Never>?

    init(store: ClipboardStore, coordinator: PasteboardCoordinator = MainActor.assumeIsolated { .shared },
         monitor: ClipboardMonitor, showHUD: Bool = true) {
        self.store = store
        self.coordinator = coordinator
        self.monitor = monitor
        self.showHUD = showHUD
    }

    func pastePreviousItem() {
        guard let target = VoiceTarget(manualPaste: true) else { return }
        pastePreviousItem(into: target)
    }

    func pastePreviousItem(into target: PasteboardTarget) {
        lookup?.cancel()
        let count = monitor.pasteboard.changeCount
        lookup = Task { [weak self, monitor, store] in
            await monitor.captureBeforeLookup()
            guard !Task.isCancelled, let clip = try? await store.secondMostRecent(),
                  !Task.isCancelled, let self, monitor.pasteboard.changeCount == count else { return }
            self.begin([clip], into: target)
        }
    }

    func startStack(fromOldestSeq seq: Int64, target: VoiceTarget?) {
        lookup?.cancel()
        let count = monitor.pasteboard.changeCount
        lookup = Task { [weak self, store] in
            guard let clips = try? await store.prefixStack(throughSeq: seq), !Task.isCancelled, let self,
                  self.monitor.pasteboard.changeCount == count else { return }
            self.startStack(clips: clips, target: target)
        }
    }

    func startStack(clips: [ClipboardClip], target: VoiceTarget?) {
        begin(clips, into: target)
    }

    func begin(_ clips: [ClipboardClip], into target: PasteboardTarget?) {
        guard let first = clips.first else { return }
        dismiss()
        if clips.count == 1 {
            if let target {
                coordinator.pasteVerbatim(first.body, into: target) { [monitor] success in
                    if success { monitor.bumpToMostRecent(contentHash: first.summary.contentHash) }
                }
            } else if coordinator.copyPlainText(first.body, recordInHistory: false) {
                monitor.bumpToMostRecent(contentHash: first.summary.contentHash)
            }
            return
        }

        items = clips.map {
            StackItem(id: $0.summary.id, contentHash: $0.summary.contentHash,
                      preview: $0.summary.preview, body: $0.body)
        }
        guard let target else { return arm(0) }
        advancing = true
        dismissAfterIdle()
        coordinator.pasteVerbatim(first.body, into: target, settleDelay: 0.16) { [weak self, generation] success in
            guard let self, self.generation == generation else { return }
            guard success else { return self.dismiss() }
            self.advance()
        }
        // pasteVerbatim writes synchronously, then waits for the target to consume ⌘V.
        if advancing { trackClipboard() }
    }

    func observeUserPasteKeystroke() {
        guard isActive, !isDoneFlash, !advancing else { return }
        advancing = true
        advanceTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(160)) } catch { return }
            guard !Task.isCancelled else { return }
            self?.advance()
        }
    }

    private func advance() {
        advancing = false
        guard isActive, monitor.pasteboard.changeCount == armedClipboardGeneration else { return dismiss() }
        if nextIndex + 1 < items.count {
            arm(nextIndex + 1)
        } else {
            nextIndex = items.count
            isDoneFlash = true
            scheduleDismissal(after: .seconds(4))
        }
    }

    func stepBack() {
        jumpTo(index: nextIndex - 1)
    }

    func jumpTo(index: Int) {
        guard isActive else { return }
        arm(min(max(0, index), items.count - 1))
    }

    private func arm(_ index: Int) {
        cancelPendingActions()
        guard coordinator.copyPlainText(items[index].body, recordInHistory: false) else { return dismiss() }
        trackClipboard()
        guard isActive else { return }
        nextIndex = index
        isDoneFlash = false
        dismissAfterIdle()
        if showHUD, hud == nil {
            hud = PasteStackHUD(controller: self)
            hud?.show()
        }
    }

    private func trackClipboard() {
        let count = monitor.pasteboard.changeCount
        guard coordinator.isOwnedGeneration(count) else { return dismiss() }
        armedClipboardGeneration = count
        monitor.onExternalChange = { [weak self] in self?.handleExternalCopy() }
    }

    func handleExternalCopy() {
        guard isActive else { return }
        // Preflight may finish saving an older copy after we've already armed the stack.
        if let captured = monitor.reportingGeneration, captured != monitor.pasteboard.changeCount { return }
        dismiss()
    }

    func handleClipDeleted(_ contentHash: Data) {
        lookup?.cancel()
        guard items.contains(where: { $0.contentHash == contentHash }) else { return }
        let removedBefore = items.prefix(nextIndex).filter { $0.contentHash == contentHash }.count
        let removedCurrent = items.indices.contains(nextIndex) && items[nextIndex].contentHash == contentHash
        items.removeAll { $0.contentHash == contentHash }
        guard isActive else { return dismiss() }
        nextIndex -= removedBefore
        if removedCurrent {
            guard monitor.pasteboard.changeCount == armedClipboardGeneration else { return dismiss() }
            jumpTo(index: nextIndex)
        }
    }

    func dismiss() {
        cancelPendingActions()
        hud?.orderOut(nil)
        hud = nil
        armedClipboardGeneration = nil
        items = []
        nextIndex = 0
        isDoneFlash = false
    }

    private func cancelPendingActions() {
        generation += 1
        monitor.onExternalChange = nil
        lookup?.cancel()
        advanceTask?.cancel()
        dismissal?.cancel()
        advancing = false
    }

    private func dismissAfterIdle() {
        scheduleDismissal(after: .seconds(600))
    }

    private func scheduleDismissal(after delay: Duration) {
        dismissal?.cancel()
        dismissal = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard !Task.isCancelled else { return }
            self?.dismiss()
        }
    }
}
