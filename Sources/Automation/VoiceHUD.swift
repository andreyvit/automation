import AppKit

@preconcurrency @MainActor
final class VoiceHUD {
    private let view = VoiceMeter(frame: NSRect(x: 0, y: 0, width: 202, height: 36))
    private let panel: NSPanel
    private var animation: Task<Void, Never>?
    private var dismissal: Task<Void, Never>?

    init() {
        panel = NSPanel(contentRect: view.bounds, styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        panel.animationBehavior = .none
        panel.contentView = view
    }

    func begin(polish: Bool, locked: Bool) {
        animation?.cancel()
        dismissal?.cancel()
        view.polish = polish
        view.state = .recording
        view.symbol(locked ? "lock.fill" : "mic.fill", color: view.accent)
        view.started = CACurrentMediaTime()
        view.peak = 0
        view.bars = Array(repeating: 0, count: view.barCount)
        show()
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
        view.state = .processing(CACurrentMediaTime())
        view.symbol("waveform", color: view.accent)
        view.needsDisplay = true
    }

    func message(_ text: String, error: Bool) {
        animation?.cancel()
        dismissal?.cancel()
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
        view.state = .hidden
    }

    private func show() {
        panel.alphaValue = 1
        view.needsDisplay = true
        guard !panel.isVisible, let frame = NSScreen.main?.visibleFrame else { return }
        panel.setFrameOrigin(NSPoint(x: (frame.midX - view.bounds.midX).rounded(), y: frame.minY + 8))
        panel.orderFrontRegardless()
    }
}

private final class VoiceMeter: NSView {
    enum State {
        case hidden, recording, processing(CFTimeInterval), message(String)
    }

    var state = State.hidden
    var polish = false
    var started: CFTimeInterval = 0
    var peak: CGFloat = 0
    var bars: [CGFloat] = []
    let accent = NSColor(srgbRed: 0.54, green: 0.79, blue: 0.96, alpha: 1)
    let amber = NSColor(srgbRed: 0.96, green: 0.77, blue: 0.60, alpha: 1)
    private let cyan = NSColor(srgbRed: 0.49, green: 0.85, blue: 0.95, alpha: 1)
    private let blue = NSColor(srgbRed: 0.47, green: 0.65, blue: 1, alpha: 1)
    private let top = NSColor(srgbRed: 0.137, green: 0.224, blue: 0.325, alpha: 1)
    private let bottom = NSColor(srgbRed: 0.071, green: 0.125, blue: 0.208, alpha: 1)
    private var waveWidth: CGFloat { polish ? 84 : 106 }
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
        let line = 1 / (window?.backingScaleFactor ?? 2)
        let capsule = NSBezierPath(roundedRect: bounds.insetBy(dx: line / 2, dy: line / 2),
                                   xRadius: bounds.midY, yRadius: bounds.midY)
        NSGradient(starting: top,
                   ending: bottom)?.draw(in: capsule, angle: -90)
        accent.withAlphaComponent(0.33).setStroke()
        capsule.lineWidth = line
        capsule.stroke()

        let now = CACurrentMediaTime()
        switch state {
        case .hidden:
            return
        case let .message(text):
            let width = text.size(withAttributes: [.font: Self.messageFont]).width
            label(text, at: 34 + width / 2, font: Self.messageFont, color: .white)
            return
        case .recording:
            let wave = NSBezierPath()
            for (index, sample) in bars.enumerated() {
                let half = 1 + 9 * sqrt(sample)
                let rect = NSRect(x: 34 + CGFloat(index) * (waveWidth - 2) / CGFloat(bars.count - 1), y: bounds.midY - half, width: 2, height: half * 2)
                wave.appendRoundedRect(rect, xRadius: 1.25, yRadius: 1.25)
            }
            NSGradient(starting: cyan, ending: blue)?.draw(in: wave, angle: 0)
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
            let rect = NSRect(x: 169, y: 9.5, width: 17, height: 17)
            NSGraphicsContext.current?.cgContext.beginTransparencyLayer(auxiliaryInfo: nil)
            sparkle.draw(in: rect)
            accent.setFill()
            rect.fill(using: .sourceIn)
            NSGraphicsContext.current?.cgContext.endTransparencyLayer()
        }
    }

    func symbol(_ name: String?, color: NSColor) {
        glyph.image = name.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
        glyph.contentTintColor = color
    }

    private func timer(_ end: CFTimeInterval) {
        let seconds = Int(end - started)
        let text = String(format: "%02d:%02d", seconds / 60, seconds % 60)
        label(text, at: polish ? 143 : 169, font: .monospacedDigitSystemFont(ofSize: 11.5, weight: .medium),
              color: .white)
    }

    private func label(_ text: String, at x: CGFloat, font: NSFont, color: NSColor) {
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        let size = text.size(withAttributes: attributes)
        text.draw(at: NSPoint(x: x - size.width / 2, y: bounds.midY - size.height / 2), withAttributes: attributes)
    }
}
