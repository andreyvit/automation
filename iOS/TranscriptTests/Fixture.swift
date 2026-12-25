import SwiftUI

@main struct Fixture: App {
    var body: some Scene { WindowGroup { Chat() } }
}

struct Chat: View {
    @State var playback = TranscriptScroll.Playback.idle
    @State var tiny = false
    @State var lines = 12
    @State var second = false
    @State var narrow = false
    @State var sent = false
    @State var tappedBelow = false
    @State var replay: UUID?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button("Grow") { lines += 10 }
                Button("Resize") { narrow.toggle() }
                Button("Switch") { second.toggle(); playback = .idle }
                Button("Replay") { replay = UUID(); playback = .preparing }
            }
            HStack {
                Button("First") { playback = .playing("2") }
                Button("Cue") { playback = .preparing }
                Button("Last") { playback = .playing("8") }
                Button("Finish") { playback = .idle }
                Button("Short") { lines = 0 }
            }
            HStack {
                Button("Deliver") { sent.toggle() }
                Button("Tiny") { tiny = true; lines = 0 }
            }
            TranscriptScrollView(playback: playback, replayRequest: replay) {
                VStack(alignment: .leading, spacing: 18) {
                    ForEach((tiny ? 8 : 0)..<9, id: \.self) { row in
                        Text("Message \(row)")
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .frame(height: row == 2 ? 600 : 110, alignment: .top)
                            .transcriptRow(String(row))
                    }
                    if lines > 0 {
                        Text(String(repeating: "Long draft with several words.\n", count: lines))
                            .fixedSize(horizontal: false, vertical: true)
                            .id(sent ? "sent" : "draft")
                    }
                    Text("End")
                }
                .padding(.top, 44).padding(.bottom, 20)
            }
            .id(second)
            .frame(width: narrow ? 220 : 320, height: 400)
            .background(.gray.opacity(0.15))
            Button {
                tappedBelow.toggle()
            } label: {
                Text(tappedBelow ? "Tapped" : "Below")
                    .frame(width: 110, height: 48)
                    .contentShape(Rectangle())
            }
            .frame(width: narrow ? 220 : 320, alignment: .trailing)
        }
    }
}
