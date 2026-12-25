import SwiftUI
import UIKit

struct AssistantReply {
    private(set) var text: AttributedString
    private(set) var copies: [(url: URL, value: String)] = []

    init(_ source: String) {
        // Foundation reports UTF-8 offsets after normalizing CRLF to LF.
        let markdown = source.replacingOccurrences(of: "\r\n", with: "\n")
        text = (try? AttributedString(markdown: markdown, options: .init(
            interpretedSyntax: .inlineOnlyPreservingWhitespace,
            appliesSourcePositionAttributes: true
        ))) ?? AttributedString(source)

        var original = source.startIndex
        var normalized = markdown.startIndex
        func originalIndex(_ index: String.Index) -> String.Index {
            guard markdown.utf8.count != source.utf8.count else { return index }
            // CRLF and LF each occupy one Character. Advance in document order.
            original = source.index(original, offsetBy: markdown.distance(from: normalized, to: index))
            normalized = index
            return original
        }

        for run in text.runs where run.link == nil && run.inlinePresentationIntent?.contains(.code) == true {
            guard let position = run.markdownSourcePosition,
                  let range = Range<String.Index>(position, in: markdown),
                  markdown[..<range.lowerBound].last == "`",
                  markdown[..<range.lowerBound].dropLast().last != "`",
                  markdown[range.upperBound...].first == "`",
                  markdown[range.upperBound...].dropFirst().first != "`" else { continue }
            let start = originalIndex(range.lowerBound)
            let end = originalIndex(range.upperBound)
            // Only this render's generated links can copy. Never put the value in a URL.
            let url = URL(string: "automation-copy:\(UUID().uuidString)")!
            copies.append((url, String(source[start..<end])))
            text[run.range].link = url
            text[run.range].backgroundColor = Color.cyan.opacity(0.15)
            text[run.range].underlineStyle = .single
        }
    }

    @MainActor
    func open(_ url: URL, copy: (String) -> Void) -> OpenURLAction.Result {
        if let span = copies.first(where: { $0.url == url }) {
            copy(span.value)
            return .handled
        }
        return url.scheme?.lowercased() == "automation-copy" ? .discarded : .systemAction
    }
}

struct AssistantReplyText: View {
    let source: String
    let didCopy: () -> Void

    var body: some View {
        let reply = AssistantReply(source)
        Text(reply.text)
            .foregroundStyle(Color(red: 0.66, green: 0.87, blue: 1))
            .tint(.cyan)
            .environment(\.openURL, OpenURLAction { url in
                reply.open(url, copy: copy)
            })
            .accessibilityActions {
                ForEach(reply.copies.indices, id: \.self) { index in
                    Button("Copy code \(index + 1)") { copy(reply.copies[index].value) }
                }
            }
    }

    private func copy(_ value: String) {
        UIPasteboard.general.string = value
        UIAccessibility.post(notification: .announcement, argument: "Copied")
        didCopy()
    }
}

struct DictationText: View {
    enum Delivery {
        case draft, sending, accepted, history

        var status: String {
            switch self {
            case .draft: "Draft"
            case .sending: "Sending"
            case .accepted: "Accepted by server"
            case .history: ""
            }
        }
    }

    let source: String
    let fontSize: CGFloat
    let delivery: Delivery
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let opacity: Double = switch delivery {
        case .draft, .history: 0
        case .sending: 0.55
        case .accepted: 1
        }
        Line(source: source, fontSize: fontSize, opacity: opacity)
            .animation(reduceMotion || delivery != .accepted ? nil : .easeOut(duration: 0.25), value: delivery)
            .accessibilityLabel(Text(verbatim: source))
            .accessibilityValue(Text(verbatim: delivery.status))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 4)
            .transition(.identity)
            .transaction { $0.animation = nil }
    }

    // Keep the same trailing glyph even in the draft so the last word never
    // rewraps on send. Interpolate only its opacity, never the dictation.
    private struct Line: View, Animatable {
        let source: String
        let fontSize: CGFloat
        var opacity: Double
        nonisolated var animatableData: Double {
            get { opacity }
            set { opacity = newValue }
        }

        var body: some View {
            let check = Text(verbatim: "\u{202F}✓")
                .font(.system(size: fontSize * 0.65, weight: .semibold))
                .foregroundStyle(Color.white.opacity(opacity))
            Text("\(Text(verbatim: source))\(check)")
                .font(.system(size: fontSize))
                .foregroundStyle(.white)
                .lineSpacing(4)
        }
    }
}
