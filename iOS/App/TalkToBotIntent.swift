import AppIntents
import Foundation

/// Coordinates Action Button / ControlWidget `TalkToBotIntent` triggers across both
/// cold launch (before SwiftUI binds `AppState`) and warm foreground runs.
@MainActor
final class ActionButtonIntentCoordinator {
    static let shared = ActionButtonIntentCoordinator()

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
