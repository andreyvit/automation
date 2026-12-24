import Foundation

// MARK: - Gatekeeper Outcomes & Policy

/// Decision emitted by the turn-end gatekeeper after a speech pause.
///
/// Intentionally has NO `.cancel` case: a gatekeeper error or ambiguous tail
/// must NEVER discard the user's in-progress voice draft.
public enum TurnGatekeeperOutcome: String, Codable, Sendable, Equatable {
    case wait
    case send
    case stopOnly
}

/// Provenance of a gatekeeper decision.
public enum TurnGatekeeperSource: String, Codable, Sendable, Equatable {
    case rule
    case jev
    case fallbackWait
}

/// Per-assistant turn-end policy combining silence wait time with calibrated Jev thresholds.
///
/// Thresholds are calibrated from a 40-sample EN/RU live bake-off on `jev-1.16.0`:
/// - `.brisk`: 0/19 false sends, 17/19 send recall (100% RU), 2/2 barge-in stop-only, 206 ms median latency.
/// - `.patient`: 0/6 reflective pause false sends (all scored 0.00), 4/4 EN/RU explicit handoff recall (0.99–1.00).
public struct TurnGatekeeperPolicy: Codable, Sendable, Equatable {
    public let kind: TurnPolicy
    public let silenceThresholdSeconds: TimeInterval
    public let sendProbabilityThreshold: Double
    public let stopOnlyProbabilityThreshold: Double
    public let allowSilenceOnlySend: Bool

    public init(
        kind: TurnPolicy,
        silenceThresholdSeconds: TimeInterval,
        sendProbabilityThreshold: Double,
        stopOnlyProbabilityThreshold: Double = 0.80,
        allowSilenceOnlySend: Bool
    ) {
        self.kind = kind
        self.silenceThresholdSeconds = silenceThresholdSeconds
        self.sendProbabilityThreshold = sendProbabilityThreshold
        self.stopOnlyProbabilityThreshold = stopOnlyProbabilityThreshold
        self.allowSilenceOnlySend = allowSilenceOnlySend
    }

    /// Action-oriented assistant: ~1.2 s pause, sends on a clear complete ask, command, or handoff.
    public static let brisk = TurnGatekeeperPolicy(
        kind: .brisk,
        silenceThresholdSeconds: 1.2,
        sendProbabilityThreshold: 0.85,
        stopOnlyProbabilityThreshold: 0.80,
        allowSilenceOnlySend: true
    )

    /// Reflective assistant: ~2.5 s pause, NEVER sends on silence alone — requires an explicit direct question or handoff.
    public static let patient = TurnGatekeeperPolicy(
        kind: .patient,
        silenceThresholdSeconds: 2.5,
        sendProbabilityThreshold: 0.90,
        stopOnlyProbabilityThreshold: 0.80,
        allowSilenceOnlySend: false
    )

    public static func forTurnPolicy(_ policy: TurnPolicy) -> TurnGatekeeperPolicy {
        switch policy {
        case .brisk:
            return .brisk
        case .patient:
            return .patient
        }
    }
}

/// Input snapshot evaluated by `TurnEndRules`, `JevTurnEndClient`, and `JevTurnEndGatekeeper`.
public struct TurnGatekeeperRequest: Sendable, Equatable {
    public let draft: String
    public let policy: TurnGatekeeperPolicy
    public let afterBargeIn: Bool
    public let botLastSentence: String?
    public let silenceSeconds: TimeInterval?
    public let hasPaused: Bool

    public init(
        draft: String,
        policy: TurnGatekeeperPolicy,
        afterBargeIn: Bool = false,
        botLastSentence: String? = nil,
        silenceSeconds: TimeInterval? = nil,
        hasPaused: Bool = true
    ) {
        self.draft = draft
        self.policy = policy
        self.afterBargeIn = afterBargeIn
        self.botLastSentence = botLastSentence
        self.silenceSeconds = silenceSeconds
        self.hasPaused = hasPaused
    }
}

/// Result returned by `JevTurnEndGatekeeper` (always non-throwing and fail-closed to `.wait`).
public struct TurnGatekeeperResult: Sendable, Equatable {
    public let outcome: TurnGatekeeperOutcome
    public let source: TurnGatekeeperSource
    public let sendProbability: Double?
    public let stopOnlyProbability: Double?
    public let latencyMs: Double?
    public let matchedRule: String?
    public let fallbackReason: String?

    public init(
        outcome: TurnGatekeeperOutcome,
        source: TurnGatekeeperSource,
        sendProbability: Double? = nil,
        stopOnlyProbability: Double? = nil,
        latencyMs: Double? = nil,
        matchedRule: String? = nil,
        fallbackReason: String? = nil
    ) {
        self.outcome = outcome
        self.source = source
        self.sendProbability = sendProbability
        self.stopOnlyProbability = stopOnlyProbability
        self.latencyMs = latencyMs
        self.matchedRule = matchedRule
        self.fallbackReason = fallbackReason
    }
}

/// Abstraction for plugging `JevTurnEndGatekeeper` (or a deterministic fake) into `VoiceSessionEngine`.
public protocol TurnEndGatekeeping: Sendable {
    func evaluate(_ request: TurnGatekeeperRequest) async -> TurnGatekeeperResult
}

// MARK: - Deterministic Fast-Path Rules

public struct TurnEndRuleMatch: Sendable, Equatable {
    public let outcome: TurnGatekeeperOutcome
    public let ruleID: String

    public init(outcome: TurnGatekeeperOutcome, ruleID: String) {
        self.outcome = outcome
        self.ruleID = ruleID
    }
}

