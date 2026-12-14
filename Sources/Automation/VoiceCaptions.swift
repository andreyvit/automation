import AppKit

enum CaptionPlacement {
    static let size = NSSize(width: 348, height: 92)

    static func frame(screen: CGRect, window: CGRect?, others: [CGRect]) -> CGRect {
        func side(_ bounds: CGRect, right: Bool) -> CGRect {
            let x = right ? bounds.maxX - size.width - 16 : bounds.minX + 16
            return CGRect(origin: CGPoint(x: x.rounded(), y: (bounds.minY + bounds.height * 0.25).rounded()), size: size)
        }
        let right = side(screen, right: true)
        guard let window else { return right }
        let margin = window.insetBy(dx: -8, dy: -8)
        if !margin.intersects(right) { return right }
        let left = side(screen, right: false)
        if !margin.intersects(left) { return left }
        for other in others {
            let near = side(other, right: other.midX < screen.midX)
            if !margin.intersects(near) { return near }
        }
        // On a single display with a maximized window, stay away from the composer.
        return right
    }
}

@preconcurrency @MainActor
final class VoiceCaptions {
    private let view = CaptionView(frame: CGRect(origin: .zero, size: CaptionPlacement.size))
    private let panel: NSPanel

    init() {
        panel = NSPanel(contentRect: view.bounds, styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        panel.contentView = view
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        panel.animationBehavior = .none
    }

    func show(_ text: String) {
        guard !text.isEmpty else { return hide() }
        guard text != view.text else { return }
        view.text = text
        guard !panel.isVisible, let screen = NSScreen.main else { return }
        let frame = CaptionPlacement.frame(screen: screen.visibleFrame, window: frontWindow(),
                                           others: NSScreen.screens.filter { $0 != screen }.map(\.visibleFrame))
        panel.setFrameOrigin(frame.origin)
        panel.orderFrontRegardless()
    }

    func hide() {
        panel.orderOut(nil)
        view.text = ""
    }

    // Window bounds only. Quartz measures downwards from the primary display.
    private func frontWindow() -> CGRect? {
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
              let top = NSScreen.screens.first?.frame.maxY,
              let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                       kCGNullWindowID) as? [[String: Any]] else { return nil }
        for info in windows where info[kCGWindowOwnerPID as String] as? pid_t == pid &&
                                  info[kCGWindowLayer as String] as? Int == 0 {
            guard let bounds = info[kCGWindowBounds as String] as? [String: Any],
                  var rect = CGRect(dictionaryRepresentation: bounds as CFDictionary),
                  rect.width > 100, rect.height > 100 else { continue }
            rect.origin.y = top - rect.maxY
            return rect
        }
        return nil
    }
}

private final class CaptionView: NSView {
    var text = "" { didSet { needsDisplay = true } }
    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let outline = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 13, yRadius: 13)
        let sky = NSColor(srgbRed: 0.54, green: 0.79, blue: 0.96, alpha: 1)
        NSGradient(starting: NSColor(srgbRed: 0.13, green: 0.21, blue: 0.30, alpha: 0.97),
                   ending: NSColor(srgbRed: 0.07, green: 0.11, blue: 0.18, alpha: 0.97))?.draw(in: outline, angle: 90)
        sky.withAlphaComponent(0.28).setStroke()
        outline.stroke()

        let style = NSMutableParagraphStyle()
        style.minimumLineHeight = 22
        style.maximumLineHeight = 22
        let line = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let content = NSMutableAttributedString(string: line, attributes: [
            .font: NSFont.systemFont(ofSize: 16, weight: .medium),
            .foregroundColor: NSColor.white.withAlphaComponent(0.94), .paragraphStyle: style
        ])
        if let last = line.split(separator: " ").last {
            content.addAttribute(.foregroundColor, value: sky, range: NSRange(last.startIndex..<line.endIndex, in: line))
        }
        let width = bounds.width - 32
        let options: NSString.DrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading]
        let height = ceil(content.boundingRect(with: CGSize(width: width, height: 2000), options: options).height)
        let visible = min(height, 66)
        let box = CGRect(x: 16, y: (bounds.height - visible) / 2, width: width, height: visible)
        NSGraphicsContext.saveGraphicsState()
        box.clip()
        content.draw(with: CGRect(x: box.minX, y: box.maxY - height, width: width, height: height),
                     options: options)
        NSGraphicsContext.restoreGraphicsState()
    }
}
