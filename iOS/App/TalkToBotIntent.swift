import AppIntents
import Foundation

/// Coordinates Action Button / ControlWidget `TalkToBotIntent` triggers across both
/// cold launch (before SwiftUI binds `AppState`) and warm foreground runs.
@MainActor
final class ActionButtonIntentCoordinator {
    static let shared = ActionButtonIntentCoordinator()

    static let chief = ActionButtonIntentCoordinator()

    // Record the trigger before cold-launch binding so startup cannot extend the window.
    private static var lastPress: ContinuousClock.Instant?

    static func recordPress(at instant: ContinuousClock.Instant = .now) {
        lastPress = instant
    }

    static func shouldStopForFlash(at tap: ContinuousClock.Instant) -> Bool {
        guard let lastPress else { return false }
        return (.zero ... .seconds(10)).contains(lastPress.duration(to: tap))
    }

    private let maxPendingAge: TimeInterval = 20.0
    private var handler: (@MainActor () -> Void)?
    private var pendingPressDate: Date?

    private init() {}

    func bind(handler: @escaping @MainActor () -> Void) {
        self.handler = handler
        if let pendingPressDate,
           Date().timeIntervalSince(pendingPressDate) <= maxPendingAge {
            self.pendingPressDate = nil
            handler()
        } else {
            self.pendingPressDate = nil
        }
    }

    func trigger() {
        Self.recordPress()
        if let handler {
            pendingPressDate = nil
            handler()
        } else {
            pendingPressDate = Date()
        }
    }
}

/// AppIntent bound to the Action Button, Control Center, and Lock Screen `TalkControlWidget`.
/// Opens Automation Mobile in the foreground and invokes `AppState.pressActionButton()`.
struct TalkToBotIntent: AppIntent {
    static let title: LocalizedStringResource = "Talk to Bot"
    static let description = IntentDescription(
        "Start a hands-free voice turn with your default bot or control the active voice session."
    )
    static let openAppWhenRun: Bool = true

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult {
        ActionButtonIntentCoordinator.shared.trigger()
        return .result()
    }
}

import ActivityKit

struct WalkAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var status: String
        var speed: Int
    }
}

enum WalkError: LocalizedError {
    case unavailable
    var errorDescription: String? { "Open Automation and check Chief, microphone access and Live Activities." }
}

@MainActor
enum WalkActions {
    static var start: (() async throws -> Void)?
    static var stop: (() async -> Void)?
    static var changeSpeed: ((Int) async -> Void)?
}

struct WalkWithChiefIntent: AudioRecordingIntent {
    static let title: LocalizedStringResource = "Walk with Chief"
    static var authenticationPolicy: IntentAuthenticationPolicy { .alwaysAllowed }
    static var openAppWhenRun: Bool { false }

    @MainActor
    func perform() async throws -> some IntentResult {
        guard let start = WalkActions.start else { throw WalkError.unavailable }
        try await start()
        return .result()
    }
}

struct EndWalkIntent: AudioRecordingIntent {
    static let title: LocalizedStringResource = "End voice session"
    @MainActor
    func perform() async throws -> some IntentResult {
        await WalkActions.stop?()
        return .result()
    }
}

struct WalkSpeedIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Change speaking speed"
    @Parameter(title: "Faster") var faster: Bool
    init() {}
    init(faster: Bool) { self.faster = faster }
    @MainActor
    func perform() async throws -> some IntentResult {
        await WalkActions.changeSpeed?(faster ? 1 : -1)
        return .result()
    }
}
