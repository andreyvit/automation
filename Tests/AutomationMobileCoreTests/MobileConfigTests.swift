import Foundation
import XCTest
@testable import AutomationMobileCore

final class MobileConfigTests: XCTestCase {
    func testSetupBundleDecoding() throws {
        let json = """
        {
          "t3BaseURL": "https://example-host.ts.net",
          "skirosBaseURL": "https://server.example.ts.net",
          "skirosToken": "tok-synthetic-123",
          "elevenLabsKey": "el-synthetic-key",
          "jevKey": "jev-synthetic-key",
          "bots": [
            {
              "id": "chief",
              "name": "Chief",
              "threadId": "thread-chief",
              "environmentId": "env-001",
              "voiceId": "voice-001",
              "accentHex": "#3B82F6",
              "turnPolicy": "brisk",
              "pinned": true
            },
            {
              "id": "coach",
              "name": "Coach",
              "threadId": "thread-coach",
              "environmentId": "env-001",
              "voiceId": "voice-002",
              "accentHex": "#10B981",
              "turnPolicy": "patient",
              "pinned": false
            }
          ]
        }
        """

        let bundle = try SetupBundle.decodeJSON(json)
        XCTAssertEqual(bundle.t3OriginURL?.absoluteString, "https://example-host.ts.net")
        XCTAssertEqual(bundle.pinnedBots.map(\.id), ["chief"])
        XCTAssertEqual(bundle.overflowBots.map(\.id), ["coach"])
        XCTAssertEqual(bundle.bots[1].turnPolicy, .patient)
    }

