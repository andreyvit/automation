import SwiftUI

@main struct Fixture: App {
    var body: some Scene {
        WindowGroup {
            if CommandLine.arguments.contains("--history") {
                HistoryFixture()
            } else if CommandLine.arguments.contains("--delivery") {
                DeliveryFixture()
            } else {
                Chat()
            }
        }
    }
}

struct Chat: View {
    @State var result = "Ready"
    @State var large = false
    var body: some View {
        let size: CGFloat = large ? 36 : 24
        VStack(spacing: 18) {
            DictationText(source: "Is it ready?", fontSize: size, delivery: .accepted)
            AssistantReplyLine(source: "Yes.", fontSize: size, speaking: result == "Playing",
                               didCopy: {}, replay: { result = "Playing" })
            AssistantReplyLine(source: "The build passed.\n`sample-42`\n[See the report](replyfixture://report)",
                               fontSize: size, speaking: false,
                               didCopy: { result = "Copied" }, replay: { result = "Second" })
            Text(result).accessibilityIdentifier("result")
            Button("Resize") { large.toggle(); result = "Ready" }
        }
        .frame(width: large ? 276 : 349)
        .preferredColorScheme(.dark)
        .onOpenURL { _ in result = "Link" }
    }
}

private struct HistoryFixture: View {
    @State var state = VoiceHistoryState.loading
    @State var empty = true
    var body: some View {
        VStack {
            HistoryNotice(state: state, isEmpty: empty, retry: { state = .loading })
            Button("Fail") { state = .failed }
            Button("Load") { state = .loaded }
            Button("Toggle content") { empty.toggle() }
        }
    }
}

private struct DeliveryFixture: View {
    @State private var accepted = false
    @State private var failed = false
    @State private var copied = false
    @State private var retryable = false
    private let original = "First line.\nSecond line with *literal* text."

    var body: some View {
        VStack {
            DictationRow(source: original, fontSize: 22, pending: !failed, accepted: false,
                         failure: failed ? "Request expired." : nil,
                         retry: retryable ? { failed = false } : nil,
                         didCopy: { copied = UIPasteboard.general.string == original })
            DictationRow(source: "Next message", fontSize: 22, pending: !accepted,
                         accepted: accepted, failure: nil, retry: nil, didCopy: {})
            DictationText(source: "Still talking", fontSize: 22, delivery: .draft)
            Button("Accept second") { accepted = true }
            Button("Fail first") { failed = true }
            Button("Allow retry") { retryable = true }
            if copied { Text("Copied exact original") }
        }
        .frame(width: 224)
        .preferredColorScheme(.dark)
    }
}
