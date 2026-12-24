import AppKit

enum PanelTile: String, CaseIterable {
    case astra = "Astra", opus = "Opus", neon = "Neon"
    case sol = "Sol", fable = "Fable", grok = "Grok"

    var provider: String {
        switch self {
        case .astra, .sol: "codex"
        case .fable, .opus: "claude"
        case .neon: "gemini"
        case .grok: "grok"
        }
    }

    private var accent: CGColor {
        let rgb: Int = switch self {
        case .astra: 0x53D8FF
        case .fable: 0xFF8DBB
        case .neon: 0x92F962
        case .sol: 0xFFD04A
        case .opus: 0xC2A0FF
        case .grok: 0xFF885A
        }
        return CGColor(red: CGFloat(rgb >> 16) / 255, green: CGFloat(rgb >> 8 & 255) / 255,
                       blue: CGFloat(rgb & 255) / 255, alpha: 1)
    }

    func image(_ reading: PanelReading?) -> CGImage {
        let c = CGContext(data: nil, width: 60, height: 60, bitsPerComponent: 8, bytesPerRow: 0,
                          space: CGColorSpace(name: CGColorSpace.sRGB)!,
                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        func box(_ color: CGColor, _ x: Int, _ y: Int, _ width: Int, _ height: Int) {
            c.setFillColor(color)
            c.fill(CGRect(x: x, y: y, width: width, height: height))
        }
        func label(_ text: NSAttributedString, centerY: CGFloat) {
            let line = CTLineCreateWithAttributedString(text)
            let bounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
            c.saveGState()
            c.translateBy(x: 30, y: centerY)
            c.scaleBy(x: min(1, 54 / bounds.width), y: 1)
            c.textPosition = CGPoint(x: -bounds.midX, y: (-bounds.midY).rounded())
            CTLineDraw(line, c)
            c.restoreGState()
        }
        let ink = CGColor(gray: 0.035, alpha: 1)
        box(ink, 0, 0, 60, 60)
        box(accent, 0, 40, 60, 20)
        label(NSAttributedString(string: rawValue, attributes: [
            .font: NSFont.systemFont(ofSize: 18, weight: .heavy), .foregroundColor: NSColor.black
        ]), centerY: 50)
        guard let reading else {
            box(CGColor(gray: 0.65, alpha: 1), 19, 18, 22, 4)
            return c.makeImage()!
        }
        let value = NSMutableAttributedString(string: String(reading.percent), attributes: [
            .font: NSFont.systemFont(ofSize: 31, weight: .heavy), .foregroundColor: NSColor.white
        ])
        value.append(NSAttributedString(string: "%", attributes: [
            .font: NSFont.systemFont(ofSize: 16, weight: .bold), .foregroundColor: NSColor.white
        ]))
        label(value, centerY: 26)
        box(CGColor(gray: 0.26, alpha: 1), 3, 4, 54, 6)
        box(accent, 3, 4, Int((Double(reading.percent) * 0.54).rounded()), 6)
        if let pace = reading.pace {
            let x = 3 + Int((52 * pace).rounded())
            box(ink, x - 1, 2, 4, 10)
            box(.white, x, 2, 2, 10)
        }
        return c.makeImage()!
    }
}
