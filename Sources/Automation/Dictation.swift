import Carbon.HIToolbox
import AppKit
import AVFoundation
import OSLog

/// Only the main thread owns the gesture, target and HUD. Audio never waits for them.
final class Dictation {
    private let audio = DispatchQueue(label: "Automation.capture", qos: .userInteractive)
    private let disk = DispatchQueue(label: "Automation.archive")
    private let capture = VoiceCapture()
    private lazy var hud = VoiceHUD()
    func consumeScroll(_ event: CGEvent) -> Bool {
        active && hud.consumeScroll(event)
    }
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
        var results: VoiceResults
        var archived = false
        init(plan: VoicePlan) { results = VoiceResults(plan: plan) }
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
                    current.target = VoiceTarget(manualPaste: true)
                    current.send = false
                    current.cancelled = false
                }
                return
            }
            guard let target = VoiceTarget(manualPaste: true) else { return hud.message("Cannot paste here", error: true) }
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
        case .dictate:
            // A cancelled recording can finish archiving while the next one starts.
            if let current, !current.cancelled {
                stop(eventTime: eventTime)
            } else { begin() }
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
        begin(commandHeld: true)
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

    private func begin(commandHeld: Bool = false) {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: break
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { ok in
                DispatchQueue.main.async {
                    NotificationCenter.default.post(name: Setup.microphoneChanged, object: nil)
                    self.hud.message(ok ? "Ready · press Dictate" : "Mic access denied", error: !ok)
                }
            }
            return
        default: return hud.message("Allow mic in Settings", error: true)
        }
        let app = NSWorkspace.shared.frontmostApplication
        let plan = VoicePlan(bundleID: app?.bundleIdentifier ?? "", name: app?.localizedName ?? "")
        let polish = plan.polish
        let mode: TranscriptMode = [.zoom, .elevenLabs].contains(plan.primary) ? .selected() : .hidden
        let terms = plan.terms(in: VoiceProvider.configuration)
        let s = Session(plan: plan)
        s.protected = Set(terms.compactMap { $0.split(separator: " ").first?.lowercased() })
        s.commandHeld = commandHeld
        current = s
        s.polish = polish
        for provider in plan.rawProviders {
            // Each stream retains its session until its own final callback, even after insertion.
            func result(_ value: Result<String, Error>, polished: PolishProvider? = nil) {
                DispatchQueue.main.async {
                    if polished == nil, case .failure = value { s.results.failed.insert(provider) }
                    let text = (try? value.get()) ?? ""
                    if let polished { s.results.clean[polished] = text }
                    else { s.results.raw[provider] = text }
                    self.collect(s)
                }
            }
            var preview: ((String) -> Void)?
            if provider == plan.primary, mode != .hidden {
                preview = { [weak self, weak s] text in
                    DispatchQueue.main.async {
                        guard let self, let s, self.current === s, s.preview,
                              !s.cancelled, !s.discarded, s.finished == nil else { return }
                        self.hud.caption(text)
                    }
                }
            }
            if provider == .zoom {
                s.streams.append(ZoomStream(terms: terms, timing: s.timing, onCaption: preview) { result($0) })
                continue
            }
            if provider == .function, plan.polishProviders.contains(.aqua) {
                if let key = VoiceProvider.aqua.readKey() {
                    s.streams.append(AquaDictation(key: key, autoLanguage: plan.russianMessenger,
                                                   timing: s.timing) { result($0, polished: .aqua) })
                } else { s.results.clean[.aqua] = "" }
            }
            guard let key = provider.readKey() else {
                s.results.raw[provider] = ""
                if provider == .function, plan.polishProviders.contains(.function) { s.results.clean[.function] = "" }
                s.results.failed.insert(provider)
                continue
            }
            if provider == .aqua {
                s.streams.append(AquaDictation(key: key, autoLanguage: plan.russianMessenger,
                                               timing: s.timing, mode: .raw(terms)) { result($0) })
            } else if provider == .elevenLabs {
                s.streams.append(ElevenStream(apiKey: key, terms: terms, timing: s.timing, onCaption: preview) { result($0) })
            } else {
                s.streams.append(FunctionStream(apiKey: key, model: "function/transcribe-1.2",
                                                terms: terms, timing: s.timing, autoLanguage: plan.russianMessenger) { result($0) })
                if plan.polishProviders.contains(.function) {
                    s.streams.append(FunctionStream(apiKey: key, model: "function/dictate-1.2",
                                                    terms: terms, timing: s.timing, autoLanguage: plan.russianMessenger) { result($0, polished: .function) })
                }
            }
        }
        guard !s.streams.isEmpty else {
            current = nil
            return hud.message(plan.primary.rawValue + " key unavailable", error: true)
        }
        // Leave five seconds for capture draining before the providers' ten-minute cap.
        let deadline = DispatchTime.now() + .seconds(595)
        if !commandHeld { s.streams.forEach { $0.start() } }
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
                self.hud.begin(polish: polish, mode: mode, deadline: deadline)
                if s.warning != nil { return }
                s.streams.forEach { $0.start() }
            }
        } else {
            s.preview = true
            hud.begin(polish: polish, mode: mode, deadline: deadline)
        }
        // Keep Accessibility queries out of the modifier event callback.
        let captureTarget = {
            guard self.current === s, NSWorkspace.shared.frontmostApplication == app else { return }
            s.target = VoiceTarget()
            if let target = s.target, !target.isOverlay, target.bundleID != app?.bundleIdentifier { s.target = nil }
        }
        if commandHeld { DispatchQueue.main.async(execute: captureTarget) }
        else { captureTarget() }
        let limit = DispatchWorkItem { [weak s] in
            guard let s, self.current === s else { return }
            s.warning = "Recording limit reached"
            self.stop()
        }
        s.limit = limit
        DispatchQueue.main.asyncAfter(deadline: deadline, execute: limit)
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
        collect(s)
    }

    private func archive(_ text: VoiceRecord, session s: Session) {
        disk.async {
            do { try VoiceArchive().append(text, at: s.date) }
            catch { DispatchQueue.main.async {
                self.log.error("Could not save dictation log")
                if !self.active && !s.cancelled { self.hud.message("Could not save log", error: true) }
            } }
        }
    }

    private func collect(_ s: Session) {
        guard !s.discarded, s.finished != nil else { return }
        let results = s.results
        if results.complete && !s.archived {
            s.archived = true
            let record = results.record
            if !record.entry.isEmpty { archive(record, session: s) }
        }
        let raw = results.rawChoice
        if let raw, let value = results.raw[raw] {
            s.raw = .success(value)
        } else if results.complete { s.raw = .success("") }
        if let polished = results.polished { s.polished = .success(polished) }
        if let fallback = results.polishChoice, fallback != results.plan.polishPrimary {
            s.warning = "Using " + fallback.rawValue
        } else if let raw, raw != results.plan.primary {
            s.warning = "Using " + raw.rawValue
        } else if results.complete && raw == nil && !results.failed.isEmpty {
            s.warning = "Raw transcript failed"
        }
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
                if s.undoRequested && s.raw != nil { s.undoRequested = false; perform(.useRaw) }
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