/// Conservative deterministic zero-latency rules evaluated ONLY when a speech pause has occurred.
///
/// Priority order:
/// 1. Empty / punctuation-only draft → `.wait`
/// 2. Post-barge-in whole-utterance stop-only phrases → `.stopOnly`
/// 3. Unambiguous trailing hold phrases & pause fillers → `.wait`
/// 4. Unambiguous standalone or clause-delimited handoff phrases (no quotes/negation) → `.send`
/// 5. Otherwise `nil` (ambiguous or embedded tail — defer to TypeSafe Jev).
public enum TurnEndRules {
    private struct ParsedClause {
        let tokens: [String]
        let containsQuote: Bool
    }

    // Whole-utterance stop-only phrases after voice barge-in (EN + RU, NFC + ё→е normalized).
    private static let stopOnlyWholeUtterances: Set<String> = [
        "stop",
        "stop talking",
        "be quiet",
        "quiet",
        "shut up",
        "okay",
        "ok",
        "okay thanks",
        "ok thanks",
        "thanks",
        "thank you",
        "got it",
        "gotcha",
        "enough",
        "that's enough",
        "thats enough",
        "never mind",
        "nevermind",
        "all good",
        "okay got it",
        "ok got it",
        "okay stop",
        "ok stop",
        "стоп",
        "хватит",
        "достаточно",
        "понял",
        "понятно",
        "окей спасибо",
        "ок спасибо",
        "спасибо",
        "ладно спасибо",
        "хорошо спасибо",
        "тихо",
        "молчи",
        "перестань",
        "все понял",
        "все хватит",
    ]

    // Unambiguous multi-word trailing hold phrases (never fire if draft ends with '?').
    private static let trailingMultiWordHolds: [[String]] = [
        ["let", "me", "think"],
        ["let", "me", "think", "it", "over", "for", "a", "second"],
        ["hold", "on"],
        ["hang", "on"],
        ["wait", "a", "second"],
        ["wait", "a", "sec"],
        ["wait", "a", "minute"],
        ["wait", "a", "moment"],
        ["just", "a", "second"],
        ["just", "a", "sec"],
        ["just", "a", "moment"],
        ["give", "me", "a", "second"],
        ["give", "me", "a", "moment"],
        ["дай", "подумать"],
        ["дайте", "подумать"],
        ["подожди", "секунду"],
        ["подожди", "секундочку"],
        ["сейчас", "подумаю"],
    ]

    // Duration-like hold phrases that can appear inside real commands ("Set a timer for one second",
    // "Напомни через одну минутку"): ONLY match when they occupy the ENTIRE final clause.
    private static let clauseOnlyMultiWordHolds: [[String]] = [
        ["one", "second"],
        ["for", "a", "second"],
        ["одну", "секунду"],
        ["одну", "минутку"],
    ]

    // Single-word explicit hold cues: ONLY match when they form the ENTIRE final clause
    // (and draft does not end with '?'), so "Should I wait?" and "Напомни через минуту" defer to Jev.
    private static let standaloneClauseHoldWords: Set<String> = [
        "wait",
        "подожди",
        "подождите",
        "секунду",
        "секундочку",
        "минутку",
        "минуточку",
    ]

    // Unambiguous trailing pause fillers (never fire if draft ends with '?' or '!').
    private static let trailingFillerWords: Set<String> = [
        "and", "um", "uh", "umm", "uhh", "er", "erm", "hmm",
        "or", "but", "because",
        "и", "ну", "ээ", "эм", "мм", "а", "но", "или",
    ]

    // Predecessors that make trailing `"so"` part of a complete clause (e.g. "I think so", "I hope so")
    // rather than an unfinished trailing filler.
    private static let soNonFillerPredecessors: Set<String> = [
        "think", "thought", "hope", "guess", "suppose", "believe",
        "say", "said", "do", "did", "not", "too", "very", "just", "or", "if",
    ]

    // Explicit handoffs allowed either as the entire draft or as the entire final delimited clause.
    private static let standaloneOrClauseHandoffs: [(phrase: [String], id: String)] = [
        (["go", "ahead"], "trailing_handoff_go_ahead"),
        (["execute", "on", "that"], "trailing_handoff_execute_on_that"),
        (["do", "it"], "trailing_handoff_do_it"),
        (["what", "do", "you", "think"], "trailing_handoff_what_do_you_think"),
        (["давай"], "trailing_handoff_davai"),
        (["выполняй"], "trailing_handoff_vypolnyai"),
    ]

    // Closing-only radio handoffs: require substantive prior text before the clause delimiter,
    // so bare "over" or "приём" alone never dispatches an empty-intent turn.
    private static let closingOnlyClauseHandoffs: [(phrase: [String], id: String)] = [
        (["over"], "trailing_handoff_over"),
        (["прием"], "trailing_handoff_priem"),
    ]

    // Negation words that must never appear inside an instant-send handoff clause.
    private static let negationWords: Set<String> = [
        "don't", "dont", "didn't", "didnt", "never", "not", "не",
    ]

    /// Evaluates deterministic rules and returns an outcome if matched, or `nil` if ambiguous.
    public static func evaluate(
        draft: String,
        afterBargeIn: Bool = false,
        policy: TurnGatekeeperPolicy = .brisk,
        hasPaused: Bool = true
    ) -> TurnGatekeeperOutcome? {
        match(draft: draft, afterBargeIn: afterBargeIn, policy: policy, hasPaused: hasPaused)?.outcome
    }

