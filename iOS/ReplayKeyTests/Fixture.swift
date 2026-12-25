import SwiftUI

@main struct Fixture: App {
    var body: some Scene { WindowGroup { Controls() } }
}

struct Controls: View {
    @State var result = "None"
    @State var newest = false
    var body: some View {
        VStack {
            Text(result).accessibilityIdentifier("choice")
            Button("At latest") { newest = true; result = "None" }
            Spacer()
            ReplayKey(replay: newest ? "Latest" : "Center", previous: "Previous",
                      next: newest ? nil : "Next", latest: "Latest") { result = $0 }
                .frame(width: 160).zIndex(1)
            Button("Underlying") { result = "Incorrect" }.frame(height: 148)
        }
        .preferredColorScheme(.dark)
    }
}
