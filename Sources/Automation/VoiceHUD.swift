import AppKit

@preconcurrency @MainActor
final class VoiceHUD {
    private let view = VoiceMeter(frame: NSRect(x: 0, y: 0, width: 202, height: 36))
    private let panel = VoicePanel()
    private let split = TranscriptPanel()
    private var mode = TranscriptMode.hidden
    private var animation: Task<Void, Never>?
    private var dismissal: Task<Void, Never>?

    private var visibilityObserver: NSObjectProtocol?

    init() {
        visibilityObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification, object: panel, queue: .main
        ) { [weak self] _ in self?.updateAnimation() }
    }

    func caption(_ text: String) {
        if mode == .split { split.update(text) }
    }

    func consumeScroll(_ event: CGEvent) -> Bool {
        split.consumeScroll(event)
    }

    func begin(polish: Bool, mode: TranscriptMode, deadline: DispatchTime) {
        guard let frame = NSScreen.main?.visibleFrame else { return }
        self.mode = mode
        split.clearText()
        panel.showMeter(view, screen: frame)
        split.screenFrame = frame
        animation?.cancel()
        dismissal?.cancel()
        view.polish = polish
        view.state = .recording
        view.symbol("mic.fill", color: view.accent)
        view.deadline = deadline
        view.started = CACurrentMediaTime()
        view.peak = 0
        view.bars = Array(repeating: 0, count: view.barCount)
        show()
        updateAnimation()
    }

    private func updateAnimation() {
        animation?.cancel()
        guard panel.isVisible, panel.occlusionState.contains(.visible) else { return }
        switch view.state {
        case .hidden, .message: return
        case .recording, .processing: break
        }
        animation = Task { [weak view] in
            while !Task.isCancelled, view != nil {
                view?.tick()
                try? await Task.sleep(for: .milliseconds(33))
            }
        }
    }

    func lock() {
        guard case .recording = view.state else { return }
        view.symbol("lock.fill", color: view.accent)
        view.needsDisplay = true
    }

    func level(_ value: Float) {
        guard case .recording = view.state, value.isFinite else { return }
        view.peak = max(view.peak, min(1, CGFloat(value)))
    }

    func finishing() {
        guard case .recording = view.state else { return }
        caption("")
        view.state = .processing(CACurrentMediaTime())
        view.symbol("waveform", color: view.accent)
        view.needsDisplay = true
    }

    func message(_ text: String, error: Bool) {
        animation?.cancel()
        dismissal?.cancel()
        caption("")
        view.state = .message(text)
        let quiet = text == "No speech detected"
        let icon = quiet ? "mic.slash.fill" : error ? "exclamationmark.circle.fill" :
            text.contains("⌘V") ? "doc.on.clipboard" : "checkmark.circle.fill"
        view.symbol(icon, color: error && !quiet ? view.amber : view.accent)
        show()
        let duration = quiet ? 850 : text.contains("⌘V") ? 1600 : error ? 1350 : 1000
        fade(after: duration)
    }

    func completed() {
        guard case .processing = view.state else { return }
        fade(after: 0)
    }

    private func fade(after duration: Int) {
        dismissal?.cancel()
        dismissal = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(duration))
            guard !Task.isCancelled else { return }
            for step in 1...6 {
                self?.panel.alphaValue = 1 - CGFloat(step) / 6
                try? await Task.sleep(for: .milliseconds(16))
                if Task.isCancelled { return }
            }
            self?.hide()
        }
    }

    func hide() {
        animation?.cancel()
        dismissal?.cancel()
        panel.orderOut(nil)
        caption("")
        mode = .hidden
        view.state = .hidden
    }

    private func show() {
        panel.alphaValue = 1
        view.needsDisplay = true
        guard !panel.isVisible, let frame = NSScreen.main?.visibleFrame else { return }
        if mode == .hidden { panel.showMeter(view, screen: frame) }
        panel.orderFrontRegardless()
    }
}

struct VoiceCountdown {
    let seconds: Int
    let remaining: Double
    var urgent: Bool { seconds <= 5 }
    var label: String { seconds == 0 ? "Stopping" : "Stops in \(seconds)s" }

    init?(deadline: DispatchTime, now: DispatchTime = .now()) {
        let end = deadline.uptimeNanoseconds
        let current = now.uptimeNanoseconds
        let nanos = end > current ? end - current : 0
        guard nanos <= 15_000_000_000 else { return nil }
        remaining = Double(nanos) / 1_000_000_000
        seconds = Int(ceil(remaining))
    }
}

private final class VoiceMeter: NSView {
    enum State {
        case hidden, recording, processing(CFTimeInterval), message(String)
    }

    var state = State.hidden
    var polish = false
    var started: CFTimeInterval = 0
    var deadline = DispatchTime.distantFuture
    var peak: CGFloat = 0
    var bars: [CGFloat] = []
    let accent = NSColor(srgbRed: 0.54, green: 0.79, blue: 0.96, alpha: 1)
    let amber = NSColor(srgbRed: 0.96, green: 0.77, blue: 0.60, alpha: 1)
    private let mint = NSColor(srgbRed: 0.42, green: 1, blue: 0.79, alpha: 1)
    private let blue = NSColor(srgbRed: 0.35, green: 0.67, blue: 1, alpha: 1)
    private var waveWidth: CGFloat { bounds.width - (polish ? 118 : 96) }
    var barCount: Int { Int(waveWidth / 3) }
    static let messageFont = NSFont.systemFont(ofSize: 12, weight: .medium)
    private let glyph = NSImageView(frame: NSRect(x: 10, y: 9, width: 18, height: 18))

