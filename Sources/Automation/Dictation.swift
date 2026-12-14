import Carbon.HIToolbox
import AppKit
import AVFoundation
import OSLog

/// Only the main thread owns the gesture, target and HUD. Audio never waits for them.
final class Dictation {
    static let directory = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Application Support/Automation")
    private let audio = DispatchQueue(label: "Automation.capture", qos: .userInteractive)
    private let disk = DispatchQueue(label: "Automation.archive")
    private let capture = VoiceCapture()
    private lazy var hud = VoiceHUD()
    private let log = Logger(subsystem: "com.andreyvit.Automation", category: "Voice")
    private var current: Session?
    private var last: Session?
    var active: Bool { current?.cancelled == false }

    private final class Session {
        let timing = VoiceTiming()
        let date = Date()
        let start = ProcessInfo.processInfo.systemUptime
        var target: VoiceTarget?
        var inserted: VoiceTarget?
        var protected = Set<String>()
        var text = ""
        var undoRequested = false
        var commandHeld = false
        var discarded = false
        var preview = false
        var locked = false
        var send = false
        var cancelled = false
        var finished: TimeInterval?
        var raw: Result<String, Error>?
        var polish = false
        var pair: VoicePair?
        var polished: Result<String, Error>?
        var streams = [any VoiceStream]()
        var warning: String?
        var limit: DispatchWorkItem?
    }

    func perform(_ key: VoiceKey, eventTime: UInt64? = nil) {
        switch key {
        case .cancel:
            guard let current else { return }
            current.cancelled = true
            current.send = false
            hud.hide()
            stop(eventTime: eventTime)
        case .send:
            if let current {
                current.send = true
                stop(eventTime: eventTime)
            } else {
                DispatchQueue.main.async { VoiceTarget()?.enter() }
            }
        case .useRaw:
            guard !active, let last, let target = last.inserted else {
                if !active { hud.message("Paste raw with ⌃⌥⌘V", error: false) }
                return
            }
            guard last.raw != nil else {
                last.undoRequested = true
                return hud.message("Waiting for raw text", error: false)
            }
            guard let raw = try? last.raw?.get(), !raw.isEmpty, raw != last.text else {
                return hud.message("No alternate text", error: false)
            }
            target.replacePrevious(last.text, with: raw) { ok in
                if ok { last.text = raw; last.inserted = nil }
                guard !self.active else { return }
                self.hud.message(ok ? "Original restored" : "Paste raw with ⌃⌥⌘V", error: false)
            }
        case .paste, .pasteRaw:
            if let current {
                if key == .paste && current.finished != nil {
                    current.target = VoiceTarget()
                    current.send = false
                    current.cancelled = false
                }
                return
            }
            guard let target = VoiceTarget() else { return hud.message("Focus a text field", error: true) }
            if let last {
                if key == .pasteRaw {
                    guard let raw = try? last.raw?.get(), !raw.isEmpty else {
                        return hud.message("Raw text unavailable", error: true)
                    }
                    paste(raw, into: target, send: false)
                } else { paste(last.text, into: target, send: false, session: last) }
                return
            }
            disk.async {
                let text = VoiceArchive().last()
                DispatchQueue.main.async {
                    guard !self.active else { return }
                    if let text { self.paste(text, into: target, send: false) }
                    else { self.hud.message("No dictation yet", error: true) }
                }
            }
        case .dictate, .lock:
            // A cancelled recording can finish archiving while the next one starts.
            if let current, !current.cancelled {
                if key == .lock && !current.locked && current.finished == nil {
                    current.locked = true
                    hud.lock()
                } else { stop(eventTime: eventTime) }
            } else { begin(locked: key == .lock) }
        }
    }

    func release(tap: Bool, eventTime: UInt64) {
        guard let current, !current.locked, current.finished == nil else { return }
        if tap {
            current.locked = true
            hud.lock()
        } else { stop(eventTime: eventTime) }
    }

    func beginCommand() {
        guard !active, !IsSecureEventInputEnabled(),
              AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { return }
        begin(locked: false, commandHeld: true)
    }

    func endCommand(discard: Bool, eventTime: UInt64? = nil) {
        guard let s = current, s.commandHeld, s.finished == nil else { return }
        guard discard else { stop(eventTime: eventTime); return }
        s.discarded = true
        current = nil
        s.limit?.cancel()
        if s.preview { hud.hide() }
        // Never commit, log, or replace Paste Last for a tap or a shortcut.
        s.streams.forEach { $0.cancel() }
        audio.async { self.capture.stop() }
    }

