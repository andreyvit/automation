import Foundation

public enum PageDecision: String, Sendable, Equatable {
    case accepted, declined
}

public enum PageResponseStatus: Sendable, Equatable {
    case idle
    case sending(PageDecision)
    case retry(PageDecision, String)
    case terminal(String)
}

public enum PageResponseResult: Sendable, Equatable {
    case confirmed
    case retry
    case terminal(String)
}

/// Track choices by attempt, but only close the presentation that started the request.
public struct PageResponses: Sendable {
    public struct Request: Sendable {
        public let pageID: String
        fileprivate let decision: PageDecision
        fileprivate let presentation: UUID
    }

    private var displayed: UrgentAlert?
    private var presentation = UUID()
    private var states: [String: PageResponseStatus] = [:]

    public init() {}

    public mutating func present(_ alert: UrgentAlert?) {
        if alert != displayed { presentation = UUID() }
        displayed = alert
    }

    public func status(for alert: UrgentAlert) -> PageResponseStatus {
        alert.decisionPageID.flatMap { states[$0] } ?? .idle
    }

    public mutating func begin(_ alert: UrgentAlert, decision: PageDecision) -> Request? {
        guard displayed == alert, let page = alert.decisionPageID else { return nil }
        switch status(for: alert) {
        case .idle: break
        case .retry(let prior, _) where prior == decision: break
        default: return nil
        }
        states[page] = .sending(decision)
        return Request(pageID: page, decision: decision, presentation: presentation)
    }

    public mutating func finish(_ request: Request, result: PageResponseResult) -> Bool {
        let page = request.pageID
        guard states[page] == .sending(request.decision) else { return false }
        switch result {
        case .confirmed:
            states[page] = .terminal(request.decision == .accepted ? "Already accepted. Close with X." : "Already declined. Close with X.")
            return presentation == request.presentation && displayed?.decisionPageID == page
        case .retry:
            states[page] = .retry(request.decision, "No confirmation.")
        case .terminal(let message):
            states[page] = .terminal(message)
        }
        return false
    }
}

/// Only AlarmKit Stop offers a second chance to decide on the next app open.
/// Keep a single scheduled card in case iOS has already removed the notification.
@MainActor public struct AlarmPageResume {
    private let defaults: UserDefaults
    private let scheduledKey = "mobile.scheduledAlarmCard"
    private let stoppedKey = "mobile.stoppedAlarmPage"
    public init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    public func scheduled(_ alert: UrgentAlert) {
        guard alert.decisionPageID != nil else { return }
        defaults.set(try? JSONEncoder().encode(alert), forKey: scheduledKey)
    }

    public func stopped(_ id: String) {
        defaults.set(id, forKey: stoppedKey)
    }

    public var candidate: String? { defaults.string(forKey: stoppedKey) }

    public func clear(_ id: String) {
        if candidate == id { defaults.removeObject(forKey: stoppedKey) }
        if scheduledCard?.decisionPageID == id { defaults.removeObject(forKey: scheduledKey) }
    }

    private var scheduledCard: UrgentAlert? {
        guard let data = defaults.data(forKey: scheduledKey) else { return nil }
        return try? JSONDecoder().decode(UrgentAlert.self, from: data)
    }

    public func card(delivered: [UrgentAlert], canceled: (String) -> Bool) -> UrgentAlert? {
        guard let id = candidate else { return nil }
        guard !canceled(id), let alert = (delivered + [scheduledCard].compactMap { $0 })
            .first(where: { $0.decisionPageID == id }) else {
            clear(id)
            return nil
        }
        return alert
    }
}
