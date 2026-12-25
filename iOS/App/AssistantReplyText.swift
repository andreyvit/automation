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
