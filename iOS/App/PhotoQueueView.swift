import AutomationMobileCore
import SwiftUI

struct PhotoQueue {
    struct Owner: Hashable {
        let scope: String?
        let botID: String?
        let routeID: String?
    }

    struct Item: Identifiable, Equatable {
        let id: String
        let status: PhotoDeliveryStatus
        let progress: Double
    }

    let owner: Owner
    let items: [Item]
    let preparing: Int
    let sent: Set<String>
    let thumbnail: @MainActor (String) async -> Data?

    struct State: Equatable {
        let items: [Item]
        let preparing: Int
    }

    var state: State { State(items: items, preparing: preparing) }
    var count: Int { items.count + preparing }
    var fraction: Double {
        guard count > 0 else { return 0 }
        return max(0.06, min(0.95, items.reduce(0) { $0 + $1.progress } / Double(count)))
    }

    init(state: VoiceUIState, scope: String?, preparing: Int,
         thumbnail: @escaping @MainActor (String) async -> Data?) {
        owner = Owner(scope: scope, botID: state.activeBot?.id, routeID: state.activeBot?.routeId)
        self.preparing = preparing
        self.thumbnail = thumbnail
        sent = Set(state.photoStatuses.compactMap { $0.value == .sent ? $0.key : nil })
        items = state.pendingPhotoIDs.compactMap { id in
            guard let status = state.photoStatuses[id], status != .sent else { return nil }
            return Item(id: id, status: status, progress: min(0.95, max(0, state.photoProgress[id] ?? 0)))
        }
    }
}

private struct UploadSector: Shape {
    var fraction: Double
    var animatableData: Double {
        get { fraction }
        set { fraction = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        var path = Path()
        path.move(to: center)
        path.addArc(center: center, radius: hypot(rect.width, rect.height) / 2,
                    startAngle: .degrees(-90), endAngle: .degrees(360 * fraction - 90), clockwise: false)
        path.closeSubpath()
        return path
    }
}

struct PhotoQueueFill: View {
    let queue: PhotoQueue
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var fraction = 0.0
    @State private var visible = false
    @State private var completion: UUID?

    var body: some View {
        ZStack {
            Color(red: 0.09, green: 0.16, blue: 0.13)
            UploadSector(fraction: fraction)
                .fill(Color(red: 0.17, green: 0.40, blue: 0.27))
                .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: fraction)
        }
        .opacity(visible ? 1 : 0)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: visible)
        .onChange(of: queue.state, initial: true) { old, _ in
            update(previous: old.items)
        }
        .task(id: completion) {
            guard completion != nil else { return }
            do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
            visible = false
        }
    }

    private func update(previous: [PhotoQueue.Item]) {
        if queue.count > 0 {
            completion = nil
            fraction = queue.fraction
            visible = true
        } else if !previous.isEmpty && previous.allSatisfy({ queue.sent.contains($0.id) }) {
            fraction = 1
            completion = UUID()
        } else {
            visible = false
        }
    }
}

private struct PhotoMiniature: View {
    let item: PhotoQueue.Item
    let load: @MainActor (String) async -> Data?
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            Color(white: 0.22)
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Image(systemName: "photo")
            }
        }
        .frame(width: 42, height: 42)
        .clipped()
        .overlay {
            Circle().fill(.black.opacity(0.65)).frame(width: 26, height: 26)
            if item.status == .failed {
                Image(systemName: "exclamationmark").font(.caption.bold()).foregroundStyle(.orange)
            } else {
                Circle().stroke(.white.opacity(0.35), lineWidth: 2).frame(width: 18, height: 18)
                Circle().trim(to: max(0.06, item.progress)).stroke(.white, lineWidth: 2)
                    .rotationEffect(.degrees(-90)).frame(width: 18, height: 18)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .privacySensitive()
        .accessibilityHidden(true)
        .task(id: item.id) {
            guard let data = await load(item.id), !Task.isCancelled else { return }
            image = UIImage(data: data)
        }
    }
}

struct PhotoQueueStrip: View {
    let queue: PhotoQueue

    var body: some View {
        let shown = queue.count > 4 || queue.preparing > 0 ? 3 : 4
        HStack(spacing: 6) {
            ForEach(queue.items.prefix(shown)) { item in
                PhotoMiniature(item: item, load: queue.thumbnail)
            }
            if queue.items.isEmpty {
                Label("Saving photo…", systemImage: "photo")
            } else if queue.count > 4 || queue.preparing > 0 {
                Text("+\(queue.count - min(queue.items.count, shown))").font(.caption.bold())
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right").font(.caption.bold())
        }
        .padding(.horizontal, 8)
    }
}

struct PhotoQueueView: View {
    let queue: PhotoQueue
    let retry: (String) -> Void
    let discard: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var discarding: String?

    var body: some View {
        NavigationStack {
            List {
                ForEach(Array(queue.items.enumerated()), id: \.element.id) { index, item in
                    VStack(alignment: .leading) {
                        HStack {
                            PhotoMiniature(item: item, load: queue.thumbnail)
                            Text("Photo \(index + 1)").font(.headline)
                            Spacer()
                            switch item.status {
                            case .pending: Text("Queued")
                            case .sending: Text(item.progress, format: .percent.precision(.fractionLength(0)))
                            case .failed: Text("Unconfirmed").foregroundStyle(.orange)
                            case .sent: EmptyView()
                            }
                        }
                        if item.status == .failed || item.status == .pending {
                            HStack(spacing: 24) {
                                if item.status == .failed {
                                    Button(action: { retry(item.id) }) {
                                        Text("Retry").frame(minHeight: 44)
                                    }.accessibilityLabel("Retry photo \(index + 1)")
                                }
                                Button(role: .destructive, action: { discarding = item.id }) {
                                    Text("Discard").frame(minHeight: 44)
                                }.accessibilityLabel("Discard photo \(index + 1)")
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                }
                if queue.preparing > 0 { Label("Saving photo…", systemImage: "photo") }
            }
            .navigationTitle("Pending photos")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
            .alert("Discard this photo?", isPresented: Binding(
                get: { discarding != nil }, set: { if !$0 { discarding = nil } }
            ), presenting: discarding) { id in
                Button("Discard photo", role: .destructive) {
                    if queue.items.contains(where: { $0.id == id && ($0.status == .pending || $0.status == .failed) }) {
                        discard(id)
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: { _ in Text("This stops retries. A photo already received cannot be recalled.") }
            .onChange(of: queue.count, initial: true) { _, count in if count == 0 { dismiss() } }
        }
    }
}
