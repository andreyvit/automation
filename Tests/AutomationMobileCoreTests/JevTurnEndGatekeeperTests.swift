import Foundation
import XCTest
@testable import AutomationMobileCore

private actor MockJevTransport: HTTPTransport {
    typealias Handler = @Sendable (HTTPRequest) async throws -> HTTPResponse

    private(set) var requests: [HTTPRequest] = []
    private let handler: Handler

    init(handler: @escaping Handler) {
        self.handler = handler
    }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        requests.append(request)
        return try await handler(request)
    }

    func requestCount() -> Int {
        requests.count
    }

    func lastRequest() -> HTTPRequest? {
        requests.last
    }
}

/// Transport that ignores Swift Task cancellation (simulates a stuck/non-cooperative socket).
private final class NonCancellableSlowTransport: HTTPTransport, @unchecked Sendable {
    private let delaySeconds: TimeInterval

    init(delaySeconds: TimeInterval) {
        self.delaySeconds = delaySeconds
    }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        let delay = delaySeconds
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + delay) {
                continuation.resume(returning: HTTPResponse(statusCode: 200, body: Data()))
            }
        }
    }
}

private final class RedirectStubURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var _requestedURLs: [URL] = []

    static var requestedURLs: [URL] {
        lock.withLock { _requestedURLs }
    }

    static func reset() {
        lock.withLock { _requestedURLs = [] }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        Self.lock.withLock { Self._requestedURLs.append(url) }
        if url.host == "redirected.example.com" {
            let okResponse = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            let body = Data(#"{"model":"jev-1.16.0","answers":{"turn_action":{"type":"choice","choice":"send","confidence":0.98,"probabilities":{"wait":0.01,"send":0.99}}}}"#.utf8)
            client?.urlProtocol(self, didReceive: okResponse, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        let redirectURL = URL(string: "https://redirected.example.com/v1/systemone")!
        let response = HTTPURLResponse(
            url: url,
            statusCode: 302,
            httpVersion: "HTTP/1.1",
            headerFields: ["Location": redirectURL.absoluteString]
        )!
        client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: redirectURL), redirectResponse: response)
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

final class JevTurnEndGatekeeperTests: XCTestCase {
    private let syntheticKey = "synthetic-jev-test-key"

    private func jsonResponse(_ object: [String: Any], statusCode: Int = 200) throws -> HTTPResponse {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return HTTPResponse(
            statusCode: statusCode,
            headers: ["Content-Type": "application/json"],
            body: data
        )
    }

    // MARK: - Deterministic Trailing-Phrase, Hold & Barge-In Rules

    func testConservativeHandoffRulesDeferEmbeddedQuotedAndNegatedPhrasesToJev() {
        // Embedded, leading, quoted, or negated phrases MUST return nil (defer to Jev).
        let mustDefer = [
            "go ahead, check my calendar",
            "Go ahead and send the weekly summary to the team",
            "let me think it over",
            "I need to start over on this draft",
            "I'm afraid it's over",
            "please don't actually execute on that",
            "I didn't say 'go ahead'",
            "I didn't say \"go ahead\"",
            "He told me: \"go ahead\"",
            "He told me, 'go ahead'",
            "I'm not sure if we should go ahead",
            "I just couldn't do it.",
            "Don't execute on that",
            "Я пропустил приём",
            "Я записался на приём",
            "Только не давай им доступ",
            "Пожалуйста, не выполняй",
            // Bare closing-only radio tokens with no preceding content must not send empty turns.
            "over",
            "приём",
        ]
        for input in mustDefer {
            XCTAssertNil(TurnEndRules.evaluate(draft: input), "Expected nil (defer to Jev) for: \(input)")
        }

        // Unambiguous standalone or clause-delimited handoffs (after trimming punctuation/whitespace) trigger .send.
        let mustSend = [
            "Go ahead.",
            "check my calendar, go ahead.",
            "Check my calendar, over!",
            "Check my calendar. Over.",
            "Check my calendar. That's it over.",
            "Check my calendar. Thats it over.",
            "Check my calendar. That’s it, over.",
            "Send the summary. Execute on that.",
            "Okay, do it.",
            "Here is my plan, what do you think?",
            "Проверь мой календарь, приём.",
            "Проверь мой календарь, прием",
            // Decomposed NFD Unicode "ПРИЁМ" (Е + combining diaeresis U+0308) normalized to NFC -> "прием".
            "Проверь мой календарь. ПРИЕ\u{0308}М!",
            "Отправь это письмо, давай.",
            "Всё верно, выполняй!",
        ]
        for input in mustSend {
            XCTAssertEqual(TurnEndRules.evaluate(draft: input), .send, "Expected .send for: \(input)")
        }

        // Explicit handoff also triggers under the patient reflective policy.
        XCTAssertEqual(
            TurnEndRules.evaluate(draft: "That's what happened today, what do you think?", policy: .patient),
            .send
        )
    }

    func testRulesRequirePauseBeforeFiring() async {
        XCTAssertNil(TurnEndRules.evaluate(draft: "check my calendar, go ahead.", hasPaused: false))

        let transport = MockJevTransport { _ in
            XCTFail("HTTP transport must not be called when hasPaused == false")
            return HTTPResponse(statusCode: 500, body: Data())
        }
        let gatekeeper = JevTurnEndGatekeeper(apiKey: syntheticKey, http: transport)
        let result = await gatekeeper.evaluate(
            draft: "check my calendar, go ahead.",
            policy: .brisk,
            hasPaused: false
        )
        XCTAssertEqual(result.outcome, .wait)
        XCTAssertEqual(result.source, .rule)
        let count = await transport.requestCount()
        XCTAssertEqual(count, 0)
    }

    func testHoldPhrasesAndTrailingFillersReturnWaitAndNeverFalseTriggerOnRealQuestions() async {
        let holdInputs = [
            "",
            "   ...  ",
            "let me think",
            "I want to move the meeting, let me think...",
            "let me think it over for a second",
            "hold on",
            "wait",
            "Check my calendar, wait",
            "one second",
            "подожди",
            "дай подумать",
            "Минутку",
            "Check my calendar and",
            "I want to check the numbers, so",
            "Tell me about um",
            "Maybe we should uh",
            "Проверь календарь и",
            "Я думаю ну",
        ]

        let transport = MockJevTransport { _ in
            XCTFail("Hold phrases and fillers must not invoke Jev HTTP API")
            return HTTPResponse(statusCode: 500, body: Data())
        }
        let gatekeeper = JevTurnEndGatekeeper(apiKey: syntheticKey, http: transport)

        for input in holdInputs {
            let result = await gatekeeper.evaluate(draft: input, policy: .brisk)
            XCTAssertEqual(result.outcome, .wait, "Expected .wait for input: \(input)")
            XCTAssertEqual(result.source, .rule, "Expected .rule for input: \(input)")
        }

        let count = await transport.requestCount()
        XCTAssertEqual(count, 0)

        // Complete questions and time-phrase requests MUST NOT trigger instant hold rules (defer to Jev).
        let mustNotHold = [
            "Should I wait?",
            "How long do I have to wait?",
            "Do you think so?",
            "I think so.",
            "Напомни через минуту",
        ]
        for input in mustNotHold {
            XCTAssertNil(TurnEndRules.evaluate(draft: input), "Must not false-hold: \(input)")
        }
    }

    func testPostBargeInStopOnlyRules() async {
        let stopOnlyInputs = [
            "stop",
            "Stop!",
            "okay thanks",
            "Okay, thanks.",
            "got it",
            "enough",
            "стоп",
            "Хватит!",
        ]

        let transport = MockJevTransport { _ in
            XCTFail("Rule-matched post-barge-in stop-only must not call Jev HTTP API")
            return HTTPResponse(statusCode: 500, body: Data())
        }
        let gatekeeper = JevTurnEndGatekeeper(apiKey: syntheticKey, http: transport)

        for input in stopOnlyInputs {
            let result = await gatekeeper.evaluate(draft: input, policy: .brisk, afterBargeIn: true)
            XCTAssertEqual(result.outcome, .stopOnly, "Expected .stopOnly for: \(input)")
            XCTAssertEqual(result.source, .rule)
        }

        let count = await transport.requestCount()
        XCTAssertEqual(count, 0)

        // Extra words after "stop" MUST NOT match stop-only rule.
        XCTAssertNil(TurnEndRules.evaluate(draft: "stop and check my email", afterBargeIn: true))
        XCTAssertNil(TurnEndRules.evaluate(draft: "got it, now check Thursday", afterBargeIn: true))
        // Without barge-in, "stop" does NOT return .stopOnly.
        XCTAssertNil(TurnEndRules.evaluate(draft: "stop", afterBargeIn: false))
    }

    // MARK: - Policy Defaults & Mapping

    func testPolicyPresetsAndMapping() {
        XCTAssertEqual(TurnGatekeeperPolicy.forTurnPolicy(.brisk), .brisk)
        XCTAssertEqual(TurnGatekeeperPolicy.forTurnPolicy(.patient), .patient)

        XCTAssertEqual(TurnGatekeeperPolicy.brisk.silenceThresholdSeconds, 1.2, accuracy: 0.001)
        XCTAssertEqual(TurnGatekeeperPolicy.brisk.sendProbabilityThreshold, 0.85, accuracy: 0.001)
        XCTAssertTrue(TurnGatekeeperPolicy.brisk.allowSilenceOnlySend)

        XCTAssertEqual(TurnGatekeeperPolicy.patient.silenceThresholdSeconds, 2.5, accuracy: 0.001)
        XCTAssertEqual(TurnGatekeeperPolicy.patient.sendProbabilityThreshold, 0.90, accuracy: 0.001)
        XCTAssertFalse(TurnGatekeeperPolicy.patient.allowSilenceOnlySend)
    }

    // MARK: - HTTPS Enforcement, Redirect Rejection & URL Validation

    func testHTTPSEnforcementAndURLResolution() async throws {
        XCTAssertEqual(
            try JevTurnEndClient.resolveEndpointURL(from: URL(string: "https://api.typesafe.ai")!).absoluteString,
            "https://api.typesafe.ai/v1/systemone"
        )
        XCTAssertEqual(
            try JevTurnEndClient.resolveEndpointURL(from: URL(string: "https://api.typesafe.ai/v1")!).absoluteString,
            "https://api.typesafe.ai/v1/systemone"
        )
        XCTAssertEqual(
            try JevTurnEndClient.resolveEndpointURL(from: URL(string: "https://api.typesafe.ai/v1/systemone")!).absoluteString,
            "https://api.typesafe.ai/v1/systemone"
        )

        XCTAssertThrowsError(
            try JevTurnEndClient.resolveEndpointURL(from: URL(string: "http://api.typesafe.ai/v1/systemone")!)
        ) { error in
            XCTAssertEqual(error as? JevClientError, .insecureScheme("http"))
        }

        XCTAssertEqual(
            try JevTurnEndClient.resolveEndpointURL(
                from: URL(string: "http://127.0.0.1:8080")!,
                allowInsecureHTTP: true
            ).absoluteString,
            "http://127.0.0.1:8080/v1/systemone"
        )

        XCTAssertThrowsError(
            try JevTurnEndClient.resolveEndpointURL(from: URL(string: "https://user:pass@api.typesafe.ai/v1/systemone")!)
        )
        XCTAssertThrowsError(
            try JevTurnEndClient.resolveEndpointURL(from: URL(string: "https://api.typesafe.ai/v1/systemone?foo=bar")!)
        )
        XCTAssertThrowsError(
            try JevTurnEndClient.resolveEndpointURL(from: URL(string: "https://api.typesafe.ai/v1/systemone#frag")!)
        )

        let transport = MockJevTransport { _ in
            XCTFail("Insecure HTTP request must be rejected before transport")
            return HTTPResponse(statusCode: 200, body: Data())
        }
        let gatekeeper = JevTurnEndGatekeeper(
            apiKey: syntheticKey,
            baseURL: URL(string: "http://api.typesafe.ai/v1/systemone")!,
            allowInsecureHTTPForTesting: false,
            http: transport
        )
        let result = await gatekeeper.evaluate(draft: "Can you check my calendar for tomorrow?", policy: .brisk)
        XCTAssertEqual(result.outcome, .wait)
        XCTAssertEqual(result.source, .fallbackWait)
        XCTAssertEqual(result.fallbackReason, "insecure_scheme")
        let count = await transport.requestCount()
        XCTAssertEqual(count, 0)
    }

    func testDefaultSessionRejectsHTTP302RedirectWithoutFollowing() async {
        RedirectStubURLProtocol.reset()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RedirectStubURLProtocol.self]
        let noRedirectTransport = JevTurnEndClient.makeDefaultHTTPTransport(configuration: config)
        let gatekeeper = JevTurnEndGatekeeper(
            apiKey: syntheticKey,
            baseURL: URL(string: "https://api.typesafe.ai/v1/systemone")!,
            http: noRedirectTransport
        )

        let result = await gatekeeper.evaluate(draft: "Check my calendar for tomorrow afternoon.", policy: .brisk)
        XCTAssertEqual(result.outcome, .wait)
        XCTAssertEqual(result.source, .fallbackWait)
        XCTAssertEqual(result.fallbackReason, "http_302")
        // Verify redirect target was NEVER requested.
        XCTAssertEqual(RedirectStubURLProtocol.requestedURLs.map(\.absoluteString), ["https://api.typesafe.ai/v1/systemone"])
    }

    func testVoiceControlsUseConfiguredTargetsAndRequireStrongDiscardEvidence() async throws {
        let bot = BotProfile(id: "automation-mobile", name: "Automation Mobile", threadId: "fixture",
                             environmentId: "fixture", voiceId: "voice", accentHex: "#aaaaaa", turnPolicy: .brisk, pinned: true)
        for (text, choice, score, expected) in [
            ("Switched automation.", "bot0", 0.91, VoiceCommand.agent(bot.id) as VoiceCommand?),
            ("Switch somewhere.", "bot0", 0.55, nil),
            ("Throw away this dictation.", "discard", 0.99, .discardDictation),
            ("Clear the draft email.", "discard", 1.0, nil),
            ("Please clear my draft.", "discard", 0.87, nil),
            ("Do not clear my draft.", "discard", 1.0, nil),
            ("I said clear my draft.", "discard", 1.0, nil),
            ("«Сотри диктовку»", "discard", 1.0, nil),
            ("Сотри диктовку.", "discard", 1.0, .discardDictation)
        ] {
            let transport = MockJevTransport { _ in
                var probabilities = ["none": 1 - score, "discard": 0.0, "bot0": 0.0]
                probabilities[choice] = score
                return try self.jsonResponse(["model": JevTurnEndClient.defaultModel, "answers": [
                    "action": ["type": "choice", "choice": choice, "probabilities": probabilities]
                ]])
            }
            let gate = JevTurnEndGatekeeper(apiKey: syntheticKey, http: transport)
            let result = await gate.voiceControl(text, bots: [bot])
            XCTAssertEqual(result, expected, text)
        }
    }

    func testSendItIsAHandoffForBothPolicies() async throws {
        for policy in [TurnGatekeeperPolicy.brisk, .patient] {
            let transport = MockJevTransport { request in
                let body = try XCTUnwrap(request.body)
                XCTAssertTrue(String(decoding: body, as: UTF8.self).contains("send it"))
                return try self.jsonResponse(["model": JevTurnEndClient.defaultModel, "answers": [
                    "turn_action": ["type":"choice", "choice":"send", "confidence":1.0,
                                    "probabilities":["send":1.0, "wait":0.0]]
                ]])
            }
            let gate = JevTurnEndGatekeeper(apiKey: syntheticKey, http: transport)
            let decision = await gate.evaluate(draft: "I felt anxious at lunch. Send it.", policy: policy)
            XCTAssertEqual(decision.outcome, .send)
            XCTAssertEqual(decision.source, .jev)
        }
    }

    func testDictationStartChecksWholePhraseAndRejectsMalformedScores() async throws {
        for (score, expected) in [(0.1, DictationIntent.background), (0.5, .uncertain), (0.9, .directed), (1.2, nil)] {
            let transport = MockJevTransport { _ in
                try self.jsonResponse(["model": JevTurnEndClient.defaultModel, "answers": [
                    "addressed": ["type": "noul", "noul": score]
                ]])
            }
            let gate = JevTurnEndGatekeeper(client: JevTurnEndClient(apiKey: syntheticKey, http: transport))
            do {
                let result = try await gate.dictationIntent("Uh yeah check flights", recentReply: "Tomorrow?")
                XCTAssertEqual(result, expected)
            } catch JevClientError.invalidResponse {
                XCTAssertNil(expected)
            }
            let requests = await transport.requests
            let body = try XCTUnwrap(requests.first?.body)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            let state = try XCTUnwrap(json["state"] as? [String: Any])
            XCTAssertEqual(state["transcript"] as? String, "Uh yeah check flights")
            XCTAssertEqual(state["bot_last_sentence"] as? String, "Tomorrow?")
            let questions = try XCTUnwrap(json["questions"] as? [String: Any])
            XCTAssertEqual(Set(questions.keys), ["addressed"])
        }
    }

    // MARK: - Intent while the assistant is still speaking

    func testPlaybackUsesOnlyInterruptionAndRepeatQuestionsInOneRequest() async throws {
        let transport = MockJevTransport { _ in
            try self.jsonResponse(["model": JevTurnEndClient.defaultModel, "answers": [
                "wants_interrupt": ["type": "noul", "noul": 0.01],
                "wants_repeat": ["type": "noul", "noul": 0.01],
            ]])
        }
        let gate: any PlaybackIntentClassifier = JevTurnEndGatekeeper(client: JevTurnEndClient(
            apiKey: syntheticKey, maxBotSentenceWords: 3, http: transport
        ))
        let intent = await gate.playbackIntent(transcript: "I got it", played: "You said “stop talking”")
        XCTAssertEqual(intent, .keepSpeaking)
        let requests = await transport.requests
        XCTAssertEqual(requests.count, 1)
        let body = try XCTUnwrap(requests.first?.body)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let state = try XCTUnwrap(json["state"] as? [String: Any])
        XCTAssertEqual(state["transcript"] as? String, "I got it")
        XCTAssertEqual(state["bot_last_sentence"] as? String, "said “stop talking”")
        XCTAssertEqual(state["after_barge_in"] as? Bool, false)
        XCTAssertNil(state["silence_seconds"])
        let questions = try XCTUnwrap(json["questions"] as? [String: [String: String]])
        XCTAssertEqual(Set(questions.keys), ["wants_interrupt", "wants_repeat"])
        XCTAssertEqual(questions["wants_interrupt"]?["type"], "noul")
        XCTAssertEqual(questions["wants_repeat"]?["type"], "noul")
    }

    func testPlaybackRequiresClearConsistentScoresBeforeActing() async {
        let cases: [(String, Double, Double, PlaybackIntent)] = [
            ("uh-huh", 0.20, 0.20, .keepSpeaking),
            ("She said “repeat that”", 0.01, 0.01, .keepSpeaking),
            ("stop", 0.80, 0.01, .interrupt),
            ("No, Tuesday", 0.99, 0.01, .interrupt),
            ("What about tomorrow?", 0.99, 0.01, .interrupt),
            ("Повтори ответ", 0.99, 0.90, .repeatReply),
            ("What?", 0.50, 0.01, .uncertain),
            ("Again?", 0.99, 0.89, .uncertain),
            ("repeat", 0.01, 0.99, .uncertain),
        ]
        for (transcript, interrupt, replay, expected) in cases {
            let transport = MockJevTransport { _ in
                try self.jsonResponse(["model": JevTurnEndClient.defaultModel, "answers": [
                    "wants_interrupt": ["type": "noul", "noul": interrupt],
                    "wants_repeat": ["type": "noul", "noul": replay],
                ]])
            }
            let gate = JevTurnEndGatekeeper(apiKey: syntheticKey, http: transport)
            let intent = await gate.playbackIntent(transcript: transcript, played: nil)
            XCTAssertEqual(intent, expected, transcript)
        }
    }

    func testPlaybackUnavailableOrInvalidAnswersAreUncertain() async throws {
        let yes = ["type": "noul", "noul": 0.99] as [String: Any]
        let badAnswers: [[String: Any]] = [
            ["wants_interrupt": yes],
            ["wants_repeat": yes],
            ["wants_interrupt": ["type": "choice", "noul": 0.99], "wants_repeat": yes],
            ["wants_interrupt": yes, "wants_repeat": ["type": "noul", "noul": 1.01]],
        ]
        for answers in badAnswers {
            let response = try jsonResponse(["model": JevTurnEndClient.defaultModel, "answers": answers])
            let gate = JevTurnEndGatekeeper(apiKey: syntheticKey, http: MockJevTransport { _ in response })
            let intent = await gate.playbackIntent(transcript: "Say that again", played: nil)
            XCTAssertEqual(intent, .uncertain)
        }
        let offline = MockJevTransport { _ in throw URLError(.notConnectedToInternet) }
        for key in ["", syntheticKey] {
            let gate = JevTurnEndGatekeeper(apiKey: key, http: offline)
            let intent = await gate.playbackIntent(transcript: "stop", played: nil)
            XCTAssertEqual(intent, .uncertain)
        }
        let requestCount = await offline.requestCount()
        XCTAssertEqual(requestCount, 1)
    }

    func testPlaybackSkipsEmptyOrTruncatedInput() async {
        let transport = MockJevTransport { _ in
            XCTFail("No playback classification expected")
            throw CancellationError()
        }
        let gate = JevTurnEndGatekeeper(client: JevTurnEndClient(apiKey: syntheticKey, maxDraftWords: 2, http: transport))
        let empty = await gate.playbackIntent(transcript: "  ", played: nil)
        let truncated = await gate.playbackIntent(transcript: "Don't repeat that", played: nil)
        XCTAssertEqual(empty, .keepSpeaking)
        XCTAssertEqual(truncated, .uncertain)
    }

    // MARK: - Request Encoding, Bounded Payload & Safe Stop-Only Eligibility

    func testPlaybackRiskBypassesFastPathsAndChecksBothVoicesTogether() async throws {
        for (draft, interrupted, user, expected) in [
            ("go ahead", false, 0.01, GatekeeperOutcome.echoOnly),
            ("stop talking", true, 0.01, .echoOnly),
            ("go ahead no", false, 0.99, .mixedSend),
            ("go ahead no", true, 0.4, .mixedWait)
        ] {
            let transport = MockJevTransport { _ in
                try self.jsonResponse(["model": "jev-1.16.0", "answers": [
                    "turn_action": ["type": "choice", "choice": "send", "confidence": 0.99,
                                    "probabilities": ["wait": 0.01, "send": 0.99]],
                    "has_crosstalk": ["type": "noul", "noul": 0.99],
                    "has_user_speech": ["type": "noul", "noul": user],
                ]])
            }
            let gate = JevTurnEndGatekeeper(apiKey: syntheticKey, http: transport)
            let outcome = await gate.evaluate(draftTail: draft, botLastSentence: "go ahead stop talking",
                policy: .brisk, afterBargeIn: interrupted)
            XCTAssertEqual(outcome, expected)
            let request = await transport.lastRequest()
            let body = try XCTUnwrap(request?.body)
            let decoded = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            let questions = try XCTUnwrap(decoded["questions"] as? [String: Any])
            XCTAssertEqual(Set(questions.keys), ["turn_action", "has_crosstalk", "has_user_speech"])
        }
    }

    func testShortBargeInDraftIncludesParallelStopOnlyQuestion() async throws {
        let transport = MockJevTransport { _ in
            try self.jsonResponse([
                "model": "jev-1.16.0",
                "answers": [
                    "turn_action": [
                        "type": "choice",
                        "choice": "send",
                        "confidence": 0.96,
                        "probabilities": ["wait": 0.02, "send": 0.98],
                    ],
                    "is_stop_only": [
                        "type": "noul",
                        "noul": 0.02,
                    ],
                ],
            ])
        }

        let client = JevTurnEndClient(apiKey: syntheticKey, http: transport)
        let longBotSentence = (1...60).map { "bot\($0)" }.joined(separator: " ")
        let shortBargeDraft = "Skip Tuesday and tell me what is on Thursday afternoon."

        let result = await client.evaluate(
            TurnGatekeeperRequest(
                draft: shortBargeDraft,
                policy: .brisk,
                afterBargeIn: true,
                botLastSentence: longBotSentence,
                silenceSeconds: 1.234
            )
        )

        XCTAssertEqual(result.outcome, .send)
        XCTAssertEqual(result.source, .jev)
        XCTAssertEqual(result.sendProbability ?? -1, 0.98, accuracy: 0.0001)
        XCTAssertEqual(result.stopOnlyProbability ?? -1, 0.02, accuracy: 0.0001)
        XCTAssertNotNil(result.latencyMs)

        let lastRequest = await transport.lastRequest()
        let req = try XCTUnwrap(lastRequest)
        XCTAssertEqual(req.method, "POST")
        XCTAssertEqual(req.url.absoluteString, "https://api.typesafe.ai/v1/systemone")
        XCTAssertEqual(req.headers["Authorization"], "Bearer \(syntheticKey)")
        XCTAssertEqual(req.headers["Content-Type"], "application/json")
        XCTAssertEqual(req.timeoutInterval ?? 0, 2.5, accuracy: 0.001)

        let bodyData = try XCTUnwrap(req.body)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: bodyData) as? [String: Any])
        XCTAssertEqual(json["model"] as? String, JevTurnEndClient.defaultModel)

        let state = try XCTUnwrap(json["state"] as? [String: Any])
        XCTAssertEqual(state["transcript"] as? String, shortBargeDraft)

        let botSentence = try XCTUnwrap(state["bot_last_sentence"] as? String)
        let botWords = botSentence.split(separator: " ")
        XCTAssertEqual(botWords.count, 40)
        XCTAssertEqual(botWords.first, "bot21")
        XCTAssertEqual(botWords.last, "bot60")

        XCTAssertEqual(state["policy"] as? String, "brisk")
        XCTAssertEqual(state["after_barge_in"] as? Bool, true)
        XCTAssertEqual(state["silence_seconds"] as? Double ?? -1, 1.23, accuracy: 0.001)

        let questions = try XCTUnwrap(json["questions"] as? [String: [String: Any]])
        XCTAssertEqual(Set(questions.keys), Set(["turn_action", "is_stop_only"]))
        XCTAssertEqual(questions["turn_action"]?["type"] as? String, "choice")
        let criteria = try XCTUnwrap(questions["turn_action"]?["criteria"] as? [String: String])
        XCTAssertEqual(Set(criteria.keys), Set(["wait", "send"]))
        XCTAssertEqual(questions["is_stop_only"]?["type"] as? String, "noul")
    }

    func testLongOrTruncatedBargeInDraftBoundsTo150WordsAndNeverAsksOrAcceptsStopOnly() async throws {
        // Even if a server spuriously sends is_stop_only=0.99 on a long draft, client must neither ask nor accept it.
        let transport = MockJevTransport { _ in
            try self.jsonResponse([
                "model": "jev-1.16.0",
                "answers": [
                    "turn_action": [
                        "type": "choice",
                        "choice": "send",
                        "confidence": 0.96,
                        "probabilities": ["wait": 0.02, "send": 0.98],
                    ],
                    "is_stop_only": [
                        "type": "noul",
                        "noul": 0.99,
                    ],
                ],
            ])
        }

        let client = JevTurnEndClient(apiKey: syntheticKey, http: transport)
        let longDraft = (1...200).map { "word\($0)" }.joined(separator: " ")

        let result = await client.evaluate(
            TurnGatekeeperRequest(
                draft: longDraft,
                policy: .brisk,
                afterBargeIn: true
            )
        )

        XCTAssertEqual(result.outcome, .send)
        XCTAssertEqual(result.source, .jev)
        XCTAssertNil(result.stopOnlyProbability)

        let lastRequest = await transport.lastRequest()
        let req = try XCTUnwrap(lastRequest)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(req.body)) as? [String: Any])
        let state = try XCTUnwrap(json["state"] as? [String: Any])
        let transcript = try XCTUnwrap(state["transcript"] as? String)
        let transcriptWords = transcript.split(separator: " ")
        XCTAssertEqual(transcriptWords.count, 150)
        XCTAssertEqual(transcriptWords.first, "word51")
        XCTAssertEqual(transcriptWords.last, "word200")

        let questions = try XCTUnwrap(json["questions"] as? [String: [String: Any]])
        XCTAssertEqual(Set(questions.keys), Set(["turn_action"]))
    }

    func testNormalPauseOmitsStopOnlyQuestion() async throws {
        let transport = MockJevTransport { _ in
            try self.jsonResponse([
                "model": "jev-1.16.0",
                "answers": [
                    "turn_action": [
                        "type": "choice",
                        "choice": "wait",
                        "confidence": 0.90,
                        "probabilities": ["wait": 0.95, "send": 0.05],
                    ],
                ],
            ])
        }

        let gatekeeper = JevTurnEndGatekeeper(apiKey: syntheticKey, http: transport)
        let result = await gatekeeper.evaluate(
            draft: "I was reflecting on yesterday's meeting and felt overwhelmed.",
            policy: .patient,
            afterBargeIn: false
        )
        XCTAssertEqual(result.outcome, .wait)
        XCTAssertEqual(result.source, .jev)
        XCTAssertNil(result.stopOnlyProbability)

        let lastRequest = await transport.lastRequest()
        let req = try XCTUnwrap(lastRequest)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(req.body)) as? [String: Any])
        let state = try XCTUnwrap(json["state"] as? [String: Any])
        XCTAssertEqual(state["policy"] as? String, "patient")
        let questions = try XCTUnwrap(json["questions"] as? [String: [String: Any]])
        XCTAssertEqual(Set(questions.keys), Set(["turn_action"]))
    }

    // MARK: - Calibrated Threshold Enforcement & Parallel Barge-In

    func testCalibratedThresholdsForBriskAndPatientPolicies() async throws {
        func runWithSendProb(_ sendProb: Double, policy: TurnGatekeeperPolicy) async -> TurnGatekeeperResult {
            let waitProb = max(0, min(1, 1.0 - sendProb))
            let choice = sendProb >= waitProb ? "send" : "wait"
            let transport = MockJevTransport { _ in
                try self.jsonResponse([
                    "model": "jev-1.16.0",
                    "answers": [
                        "turn_action": [
                            "type": "choice",
                            "choice": choice,
                            "confidence": abs(sendProb - waitProb),
                            "probabilities": ["wait": waitProb, "send": sendProb],
                        ],
                    ],
                ])
            }
            let gatekeeper = JevTurnEndGatekeeper(apiKey: syntheticKey, http: transport)
            return await gatekeeper.evaluate(draft: "Check the quarterly numbers for Tuesday.", policy: policy)
        }

        let brisk80 = TurnGatekeeperPolicy(
            kind: .brisk,
            silenceThresholdSeconds: 1.2,
            sendProbabilityThreshold: 0.80,
            allowSilenceOnlySend: true
        )
        let r78 = await runWithSendProb(0.78, policy: brisk80)
        XCTAssertEqual(r78.outcome, .wait)
        XCTAssertEqual(r78.source, .jev)

        let r85 = await runWithSendProb(0.85, policy: brisk80)
        XCTAssertEqual(r85.outcome, .send)
        XCTAssertEqual(r85.source, .jev)

        // Default brisk (0.85): 0.83 -> .wait, 0.85 -> .send
        let r83Default = await runWithSendProb(0.83, policy: .brisk)
        XCTAssertEqual(r83Default.outcome, .wait)
        let r85Default = await runWithSendProb(0.85, policy: .brisk)
        XCTAssertEqual(r85Default.outcome, .send)

        // Patient reflective policy (0.90): 0.85 -> .wait, 0.92 -> .send
        let r85Patient = await runWithSendProb(0.85, policy: .patient)
        XCTAssertEqual(r85Patient.outcome, .wait)
        XCTAssertEqual(r85Patient.source, .jev)

        let r92Patient = await runWithSendProb(0.92, policy: .patient)
        XCTAssertEqual(r92Patient.outcome, .send)
        XCTAssertEqual(r92Patient.source, .jev)
    }

    func testBargeInStopOnlyOverridesHighSendProbabilityOnShortDraft() async throws {
        let transport = MockJevTransport { _ in
            try self.jsonResponse([
                "model": "jev-1.16.0",
                "answers": [
                    "turn_action": [
                        "type": "choice",
                        "choice": "send",
                        "confidence": 0.98,
                        "probabilities": ["wait": 0.01, "send": 0.99],
                    ],
                    "is_stop_only": [
                        "type": "noul",
                        "noul": 0.99,
                    ],
                ],
            ])
        }
        let gatekeeper = JevTurnEndGatekeeper(apiKey: syntheticKey, http: transport)
        let result = await gatekeeper.evaluate(
            draft: "Alright, you can stop reading that now.",
            policy: .brisk,
            afterBargeIn: true
        )
        XCTAssertEqual(result.outcome, .stopOnly)
        XCTAssertEqual(result.source, .jev)
        XCTAssertEqual(result.stopOnlyProbability ?? -1, 0.99, accuracy: 0.0001)
    }

    // MARK: - Strict Independent Timeout & Cancellation

    func testIndependentTimeoutReturnsPromptlyEvenForNonCancellableTransport() async {
        // Transport ignores Task cancellation and sleeps 2.0 s on a GCD queue;
        // 150 ms gatekeeper timeout MUST return .wait in well under 500 ms.
        let nonCancellable = NonCancellableSlowTransport(delaySeconds: 2.0)
        let gatekeeper = JevTurnEndGatekeeper(
            apiKey: syntheticKey,
            timeoutSeconds: 0.15,
            http: nonCancellable
        )

        let start = ContinuousClock.now
        let result = await gatekeeper.evaluate(draft: "Check my flights for next Monday.", policy: .brisk)
        let elapsed = start.duration(to: .now)
        let elapsedSeconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18

        XCTAssertEqual(result.outcome, .wait)
        XCTAssertEqual(result.source, .fallbackWait)
        XCTAssertEqual(result.fallbackReason, "timeout")
        XCTAssertLessThan(elapsedSeconds, 0.5, "Must not block waiting on non-cancellable slow transport")
    }

    func testAlreadyCancelledTaskReturnsWaitEvenOnImmediateMockResponse() async {
        let transport = MockJevTransport { _ in
            try self.jsonResponse([
                "model": "jev-1.16.0",
                "answers": [
                    "turn_action": [
                        "type": "choice",
                        "choice": "send",
                        "confidence": 0.98,
                        "probabilities": ["wait": 0.01, "send": 0.99],
                    ],
                ],
            ])
        }
        let gatekeeper = JevTurnEndGatekeeper(apiKey: syntheticKey, http: transport)

        let task = Task<TurnGatekeeperResult, Never> {
            withUnsafeCurrentTask { $0?.cancel() }
            return await gatekeeper.evaluate(draft: "Check my calendar for tomorrow.", policy: .brisk)
        }
        let result = await task.value

        XCTAssertEqual(result.outcome, .wait)
        XCTAssertEqual(result.source, .fallbackWait)
        XCTAssertEqual(result.fallbackReason, "cancelled")
        let count = await transport.requestCount()
        XCTAssertEqual(count, 0)

        // Mid-flight cancellation against a non-cancellable slow transport also returns .wait promptly.
        let slowTransport = NonCancellableSlowTransport(delaySeconds: 2.0)
        let slowGatekeeper = JevTurnEndGatekeeper(
            apiKey: syntheticKey,
            timeoutSeconds: 2.5,
            http: slowTransport
        )
        let inFlight = Task<TurnGatekeeperResult, Never> {
            await slowGatekeeper.evaluate(draft: "Check my calendar for tomorrow.", policy: .brisk)
        }
        try? await Task.sleep(for: .milliseconds(40))
        let cancelStart = ContinuousClock.now
        inFlight.cancel()
        let inFlightResult = await inFlight.value
        let cancelElapsed = cancelStart.duration(to: .now)
        let cancelSeconds = Double(cancelElapsed.components.seconds) + Double(cancelElapsed.components.attoseconds) / 1e18

        XCTAssertEqual(inFlightResult.outcome, .wait)
        XCTAssertEqual(inFlightResult.source, .fallbackWait)
        XCTAssertEqual(inFlightResult.fallbackReason, "cancelled")
        XCTAssertLessThan(cancelSeconds, 0.5)
    }

    // MARK: - Strict Schema Validation & Fail-Closed Safety

    func testStrictResponseSchemaValidationFailsClosed() async {
        let badPayloads: [(String, HTTPResponse)] = [
            ("http_500", HTTPResponse(statusCode: 500, body: Data("internal error".utf8))),
            ("http_429", HTTPResponse(statusCode: 429, body: Data("rate limited".utf8))),
            ("http_302", HTTPResponse(statusCode: 302, body: Data())),
            ("malformed_json", HTTPResponse(statusCode: 200, body: Data("{not valid json".utf8))),
            ("missing_model", HTTPResponse(statusCode: 200, body: Data(#"{"answers":{"turn_action":{"type":"choice","choice":"send","confidence":0.98,"probabilities":{"wait":0.01,"send":0.99}}}}"#.utf8))),
            ("empty_model", HTTPResponse(statusCode: 200, body: Data(#"{"model":"   ","answers":{"turn_action":{"type":"choice","choice":"send","confidence":0.98,"probabilities":{"wait":0.01,"send":0.99}}}}"#.utf8))),
            ("missing_confidence", HTTPResponse(statusCode: 200, body: Data(#"{"model":"jev-1.16.0","answers":{"turn_action":{"type":"choice","choice":"send","probabilities":{"wait":0.01,"send":0.99}}}}"#.utf8))),
            ("out_of_range_confidence", HTTPResponse(statusCode: 200, body: Data(#"{"model":"jev-1.16.0","answers":{"turn_action":{"type":"choice","choice":"send","confidence":1.2,"probabilities":{"wait":0.01,"send":0.99}}}}"#.utf8))),
            ("extra_probability_key", HTTPResponse(statusCode: 200, body: Data(#"{"model":"jev-1.16.0","answers":{"turn_action":{"type":"choice","choice":"send","confidence":0.98,"probabilities":{"wait":0.01,"send":0.99,"cancel":1.0}}}}"#.utf8))),
            ("missing_wait_key", HTTPResponse(statusCode: 200, body: Data(#"{"model":"jev-1.16.0","answers":{"turn_action":{"type":"choice","choice":"send","confidence":0.98,"probabilities":{"send":0.99}}}}"#.utf8))),
            ("unnormalized_sum_low", HTTPResponse(statusCode: 200, body: Data(#"{"model":"jev-1.16.0","answers":{"turn_action":{"type":"choice","choice":"send","confidence":0.90,"probabilities":{"wait":0.01,"send":0.90}}}}"#.utf8))),
            ("unnormalized_sum_high", HTTPResponse(statusCode: 200, body: Data(#"{"model":"jev-1.16.0","answers":{"turn_action":{"type":"choice","choice":"send","confidence":0.90,"probabilities":{"wait":0.15,"send":0.90}}}}"#.utf8))),
            ("out_of_range_prob", HTTPResponse(statusCode: 200, body: Data(#"{"model":"jev-1.16.0","answers":{"turn_action":{"type":"choice","choice":"send","confidence":0.98,"probabilities":{"wait":0.0,"send":1.5}}}}"#.utf8))),
            ("unknown_choice", HTTPResponse(statusCode: 200, body: Data(#"{"model":"jev-1.16.0","answers":{"turn_action":{"type":"choice","choice":"cancel","confidence":0.9,"probabilities":{"wait":0.1,"send":0.9}}}}"#.utf8))),
            ("contradictory_choice_vs_probs", HTTPResponse(statusCode: 200, body: Data(#"{"model":"jev-1.16.0","answers":{"turn_action":{"type":"choice","choice":"wait","confidence":0.9,"probabilities":{"wait":0.05,"send":0.95}}}}"#.utf8))),
            ("oversized", HTTPResponse(statusCode: 200, body: Data(repeating: 0x20, count: JevTurnEndClient.maxResponseBytes + 1))),
        ]

        for (label, response) in badPayloads {
            let transport = MockJevTransport { _ in response }
            let gatekeeper = JevTurnEndGatekeeper(apiKey: syntheticKey, http: transport)
            let result = await gatekeeper.evaluate(draft: "Summarize my notes from today.", policy: .brisk)
            XCTAssertEqual(result.outcome, .wait, "Must fail closed on \(label)")
            XCTAssertEqual(result.source, .fallbackWait, "Expected .fallbackWait on \(label)")
        }

        // Barge-in edge cases: missing is_stop_only, out-of-range noul, and tied turn_action MUST all fail closed to .wait.
        let bargeBadPayloads: [(String, [String: Any])] = [
            ("missing_stop_only", [
                "model": "jev-1.16.0",
                "answers": [
                    "turn_action": [
                        "type": "choice",
                        "choice": "send",
                        "confidence": 0.98,
                        "probabilities": ["wait": 0.01, "send": 0.99],
                    ],
                ],
            ]),
            ("invalid_noul_range", [
                "model": "jev-1.16.0",
                "answers": [
                    "turn_action": [
                        "type": "choice",
                        "choice": "send",
                        "confidence": 0.98,
                        "probabilities": ["wait": 0.01, "send": 0.99],
                    ],
                    "is_stop_only": [
                        "type": "noul",
                        "noul": 1.25,
                    ],
                ],
            ]),
            ("tied_turn_action_blocks_stop_only", [
                "model": "jev-1.16.0",
                "answers": [
                    "turn_action": [
                        "type": "choice",
                        "choice": "send",
                        "confidence": 0.0,
                        "probabilities": ["wait": 0.50, "send": 0.50],
                    ],
                    "is_stop_only": [
                        "type": "noul",
                        "noul": 0.99,
                    ],
                ],
            ]),
        ]

        for (label, payload) in bargeBadPayloads {
            let transport = MockJevTransport { _ in try self.jsonResponse(payload) }
            let bargeGatekeeper = JevTurnEndGatekeeper(apiKey: syntheticKey, http: transport)
            let bargeResult = await bargeGatekeeper.evaluate(
                draft: "Stop talking about Monday and check Tuesday.",
                policy: .brisk,
                afterBargeIn: true
            )
            XCTAssertEqual(bargeResult.outcome, .wait, "Barge-in must fail closed on \(label)")
        }
    }

    func testFailClosedOnTiedProbabilities() async {
        let lowThresholdPolicy = TurnGatekeeperPolicy(
            kind: .brisk,
            silenceThresholdSeconds: 1.0,
            sendProbabilityThreshold: 0.40,
            allowSilenceOnlySend: true
        )
        let tieTransport = MockJevTransport { _ in
            try self.jsonResponse([
                "model": "jev-1.16.0",
                "answers": [
                    "turn_action": [
                        "type": "choice",
                        "choice": "send",
                        "confidence": 0.0,
                        "probabilities": ["wait": 0.50, "send": 0.50],
                    ],
                ],
            ])
        }
        let tieGatekeeper = JevTurnEndGatekeeper(apiKey: syntheticKey, http: tieTransport)
        let tieResult = await tieGatekeeper.evaluate(draft: "Check my reminders.", policy: lowThresholdPolicy)
        XCTAssertEqual(tieResult.outcome, .wait)
        XCTAssertEqual(tieResult.source, .jev)
    }

    func testFailClosedOnMissingAPIKeyAndNetworkError() async {
        let missingKeyTransport = MockJevTransport { _ in
            XCTFail("Missing API key must fail before HTTP call")
            return HTTPResponse(statusCode: 200, body: Data())
        }
        let noKeyGatekeeper = JevTurnEndGatekeeper(apiKey: "   ", http: missingKeyTransport)
        let noKeyResult = await noKeyGatekeeper.evaluate(draft: "Check my calendar.", policy: .brisk)
        XCTAssertEqual(noKeyResult.outcome, .wait)
        XCTAssertEqual(noKeyResult.source, .fallbackWait)
        XCTAssertEqual(noKeyResult.fallbackReason, "missing_api_key")

        let errorTransport = MockJevTransport { _ in
            throw URLError(.notConnectedToInternet)
        }
        let offlineGatekeeper = JevTurnEndGatekeeper(apiKey: syntheticKey, http: errorTransport)
        let offlineResult = await offlineGatekeeper.evaluate(draft: "Check my calendar.", policy: .brisk)
        XCTAssertEqual(offlineResult.outcome, .wait)
        XCTAssertEqual(offlineResult.source, .fallbackWait)
        XCTAssertEqual(offlineResult.fallbackReason, "transport_error")
    }

    func testQuotedMultiClauseHandoffsAndEmbeddedDurationPhrasesDeferToJev() {
        // Quoted handoffs spanning delimiters MUST NOT fire instant .send (even under .patient).
        XCTAssertNil(TurnEndRules.match(draft: "He said, \u{201C}Okay, go ahead.\u{201D}", policy: .patient))
        XCTAssertNil(TurnEndRules.match(draft: "He said, \u{201C}Okay, go ahead.\u{201D}", policy: .brisk))
        XCTAssertNil(TurnEndRules.match(draft: "Он сказал: «Ладно, выполняй!»", policy: .patient))
        XCTAssertNil(TurnEndRules.match(draft: "She wrote, \"Sure, do it!\"", policy: .brisk))

        // Embedded duration phrases MUST NOT falsely trigger instant .wait.
        XCTAssertNil(TurnEndRules.match(draft: "Set a timer for one second."))
        XCTAssertNil(TurnEndRules.match(draft: "Напомни через одну минутку."))

        // Standalone clause-only durations still hold cleanly.
        XCTAssertEqual(TurnEndRules.evaluate(draft: "Check the schedule, one second."), .wait)
        XCTAssertEqual(TurnEndRules.evaluate(draft: "Посмотри календарь, одну минутку."), .wait)
    }
}