    /// Evaluates deterministic rules and returns both outcome and diagnostic rule ID (no user text).
    public static func match(
        draft: String,
        afterBargeIn: Bool = false,
        policy: TurnGatekeeperPolicy = .brisk,
        hasPaused: Bool = true
    ) -> TurnEndRuleMatch? {
        // Deterministic turn-end rules ONLY fire after a pause has occurred.
        guard hasPaused else {
            return nil
        }

        // Normalize to NFC first so decomposed Unicode (e.g. "ПРИЕ\u{0308}М") matches cleanly.
        let normalizedDraft = draft
            .precomposedStringWithCanonicalMapping
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let clauses = parseClauses(normalizedDraft)
        let allTokens = clauses.flatMap(\.tokens)
        guard !allTokens.isEmpty else {
            return TurnEndRuleMatch(outcome: .wait, ruleID: "empty_draft")
        }

        // 1. Post-barge-in whole-utterance stop-only check.
        if afterBargeIn {
            let joined = allTokens.joined(separator: " ")
            let joinedNoApostrophe = joined.replacingOccurrences(of: "'", with: "")
            if stopOnlyWholeUtterances.contains(joined) || stopOnlyWholeUtterances.contains(joinedNoApostrophe) {
                return TurnEndRuleMatch(outcome: .stopOnly, ruleID: "barge_in_stop_only")
            }
        }

        let endsWithQuestion = normalizedDraft.hasSuffix("?")
        let endsWithExclamation = normalizedDraft.hasSuffix("!")
        let finalClause = clauses[clauses.count - 1]
        let finalTokens = finalClause.tokens
        let hasPriorContent = clauses.count >= 2

        // 2. Unambiguous trailing hold phrases & pause fillers (zero API call → .wait).
        if !endsWithQuestion {
            for holdPhrase in trailingMultiWordHolds {
                if matchesTrailing(tokens: allTokens, phrase: holdPhrase) {
                    return TurnEndRuleMatch(outcome: .wait, ruleID: "trailing_hold_phrase")
                }
            }

            if clauseOnlyMultiWordHolds.contains(where: { finalTokens == $0 }) {
                return TurnEndRuleMatch(outcome: .wait, ruleID: "trailing_hold_clause")
            }

            if finalTokens.count == 1 && standaloneClauseHoldWords.contains(finalTokens[0]) {
                return TurnEndRuleMatch(outcome: .wait, ruleID: "trailing_hold_word")
            }

            if !endsWithExclamation {
                let lastToken = finalTokens[finalTokens.count - 1]
                if trailingFillerWords.contains(lastToken) {
                    return TurnEndRuleMatch(outcome: .wait, ruleID: "trailing_filler")
                }
                if lastToken == "so" {
                    let isCompleteSoClause =
                        finalTokens.count >= 2 &&
                        soNonFillerPredecessors.contains(finalTokens[finalTokens.count - 2])
                    if !isCompleteSoClause {
                        return TurnEndRuleMatch(outcome: .wait, ruleID: "trailing_filler_so")
                    }
                }
            }
        }

        // 3. Conservative explicit handoff rules:
        //    Only fire if the ENTIRE final clause (either the whole draft or text after a
        //    sentence/clause delimiter) equals an explicit handoff phrase, with NO quotes
        //    and NO negation in that final clause. Embedded phrases defer to TypeSafe Jev.
        _ = policy
        guard !finalClause.containsQuote,
              !finalTokens.contains(where: { negationWords.contains($0) })
        else {
            return nil
        }

        for candidate in standaloneOrClauseHandoffs {
            if finalTokens == candidate.phrase {
                return TurnEndRuleMatch(outcome: .send, ruleID: candidate.id)
            }
        }

        if hasPriorContent {
            for candidate in closingOnlyClauseHandoffs {
                if finalTokens == candidate.phrase {
                    return TurnEndRuleMatch(outcome: .send, ruleID: candidate.id)
                }
            }
        }

        return nil
    }

    private static func matchesTrailing(tokens: [String], phrase: [String]) -> Bool {
        guard tokens.count >= phrase.count else { return false }
        let start = tokens.count - phrase.count
        for offset in 0..<phrase.count {
            if tokens[start + offset] != phrase[offset] {
                return false
            }
        }
        return true
    }

    /// Splits NFC-normalized text on sentence/clause delimiters while preserving quote state
    /// across clause delimiters (distinguishing contraction apostrophes like `don't` from quotes).
    private static func parseClauses(_ input: String) -> [ParsedClause] {
        var clauses: [ParsedClause] = []
        var clauseTokens: [String] = []
        var clauseContainsQuote = false
        var currentWord = ""

        var pairedQuoteDepth = 0
        var inStraightDoubleQuote = false
        var inStraightSingleQuote = false

        let isInsideQuote = {
            pairedQuoteDepth > 0 || inStraightDoubleQuote || inStraightSingleQuote
        }

        let scalars = Array(input.unicodeScalars)

        let flushWord = {
            if !currentWord.isEmpty {
                let cleaned = currentWord.trimmingCharacters(in: CharacterSet(charactersIn: "'"))
                if !cleaned.isEmpty {
                    if isInsideQuote() {
                        clauseContainsQuote = true
                    }
                    clauseTokens.append(cleaned)
                }
                currentWord = ""
            }
        }

        let flushClause = {
            flushWord()
            if !clauseTokens.isEmpty {
                let quoted = clauseContainsQuote || isInsideQuote()
                clauses.append(ParsedClause(tokens: clauseTokens, containsQuote: quoted))
                clauseTokens = []
                clauseContainsQuote = isInsideQuote()
            }
        }

        for index in scalars.indices {
            let scalar = scalars[index]
            if isWordScalar(scalar) {
                var lower = String(scalar).lowercased()
                if lower == "ё" {
                    lower = "е"
                }
                if isInsideQuote() {
                    clauseContainsQuote = true
                }
                currentWord.append(lower)
            } else if isApostropheOrSingleQuote(scalar) {
                let prevIsWord = index > 0 && isWordScalar(scalars[index - 1])
                let nextIsWord = index + 1 < scalars.count && isWordScalar(scalars[index + 1])
                if prevIsWord && nextIsWord {
                    // Internal contraction apostrophe (e.g., "don't", "it's").
                    currentWord.append("'")
                } else {
                    flushWord()
                    clauseContainsQuote = true
                    if scalar == "\u{2018}" {
                        pairedQuoteDepth += 1
                    } else if scalar == "\u{2019}" {
                        pairedQuoteDepth = max(0, pairedQuoteDepth - 1)
                    } else {
                        inStraightSingleQuote.toggle()
                    }
                }
            } else if isOpeningDoubleQuoteScalar(scalar) {
                flushWord()
                clauseContainsQuote = true
                pairedQuoteDepth += 1
            } else if isClosingDoubleQuoteScalar(scalar) {
                flushWord()
                clauseContainsQuote = true
                pairedQuoteDepth = max(0, pairedQuoteDepth - 1)
            } else if scalar == "\"" {
                flushWord()
                clauseContainsQuote = true
                inStraightDoubleQuote.toggle()
            } else if isClauseDelimiterScalar(scalar) {
                flushClause()
            } else {
                flushWord()
            }
        }
        flushClause()
        return clauses
    }