    private func begin(locked: Bool, commandHeld: Bool = false) {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: break
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { ok in
                DispatchQueue.main.async { self.hud.message(ok ? "Ready · press Dictate" : "Mic access denied", error: !ok) }
            }
            return
        default: return hud.message("Allow mic in Settings", error: true)
        }
        let app = NSWorkspace.shared.frontmostApplication
        let polish = VoiceRules.polish(bundleID: app?.bundleIdentifier ?? "", name: app?.localizedName ?? "")
        let mode = RawMode.select(polish: polish, preference: UserDefaults.standard.string(forKey: RawMode.preferenceKey))
        var keys = [VoiceProvider: String]()
        for provider in mode.providers {
            let keyFile = Self.directory.appending(path: provider.rawValue + ".key")
            guard let key = try? String(contentsOf: keyFile, encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty else {
                return hud.message("Missing " + provider.rawValue + " key", error: true)
            }
            keys[provider] = key
        }
        let file = Self.directory.appending(path: "Dictionary.json")
        let terms = (try? JSONDecoder().decode([String].self, from: Data(contentsOf: file))) ?? []
        let s = Session()
        s.protected = Set(terms.compactMap { $0.split(separator: " ").first?.lowercased() })
        s.commandHeld = commandHeld
        current = s
        s.locked = locked
        s.polish = polish
        if mode == .both { s.pair = VoicePair() }
        let providers = polish ? [VoiceProvider.function, .function] : mode.providers
        for (index, provider) in providers.enumerated() {
            let cleanup = polish && index == 1
            let key = keys[provider]!
            let stream = provider.stream(key: key, terms: terms, timing: s.timing, cleanup: cleanup) { result in
                // Keep the archive callback alive even if polished text arrived first.
                DispatchQueue.main.async {
                    self.result(result, provider: provider, cleanup: cleanup, session: s)
                }
            }
            s.streams.append(stream)
            if !commandHeld { stream.start() }
        }
        audio.async { [streams = s.streams] in
            let fail: (String) -> Void = { _ in
                DispatchQueue.main.async {
                    guard self.current === s else { return }
                    s.warning = "Mic unavailable"
                    if !s.commandHeld { self.stop() }
                }
            }
            do {
                let mic = try self.capture.start(onAudio: { bytes, level in
                    for stream in streams { stream.append(bytes) }
                    DispatchQueue.main.async { if self.current === s && s.preview { self.hud.level(level) } }
                }, onError: fail)
                let ms = Int((ProcessInfo.processInfo.systemUptime - s.start) * 1000)
                self.log.notice("Mic ready in \(ms) ms, \(mic, privacy: .public)")
            } catch { fail(error.localizedDescription) }
        }
        if commandHeld {
            // Capture immediately. The stream buffers early frames until start().
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(CommandHold.previewMS)) { [weak s] in
                guard let s, self.current === s, s.finished == nil else { return }
                s.preview = true
                self.hud.begin(polish: polish, locked: false)
                if s.warning != nil { return }
                s.streams.forEach { $0.start() }
            }
        } else {
            s.preview = true
            hud.begin(polish: polish, locked: locked)
        }
        // Keep Accessibility queries out of the modifier event callback.
        let captureTarget = {
            guard self.current === s, NSWorkspace.shared.frontmostApplication == app else { return }
            s.target = VoiceTarget()
            if s.target?.bundleID != app?.bundleIdentifier { s.target = nil }
        }
        if commandHeld { DispatchQueue.main.async(execute: captureTarget) }
        else { captureTarget() }
        let limit = DispatchWorkItem { [weak s] in
            guard let s, self.current === s else { return }
            s.warning = "Recording limit reached"
            self.stop()
        }
        s.limit = limit
        DispatchQueue.main.asyncAfter(deadline: .now() + 595, execute: limit)
    }

    func finishInterruptedRecording() {
        guard let current, current.finished == nil else { return }
        current.send = false
        stop()
    }

    private func stop(eventTime: UInt64? = nil) {
        guard let s = current, s.finished == nil else { return }
        if let eventTime { s.timing.mark("input", timestamp: eventTime) }
        s.timing.mark(s.polish ? "stop POLISH" : "stop RAW")
        s.finished = ProcessInfo.processInfo.systemUptime
        s.limit?.cancel()
        if !s.cancelled { hud.finishing() }
        audio.async {
            s.timing.mark("stopping mic")
            self.capture.stop()
            s.timing.mark("mic drained")
            for stream in s.streams { stream.finish() }
        }
        // A stream can fail before the right Command key comes up.
        if s.commandHeld { deliverIfReady(s) }
    }

    private func archive(_ text: String, session s: Session) {
        disk.async {
            do { try VoiceArchive().append(text, at: s.date) }
            catch { DispatchQueue.main.async {
                self.log.error("Could not save dictation log")
                if !self.active && !s.cancelled { self.hud.message("Could not save log", error: true) }
            } }
        }
    }

    private func result(_ result: Result<String, Error>, provider: VoiceProvider, cleanup: Bool, session s: Session) {
        guard !s.discarded else { return }
        if var pair = s.pair {
            let text = (try? result.get()) ?? ""
            if provider == .elevenLabs { pair.eleven = text } else { pair.function = text }
            s.pair = pair
            if let entry = pair.entry { archive(entry, session: s) }
            // Only one delivery, even when Function arrives after the next recording starts.
            guard s.raw == nil, let insertion = pair.insertion else { return }
            s.raw = .success(insertion)
            if pair.eleven == "" && !insertion.isEmpty { s.warning = "Using Function" }
        } else if !cleanup {
            s.raw = result
            if case .success(let text) = result, !text.isEmpty {
                archive(text, session: s)
            } else if case .failure = result {
                s.warning = "Raw transcript failed"
                if current === s && !s.commandHeld && s.streams.count == 1 { stop() }
            }
        } else { s.polished = result }
        deliverIfReady(s)
    }

    private func deliverIfReady(_ s: Session) {
        // An early failure must not turn a shortcut into a dictation.
        if s.commandHeld && s.finished == nil { return }
        guard current === s else {
            if s.cancelled && (last?.start ?? -1) < s.start {
                let clean = (try? s.polished?.get()) ?? ""
                s.text = clean.isEmpty ? ((try? s.raw?.get()) ?? "") : clean
                if !s.text.isEmpty { last = s }
            }
            if last === s && !active {
                if s.undoRequested { s.undoRequested = false; perform(.useRaw) }
                else if !s.cancelled, let warning = s.warning { hud.message(warning, error: true) }
            }
            return
        }
        let clean = (try? s.polished?.get()) ?? ""
        guard Self.ready(polish: s.polish, rawDone: s.raw != nil,
                         polishDone: s.polished != nil, clean: clean) else { return }
        if s.finished == nil { stop() }
        current = nil
        let ms = Int((ProcessInfo.processInfo.systemUptime - (s.finished ?? s.start)) * 1000)
        s.timing.mark("main result")
        log.notice("Transcript ready in \(ms) ms")
        let original = (try? s.raw?.get()) ?? ""
        guard !original.isEmpty || !clean.isEmpty else {
            if !s.cancelled { hud.message(s.warning ?? "No speech detected", error: true) }
            return
        }
        let text = clean.isEmpty ? original : clean
        s.text = text
        last = s
        guard !s.cancelled else { return }
        if s.target == nil {
            hud.message(s.warning ?? "Kept · ⌃⌘V to paste", error: s.warning != nil)
        } else {
            if s.warning == nil && s.polished != nil && clean.isEmpty { s.warning = "Cleanup failed · raw" }
            if let warning = s.warning { hud.message(warning, error: true) }
            else { hud.completed() }
            paste(text, into: s.target!, send: s.send && s.warning == nil, session: s)
        }
    }

    static func ready(polish: Bool, rawDone: Bool, polishDone: Bool, clean: String) -> Bool {
        if !polish { return rawDone }
        return polishDone && (!clean.isEmpty || rawDone)
    }

    private func paste(_ text: String, into target: VoiceTarget, send: Bool, session: Session? = nil) {
        target.paste(text, send: send, timing: session?.timing, protected: session?.protected ?? []) { ok in
            if ok && !send { session?.inserted = target }
            if !ok && !self.active { self.hud.message("Kept · ⌃⌘V to paste", error: false) }
        }
    }
}
