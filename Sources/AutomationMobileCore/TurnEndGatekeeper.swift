import Foundation

/// Outcome produced by a turn-end gatekeeper.
///
/// Intentionally has NO `.cancel` case: interrupting a speaking bot never cancels a T3 run.
public enum GatekeeperOutcome: String, Sendable, Equatable {
    case wait
    case send
    case stopOnly
    case echoOnly
    case mixedWait
    case mixedSend
}

public protocol TurnEndGatekeeper: Sendable {
    func evaluate(
        draftTail: String,
        botLastSentence: String?,
        policy: TurnPolicy,
        afterBargeIn: Bool
    ) async -> GatekeeperOutcome
}

/// Default Subtask 3 gatekeeper: waits for explicit tap or Action Button send.
/// Subtask 4 replaces this with trailing-phrase rules + TypeSafe Jev classification.
public struct ExplicitOnlyGatekeeper: TurnEndGatekeeper {
    public init() {}

    public func evaluate(
        draftTail: String,
        botLastSentence: String?,
        policy: TurnPolicy,
        afterBargeIn: Bool
    ) async -> GatekeeperOutcome {
        .wait
    }
}