    private static func isWordScalar(_ scalar: Unicode.Scalar) -> Bool {
        CharacterSet.letters.contains(scalar) || CharacterSet.decimalDigits.contains(scalar)
    }

    private static func isApostropheOrSingleQuote(_ scalar: Unicode.Scalar) -> Bool {
        scalar == "'" || scalar == "\u{2018}" || scalar == "\u{2019}"
    }

    private static func isOpeningDoubleQuoteScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar {
        case "\u{201C}", "«", "„":
            return true
        default:
            return false
        }
    }

    private static func isClosingDoubleQuoteScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar {
        case "\u{201D}", "»", "‟":
            return true
        default:
            return false
        }
    }

    private static func isClauseDelimiterScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar {
        case ",", ".", "!", "?", ";", ":", "\n", "\r", "\u{2014}", "\u{2013}":
            return true
        default:
            return false
        }
    }
}

// MARK: - TypeSafe Jev Client Errors

public enum JevClientError: Error, Sendable, Equatable, LocalizedError {
    case invalidURL(String)
    case insecureScheme(String)
    case missingAPIKey
    case timeout
    case httpError(statusCode: Int)
    case responseTooLarge(Int)
    case invalidResponse(String)

    public var errorDescription: String? {
        switch self {
        case .invalidURL(let raw):
            return "Invalid TypeSafe Jev endpoint URL: \(raw)"
        case .insecureScheme(let scheme):
            return "TypeSafe Jev endpoint requires HTTPS (refusing '\(scheme)://')."
        case .missingAPIKey:
            return "TypeSafe Jev API key is missing."
        case .timeout:
            return "TypeSafe Jev request timed out."
        case .httpError(let statusCode):
            return "TypeSafe Jev returned HTTP \(statusCode)."
        case .responseTooLarge(let bytes):
            return "TypeSafe Jev response exceeded safety cap (\(bytes) bytes)."
        case .invalidResponse(let detail):
            return "Invalid TypeSafe Jev response: \(detail)"
        }
    }

    var fallbackReasonCode: String {
        switch self {
        case .invalidURL: return "invalid_url"
        case .insecureScheme: return "insecure_scheme"
        case .missingAPIKey: return "missing_api_key"
        case .timeout: return "timeout"
        case .httpError(let statusCode): return "http_\(statusCode)"
        case .responseTooLarge: return "response_too_large"
        case .invalidResponse: return "malformed_response"
        }
    }
}

// MARK: - No-Redirect URLSession Delegate & Independent Race Helper

/// Refuses all HTTP 3xx redirects so bearer credentials are never forwarded across redirects.
private final class JevNoRedirectSessionDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

/// One-shot race coordinator between an async HTTP transport and an independent timeout timer.
/// Resumes immediately on timeout or parent cancellation without blocking on a non-cancellable transport.
private final class TimeoutRaceBox: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<HTTPResponse, Error>?
    private var pendingResult: Result<HTTPResponse, Error>?
    private var finished = false
    private var transportTask: Task<Void, Never>?
    private var timerTask: Task<Void, Never>?

    func attach(
        continuation: CheckedContinuation<HTTPResponse, Error>,
        transportTask: Task<Void, Never>,
        timerTask: Task<Void, Never>
    ) {
        lock.lock()
        if let pending = pendingResult {
            finished = true
            pendingResult = nil
            lock.unlock()
            transportTask.cancel()
            timerTask.cancel()
            continuation.resume(with: pending)
            return
        }
        self.continuation = continuation
        self.transportTask = transportTask
        self.timerTask = timerTask
        lock.unlock()
    }

    func resolve(_ result: Result<HTTPResponse, Error>) {
        lock.lock()
        guard !finished && pendingResult == nil else {
            lock.unlock()
            return
        }
        if let cont = continuation {
            finished = true
            continuation = nil
            let tTask = transportTask
            let tmTask = timerTask
            transportTask = nil
            timerTask = nil
            lock.unlock()
            tTask?.cancel()
            tmTask?.cancel()
            cont.resume(with: result)
        } else {
            pendingResult = result
            let tTask = transportTask
            let tmTask = timerTask
            transportTask = nil
            timerTask = nil
            lock.unlock()
            tTask?.cancel()
            tmTask?.cancel()
        }
    }
}

// MARK: - Wire Models (TypeSafe System One API)

struct JevSystemOneRequestBody: Encodable, Sendable, Equatable {
    struct State: Encodable, Sendable, Equatable {
        let transcript: String
        let policy: String
        let afterBargeIn: Bool
        let silenceSeconds: Double?
        let botLastSentence: String?

