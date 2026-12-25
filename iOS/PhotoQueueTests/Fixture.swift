import SwiftUI

enum PhotoDeliveryStatus { case pending, sending, sent, failed }
struct Bot { var id = "one"; var routeId = "local" }
struct VoiceUIState {
    var activeBot: Bot? = Bot()
    var pendingPhotoIDs = ["lake", "forest", "sky"]
    var photoStatuses: [String: PhotoDeliveryStatus] = ["lake": .sending, "forest": .pending, "sky": .failed]
    var photoProgress = ["lake": 0.84]
}

@main struct Fixture: App {
    var body: some Scene { WindowGroup { Chat() } }
}

struct Chat: View {
    @State var state = VoiceUIState()
    @State var open = false
    @State var selection = "None"

    private var queue: PhotoQueue {
        PhotoQueue(state: state, scope: "fixture", preparing: 0) { id in
            UIGraphicsImageRenderer(size: CGSize(width: 52, height: 52)).pngData { context in
                let color: UIColor = id == "lake" ? .systemTeal : id == "forest" ? .systemGreen : .systemIndigo
                color.setFill()
                context.fill(CGRect(x: 0, y: 0, width: 52, height: 52))
                UIColor.systemYellow.setFill()
                context.cgContext.fillEllipse(in: CGRect(x: 31, y: 5, width: 12, height: 12))
                UIColor.black.withAlphaComponent(0.4).setFill()
                context.cgContext.fillEllipse(in: CGRect(x: -10, y: 31, width: 70, height: 40))
            }
        }
    }

    var body: some View {
        let rows = ["Settings", "What can I say?"] + (queue.count > 0 ? ["Pending photos"] : []) + ["Photo Library", "Camera"]
        VStack {
            Text(selection).accessibilityIdentifier("choice")
            Button("Acknowledge") {
                for id in state.pendingPhotoIDs { state.photoStatuses[id] = .sent }
                state.pendingPhotoIDs = []
            }
            Spacer()
            HStack {
                Spacer()
                Image(systemName: "plus")
                    .font(.title3.weight(.semibold))
                    .frame(width: Keys.middle, height: 56)
                    .background {
                        ZStack { Keys.fill; PhotoQueueFill(queue: queue) }.clipShape(Keys.shape)
                    }
                    .padding(.trailing, 12)
                    .modifier(SlideMenu(rows: rows, selected: nil, trailing: true, queue: queue) { index in
                        selection = rows[index]
                        open = selection == "Pending photos"
                    })
                    .accessibilityLabel("More")
            }
        }
        .padding(.bottom, 140)
        .coordinateSpace(name: "voice-screen")
        .preferredColorScheme(.dark)
        .sheet(isPresented: $open) {
            PhotoQueueView(queue: queue, retry: { state.photoStatuses[$0] = .pending }, discard: { id in
                state.pendingPhotoIDs.removeAll { $0 == id }
                state.photoStatuses[id] = nil
            })
        }
    }
}
