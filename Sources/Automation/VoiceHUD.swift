import AppKit

@preconcurrency @MainActor
final class VoiceHUD {
    private let view = VoiceMeter(frame: NSRect(x: 0, y: 0, width: 250, height: 48))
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
        view.bars = Array(repeating: 0, count: 28)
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
        view.state = .writing(CACurrentMediaTime())
        view.symbol("pencil", color: view.accent)
        view.needsDisplay = true
    }

    func message(_ text: String, error: Bool) {
        hide()
        view.state = .message(text)
        view.symbol(error ? "exclamationmark.triangle.fill" : "info.circle.fill",
                    color: error ? .systemOrange : view.mint)
        show()
        dismissal = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            if !Task.isCancelled { self?.hide() }
        }
    }

    func hide() {
        animation?.cancel()
        dismissal?.cancel()
        view.state = .hidden
        panel.orderOut(nil)
    }

    private func show() {
        guard let frame = NSScreen.main?.visibleFrame else { return }
        panel.setFrameOrigin(NSPoint(x: (frame.midX - view.bounds.midX).rounded(), y: frame.minY + 72))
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
    private let glyph = NSImageView(frame: NSRect(x: 13, y: 14, width: 20, height: 20))

    override init(frame: NSRect) {
        super.init(frame: frame)
        glyph.symbolConfiguration = .init(pointSize: 15, weight: .medium)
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
                                   xRadius: 24, yRadius: 24)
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
            let style = NSMutableParagraphStyle()
            style.lineBreakMode = .byWordWrapping
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 12, weight: .medium),
                .foregroundColor: NSColor.white, .paragraphStyle: style
            ]
            let options: NSString.DrawingOptions = [.usesLineFragmentOrigin, .truncatesLastVisibleLine]
            let size = NSSize(width: 192, height: 32)
            let height = min(size.height, ceil((text as NSString).boundingRect(
                with: size, options: options, attributes: attributes).height))
            (text as NSString).draw(with: NSRect(x: 40, y: 24 - height / 2, width: size.width, height: height),
                                    options: options, attributes: attributes)
        case .recording:
            let wave = NSBezierPath()
            for (index, sample) in bars.enumerated() {
                let half = 1.25 + 12 * sqrt(sample)
                let rect = NSRect(x: 41 + CGFloat(index) * 3.5, y: 24 - half, width: 2.5, height: half * 2)
                wave.appendRoundedRect(rect, xRadius: 1.25, yRadius: 1.25)
            }
            NSGradient(starting: mint, ending: blue)?.draw(in: wave, angle: 0)
            timer(now)
            let badge = NSRect(x: 190, y: 14, width: 48, height: 20)
            accent.withAlphaComponent(0.13).setFill()
            NSBezierPath(roundedRect: badge, xRadius: 10, yRadius: 10).fill()
            label(polish ? "POLISH" : "RAW", at: badge.midX, font: .systemFont(ofSize: 10, weight: .bold),
                  color: accent)
        case let .writing(end):
            let phase = ((now - end) / 1.35).truncatingRemainder(dividingBy: 1)
            for (index, letter) in "WRITING".enumerated() {
                let distance = CGFloat(index) - (phase * 12 - 3)
                let glow = exp(-distance * distance / 3)
                label(String(letter), at: 64 + CGFloat(index) * 13, font: .systemFont(ofSize: 12, weight: .bold),
                      color: accent.blended(withFraction: glow, of: .white) ?? accent)
            }
            timer(end, x: 207)
        }
    }

    func symbol(_ name: String, color: NSColor) {
        glyph.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)
        glyph.contentTintColor = color
    }

    private func timer(_ end: CFTimeInterval, x: CGFloat = 164) {
        let seconds = Int(end - started)
        let text = String(format: "%02d:%02d", seconds / 60, seconds % 60)
        label(text, at: x, font: .monospacedDigitSystemFont(ofSize: seconds < 6000 ? 12 : 10, weight: .medium),
              color: .white)
    }

    private func label(_ text: String, at x: CGFloat, font: NSFont, color: NSColor) {
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        let size = text.size(withAttributes: attributes)
        text.draw(at: NSPoint(x: x - size.width / 2, y: 24 - size.height / 2), withAttributes: attributes)
    }
}