        private enum CodingKeys: String, CodingKey {
            case transcript
            case policy
            case afterBargeIn = "after_barge_in"
            case silenceSeconds = "silence_seconds"
            case botLastSentence = "bot_last_sentence"
        }
    }

    struct Question: Encodable, Sendable, Equatable {
        let type: String
        let instructions: String
        let criteria: [String: String]?
    }

    let model: String
    let state: State
    let questions: [String: Question]
}

struct JevSystemOneResponseBody: Decodable, Sendable, Equatable {
    struct Answer: Decodable, Sendable, Equatable {
        let type: String
        let choice: String?
        let confidence: Double?
        let probabilities: [String: Double]?
        let noul: Double?
    }

    let model: String?
    let answers: [String: Answer]
}

/// Decoded, validated classification returned by `JevTurnEndClient.classify(_:)`.
public struct JevClassification: Sendable, Equatable {
    public let outcome: TurnGatekeeperOutcome
    public let sendProbability: Double
    public let waitProbability: Double
    public let stopOnlyProbability: Double?
    public let model: String
    public let latencyMs: Double

    public init(
        outcome: TurnGatekeeperOutcome,
        sendProbability: Double,
        waitProbability: Double,
        stopOnlyProbability: Double?,
        model: String,
        latencyMs: Double
    ) {
        self.outcome = outcome
        self.sendProbability = sendProbability
        self.waitProbability = waitProbability
        self.stopOnlyProbability = stopOnlyProbability
        self.model = model
        self.latencyMs = latencyMs
    }
}

// MARK: - Direct TypeSafe System One Client

/// Direct HTTP client for `POST https://api.typesafe.ai/v1/systemone`.
///
/// Enforces HTTPS (unless explicitly overridden for tests), refuses HTTP redirects on the
/// default transport, enforces an independent 2.5 s timeout, bounds transcript input (~150 words),
/// asks parallel typed questions (`turn_action` choice + short-draft `is_stop_only` noul),
/// validates strict schema & probability mass, and fails closed to `.wait` on any error or tie.
public struct JevTurnEndClient: Sendable {
    public static let defaultBaseURL = URL(string: "https://api.typesafe.ai")!
    public static let defaultEndpointURL = URL(string: "https://api.typesafe.ai/v1/systemone")!
    public static let defaultModel = "jev-1.16.0"
    public static let defaultTimeoutSeconds: TimeInterval = 2.5
    public static let defaultMaxDraftWords = 150
    public static let defaultMaxBotSentenceWords = 40
    public static let maxStopOnlyDraftWords = 12
    public static let maxResponseBytes = 256 * 1024

    private static let sharedNoRedirectTransport: URLSessionHTTPTransport = makeDefaultHTTPTransport()

    public let baseURL: URL
    public let allowInsecureHTTPForTesting: Bool
    public let model: String
    public let timeoutSeconds: TimeInterval
    public let maxDraftWords: Int
    public let maxBotSentenceWords: Int

    private let apiKey: String
    private let http: any HTTPTransport

    /// Builds a `URLSessionHTTPTransport` configured to refuse all HTTP 3xx redirects.
    public static func makeDefaultHTTPTransport(
        configuration: URLSessionConfiguration = .ephemeral
    ) -> URLSessionHTTPTransport {
        let session = URLSession(
            configuration: configuration,
            delegate: JevNoRedirectSessionDelegate(),
            delegateQueue: nil
        )
        return URLSessionHTTPTransport(session: session)
    }

    public init(
        apiKey: String,
        baseURL: URL = JevTurnEndClient.defaultEndpointURL,
        allowInsecureHTTPForTesting: Bool = false,
        model: String = JevTurnEndClient.defaultModel,
        timeoutSeconds: TimeInterval = JevTurnEndClient.defaultTimeoutSeconds,
        maxDraftWords: Int = JevTurnEndClient.defaultMaxDraftWords,
        maxBotSentenceWords: Int = JevTurnEndClient.defaultMaxBotSentenceWords,
        http: (any HTTPTransport)? = nil
    ) {
        self.apiKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        self.baseURL = baseURL
        self.allowInsecureHTTPForTesting = allowInsecureHTTPForTesting
        self.model = model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? Self.defaultModel : model
        self.timeoutSeconds = timeoutSeconds
        self.maxDraftWords = max(1, maxDraftWords)
        self.maxBotSentenceWords = max(1, maxBotSentenceWords)
        self.http = http ?? Self.sharedNoRedirectTransport
    }

    /// Validates and resolves a base URL or full `/v1/systemone` URL.
    ///
    /// Rejects non-HTTPS schemes unless `allowInsecureHTTP == true`, and always rejects
    /// empty hosts, embedded URL credentials, query strings, or fragments.
    public static func resolveEndpointURL(
        from rawURL: URL,
        allowInsecureHTTP: Bool = false
    ) throws -> URL {
        guard var components = URLComponents(url: rawURL, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased(),
              let host = components.host,
              !host.isEmpty
        else {
            throw JevClientError.invalidURL(rawURL.absoluteString)
        }

        guard scheme == "https" || (allowInsecureHTTP && scheme == "http") else {
            if scheme == "http" {
                throw JevClientError.insecureScheme(scheme)
            }
            throw JevClientError.invalidURL(rawURL.absoluteString)
        }

        if components.user != nil || components.password != nil {
            throw JevClientError.invalidURL("URL must not embed credentials.")
        }
        if components.query != nil || components.fragment != nil {
            throw JevClientError.invalidURL("URL must not include query or fragment.")
        }

        let trimmedPath = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if trimmedPath.isEmpty {
            components.path = "/v1/systemone"
        } else if trimmedPath == "v1" {
            components.path = "/v1/systemone"
        } else if trimmedPath == "v1/systemone" || trimmedPath.hasSuffix("/v1/systemone") {
            components.path = "/" + trimmedPath
        } else if trimmedPath.hasSuffix("/v1") {
            components.path = "/" + trimmedPath + "/systemone"
        } else {
            components.path = "/" + trimmedPath + "/v1/systemone"
        }

        guard let resolved = components.url else {
            throw JevClientError.invalidURL(rawURL.absoluteString)
        }
        return resolved
    }

    /// Bounds text to at most `maxWords` trailing whitespace-separated tokens.
    public static func boundTrailingWords(_ text: String, maxWords: Int) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, maxWords > 0 else { return "" }
        let words = trimmed.split(whereSeparator: \.isWhitespace)
        if words.count <= maxWords {
            return words.joined(separator: " ")
        }
        return words.suffix(maxWords).joined(separator: " ")
    }

