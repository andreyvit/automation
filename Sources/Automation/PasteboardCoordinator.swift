import AppKit
import Carbon.HIToolbox
import OSLog

protocol PasteboardTarget {
    func isStillCurrent() -> Bool
    func postKey(_ code: Int, flags: CGEventFlags) -> Bool
}

/// One writer at a time, including the interval while another app reads a posted paste.
@preconcurrency @MainActor
final class PasteboardCoordinator {
    static let shared = PasteboardCoordinator(board: .general)

    var preflightCaptureHandler: (() -> Void)?
    var isPickerBlockingAutoPaste: (() -> Bool)?
    private(set) var isBusy = false

    private let board: NSPasteboard
    private let log = Logger(subsystem: "com.andreyvit.Automation", category: "Pasteboard")
    private var ownedGenerations: [Int] = []

    init(board: NSPasteboard) {
        self.board = board
    }

    func isOwnedGeneration(_ count: Int) -> Bool {
        ownedGenerations.contains(count)
    }

    // Only trust the count returned by our write. A later read could belong to another app.
    private func own(_ count: Int) {
        if ownedGenerations.count == 64 { ownedGenerations.removeFirst() }
        ownedGenerations.append(count)
    }

    // Capturing lazy contents can take time. Leave a newer copy alone.
    private func preflight(_ expected: Int) -> Bool {
        guard board.changeCount == expected else { return false }
        preflightCaptureHandler?()
        return board.changeCount == expected
    }

    @discardableResult
    func copyPlainText(_ text: String, recordInHistory: Bool = true) -> Bool {
        guard !isBusy else { return false }
        isBusy = true
        defer { isBusy = false }
        return writePlainText(text, recordInHistory: recordInHistory)
    }

    private func writePlainText(_ text: String, recordInHistory: Bool) -> Bool {
        guard preflight(board.changeCount) else { return false }
        let count = board.clearContents()
        if !recordInHistory { own(count) }
        return board.setString(text, forType: .string) && board.changeCount == count
    }

    /// History and Paste Stack leave their text on ⌘V. The caller controls history order.
    func pasteVerbatim(_ text: String, into target: PasteboardTarget, settleDelay: TimeInterval = 0.16,
                       completion: @escaping (Bool) -> Void) {
        guard !isBusy, !text.isEmpty else { return completion(false) }
        isBusy = true
        guard target.isStillCurrent(), writePlainText(text, recordInHistory: false),
              target.postKey(kVK_ANSI_V, flags: .maskCommand) else {
            isBusy = false
            return completion(false)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + settleDelay) {
            self.isBusy = false
            completion(true)
        }
    }

    /// Dictation prepares the join after the snapshot and may select a previous insertion before posting.
    func pasteTransient(into target: PasteboardTarget, send: Bool, timing: VoiceTiming? = nil,
                        prepare: () -> String, insert: (String, () -> Bool) -> Bool = { _, post in post() },
                        completion: @escaping (Bool) -> Void) {
        func current() -> Bool {
            isPickerBlockingAutoPaste?() != true && target.isStillCurrent()
        }
        guard !isBusy else {
            log.notice("pasteTransient skipped: busy")
            return completion(false)
        }
        isBusy = true
        func finish(_ success: Bool) {
            isBusy = false
            completion(success)
        }

        guard current() else {
            log.notice("pasteTransient skipped: target not current or picker active")
            return finish(false)
        }
        timing?.mark("snapshot clipboard")
        let original = board.changeCount
        let saved = snapshot()
        timing?.mark("clipboard saved")
        let text = prepare()
        guard current(), preflight(original) else {
            log.notice("pasteTransient skipped: focus or clipboard changed during prepare")
            return finish(false)
        }
        let transient = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
        let owned = board.declareTypes([.string, transient], owner: nil)
        own(owned)
        func restore() {
            guard preflight(owned) else { return }
            own(board.clearContents())
            if !saved.isEmpty { board.writeObjects(saved) }
        }
        func postPaste() -> Bool {
            board.changeCount == owned && target.postKey(kVK_ANSI_V, flags: .maskCommand)
        }
        guard board.setData(Data(), forType: transient), board.setString(text, forType: .string),
              board.changeCount == owned, insert(text, postPaste) else {
            restore()
            return finish(false)
        }
        // Give Electron and terminal event loops time to read the pasteboard.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            let success = !send || (current() && self.board.changeCount == owned && target.postKey(kVK_Return, flags: []))
            restore()
            finish(success)
        }
    }

    // Materialize lazy representations while their original owner still serves them.
    // Skip unmaterializable/nil representations (e.g. a dead or declined lazy promise such as
    // `public.utf16-plain-text`) so a partial or stale pasteboard item never blocks dictation paste.
    private func snapshot() -> [NSPasteboardItem] {
        guard let items = board.pasteboardItems else { return [] }
        var copies: [NSPasteboardItem] = []
        var skippedTypes: [String] = []
        for item in items {
            let copy = NSPasteboardItem()
            var copiedAny = false
            for type in item.types {
                guard let data = item.data(forType: type) else {
                    skippedTypes.append(type.rawValue)
                    continue
                }
                if copy.setData(data, forType: type) {
                    copiedAny = true
                }
            }
            if copiedAny {
                copies.append(copy)
            }
        }
        if !skippedTypes.isEmpty {
            log.notice("Clipboard snapshot skipped unmaterializable types: \(skippedTypes.joined(separator: ", "), privacy: .public)")
        }
        return copies
    }
}
