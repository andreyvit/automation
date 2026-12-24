import AppKit
import SwiftUI

@MainActor
final class PasteStackHUD: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init(controller: PasteStackController) {
        let trackWidth = min(216, CGFloat(controller.items.count) * 18 + 8)
        let size = NSSize(width: 376 + trackWidth, height: 36)
        super.init(contentRect: NSRect(origin: .zero, size: size),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        level = .floating
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        animationBehavior = .none
        let host = StackHostingView(rootView: StackPill(controller: controller, trackWidth: trackWidth))
        host.sizingOptions = []
        contentView = host
    }

    func show() {
        guard let screen = NSScreen.main?.visibleFrame else { return }
        setFrameTopLeftPoint(NSPoint(x: (screen.midX - frame.width / 2).rounded(), y: screen.maxY - 8))
        orderFrontRegardless()
    }
}

private final class StackHostingView: NSHostingView<StackPill> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var needsPanelToBecomeKey: Bool { false }
}

private struct StackPill: View {
    @ObservedObject var controller: PasteStackController
    let trackWidth: CGFloat
    private let mint = Color(red: 107 / 255, green: 1, blue: 201 / 255)

    private var preview: String {
        guard controller.items.indices.contains(controller.nextIndex) else { return "Done" }
        let text = controller.items[controller.nextIndex].preview
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return text.count > 26 ? String(text.prefix(25)) + "…" : text
    }

    var body: some View {
        let count = controller.items.count
        let position = min(controller.nextIndex + 1, count)
        HStack(spacing: 10) {
            HStack(spacing: 5) {
                Image(systemName: controller.isDoneFlash ? "checkmark" : "play.fill")
                    .font(.system(size: 10, weight: .bold))
                Text("\(position)/\(count)").monospacedDigit()
            }
            .foregroundStyle(mint)
            .fixedSize()
            Text(verbatim: preview)
                .fontWeight(.regular)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
            dots
            Button(action: controller.stepBack) {
                HStack(spacing: 3) {
                    Image(systemName: "chevron.left").font(.system(size: 10, weight: .bold))
                    Text("Undo")
                }
                .padding(.horizontal, 8)
                .frame(height: 24)
                .background(mint.opacity(0.11), in: Capsule())
                .foregroundStyle(mint)
                .contentShape(Capsule())
            }
            .help("Reload the previous item on ⌘V")
            Button(action: controller.dismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(Atlas.secondary)
                    .frame(width: 24, height: 28)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Dismiss Paste Stack")
            .help("Dismiss Paste Stack")
        }
        .buttonStyle(.plain)
        .font(.system(size: 13, weight: .semibold))
        .foregroundStyle(Atlas.ink)
        .padding(.leading, 15)
        .padding(.trailing, 6)
        .frame(height: 36)
        .background(LinearGradient(colors: [
            Color(red: 40 / 255, green: 44 / 255, blue: 52 / 255),
            Color(red: 29 / 255, green: 31 / 255, blue: 38 / 255)
        ], startPoint: .top, endPoint: .bottom), in: Capsule())
        .overlay(Capsule().strokeBorder(mint.opacity(0.45), lineWidth: 0.5).allowsHitTesting(false))
    }

    private var dots: some View {
        ScrollViewReader { reader in
            ScrollView(.horizontal) {
                LazyHStack(spacing: 0) {
                    ForEach(controller.items.indices, id: \.self) { index in
                        if controller.items.indices.contains(index) {
                            dot(index, preview: controller.items[index].preview)
                        }
                    }
                }
            }
            .scrollIndicators(.hidden)
            .frame(width: trackWidth, height: 30)
            .onChange(of: controller.nextIndex, initial: true) { _, next in
                reader.scrollTo(next, anchor: .center)
            }
        }
    }

    private func dot(_ index: Int, preview: String) -> some View {
        let current = index == controller.nextIndex
        return Button { controller.jumpTo(index: index) } label: {
            Capsule()
                .fill(index < controller.nextIndex ? mint.opacity(0.4) : current ? mint : .clear)
                .overlay(Capsule().strokeBorder(index > controller.nextIndex ? mint.opacity(0.55) : .clear))
                .frame(width: current ? 16 : 7, height: 7)
                .frame(width: current ? 26 : 18, height: 28)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("Item \(index + 1), \(preview)")
        .help(Text(verbatim: preview))
    }
}