    /// Returns true only when `afterBargeIn` is set AND the full un-truncated draft is short enough
    /// to plausibly be a stop-only utterance (never true for long or truncated drafts).
    func shouldEvaluateStopOnly(for request: TurnGatekeeperRequest) -> Bool {
        guard request.afterBargeIn else { return false }
        let fullWordCount = request.draft
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: \.isWhitespace)
            .count
        return fullWordCount > 0 && fullWordCount <= Self.maxStopOnlyDraftWords && fullWordCount <= maxDraftWords
    }

    /// Builds the exact `HTTPRequest` for a System One evaluation (exposed internally for unit tests).
    func buildHTTPRequest(for request: TurnGatekeeperRequest) throws -> HTTPRequest {
        let endpoint = try Self.resolveEndpointURL(
            from: baseURL,
            allowInsecureHTTP: allowInsecureHTTPForTesting
        )
        guard !apiKey.isEmpty else {
            throw JevClientError.missingAPIKey
        }

        let boundedDraft = Self.boundTrailingWords(request.draft, maxWords: maxDraftWords)
        let boundedBotSentence: String? = request.botLastSentence.flatMap { raw in
            let bounded = Self.boundTrailingWords(raw, maxWords: maxBotSentenceWords)
            return bounded.isEmpty ? nil : bounded
        }
        let silenceRounded: Double? = request.silenceSeconds.flatMap { seconds in
            guard seconds.isFinite && seconds >= 0 else { return nil }
            return (seconds * 100).rounded() / 100
        }

        let askStopOnly = shouldEvaluateStopOnly(for: request)
        var questions: [String: JevSystemOneRequestBody.Question] = [
            "turn_action": Self.turnActionQuestion(for: request.policy),
        ]
        if askStopOnly {
            questions["is_stop_only"] = Self.stopOnlyQuestion()
        }

        let payload = JevSystemOneRequestBody(
            model: model,
            state: JevSystemOneRequestBody.State(
                transcript: boundedDraft,
                policy: request.policy.kind.rawValue,
                afterBargeIn: request.afterBargeIn,
                silenceSeconds: silenceRounded,
                botLastSentence: boundedBotSentence
            ),
            questions: questions
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let body = try encoder.encode(payload)

        return HTTPRequest(
            method: "POST",
            url: endpoint,
            headers: [
                "Authorization": "Bearer \(apiKey)",
                "Content-Type": "application/json",
                "Accept": "application/json",
            ],
            body: body,
            timeoutInterval: timeoutSeconds
        )
    }

    /// Calls TypeSafe Jev and returns a validated `JevClassification`, throwing `JevClientError` or `CancellationError`.
    public func classify(_ request: TurnGatekeeperRequest) async throws -> JevClassification {
        try Task.checkCancellation()
        let httpRequest = try buildHTTPRequest(for: request)
        let start = ContinuousClock.now
        let response = try await sendWithStrictTimeout(httpRequest)
        try Task.checkCancellation()
        let latencyMs = Self.elapsedMilliseconds(since: start)

        guard (200..<300).contains(response.statusCode) else {
            throw JevClientError.httpError(statusCode: response.statusCode)
        }
        guard response.body.count <= Self.maxResponseBytes else {
            throw JevClientError.responseTooLarge(response.body.count)
        }

        let decoded: JevSystemOneResponseBody
        do {
            decoded = try JSONDecoder().decode(JevSystemOneResponseBody.self, from: response.body)
        } catch {
            throw JevClientError.invalidResponse("Failed to decode JSON response.")
        }

        guard let responseModel = decoded.model?.trimmingCharacters(in: .whitespacesAndNewlines),
              !responseModel.isEmpty
        else {
            throw JevClientError.invalidResponse("Missing or empty 'model' field.")
        }

        guard let turnAnswer = decoded.answers["turn_action"],
              turnAnswer.type == "choice",
              let choice = turnAnswer.choice,
              (choice == "wait" || choice == "send"),
              let confidence = turnAnswer.confidence,
              Self.isValidProbability(confidence),
              let probabilities = turnAnswer.probabilities,
              Set(probabilities.keys) == ["wait", "send"],
              let sendProb = probabilities["send"],
              let waitProb = probabilities["wait"],
              Self.isValidProbability(sendProb),
              Self.isValidProbability(waitProb)
        else {
            throw JevClientError.invalidResponse("Missing or invalid 'turn_action' choice schema.")
        }

        let mass = sendProb + waitProb
        guard mass.isFinite && abs(mass - 1.0) <= 0.02 else {
            throw JevClientError.invalidResponse("Unnormalized 'turn_action' probabilities.")
        }

        // Reject contradictory choice/probability combinations (choice must agree with strict argmax when untied).
        if (choice == "send" && sendProb < waitProb) || (choice == "wait" && waitProb < sendProb) {
            throw JevClientError.invalidResponse("Contradictory 'turn_action' choice and probabilities.")
        }

        // Exact probability tie fails closed to .wait before considering .stopOnly or .send.
        let isTied = sendProb == waitProb
        if isTied {
            return JevClassification(
                outcome: .wait,
                sendProbability: sendProb,
                waitProbability: waitProb,
                stopOnlyProbability: nil,
                model: responseModel,
                latencyMs: latencyMs
            )
        }

        var stopOnlyProb: Double?
        if shouldEvaluateStopOnly(for: request) {
            guard let stopAnswer = decoded.answers["is_stop_only"],
                  stopAnswer.type == "noul",
                  let noul = stopAnswer.noul,
                  Self.isValidProbability(noul)
            else {
                throw JevClientError.invalidResponse("Missing or invalid 'is_stop_only' noul probability.")
            }
            stopOnlyProb = noul

            let stopThreshold = request.policy.stopOnlyProbabilityThreshold
            if Self.isValidThreshold(stopThreshold) && noul >= stopThreshold {
                return JevClassification(
                    outcome: .stopOnly,
                    sendProbability: sendProb,
                    waitProbability: waitProb,
                    stopOnlyProbability: noul,
                    model: responseModel,
                    latencyMs: latencyMs
                )
            }
        }

        let sendThreshold = request.policy.sendProbabilityThreshold
        let outcome: TurnGatekeeperOutcome
        if Self.isValidThreshold(sendThreshold),
           choice == "send",
           sendProb > waitProb,
           sendProb >= sendThreshold
        {
            outcome = .send
        } else {
            outcome = .wait
        }

        return JevClassification(
            outcome: outcome,
            sendProbability: sendProb,
            waitProbability: waitProb,
            stopOnlyProbability: stopOnlyProb,
            model: responseModel,
            latencyMs: latencyMs
        )
    }

    /// Fail-closed wrapper around `classify(_:)`: NEVER throws and NEVER returns `.send` or `.stopOnly` on error/cancellation.
    public func evaluate(_ request: TurnGatekeeperRequest) async -> TurnGatekeeperResult {
        guard !Task.isCancelled else {
            return TurnGatekeeperResult(outcome: .wait, source: .fallbackWait, fallbackReason: "cancelled")
        }
        guard request.hasPaused else {
            return TurnGatekeeperResult(outcome: .wait, source: .fallbackWait, fallbackReason: "no_pause")
        }
        let start = ContinuousClock.now
        do {
            let classification = try await classify(request)
            guard !Task.isCancelled else {
                return TurnGatekeeperResult(
                    outcome: .wait,
                    source: .fallbackWait,
                    latencyMs: Self.elapsedMilliseconds(since: start),
                    fallbackReason: "cancelled"
                )
            }
            return TurnGatekeeperResult(
                outcome: classification.outcome,
                source: .jev,
                sendProbability: classification.sendProbability,
                stopOnlyProbability: classification.stopOnlyProbability,
                latencyMs: classification.latencyMs
            )
        } catch let error as JevClientError {
            return TurnGatekeeperResult(
                outcome: .wait,
                source: .fallbackWait,
                latencyMs: Self.elapsedMilliseconds(since: start),
                fallbackReason: error.fallbackReasonCode
            )
        } catch is CancellationError {
            return TurnGatekeeperResult(
                outcome: .wait,
                source: .fallbackWait,
                latencyMs: Self.elapsedMilliseconds(since: start),
                fallbackReason: "cancelled"
            )
        } catch {
            return TurnGatekeeperResult(
                outcome: .wait,
                source: .fallbackWait,
                latencyMs: Self.elapsedMilliseconds(since: start),
                fallbackReason: "transport_error"
            )
        }
    }

    // MARK: - Private Helpers

    /// Races `http.send(request)` against an independent timeout timer using a one-shot continuation.
    /// Unlike `withThrowingTaskGroup`, this returns immediately when the timeout fires or the parent
    /// task is cancelled, even if the underlying `HTTPTransport` ignores Swift task cancellation.
    private func sendWithStrictTimeout(_ request: HTTPRequest) async throws -> HTTPResponse {
        try Task.checkCancellation()
        let timeout = max(0.05, timeoutSeconds)
        let transport = http
        let race = TimeoutRaceBox()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let transportTask = Task.detached(priority: .userInitiated) {
                    do {
                        let response = try await transport.send(request)
                        race.resolve(.success(response))
                    } catch {
                        race.resolve(.failure(error))
                    }
                }
                let timerTask = Task.detached(priority: .userInitiated) {
                    do {
                        try await Task.sleep(for: .seconds(timeout))
                        race.resolve(.failure(JevClientError.timeout))
                    } catch {
                        // Timer cancelled because transport or parent task finished first.
                    }
                }
                race.attach(
                    continuation: continuation,
                    transportTask: transportTask,
                    timerTask: timerTask
                )
                if Task.isCancelled {
                    race.resolve(.failure(CancellationError()))
                }
            }
        } onCancel: {
            race.resolve(.failure(CancellationError()))
        }
    }

    private static func isValidProbability(_ value: Double) -> Bool {
        value.isFinite && value >= 0.0 && value <= 1.0
    }

    private static func isValidThreshold(_ value: Double) -> Bool {
        value.isFinite && value > 0.0 && value <= 1.0
    }

    private static func elapsedMilliseconds(since start: ContinuousClock.Instant) -> Double {
        let duration = start.duration(to: .now)
        let seconds = Double(duration.components.seconds)
        let attoseconds = Double(duration.components.attoseconds)
        return (seconds * 1_000.0) + (attoseconds / 1_000_000_000_000_000.0)
    }

    private static func turnActionQuestion(for policy: TurnGatekeeperPolicy) -> JevSystemOneRequestBody.Question {
        if !policy.allowSilenceOnlySend || policy.kind == .patient {
            return JevSystemOneRequestBody.Question(
                type: "choice",
                instructions: "You are the turn-end gatekeeper for a patient reflective voice companion (English and Russian). The user frequently pauses for several seconds while reflecting, venting, or thinking aloud. Silence alone MUST NEVER trigger sending. Prefer WAIT for reflections, stories, feelings, open-ended musings, or pauses even after a grammatically complete sentence. Choose SEND ONLY if the user explicitly addressed the assistant with a direct question or an explicit handoff asking for a response right now.",
                criteria: [
                    "wait": "User is reflecting, sharing feelings, thinking aloud, telling a story, pausing between thoughts, or has not explicitly asked the assistant to respond. Keep listening.",
                    "send": "User explicitly asked the assistant a direct question or explicitly handed the turn over to the assistant to respond right now.",
                ]
            )
        }
        return JevSystemOneRequestBody.Question(
            type: "choice",
            instructions: "You are the turn-end gatekeeper for an eyes-free voice assistant (English and Russian). The user paused after speaking the transcript below. Decide whether to WAIT for the user to keep talking or SEND the draft now. Prefer WAIT if the user paused mid-thought, trailed off, is still thinking aloud, gave only background context without an ask, or ended with an incomplete clause. Choose SEND only when the user finished a complete actionable request, direct question, confirmation, or natural handoff to the assistant.",
            criteria: [
                "wait": "User is still rambling, thinking aloud, mid-sentence, giving unfinished context with no ask yet, or paused to gather their next thought. Keep listening.",
                "send": "User clearly finished a complete question, actionable command, direct reply to the assistant, or explicit handoff and is waiting for the assistant to respond.",
            ]
        )
    }

    private static func stopOnlyQuestion() -> JevSystemOneRequestBody.Question {
        JevSystemOneRequestBody.Question(
            type: "noul",
            instructions: "The user interrupted while the assistant was speaking aloud. Is the user's entire transcript merely telling the assistant to stop talking or briefly acknowledging it (e.g., 'you can stop reading', 'got it thanks', 'всё, можешь не читать'), with NO new question, correction, or follow-up request?",
            criteria: nil
        )
    }
}

