import AutomationMobileCore
import CoreGraphics
import Foundation

// Use a separate process so no in-memory state can satisfy the restart check.
@main struct Recovery {
    @MainActor static func main() async throws {
        let folder = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("outbox")
        let target = PhotoAttachment.Destination(scope: "test|installation", botID: "test", routeID: "route")
        let store = PhotoOutbox(directory: folder)
        if CommandLine.arguments.last == "recover" {
            let items = try await store.items(scope: target.scope)
            precondition(items.count == 1 && items[0].botID == target.botID && items[0].threadID == target.routeID)
            let bytes = try await store.jpeg(for: items[0])
            precondition(PhotoAttachment.thumbnail(bytes) != nil)
            try await store.remove(items[0])
            print("Recovered exactly one confirmed photo and its original destination after forced termination")
            return
        }

        let context = CGContext(data: nil, width: 4032, height: 3024, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        arc4random_buf(context.data!, context.height * context.bytesPerRow)
        let camera = PhotoAttachment.Selection.camera(context.makeImage()!, orientation: .right)
        // A file where the outbox directory belongs simulates a storage failure.
        let failure = CommandLine.arguments.last == "failure"
        if failure { try Data().write(to: folder) }
        let start = ContinuousClock.now
        var saved = false
        await camera.handoff(to: target) { data, recipient in
            _ = try await store.enqueue(scope: recipient.scope, botID: recipient.botID,
                                        threadID: recipient.routeID, jpeg: data, createdAt: Date())
            saved = true
        } finished: { error in
            if failure {
                precondition(!saved && error != nil)
                return
            }
            precondition(saved && error == nil)
            let elapsed = ContinuousClock.now - start
            FileHandle.standardOutput.write(Data("12 MP camera confirmation to dismissal callback: \(elapsed)\n".utf8))
            kill(getpid(), SIGKILL)
        }.value
        precondition(failure)
        try FileManager.default.removeItem(at: folder)
        print("Verified disk failure does not report a successful save")
    }
}
