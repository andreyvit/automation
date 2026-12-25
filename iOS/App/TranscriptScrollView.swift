import SwiftUI

struct TranscriptScroll {
    enum Playback: Equatable {
        case idle, preparing, playing(String)
    }

    private(set) var manual = false
    private(set) var turn: String?
    private(set) var dragging = false
    private var lastY: CGFloat = 0
    private var replayPending = false

    mutating func playback(_ playback: Playback) {
        if playback != .preparing && replayPending {
            manual = false
            replayPending = false
        }
        switch playback {
        case .preparing: break // Keep the previous turn during the next cue.
        case .playing(let id): turn = id
        case .idle: turn = nil
        }
    }

    mutating func bottom() {
        manual = false
        replayPending = false
        turn = nil
        dragging = false
    }

    mutating func requestReplay() {
        // Reclaim a manual transcript only when speech starts. A later drag wins.
        replayPending = true
    }

    mutating func startDrag(y: CGFloat) {
        replayPending = false
        dragging = true
        lastY = y
    }

    mutating func move(y: CGFloat, limit: CGFloat) {
        guard dragging else { return }
        defer { lastY = y }
        if y > lastY && y >= limit - 2 && (manual || turn != nil) {
            bottom()
        } else if limit > 2 && y < limit - 2 && (y < lastY || (turn != nil && y > lastY)) {
            // While reading a long spoken reply, either direction takes control.
            manual = true
        }
    }

    mutating func endDrag() { dragging = false }
}

private struct TranscriptOffsets: PreferenceKey {
    static let defaultValue: [String: CGFloat] = [:]
    static func reduce(value: inout [String: CGFloat], nextValue: () -> [String: CGFloat]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

extension View {
    func transcriptRow(_ id: String) -> some View {
        background {
            GeometryReader { proxy in
                Color.clear.preference(key: TranscriptOffsets.self,
                    value: [id: proxy.frame(in: .named("transcript")).minY])
            }
        }
    }
}

struct TranscriptScrollView<Content: View>: View {
    let playback: TranscriptScroll.Playback
    let replayRequest: UUID?
    @ViewBuilder let content: () -> Content
    @State private var follow = TranscriptScroll()
    @State private var position = ScrollPosition(edge: .bottom)
    @State private var offsets: [String: CGFloat] = [:]
    @State private var limit: CGFloat = 0

    // Leave the first line below the fade without scrolling past the natural bottom.
    private var target: CGFloat? {
        guard !follow.manual else { return nil }
        return follow.turn.flatMap { offsets[$0] }.map { max(0, $0 - 44) }
    }

    private func align() {
        guard !follow.manual, !follow.dragging else { return }
        if let target, target < limit { position.scrollTo(y: target) }
        else { position.scrollTo(edge: .bottom) }
    }

    var body: some View {
        ScrollView {
            content()
                .coordinateSpace(name: "transcript")
                .onPreferenceChange(TranscriptOffsets.self) { offsets = $0 }
        }
        .scrollIndicators(.hidden)
        .defaultScrollAnchor(.bottom, for: .initialOffset)
        .defaultScrollAnchor(.top, for: .sizeChanges)
        .scrollPosition($position)
        .onScrollPhaseChange { _, phase, context in
            if phase == .interacting {
                follow.startDrag(y: context.geometry.contentOffset.y)
            } else if phase == .idle && follow.dragging {
                follow.move(y: context.geometry.contentOffset.y,
                            limit: limit)
                follow.endDrag()
                align()
            }
        }
        .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y } action: { _, y in
            if follow.dragging { follow.move(y: y, limit: limit) }
        }
        .onScrollGeometryChange(for: CGSize.self) {
            CGSize(width: $0.containerSize.height, height: $0.contentSize.height)
        } action: { _, sizes in
            limit = max(0, sizes.height - sizes.width)
            align()
        }
        .onChange(of: replayRequest) { _, _ in follow.requestReplay() }
        .onChange(of: playback, initial: true) { _, state in
            follow.playback(state)
            align()
        }
        .onChange(of: target) { _, _ in align() }
        .overlay(alignment: .bottomTrailing) {
            if follow.manual {
                Button {
                    follow.bottom()
                    align()
                } label: {
                    Image(systemName: "arrow.down")
                        .font(.headline.bold())
                        .frame(width: 44, height: 44)
                        .background(.thinMaterial, in: Circle())
                        .padding(.trailing, 12)
                        .frame(width: 110, height: 56, alignment: .trailing)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Scroll to bottom")
            }
        }
    }
}