// MARK: - Combined Turn-End Gatekeeper

/// Combines deterministic `TurnEndRules` (zero latency) with `JevTurnEndClient` (TypeSafe System One)
/// for ambiguous speech pauses. Always fails closed to `.wait`.
public struct JevTurnEndGatekeeper: TurnEndGatekeeping, Sendable {
    public let client: JevTurnEndClient

    public init(client: JevTurnEndClient) {
        self.client = client
    }

    public init(
        apiKey: String,
        baseURL: URL = JevTurnEndClient.defaultEndpointURL,
        allowInsecureHTTPForTesting: Bool = false,
        model: String = JevTurnEndClient.defaultModel,
        timeoutSeconds: TimeInterval = JevTurnEndClient.defaultTimeoutSeconds,
        http: (any HTTPTransport)? = nil
    ) {
        self.client = JevTurnEndClient(
            apiKey: apiKey,
            baseURL: baseURL,
            allowInsecureHTTPForTesting: allowInsecureHTTPForTesting,
            model: model,
            timeoutSeconds: timeoutSeconds,
            http: http
        )
    }

    public func evaluate(_ request: TurnGatekeeperRequest) async -> TurnGatekeeperResult {
        guard !Task.isCancelled else {
            return TurnGatekeeperResult(outcome: .wait, source: .fallbackWait, fallbackReason: "cancelled")
        }
        guard request.hasPaused else {
            return TurnGatekeeperResult(outcome: .wait, source: .rule, matchedRule: "no_pause")
        }

        if let ruleMatch = TurnEndRules.match(
            draft: request.draft,
            afterBargeIn: request.afterBargeIn,
            policy: request.policy,
            hasPaused: request.hasPaused
        ) {
            return TurnGatekeeperResult(
                outcome: ruleMatch.outcome,
                source: .rule,
                latencyMs: 0,
                matchedRule: ruleMatch.ruleID
            )
        }

        return await client.evaluate(request)
    }

