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
        hide()
        view.polish = polish
        view.state = .recording
        view.symbol(locked ? "lock.fill" : "mic.fill", color: view.accent)
        view.started = CACurrentMediaTime()
        view.peak = 0
        view.bars = Array(repeating: 0, count: 22)
        show(width: 202, height: 36)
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
        view.state = .writing(CACurrentMediaTime())
        view.symbol(nil, color: view.accent)
        show(width: 58, height: 28)
    }

    func message(_ text: String, error: Bool) {
        hide()
        view.state = .message(text)
        let quiet = text == "No speech detected"
        let icon = quiet ? "mic.slash.fill" : error ? "exclamationmark.circle.fill" :
            text.contains("⌘V") ? "doc.on.clipboard" : "checkmark.circle.fill"
        view.symbol(icon, color: quiet ? .lightGray : error ? .systemOrange : view.mint)
        let width = text.size(withAttributes: [.font: VoiceMeter.messageFont]).width
        show(width: ceil(width) + 45, height: 30)
        let duration = quiet ? 850 : text.contains("⌘V") ? 1600 : error ? 1350 : 1000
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
        view.state = .hidden
        panel.orderOut(nil)
    }

    private func show(width: CGFloat, height: CGFloat) {
        guard let frame = NSScreen.main?.visibleFrame else { return }
        panel.alphaValue = 1
        panel.setFrame(NSRect(x: (frame.midX - width / 2).rounded(), y: frame.minY + 8,
                              width: width, height: height), display: false)
        view.positionSymbol()
        view.needsDisplay = true
        panel.orderFrontRegardless()
    }
}

private final class VoiceMeter: NSView {
    enum State {
        case hidden, recording, writing(CFTimeInterval), message(String)
    }

    var state = State.hidden
    var polish = false
    var accent: NSColor { polish ? lavender : mint }
    var started: CFTimeInterval = 0
    var peak: CGFloat = 0
    var bars: [CGFloat] = []

    let mint = NSColor(srgbRed: 0.42, green: 1, blue: 0.79, alpha: 1)
    private let lavender = NSColor(srgbRed: 0.81, green: 0.72, blue: 1, alpha: 1)
    private let blue = NSColor(srgbRed: 0.35, green: 0.67, blue: 1, alpha: 1)
    static let messageFont = NSFont.systemFont(ofSize: 12, weight: .medium)
    private let glyph = NSImageView(frame: NSRect(x: 10, y: 9, width: 18, height: 18))

    func positionSymbol() {
        glyph.setFrameOrigin(NSPoint(x: 10, y: bounds.midY - 9))
    }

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
        NSGradient(starting: NSColor(white: 0.21, alpha: 0.98),
                   ending: NSColor(white: 0.095, alpha: 0.98))?.draw(in: capsule, angle: -90)
        NSColor.white.withAlphaComponent(0.24).setStroke()
        capsule.lineWidth = line
        capsule.stroke()

        let now = CACurrentMediaTime()
        switch state {
        case .hidden:
            return
        case let .message(text):
            label(text, at: bounds.midX + 10, font: Self.messageFont, color: .white)
        case .recording:
            let wave = NSBezierPath()
            for (index, sample) in bars.enumerated() {
                let half = 1 + 9 * sqrt(sample)
                let rect = NSRect(x: 34 + CGFloat(index) * 3, y: bounds.midY - half, width: 2, height: half * 2)
                wave.appendRoundedRect(rect, xRadius: 1.25, yRadius: 1.25)
            }
            NSGradient(starting: mint, ending: blue)?.draw(in: wave, angle: 0)
            timer(now)
            let badge = NSRect(x: 148, y: 9, width: 46, height: 18)
            accent.withAlphaComponent(0.13).setFill()
            NSBezierPath(roundedRect: badge, xRadius: 9, yRadius: 9).fill()
            label(polish ? "POLISH" : "RAW", at: badge.midX, font: .systemFont(ofSize: 10, weight: .bold),
                  color: accent)
        case let .writing(end):
            let phase = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : (now - end) * 6
            for index in -2...2 {
                let pulse = 0.5 + 0.5 * cos(phase - Double(index) * 1.1)
                let height = 4 + pulse * 10
                let rect = NSRect(x: bounds.midX + CGFloat(index) * 6 - 1.5,
                                  y: bounds.midY - height / 2, width: 3, height: height)
                accent.withAlphaComponent(0.42 + pulse * 0.58).setFill()
                NSBezierPath(roundedRect: rect, xRadius: 1.5, yRadius: 1.5).fill()
            }
        }
    }

    func symbol(_ name: String?, color: NSColor) {
        glyph.image = name.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
        glyph.contentTintColor = color
    }

    private func timer(_ end: CFTimeInterval) {
        let seconds = Int(end - started)
        let text = String(format: "%02d:%02d", seconds / 60, seconds % 60)
        label(text, at: 123, font: .monospacedDigitSystemFont(ofSize: 11.5, weight: .medium),
              color: .white)
    }

    private func label(_ text: String, at x: CGFloat, font: NSFont, color: NSColor) {
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        let size = text.size(withAttributes: attributes)
        text.draw(at: NSPoint(x: x - size.width / 2, y: bounds.midY - size.height / 2), withAttributes: attributes)
    }
}
