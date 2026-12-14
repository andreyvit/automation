import AppKit

enum TranscriptMode: String, CaseIterable {
    case joined = "Show Transcript"
    case split = "Split Transcript"
    case hidden = "Hide Transcript"

    static func selected(_ defaults: UserDefaults = .standard) -> Self {
        if let name = defaults.string(forKey: "TranscriptMode"), let mode = Self(rawValue: name) { return mode }
        return defaults.object(forKey: "ZoomCaptions") as? Bool == false ? .hidden : .joined
    }
}

enum CaptionPlacement {
    static let width: CGFloat = 348
    static func frame(screen: CGRect, side: Bool, textHeight: CGFloat, footer: CGFloat) -> CGRect {
        let w: CGFloat = side ? width : 202
        let h = min(screen.height - 24, footer + (textHeight > 0 ? ceil(textHeight) + 16 : 0))
        return CGRect(x: side ? screen.maxX - w - 16 : (screen.midX - w / 2).rounded(),
                      y: screen.minY + 8, width: w, height: h)
    }
}

/// The same shell holds the meter, the transcript, or both. The footer never moves.
final class VoicePanel: NSPanel {
    private let shell = VoiceShell()
    private let clip = NSClipView()
    private let text = NSTextView(usingTextLayoutManager: false)
    private let live = NSTextField(labelWithString: "●  Live")
    private var screenFrame = CGRect.zero
    private var side = false
    private var footer: CGFloat = 36
    private var overflow: CGFloat = 0

    init() {
        super.init(contentRect: CGRect(x: 0, y: 0, width: 202, height: 36),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        contentView = shell
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        level = .floating
        hidesOnDeactivate = false
        ignoresMouseEvents = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        animationBehavior = .none
        clip.drawsBackground = false
        text.drawsBackground = false
        text.isEditable = false
        text.isSelectable = false
        text.textContainerInset = .zero
        text.textContainer?.lineFragmentPadding = 0
        text.isVerticallyResizable = false
        text.isHorizontallyResizable = false
        text.textContainer?.widthTracksTextView = false
        text.textContainer?.heightTracksTextView = false
        clip.documentView = text
        shell.addSubview(clip)
        live.font = .systemFont(ofSize: 11, weight: .medium)
        live.textColor = VoiceShell.accent
        shell.addSubview(live)
    }

    func prepare(screen: CGRect, side: Bool, meter: NSView?) {
        screenFrame = screen
        self.side = side
        footer = meter == nil ? 28 : 36
        live.isHidden = meter != nil
        live.frame = CGRect(x: CaptionPlacement.width - 86, y: 8, width: 70, height: 16)
        live.alignment = .right
        resize(0)
        if let meter {
            if meter.superview !== shell { shell.addSubview(meter) }
            meter.frame = CGRect(x: 0, y: 0, width: frame.width, height: footer)
        }
    }

    private func resize(_ height: CGFloat) {
        let target = CaptionPlacement.frame(screen: screenFrame, side: side, textHeight: height, footer: footer)
        if target != frame { setFrame(target, display: false) }
        clip.isHidden = height == 0
        clip.frame = CGRect(x: 16, y: footer + 2, width: frame.width - 32,
                            height: max(0, frame.height - footer - 16))
        shell.needsDisplay = true
    }

    func update(_ value: String) {
        guard !value.isEmpty else { return clearText() }
        guard text.string != value, let layout = text.layoutManager, let container = text.textContainer else { return }
        let oldY = clip.bounds.minY
        let following = overflow - oldY <= 1
        let style = NSMutableParagraphStyle()
        style.minimumLineHeight = 22
        style.maximumLineHeight = 22
        let content = NSMutableAttributedString(string: value, attributes: [
            .font: NSFont.systemFont(ofSize: 16, weight: .medium),
            .foregroundColor: NSColor.white.withAlphaComponent(0.94), .paragraphStyle: style
        ])
        if let last = value.split(whereSeparator: \.isWhitespace).last {
            content.addAttribute(.foregroundColor, value: VoiceShell.accent,
                                 range: NSRange(last.startIndex..<last.endIndex, in: value))
        }
        container.containerSize = NSSize(width: clip.frame.width, height: .greatestFiniteMagnitude)
        text.textStorage?.setAttributedString(content)
        layout.ensureLayout(for: container)
        let h = ceil(layout.usedRect(for: container).height)
        resize(h)
        text.frame = CGRect(x: 0, y: 0, width: clip.frame.width, height: h)
        overflow = max(0, h - clip.frame.height)
        scroll(to: following ? overflow : oldY)
        if !isVisible { orderFrontRegardless() }
    }

    func clearText() {
        text.string = ""
        overflow = 0
        clip.layer?.mask = nil
        if !live.isHidden { orderOut(nil) }
        else if !screenFrame.isEmpty { resize(0) }
    }

    private func scroll(to y: CGFloat) {
        let offset = max(0, min(y, overflow))
        clip.scroll(to: CGPoint(x: 0, y: offset))
        let following = overflow - offset <= 1
        live.stringValue = following ? "●  Live" : "↓  Latest"
        clip.wantsLayer = true
        let fade = CAGradientLayer()
        fade.frame = clip.bounds
        fade.startPoint = CGPoint(x: 0.5, y: 0)
        fade.endPoint = CGPoint(x: 0.5, y: 1)
        let edge = min(0.4, 12 / max(1, clip.frame.height))
        fade.locations = [0, NSNumber(value: Double(edge)), NSNumber(value: Double(1 - edge)), 1]
        let solid = NSColor.black.cgColor, clear = NSColor.clear.cgColor
        let top = offset > 0 ? clear : solid, bottom = following ? solid : clear
        fade.colors = clip.isFlipped ? [top, solid, solid, bottom] : [bottom, solid, solid, top]
        clip.layer?.mask = fade
    }

    // Keep clicks transparent, including the wheel button. Only consume vertical
    // wheel motion over an overflowing transcript, without activating this app.
    func consumeScroll(_ event: CGEvent) -> Bool {
        guard isVisible, overflow > 0, frame.contains(event.unflippedLocation),
              let wheel = NSEvent(cgEvent: event), wheel.scrollingDeltaY != 0 else { return false }
        scroll(to: clip.bounds.minY - wheel.scrollingDeltaY * (wheel.hasPreciseScrollingDeltas ? 1 : 22))
        return true
    }
}

private final class VoiceShell: NSView {
    static let accent = NSColor(srgbRed: 0.54, green: 0.79, blue: 0.96, alpha: 1)
    override func draw(_ dirtyRect: NSRect) {
        let line = 1 / (window?.backingScaleFactor ?? 2)
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: line / 2, dy: line / 2),
                                 xRadius: 18, yRadius: 18)
        NSGradient(starting: NSColor(srgbRed: 0.137, green: 0.224, blue: 0.325, alpha: 1),
                   ending: NSColor(srgbRed: 0.071, green: 0.125, blue: 0.208, alpha: 1))?.draw(in: shape, angle: -90)
        Self.accent.withAlphaComponent(0.33).setStroke()
        shape.lineWidth = line
        shape.stroke()
    }
}