    public func evaluate(
        draft: String,
        policy: TurnGatekeeperPolicy,
        afterBargeIn: Bool = false,
        botLastSentence: String? = nil,
        silenceSeconds: TimeInterval? = nil,
        hasPaused: Bool = true
    ) async -> TurnGatekeeperResult {
        await evaluate(
            TurnGatekeeperRequest(
                draft: draft,
                policy: policy,
                afterBargeIn: afterBargeIn,
                botLastSentence: botLastSentence,
                silenceSeconds: silenceSeconds,
                hasPaused: hasPaused
            )
        )
    }
}

extension JevTurnEndGatekeeper: TurnEndGatekeeper {
    public func evaluate(
        draftTail: String,
        botLastSentence: String?,
        policy: TurnPolicy,
        afterBargeIn: Bool
    ) async -> GatekeeperOutcome {
        let resolvedPolicy = TurnGatekeeperPolicy.forTurnPolicy(policy)
        let result = await evaluate(
            TurnGatekeeperRequest(
                draft: draftTail,
                policy: resolvedPolicy,
                afterBargeIn: afterBargeIn,
                botLastSentence: botLastSentence,
                silenceSeconds: resolvedPolicy.silenceThresholdSeconds,
                hasPaused: true
            )
        )
        switch result.outcome {
        case .wait:
            return .wait
        case .send:
            return .send
        case .stopOnly:
            return .stopOnly
        }
    }
}