    override init(frame: NSRect) {
        super.init(frame: frame)
        glyph.symbolConfiguration = .init(pointSize: 13, weight: .medium)
        addSubview(glyph)
    }

    required init?(coder: NSCoder) { nil }

    func tick() {
        if case .recording = state {
            // Keep short peaks between frames and let the envelope fall between syllables.
            let last = bars.last ?? 0
            bars.removeFirst()
            bars.append(max(peak, last * 0.78))
            peak = 0
        }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let now = CACurrentMediaTime()
        switch state {
        case .hidden:
            return
        case let .message(text):
            let width = text.size(withAttributes: [.font: Self.messageFont]).width
            label(text, at: 34 + width / 2, font: Self.messageFont, color: .white)
            return
        case .recording:
            if let countdown = VoiceCountdown(deadline: deadline) {
                drawCountdown(countdown)
                return
            }
            let wave = NSBezierPath()
            for (index, sample) in bars.enumerated() {
                let half = 1 + 9 * sqrt(sample)
                let rect = NSRect(x: 34 + CGFloat(index) * (waveWidth - 2) / CGFloat(bars.count - 1), y: bounds.midY - half, width: 2, height: half * 2)
                wave.appendRoundedRect(rect, xRadius: 1.25, yRadius: 1.25)
            }
            NSGradient(starting: mint, ending: blue)?.draw(in: wave, angle: 0)
            timer(now)
        case let .processing(end):
            timer(end)
            let elapsed = now - end
            let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            let t = reduce ? 1 : min(1, elapsed / 0.18)
            let settle = t * t * (3 - 2 * t)
            // Settle the existing waveform into a quiet traveling pulse in the same slot.
            for (index, sample) in bars.enumerated() {
                let x = CGFloat(index) / CGFloat(bars.count - 1)
                let phase = reduce ? 0.5 : (elapsed / 1.2).truncatingRemainder(dividingBy: 1) * 1.6 - 0.3
                let pulse = exp(-pow((x - phase) / 0.14, 2))
                let half = 1 + 9 * sqrt(sample) * (1 - settle) + 4 * pulse * settle
                let rect = NSRect(x: 34 + CGFloat(index) * (waveWidth - 2) / CGFloat(bars.count - 1), y: bounds.midY - half, width: 2, height: 2 * half)
                accent.withAlphaComponent(1 - settle * 0.72 * (1 - pulse)).setFill()
                NSBezierPath(roundedRect: rect, xRadius: 1, yRadius: 1).fill()
            }
        }
        if polish, let sparkle = NSImage(systemSymbolName: "sparkles", accessibilityDescription: "Cleanup") {
            let rect = NSRect(x: bounds.width - 33, y: 9.5, width: 17, height: 17)
            NSGraphicsContext.current?.cgContext.beginTransparencyLayer(auxiliaryInfo: nil)
            sparkle.draw(in: rect)
            accent.setFill()
            rect.fill(using: .sourceIn)
            NSGraphicsContext.current?.cgContext.endTransparencyLayer()
        }
    }

    private func drawCountdown(_ countdown: VoiceCountdown) {
        let hot = countdown.urgent
        let tint = hot ? NSColor(srgbRed: 1, green: 0.35, blue: 0.31, alpha: 1)
                       : NSColor(srgbRed: 1, green: 0.69, blue: 0.22, alpha: 1)
        let pulse = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            ? 1 : 0.5 + 0.5 * cos(countdown.remaining * .pi * (hot ? 4 : 2))
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 17, yRadius: 17)
        tint.withAlphaComponent(0.16 + 0.22 * pulse).setFill()
        shape.fill()
        tint.withAlphaComponent(0.5 + 0.5 * pulse).setStroke()
        shape.lineWidth = 2
        shape.stroke()

        // Keep a short, live waveform next to the warning, even with the mic locked.
        NSColor.white.withAlphaComponent(0.88).setFill()
        for (i, level) in bars.suffix(15).enumerated() {
            let half = 1 + 8 * sqrt(level)
            let rect = NSRect(x: 35 + CGFloat(i) * 3, y: bounds.midY - half, width: 2, height: half * 2)
            NSBezierPath(roundedRect: rect, xRadius: 1, yRadius: 1).fill()
        }
        label(countdown.label, at: 136, font: .monospacedDigitSystemFont(ofSize: 15, weight: .bold), color: .white)
    }

    func symbol(_ name: String?, color: NSColor) {
        glyph.image = name.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
        glyph.contentTintColor = color
    }

    private func timer(_ end: CFTimeInterval) {
        let seconds = Int(end - started)
        let text = String(format: "%02d:%02d", seconds / 60, seconds % 60)
        label(text, at: bounds.width - (polish ? 59 : 33), font: .monospacedDigitSystemFont(ofSize: 11.5, weight: .medium),
              color: .white)
    }

    private func label(_ text: String, at x: CGFloat, font: NSFont, color: NSColor) {
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        let size = text.size(withAttributes: attributes)
        text.draw(at: NSPoint(x: x - size.width / 2, y: bounds.midY - size.height / 2), withAttributes: attributes)
    }
}