    func testSetupBundleValidationErrors() throws {
        let missingBotsJSON = """
        {
          "t3BaseURL": "https://example-host.ts.net",
          "bots": []
        }
        """
        XCTAssertThrowsError(try SetupBundle.decodeJSON(missingBotsJSON)) { error in
            XCTAssertEqual(error as? MobileConfigError, .missingBots)
        }

        let duplicateBotJSON = """
        {
          "t3BaseURL": "https://example-host.ts.net",
          "bots": [
            { "id": "dup", "name": "One", "threadId": "t1", "environmentId": "e1", "voiceId": "v1", "accentHex": "#FFFFFF", "turnPolicy": "brisk", "pinned": true },
            { "id": "dup", "name": "Two", "threadId": "t2", "environmentId": "e1", "voiceId": "v2", "accentHex": "#000000", "turnPolicy": "patient", "pinned": false }
          ]
        }
        """
        XCTAssertThrowsError(try SetupBundle.decodeJSON(duplicateBotJSON)) { error in
            XCTAssertEqual(error as? MobileConfigError, .duplicateBotID("dup"))
        }

        let legacyJSON = """
        {
          "t3BaseURL": "https://example-host.ts.net",
          "maxWords": 0,
          "bots": [
            { "id": "chief", "name": "Chief", "threadId": "t1", "environmentId": "e1", "voiceId": "v1", "accentHex": "#FFFFFF", "turnPolicy": "brisk", "pinned": true }
          ]
        }
        """

        let legacy = try SetupBundle.decodeJSON(legacyJSON)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(legacy), as: UTF8.self).contains("maxWords"))

        let slashBotIDJSON = """
        {
          "t3BaseURL": "https://example-host.ts.net",
          "bots": [
            { "id": "team/planner", "name": "Planner", "threadId": "t1", "environmentId": "e1", "voiceId": "v1", "accentHex": "#3B82F6", "turnPolicy": "brisk", "pinned": true }
          ]
        }
        """
        XCTAssertThrowsError(try SetupBundle.decodeJSON(slashBotIDJSON)) { error in
            XCTAssertEqual(error as? MobileConfigError, .invalidBotField("Bot id 'team/planner' cannot contain '/'."))
        }

        let paddedBotIDJSON = """
        {
          "t3BaseURL": "https://example-host.ts.net",
          "bots": [
            { "id": "  planner  ", "name": " Planner ", "threadId": " thr_1 ", "environmentId": " env_1 ", "voiceId": " v1 ", "accentHex": " #3B82F6 ", "turnPolicy": "brisk", "pinned": true }
          ]
        }
        """
        let trimmedBundle = try? SetupBundle.decodeJSON(paddedBotIDJSON)
        XCTAssertEqual(trimmedBundle?.bots.first?.id, "planner")
        XCTAssertEqual(trimmedBundle?.bots.first?.name, "Planner")

        let directUntrimmed = SetupBundle(
            t3BaseURL: "https://example-host.ts.net",
            skirosBaseURL: "",
            skirosToken: "",
            elevenLabsKey: "",
            jevKey: "",
            bots: [
                BotProfile(
                    id: " planner ",
                    name: "Planner",
                    threadId: "thr_1",
                    environmentId: "env_1",
                    voiceId: "v1",
                    accentHex: "#3B82F6",
                    turnPolicy: .brisk,
                    pinned: true
                ),
            ]
        )
        XCTAssertThrowsError(try directUntrimmed.validate()) { error in
            XCTAssertEqual(
                error as? MobileConfigError,
                .invalidBotField("Bot id ' planner ' must not have leading or trailing whitespace.")
            )
        }
    }

    func testPairingInputParsesWebURLsAppLinksCLIOutputAndManualHost() throws {
        // Standard HTTPS pairing URL with hash fragment
        let hashInput = try T3PairingInput.parse("https://example-host.ts.net/pair#token=pair-tok-01")
        XCTAssertEqual(hashInput.baseURL.absoluteString, "https://example-host.ts.net")
        XCTAssertEqual(hashInput.pairingCode, "pair-tok-01")

        // Query parameter form
        let queryInput = try T3PairingInput.parse("https://example-host.ts.net:8443/pair?token=pair-tok-02")
        XCTAssertEqual(queryInput.baseURL.absoluteString, "https://example-host.ts.net:8443")
        XCTAssertEqual(queryInput.pairingCode, "pair-tok-02")

        // App link (t3code://pair?pairingUrl=...)
        let appLink = "t3code://pair?pairingUrl=https%3A%2F%2Fexample-host.ts.net%2Fpair%23token%3Dpair-tok-03"
        let appLinkInput = try T3PairingInput.parse(appLink)
        XCTAssertEqual(appLinkInput.baseURL.absoluteString, "https://example-host.ts.net")
        XCTAssertEqual(appLinkInput.pairingCode, "pair-tok-03")

        // Dev app link scheme
        let devAppLink = "t3code-dev://pair?pairingUrl=https%3A%2F%2Fexample-host.ts.net%2Fpair%23token%3Dpair-tok-04"
        let devLinkInput = try T3PairingInput.parse(devAppLink)
        XCTAssertEqual(devLinkInput.pairingCode, "pair-tok-04")

        // Multi-line `t3 pair` CLI output
        let cliText = """
        Pairing with Example Host (https://example-host.ts.net).
        Pairing URL: https://example-host.ts.net/pair#token=pair-tok-05
        Token: pair-tok-05
        """
        let cliInput = try T3PairingInput.parse(cliText)
        XCTAssertEqual(cliInput.baseURL.absoluteString, "https://example-host.ts.net")
        XCTAssertEqual(cliInput.pairingCode, "pair-tok-05")

        // Bare code with fallback host
        let fallbackURL = URL(string: "https://example-host.ts.net/extra")!
        let bareInput = try T3PairingInput.parse("raw-code-06", fallbackBaseURL: fallbackURL)
        XCTAssertEqual(bareInput.baseURL.absoluteString, "https://example-host.ts.net")
        XCTAssertEqual(bareInput.pairingCode, "raw-code-06")

        // Manual host + code (hostname defaults to https, IP defaults to http)
        let manualHostname = try T3PairingInput.parse(host: "example-host.ts.net", code: "code-07")
        XCTAssertEqual(manualHostname.baseURL.absoluteString, "https://example-host.ts.net")
        XCTAssertEqual(manualHostname.pairingCode, "code-07")

        let manualIP = try T3PairingInput.parse(host: "192.168.1.50:3773", code: "code-08")
        XCTAssertEqual(manualIP.baseURL.absoluteString, "http://192.168.1.50:3773")
        XCTAssertEqual(manualIP.pairingCode, "code-08")
    }

    func testPairingInputHandlesPercentEncodedFragmentSpacesAndHostedHostParam() throws {
        // Regression: percent-encoded space in fragment (#token=test%20code) must not crash URLComponents.
        let spaced = try T3PairingInput.parse("https://example-host.ts.net/pair#token=test%20code")
        XCTAssertEqual(spaced.baseURL.absoluteString, "https://example-host.ts.net")
        XCTAssertEqual(spaced.pairingCode, "test code")

        // Hosted web pairing URL with explicit `host=` query param pointing to target server.
        let hostedQuery = try T3PairingInput.parse(
            "https://web.example.com/pair?host=https%3A%2F%2Ftarget-node.ts.net%3A8443#token=pair-hosted-1"
        )
        XCTAssertEqual(hostedQuery.baseURL.absoluteString, "https://target-node.ts.net:8443")
        XCTAssertEqual(hostedQuery.pairingCode, "pair-hosted-1")

        // Hosted pairing URL with `host=` in fragment and schemeless hostname.
        let hostedFragment = try T3PairingInput.parse(
            "https://web.example.com/pair#host=target-node.ts.net&token=pair-hosted-2"
        )
        XCTAssertEqual(hostedFragment.baseURL.absoluteString, "https://target-node.ts.net")
        XCTAssertEqual(hostedFragment.pairingCode, "pair-hosted-2")

        // Hosted pairing URL with `origin=` query param and `code=` token param.
        let hostedOrigin = try T3PairingInput.parse(
            "https://web.example.com/pair?origin=https%3A%2F%2Fnode-b.ts.net&code=pair-hosted-3"
        )
        XCTAssertEqual(hostedOrigin.baseURL.absoluteString, "https://node-b.ts.net")
        XCTAssertEqual(hostedOrigin.pairingCode, "pair-hosted-3")
    }

    func testVoiceTextSplitterSpeaksLabelsAndKeepsDisplayLinks() {
        let examples = [
            ("The [product specs](/Users/example/docs/spec/README.md) are on GitHub.",
             "The product specs are on GitHub."),
            (#"See [source](/My Files/a(b(c)).swift:12) and [notes](<file:///a b)> "title )") below."#,
             "See source and notes below."),
            (#"[Open](t3://thread/a\)b 'title') or ![view](photo.png) now."#, "Open or view now."),
            ("[![Map](map.png)](maps://place) and [step [2]](../two) here", "Map and step [2] here"),
            ("Привет, [мир](https://пример.рф)! [地図](maps://tokyo)です。", "Привет, мир! 地図です。"),
            ("See [guide][ID], [FAQ][] and [more] below.\n\n[id]: /docs \"Guide\"\n[FAQ]: <faq.md>\n[more]: app://x",
             "See guide, FAQ and more below."),
            ("Go <https://example.org/a> now. See https://example.org/wiki/A_(B). Next.", "Go now. See. Next."),
            ("Done (www.example.com). Next <app://open/1>! Yes.", "Done. Next! Yes."),
            ("[https://example.org](https://example.org) <test@example.org>.", ""),
            ("https://example.org", ""),
            ("[https://example.org](https://example.org)[Read](app://abc) now", "Read now"),
            ("[Build]: OK\n[Status]: Done.\nCall foo() and [read](guide.md) now.", "[Build]: OK\n[Status]: Done.\nCall foo() and read now."),
            ("Here https://example.org/a。次です。", "Here。次です。"),
            ("[Ready] (almost). Use array[0], [a][b], 2 < 3, or foo.bar.", "[Ready] (almost). Use array[0], [a][b], 2 < 3, or foo.bar."),
            ("[Note]: This is ordinary prose. [unfinished](a", "[Note]: This is ordinary prose. [unfinished](a")
        ]
        for (input, expected) in examples {
            let result = VoiceTextSplitter.split(input)
            XCTAssertEqual(result.spoken, expected, input)
            XCTAssertEqual(result.full, input)
        }
    }

    func testVoiceTextSplitterSkipsTrailingDetails() {
        let examples = [
            ("The [product specs](/Users/example/docs/spec/README.md) are on GitHub. [Specs](/docs)", "The product specs are on GitHub."),
            ("All 68 links passed verification.\n\n- [Specs](/docs/a(b))\n- [Proposal](file:///tmp/x)\n- `AB  12\t34`.", "All 68 links passed verification."),
            ("Contact details.\n1. [Call](tel:+15550100)\n2. [Email](mailto:a@example.org)", "Contact details."),
            ("Готово! • [Сайт](https://example.org) · `42`", "Готово!"),
            ("Saved: `  AB  12  `", "Saved"),
            ("Use `main` for [the build](app://build) today. [Logs](/logs), `id`; <https://example.org>.", "Use main for the build today."),
            ("[Read][doc]\n\n[doc]: /file", ""),
            ("[Call](tel:+15550100) | [Email](mailto:a@example.org)", ""),
            ("• `AB  123`\n• `45`", ""),
            ("`  AB  123  `", ""),
            ("tel:+15550100", ""),
            ("mailto:a@example.org", ""),
            ("1. [Call](tel:+15550100)\n2. `AB`", ""),
            ("See [version](/v) 2. [Release notes](/docs)", "See version 2."),
            ("Done.\n- [https://example.org](https://example.org)", "Done."),
            ("I paid 12. [Receipt](/receipt)", "I paid 12."),
            ("See [docs](/docs) and ordinary prose.", "See docs and ordinary prose."),
            ("Ready. `see https://example.com here`", "Ready."),
            ("`see https://example.com here`", ""),
            ("`[Label](url)`", ""),
            ("Done. `copy [Label](url) here`", "Done."),
            ("Done.\n- `see https://example.com here`\n- `[Label](url)`", "Done."),
            ("Done.\r\n` first\r\nsecond\t `", "Done."),
            ("Keep ``two``", "Keep ``two``"),
            ("Keep `unfinished", "Keep `unfinished")
        ]
        for (input, expected) in examples {
            let result = VoiceTextSplitter.split(input)
            XCTAssertEqual(result.spoken, expected, input)
            XCTAssertEqual(result.full, input)
        }
    }

    func testReplaySkipsDisplayOnlyDetails() {
        let turns = ["First", "Second", "`see https://example.com here`", "`[Label](url)`", "[Call](tel:+15550100)"]
            .map { source in
                let split = VoiceTextSplitter.split(source)
                return VoiceTurn(id: source, role: .assistant, botId: "test", fullText: split.full,
                                 spokenText: split.spoken, createdAt: .distantPast)
            }
        XCTAssertEqual(turns.replyID(previous: false), "Second")
        XCTAssertEqual(turns.replyID(previous: true), "First")
        XCTAssertNil(Array(turns.dropFirst(2)).replyID(previous: false))
    }

    func testVoiceTextSplitterKeepsHiddenLinkLabelsSilent() {
        let result = VoiceTextSplitter.split("[Read](/a) <screen_only>[secret](/b)</screen_only>now.")
        XCTAssertEqual(result.spoken, "Read now.")
        XCTAssertEqual(result.full, "[Read](/a) [secret](/b)now.")
    }

    func testVoiceTextSplitterSeparatesScreenOnlyContent() {
        let raw = """
        Your next meeting is at 2 PM with Alex.

        <screen_only>
        | Time | Event |
        |---|---|
        | 14:00 | Sync with Alex |
        https://calendar.example.com/e/123
        </screen_only>

        Want me to move it back thirty minutes?
        """

        let split = VoiceTextSplitter.split(raw)
        XCTAssertEqual(
            split.spoken,
            "Your next meeting is at 2 PM with Alex.\n\nWant me to move it back thirty minutes?"
        )
        XCTAssertTrue(split.full.contains("Sync with Alex"))
        XCTAssertTrue(split.full.contains("https://calendar.example.com/e/123"))
        XCTAssertFalse(split.full.contains("<screen_only>"))
        XCTAssertFalse(split.full.contains("</screen_only>"))
    }

    func testVoiceTextSplitterHandlesMultipleBlocksCaseInsensitiveAndUnclosedTag() {
        let raw = "Done. <SCREEN_ONLY>ref A</SCREEN_ONLY> Next step <screen_only>ref B"
        let split = VoiceTextSplitter.split(raw)
        XCTAssertEqual(split.spoken, "Done. Next step")
        XCTAssertEqual(split.full, "Done. ref A Next step ref B")
    }

    func testPassA_RejectsDuplicateThreadIDAcrossBots() {
        let duplicateThreadJSON = """
        {
          "t3BaseURL": "https://example-host.ts.net",
          "bots": [
            { "id": "bot-a", "name": "Alpha", "threadId": "shared-thread-1", "environmentId": "e1", "voiceId": "v1", "accentHex": "#FFFFFF", "turnPolicy": "brisk", "pinned": true },
            { "id": "bot-b", "name": "Beta", "threadId": "shared-thread-1", "environmentId": "e1", "voiceId": "v2", "accentHex": "#000000", "turnPolicy": "patient", "pinned": false }
          ]
        }
        """
        XCTAssertThrowsError(try SetupBundle.decodeJSON(duplicateThreadJSON)) { error in
            XCTAssertEqual(error as? MobileConfigError, .duplicateThreadID("shared-thread-1"))
        }
    }
}
