import XCTest
@testable import Automation

final class MeetingMonitorTests: XCTestCase {
    func testChromeMediaEvidenceWinsBeforeCleaning() {
        func pick(_ titles: [String]) -> String? {
            MeetingWindowTitlePicker.pickTitle(from: titles, appName: "Google Chrome", bundleIdentifier: "com.google.Chrome")
        }
        let actual = "EPOSNOW and Bubblehouse | Microsoft Teams - Camera and microphone recording"
        XCTAssertEqual(pick([actual]), "EPOSNOW and Bubblehouse")
        XCTAssertEqual(pick(["Meet - abc", actual + " – Audio playing — Google Chrome - Personal"]), "EPOSNOW and Bubblehouse")
        for indicator in ["Camera recording", "Microphone recording", "Camera and microphone recording"] {
            XCTAssertEqual(pick(["Meet - abc", "Review — " + indicator + " - Google Chrome"]), "Review")
        }
        for indicator in ["Audio playing", "Audio muted", "Tab content shared", "Desktop content shared",
                          "Video playing in picture-in-picture mode"] {
            XCTAssertNil(pick(["Review – " + indicator]))
            XCTAssertEqual(pick(["Review | Microsoft Teams – " + indicator]), "Review")
        }
        XCTAssertEqual(pick(["Review | Microsoft Teams"]), "Review")
        XCTAssertEqual(pick(["Review - Camera recording notes | Microsoft Teams"]), "Review - Camera recording notes")
        XCTAssertNil(pick(["Inbox - Gmail - Google Chrome", "GitHub - PR #42 - Google Chrome"]))
        XCTAssertNil(pick(["Inbox - Gmail - Google Chrome - Zoom Meeting"]))
        for idle in ["Calls", "Chat", "Calendar", "Activity", "Teams", "Files"] {
            XCTAssertNil(pick([idle + " | Microsoft Teams"]))
            XCTAssertNil(pick([idle + " | Microsoft Teams - Microphone recording - Google Chrome"]))
        }
        XCTAssertNil(pick(["Microsoft Teams"]))
    }

    func testChromeStackedStatusAndAppSuffixes() {
        func pick(_ title: String) -> String? {
            MeetingWindowTitlePicker.pickTitle(from: [title], appName: "Google Chrome", bundleIdentifier: "com.google.Chrome")
        }
        let teams = "Bubblehouse - Arc - Weekly | Microsoft Teams - Camera and microphone recording"
        XCTAssertEqual(pick(teams), "Bubblehouse - Arc - Weekly")
        XCTAssertEqual(pick(teams + " – High memory usage - 1.2 GB — Pinned - Part of group Work - Google Chrome - Andrey"),
                       "Bubblehouse - Arc - Weekly")
        for status in ["High memory usage - 850 MB", "Memory Saver", "Pinned", "Part of group My Project",
                       "Split view", "Split tab"] {
            XCTAssertEqual(pick("Weekly - \(status) – Microphone recording - Google Chrome"), "Weekly")
            XCTAssertEqual(pick("Weekly — Camera recording - \(status) - Google Chrome"), "Weekly")
            XCTAssertNil(pick("Meeting notes - Gmail - \(status)"))
        }
    }

    func testChromeTeamsGroupNameWithSpacedDashes() {
        func pick(_ title: String) -> String? {
            MeetingWindowTitlePicker.pickTitle(from: [title], appName: "Google Chrome", bundleIdentifier: "com.google.Chrome")
        }
        XCTAssertNil(pick("Chat | Jane Doe | Microsoft Teams - Part of group Product - Growth - Camera recording - Google Chrome"))
        XCTAssertEqual(pick("Weekly Sync | Microsoft Teams - Part of group Product - Growth - Camera recording - Google Chrome"),
                       "Weekly Sync")
        XCTAssertEqual(pick("Weekly Sync | Microsoft Teams – Part of group Product — Growth - Google Chrome"), "Weekly Sync")
        XCTAssertEqual(pick("Review - Part of group People | Microsoft Teams - Google Chrome"), "Review - Part of group People")
    }

    func testChromeRequiresRecordingOrProviderAndRejectsIdleTeams() {
        func pick(_ title: String) -> String? {
            MeetingWindowTitlePicker.pickTitle(from: [title], appName: "Google Chrome", bundleIdentifier: "com.google.Chrome")
        }
        for title in ["Meeting notes - Gmail", "Q1 Planning Meeting - Google Docs", "Meeting notes - GitHub",
                      "Weekly webinar", "Call with Jane", "Daily meeting notes - Gmail", "Teams - Google Search",
                      "Microsoft Teams daily digest - Gmail", "Meeting notes - Part of group Team recording",
                      "Weekly | Microsoft Teams - Part of group Work - Gmail", "Zoom Meeting - Google Search",
                      "Google Meet - Google Docs", "Daily - Gmail", "Fix Zoom Meeting - GitHub"] {
            XCTAssertNil(pick(title + " - Google Chrome"), title)
        }
        for title in ["(1) Calls", "Chat | Jane Doe", "(24) Chat | Jane Doe", "Calendar", "Activity", "Teams", "Files"] {
            XCTAssertNil(pick(title + " | Microsoft Teams"), title)
            XCTAssertNil(pick(title + " | Microsoft Teams - Pinned - Camera recording - Google Chrome"), title)
        }
        for title in ["Google Meet", "Meet - abc", "Meet – abc", "meet.google.com", "Zoom Meeting", "Zoom Webinar",
                      "Teams Meeting", "Whereby", "Jitsi", "Daily", "Riverside", "Gather", "Huddle"] {
            XCTAssertEqual(pick(title + " - Google Chrome"), title)
        }
    }

    func testMeaningfulTitleBeatsGenericInEitherOrder() {
        for titles in [["Weekly Sync", "Zoom Meeting"], ["Zoom Meeting", "Weekly Sync"]] {
            XCTAssertEqual(MeetingWindowTitlePicker.pickTitle(from: titles, appName: "Zoom", bundleIdentifier: "us.zoom.xos"),
                           "Weekly Sync")
        }
        XCTAssertEqual(MeetingWindowTitlePicker.pickTitle(from: ["Zoom Meeting - Camera recording", "Weekly Sync | Microsoft Teams"],
                                                          appName: "Google Chrome", bundleIdentifier: "com.google.Chrome"), "Weekly Sync")
    }

    func testRecordingTabTitleSurvivesWeakerBrowserWindowsAndEvidenceOnlyChanges() {
        func detect(_ raw: String) -> DetectedMeeting {
            let selection = MeetingWindowTitlePicker.pick(from: [raw], appName: "Google Chrome", bundleIdentifier: "com.google.Chrome")
            return DetectedMeeting(appName: "Google Chrome", bundleIdentifier: "com.google.Chrome", pid: 1,
                                   signal: "mic", title: selection?.title, detectedAt: Date(), titleEvidence: selection?.evidence)
        }
        var context = RecordingMeetingContext()
        let weak = detect("Weekly | Microsoft Teams")
        let strong = detect("Weekly | Microsoft Teams - Camera recording - Pinned")
        XCTAssertFalse(MeetingMonitor.meaningfullyEqual(weak, strong))
        context.detect(weak)
        context.detect(strong)
        for next in ["Meet - abc", "Meeting notes - Gmail", "Q1 Planning Meeting - Google Docs", "Zoom Meeting"] {
            context.detect(detect(next))
            XCTAssertEqual(context.title, "Weekly")
        }
        context.detect(detect("Next call - Microphone recording"))
        XCTAssertEqual(context.title, "Next call")
        context.readZoomRoom("Zoom room 12")
        context.detect(strong)
        XCTAssertEqual(context.title, "Zoom room 12")
    }

    func testStandaloneProbeMatchesOnlyTeamsChromeWindows() throws {
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("scripts/teams-ax-probe.swift")
        let cases = [
            ("Microsoft Teams", true),
            ("Weekly | Microsoft Teams - Camera recording — High memory usage - 1.2 GB – Pinned - Google Chrome - Work", true),
            ("Weekly | Microsoft Teams - Part of group Work - Split tab - Memory Saver", true),
            ("Chat | Jane Doe | Microsoft Teams - Part of group Product - Growth - Camera recording - Google Chrome", false),
            ("Weekly Sync | Microsoft Teams - Part of group Product - Growth - Camera recording - Google Chrome", true),
            ("Weekly Sync | Microsoft Teams – Part of group Product — Growth - Google Chrome", true),
            ("Microsoft Teams - Google Search", false),
            ("Microsoft Teams daily digest - Gmail", false),
            ("Microsoft Teams - Google Search - Microphone recording - Google Chrome", false),
            ("Weekly | Microsoft Teams - Gmail - Google Chrome - Work", false),
            ("Weekly | Microsoft Teams - Part of group Work - Gmail - Google Chrome", false),
        ]
        let output = Pipe()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/swift")
        process.arguments = ["-DTEST_TEAMS_WINDOW_MATCHER", script.path] + cases.map(\.0)
        process.standardOutput = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        XCTAssertEqual(String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init),
                       cases.map { String($0.1) })
    }

    func testBrowserAndProfileSuffixes() {
        for (app, bundle) in [("Google Chrome", "com.google.Chrome.canary"), ("Brave Browser", "com.brave.Browser"),
                              ("Brave", "com.brave.Browser"), ("Microsoft Edge", "com.microsoft.edgemac"),
                              ("Arc", "company.thebrowser.Browser"), ("Chromium", "org.chromium.Chromium"),
                              ("Safari", "com.apple.Safari")] {
            for separator in [" - ", " – ", " — "] {
                let title = "Review | Microsoft Teams" + separator + "Camera recording" + separator + app + separator + "Work"
                XCTAssertEqual(MeetingWindowTitlePicker.pickTitle(from: [title], appName: app, bundleIdentifier: bundle), "Review")
            }
        }
    }


    // MARK: - MeetingSignalMatcher: Mic Input

    func testMicMatcherRecognizesAllSupportedAppsAndHelpers() {
        let cases: [(bundle: String, expectedApp: String, expectedBundle: String, isBrowser: Bool)] = [
            ("us.zoom.xos", "Zoom", "us.zoom.xos", false),
            ("com.microsoft.teams2", "Microsoft Teams", "com.microsoft.teams2", false),
            ("com.microsoft.teams", "Microsoft Teams", "com.microsoft.teams", false),
            ("com.microsoft.teams2.helper", "Microsoft Teams", "com.microsoft.teams2", false),
            ("Cisco-Systems.Spark", "Webex", "Cisco-Systems.Spark", false),
            ("com.cisco.webexmeetingsapp", "Webex", "com.cisco.webexmeetingsapp", false),
            ("net.whatsapp.WhatsApp", "WhatsApp", "net.whatsapp.WhatsApp", false),
            ("com.apple.FaceTime", "FaceTime", "com.apple.FaceTime", false),
            ("com.apple.avconferenced", "FaceTime", "com.apple.FaceTime", false),
            ("com.tinyspeck.slackmacgap", "Slack", "com.tinyspeck.slackmacgap", false),
            ("com.tinyspeck.slackmacgap.helper", "Slack", "com.tinyspeck.slackmacgap", false),
            ("com.hnc.Discord", "Discord", "com.hnc.Discord", false),
            ("com.hnc.Discord.helper.Renderer", "Discord", "com.hnc.Discord", false),
            ("ru.keepcoder.Telegram", "Telegram", "ru.keepcoder.Telegram", false),
            ("com.tdesktop.Telegram", "Telegram", "com.tdesktop.Telegram", false),
            ("com.google.Chrome", "Google Chrome", "com.google.Chrome", true),
            ("com.google.Chrome.helper.Renderer", "Google Chrome", "com.google.Chrome", true),
            ("com.brave.Browser", "Brave Browser", "com.brave.Browser", true),
            ("com.brave.Browser.helper", "Brave Browser", "com.brave.Browser", true),
            ("company.thebrowser.Browser", "Arc", "company.thebrowser.Browser", true),
            ("company.thebrowser.Browser.helper", "Arc", "company.thebrowser.Browser", true),
            ("com.microsoft.edgemac", "Microsoft Edge", "com.microsoft.edgemac", true),
            ("com.microsoft.edgemac.helper", "Microsoft Edge", "com.microsoft.edgemac", true),
            ("org.chromium.Chromium", "Chromium", "org.chromium.Chromium", true),
            ("org.chromium.Chromium.helper", "Chromium", "org.chromium.Chromium", true),
            ("com.apple.Safari", "Safari", "com.apple.Safari", true),
            ("com.apple.WebKit.GPU", "Safari", "com.apple.Safari", true),
        ]

        for entry in cases {
            let signal = AudioProcessSignal(bundleIdentifier: entry.bundle, pid: 100, isRunningInput: true)
            let match = MeetingSignalMatcher.matchMicProcess(signal, safariRunning: true)
            XCTAssertNotNil(match, "Expected match for \(entry.bundle)")
            XCTAssertEqual(match?.appName, entry.expectedApp, "Wrong appName for \(entry.bundle)")
            XCTAssertEqual(match?.bundleIdentifier, entry.expectedBundle, "Wrong bundle for \(entry.bundle)")
            XCTAssertEqual(match?.isBrowser, entry.isBrowser, "Wrong isBrowser for \(entry.bundle)")
            XCTAssertEqual(match?.sources, [.mic])
        }
    }

    func testMicMatcherRejectsNegativeAndInactiveProcesses() {
        // Inactive input (even with active output)
        let inactiveZoom = AudioProcessSignal(bundleIdentifier: "us.zoom.xos", pid: 10, isRunningInput: false, isRunningOutput: true)
        XCTAssertNil(MeetingSignalMatcher.matchMicProcess(inactiveZoom))

        // Unrelated apps capturing or playing audio
        for bundle in ["com.spotify.client", "com.apple.Music", "com.andreyvit.Automation", "com.apple.QuickTimePlayerX", ""] {
            let sig = AudioProcessSignal(bundleIdentifier: bundle, pid: 20, isRunningInput: true)
            XCTAssertNil(MeetingSignalMatcher.matchMicProcess(sig), "Unexpected match for \(bundle)")
        }

        // WebKit.GPU must NOT attribute to Safari when Safari is not running
        let gpuSig = AudioProcessSignal(bundleIdentifier: "com.apple.WebKit.GPU", pid: 30, isRunningInput: true)
        XCTAssertNil(MeetingSignalMatcher.matchMicProcess(gpuSig, safariRunning: false))
    }

    func testMicMatcherResolvesHelperAndDaemonPIDsToMainApp() {
        let discordHelper = AudioProcessSignal(bundleIdentifier: "com.hnc.Discord.helper.Renderer", pid: 901, isRunningInput: true)
        let match = MeetingSignalMatcher.matchMicProcess(discordHelper) { bundles in
            XCTAssertEqual(bundles, ["com.hnc.Discord"])
            return ResolvedAppIdentity(bundleIdentifier: "com.hnc.Discord", pid: 900, appName: "Discord")
        }
        XCTAssertEqual(match?.pid, 900)
        XCTAssertEqual(match?.bundleIdentifier, "com.hnc.Discord")
    }

    // MARK: - MeetingSignalMatcher: Power Assertions

    func testPowerAssertionMatcherZoomTeamsWebexAndChromiumWebRTC() {
        // Zoom by keyword
        let zoomByName = PowerAssertionSignal(pid: 10, processName: "zoom.us", assertName: "Zoom Meeting", assertType: "NoIdleSleepAssertion")
        XCTAssertEqual(MeetingSignalMatcher.matchPowerAssertion(zoomByName)?.appName, "Zoom")

        // Zoom newer build placeholder name + PreventUserIdleDisplaySleep / NoDisplaySleepAssertion
        let zoomByType1 = PowerAssertionSignal(pid: 10, processName: "zoom.us", assertName: "Describe Activity Type", assertType: "PreventUserIdleDisplaySleep")
        XCTAssertEqual(MeetingSignalMatcher.matchPowerAssertion(zoomByType1)?.appName, "Zoom")

        let zoomByType2 = PowerAssertionSignal(pid: 10, processName: "zoom.us", assertName: "Display", assertType: "NoDisplaySleepAssertion")
        XCTAssertEqual(MeetingSignalMatcher.matchPowerAssertion(zoomByType2)?.appName, "Zoom")

        // Teams call in progress
        let teams1 = PowerAssertionSignal(pid: 20, processName: "MSTeams", assertName: "Call in progress", assertType: "PreventUserIdleDisplaySleep")
        XCTAssertEqual(MeetingSignalMatcher.matchPowerAssertion(teams1)?.appName, "Microsoft Teams")

        let teams2 = PowerAssertionSignal(pid: 21, processName: "Microsoft Teams WebView", assertName: "Microsoft Teams Call in progress", assertType: "NoDisplaySleepAssertion")
        XCTAssertEqual(MeetingSignalMatcher.matchPowerAssertion(teams2)?.appName, "Microsoft Teams")

        // Webex
        let webex1 = PowerAssertionSignal(pid: 30, processName: "Webex", assertName: "On a call", assertType: "PreventUserIdleDisplaySleep")
        XCTAssertEqual(MeetingSignalMatcher.matchPowerAssertion(webex1)?.appName, "Webex")

        let webex2 = PowerAssertionSignal(pid: 31, processName: "Cisco Webex Meetings", assertName: "Webex meeting active", assertType: "NoIdleSleepAssertion")
        XCTAssertEqual(MeetingSignalMatcher.matchPowerAssertion(webex2)?.appName, "Webex")

        let webex3 = PowerAssertionSignal(pid: 32, processName: "Meeting Center", assertName: "On a call", assertType: "PreventUserIdleDisplaySleep")
        XCTAssertEqual(MeetingSignalMatcher.matchPowerAssertion(webex3)?.appName, "Webex")

        // Chromium WebRTC
        let chrome = PowerAssertionSignal(pid: 40, processName: "Google Chrome", assertName: "WebRTC has active PeerConnections", assertType: "NoIdleSleepAssertion")
        let chromeMatch = MeetingSignalMatcher.matchPowerAssertion(chrome)
        XCTAssertEqual(chromeMatch?.appName, "Google Chrome")
        XCTAssertEqual(chromeMatch?.bundleIdentifier, "com.google.Chrome")
        XCTAssertEqual(chromeMatch?.isBrowser, true)

        let arc = PowerAssertionSignal(pid: 41, processName: "Arc Helper", assertName: "WebRTC has active PeerConnections", assertType: "NoIdleSleepAssertion")
        XCTAssertEqual(MeetingSignalMatcher.matchPowerAssertion(arc)?.bundleIdentifier, "company.thebrowser.Browser")

        let brave = PowerAssertionSignal(pid: 42, processName: "Brave Browser", assertName: "PeerConnection active", assertType: "NoIdleSleepAssertion")
        XCTAssertEqual(MeetingSignalMatcher.matchPowerAssertion(brave)?.bundleIdentifier, "com.brave.Browser")

        let edge = PowerAssertionSignal(pid: 43, processName: "Microsoft Edge", assertName: "WebRTC audio", assertType: "NoIdleSleepAssertion")
        XCTAssertEqual(MeetingSignalMatcher.matchPowerAssertion(edge)?.bundleIdentifier, "com.microsoft.edgemac")
    }

    func testPowerAssertionMatcherRejectsFalsePositives() {
        // Teams WebView idle video wake lock MUST NOT match
        let teamsIdle = PowerAssertionSignal(pid: 20, processName: "Microsoft Teams WebView", assertName: "Video Wake Lock", assertType: "PreventUserIdleDisplaySleep")
        XCTAssertNil(MeetingSignalMatcher.matchPowerAssertion(teamsIdle))

        // Chrome YouTube playback MUST NOT match
        let chromeVideo = PowerAssertionSignal(pid: 40, processName: "Google Chrome", assertName: "Video Wake Lock", assertType: "NoDisplaySleepAssertion")
        XCTAssertNil(MeetingSignalMatcher.matchPowerAssertion(chromeVideo))

        // Native Electron clients holding a WebRTC assertion must NOT match as a Chromium browser
        let slackWebRTC = PowerAssertionSignal(pid: 50, processName: "Slack Helper", assertName: "WebRTC has active PeerConnections", assertType: "NoIdleSleepAssertion")
        XCTAssertNil(MeetingSignalMatcher.matchPowerAssertion(slackWebRTC))

        let whatsappWebRTC = PowerAssertionSignal(pid: 51, processName: "WhatsApp", assertName: "WebRTC has active PeerConnections", assertType: "NoIdleSleepAssertion")
        XCTAssertNil(MeetingSignalMatcher.matchPowerAssertion(whatsappWebRTC))

        // Zoom unrelated assertion
        let zoomIdle = PowerAssertionSignal(pid: 10, processName: "zoom.us", assertName: "Background Sync", assertType: "PreventUserIdleSystemSleep")
        XCTAssertNil(MeetingSignalMatcher.matchPowerAssertion(zoomIdle))

        // Non-browser app with unrelated assertion
        let randomApp = PowerAssertionSignal(pid: 60, processName: "Xcode", assertName: "Building", assertType: "PreventUserIdleSystemSleep")
        XCTAssertNil(MeetingSignalMatcher.matchPowerAssertion(randomApp))
    }

    func testCollectCandidatesMergesMicAndAssertionForStrongAgreement() {
        let mic = AudioProcessSignal(bundleIdentifier: "com.google.Chrome.helper.Renderer", pid: 4002, isRunningInput: true)
        let assertion = PowerAssertionSignal(pid: 4000, processName: "Google Chrome", assertName: "WebRTC has active PeerConnections", assertType: "NoIdleSleepAssertion")

        let candidates = MeetingSignalMatcher.collectCandidates(
            audioProcesses: [mic],
            powerAssertions: [assertion],
            resolveMainApp: { bundles in
                if bundles.contains("com.google.Chrome") {
                    return ResolvedAppIdentity(bundleIdentifier: "com.google.Chrome", pid: 4000, appName: "Google Chrome")
                }
                return nil
            }
        )

        XCTAssertEqual(candidates.count, 1)
        XCTAssertEqual(candidates.first?.bundleIdentifier, "com.google.Chrome")
        XCTAssertEqual(candidates.first?.pid, 4000)
        XCTAssertEqual(candidates.first?.hasStrongAgreement, true)
        XCTAssertEqual(candidates.first?.sources.label, "mic+power_assertion")
    }

    // MARK: - MeetingDebounceState

    func testDebounceRequiresTwoConsecutiveHitsSpacedApart() {
        var debounce = MeetingDebounceState(confirmationCount: 2, minConfirmationInterval: 2.0)
        let whatsapp = MeetingCandidate(appName: "WhatsApp", bundleIdentifier: "net.whatsapp.WhatsApp", pid: 500, sources: [.mic], isBrowser: false)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        // Hit 1 at t=0 -> not yet confirmed
        XCTAssertNil(debounce.update(candidates: [whatsapp], now: t0))
        XCTAssertTrue(debounce.hasPendingUnconfirmed)

        // Rapid duplicate event at t=0.5s -> still only 1 counted hit
        XCTAssertNil(debounce.update(candidates: [whatsapp], now: t0.addingTimeInterval(0.5)))

        // Hit 2 at t=2.1s -> confirmed!
        let confirmed = debounce.update(candidates: [whatsapp], now: t0.addingTimeInterval(2.1))
        XCTAssertNotNil(confirmed)
        XCTAssertEqual(confirmed?.appName, "WhatsApp")
        XCTAssertEqual(confirmed?.signal, "mic")
        XCTAssertEqual(confirmed?.detectedAt, t0.addingTimeInterval(2.1))

        // Repeated check at t=7.1s keeps original detectedAt
        let stillActive = debounce.update(candidates: [whatsapp], now: t0.addingTimeInterval(7.1))
        XCTAssertEqual(stillActive?.detectedAt, t0.addingTimeInterval(2.1))

        // Loss of signal -> clears immediately
        XCTAssertNil(debounce.update(candidates: [], now: t0.addingTimeInterval(8.0)))
    }

    func testDebounceResetsWhenSingleHitDisappears() {
        var debounce = MeetingDebounceState(confirmationCount: 2, minConfirmationInterval: 2.0)
        let slack = MeetingCandidate(appName: "Slack", bundleIdentifier: "com.tinyspeck.slackmacgap", pid: 600, sources: [.mic], isBrowser: false)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        // Brief mic blip (e.g. voice clip)
        XCTAssertNil(debounce.update(candidates: [slack], now: t0))
        XCTAssertNil(debounce.update(candidates: [], now: t0.addingTimeInterval(1.0)))
        XCTAssertFalse(debounce.hasPendingUnconfirmed)

        // Next blip 3s later starts fresh at hit 1, NOT confirmed immediately
        XCTAssertNil(debounce.update(candidates: [slack], now: t0.addingTimeInterval(3.0)))
    }

    func testDebounceImmediatelyConfirmsWhenMicAndAssertionAgree() {
        var debounce = MeetingDebounceState(confirmationCount: 2, minConfirmationInterval: 2.5)
        let zoomBoth = MeetingCandidate(
            appName: "Zoom",
            bundleIdentifier: "us.zoom.xos",
            pid: 700,
            sources: [.mic, .powerAssertion],
            isBrowser: false
        )
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        let confirmed = debounce.update(candidates: [zoomBoth], now: t0)
        XCTAssertNotNil(confirmed)
        XCTAssertEqual(confirmed?.appName, "Zoom")
        XCTAssertEqual(confirmed?.signal, "mic+power_assertion")
    }

    func testDebounceInvalidatesImmediatelyOnTermination() {
        var debounce = MeetingDebounceState(confirmationCount: 2, minConfirmationInterval: 2.0)
        let zoomBoth = MeetingCandidate(appName: "Zoom", bundleIdentifier: "us.zoom.xos", pid: 700, sources: [.mic, .powerAssertion], isBrowser: false)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        XCTAssertNotNil(debounce.update(candidates: [zoomBoth], now: t0))
        debounce.invalidate(pid: 700)
        XCTAssertNil(debounce.confirmed)
    }

    // MARK: - AX Window Title Picking

    func testWindowTitlePickerSkipsIdleTitlesAndPrefersMeetingTitles() {
        // Zoom: skip "Zoom", "Zoom Workplace", "Chat", empty; pick "Zoom Meeting"
        let zoomTitles = ["", "Zoom", "Zoom Workplace", "Zoom Workplace - Pro account", "Chat", "Zoom Meeting"]
        XCTAssertEqual(
            MeetingWindowTitlePicker.pickTitle(from: zoomTitles, appName: "Zoom", bundleIdentifier: "us.zoom.xos"),
            "Zoom Meeting"
        )

        // Zoom only idle windows -> nil
        let zoomIdleOnly = ["Zoom", "Zoom Workplace", "Chat", "   "]
        XCTAssertNil(
            MeetingWindowTitlePicker.pickTitle(from: zoomIdleOnly, appName: "Zoom", bundleIdentifier: "us.zoom.xos")
        )

        // Chrome: prefer Google Meet tab over unrelated tab and strip browser suffix
        let chromeTitles = ["GitHub - PR #42 - Google Chrome", "Meet - abc-defg-hij - Google Chrome"]
        XCTAssertEqual(
            MeetingWindowTitlePicker.pickTitle(from: chromeTitles, appName: "Google Chrome", bundleIdentifier: "com.google.Chrome"),
            "Meet - abc-defg-hij"
        )

        // Teams: skip idle tabs, pick 1:1 call window
        let teamsTitles = ["Chat | Microsoft Teams", "Calendar | Microsoft Teams", "Dr. Elena Ivanova"]
        XCTAssertEqual(
            MeetingWindowTitlePicker.pickTitle(from: teamsTitles, appName: "Microsoft Teams", bundleIdentifier: "com.microsoft.teams2"),
            "Dr. Elena Ivanova"
        )
    }

    // MARK: - ZoomNameFilter

    func testZoomNameFilterStripsRoleAndMediaSuffixes() {
        XCTAssertEqual(ZoomNameFilter.sanitize("Dr. Elena Ivanova (Host)"), "Dr. Elena Ivanova")
        XCTAssertEqual(ZoomNameFilter.sanitize("Andrey Tarantsov (Me)"), "Andrey Tarantsov")
        XCTAssertEqual(ZoomNameFilter.sanitize("Andrey Tarantsov (Host, me)"), "Andrey Tarantsov")
        XCTAssertEqual(ZoomNameFilter.sanitize("Alex Rivera (Co-host)"), "Alex Rivera")
        XCTAssertEqual(ZoomNameFilter.sanitize("Jane Doe (You)"), "Jane Doe")
        XCTAssertEqual(ZoomNameFilter.sanitize("John Smith, muted"), "John Smith")
        XCTAssertEqual(ZoomNameFilter.sanitize("John Smith, unmuted"), "John Smith")
        XCTAssertEqual(ZoomNameFilter.sanitize("John Smith, audio, video"), "John Smith")
        XCTAssertEqual(ZoomNameFilter.sanitize("John Smith (Host), audio muted, video off"), "John Smith")
        XCTAssertEqual(ZoomNameFilter.sanitize("Mia Choi, Computer audio muted, Video off"), "Mia Choi")
        XCTAssertEqual(ZoomNameFilter.sanitize("Ram Bhupal, Computer audio unmuted, Video on"), "Ram Bhupal")
        XCTAssertEqual(ZoomNameFilter.sanitize("Anton K., Computer audio muted, Video off"), "Anton K.")
        XCTAssertEqual(ZoomNameFilter.sanitize("Egor, Computer audio muted, Video off"), "Egor")
        XCTAssertEqual(ZoomNameFilter.sanitize("Jane Doe, Phone audio muted, Video off"), "Jane Doe")
        XCTAssertEqual(ZoomNameFilter.sanitize("Jane Doe, No audio, Video off"), "Jane Doe")
        XCTAssertEqual(ZoomNameFilter.sanitize("Speaking: Elena Ivanova"), "Elena Ivanova")
        XCTAssertEqual(ZoomNameFilter.sanitize("Елена Иванова (Host), muted"), "Елена Иванова")
        XCTAssertEqual(ZoomNameFilter.sanitize("Андрей Таранцов (Me)"), "Андрей Таранцов")
        // Surnames containing "chat" as a substring remain allowed
        XCTAssertEqual(ZoomNameFilter.sanitize("Priya Chatterjee (Co-host)"), "Priya Chatterjee")
    }

    func testZoomNameFilterRejectsChromeChatTimestampsNumbersAndInvalidLengths() {
        let rejected = [
            "Mute",
            "Unmute",
            "Start Video",
            "Stop Video",
            "Participants",
            "Participants (4)",
            "Chat",
            "Meeting Chat",
            "Send a message",
            "Share",
            "Share Screen",
            "Record",
            "Reactions",
            "Security",
            "Apps",
            "Whiteboards",
            "Notes",
            "More",
            "Leave",
            "End",
            "View",
            "Speaker",
            "Gallery",
            "Zoom Meeting",
            "00:12",
            "1:23:45",
            "12:05 PM",
            "42",
            "100%",
            "3 participants",
            "A",
            "   ",
            "https://zoom.us/j/123456789",
            String(repeating: "a", count: 65),
            "Are you sure you want to leave?",
        ]

        for label in rejected {
            XCTAssertNil(ZoomNameFilter.sanitize(label), "Expected '\(label)' to be filtered out")
        }
    }

    func testZoomNameFilterDeduplicatesCaseInsensitivelyPreservingOrder() {
        let raw = [
            "Mute",
            "Andrey Tarantsov (Me), muted",
            "Dr. Elena (Host)",
            "andrey tarantsov (Host, me)",
            "DR. ELENA, audio on",
            "Share Screen",
            "00:15",
            "Alex (Co-host)",
        ]
        XCTAssertEqual(
            ZoomNameFilter.deduplicate(raw),
            ["Andrey Tarantsov", "Dr. Elena", "Alex"]
        )
    }

    func testZoomWindowClassifierAndPrivacyPruning() {
        XCTAssertTrue(ZoomNameFilter.isZoomMeetingWindow(title: "Zoom Meeting"))
        XCTAssertTrue(ZoomNameFilter.isExplicitZoomMeetingWindow(title: "Zoom Meeting"))
        XCTAssertTrue(ZoomNameFilter.isExplicitZoomMeetingWindow(title: "Zoom Webinar"))
        XCTAssertTrue(ZoomNameFilter.isExplicitZoomMeetingWindow(title: "Participants (2)"))
        XCTAssertTrue(ZoomNameFilter.isZoomMeetingWindow(title: "Weekly Sync"))

        XCTAssertFalse(ZoomNameFilter.isZoomMeetingWindow(title: "Zoom"))
        XCTAssertFalse(ZoomNameFilter.isZoomMeetingWindow(title: "Zoom Workplace"))
        XCTAssertFalse(ZoomNameFilter.isZoomMeetingWindow(title: "Zoom Workplace - Pro account"))
        XCTAssertFalse(ZoomNameFilter.isZoomMeetingWindow(title: "Chat"))
        XCTAssertFalse(ZoomNameFilter.isZoomMeetingWindow(title: "Meeting Chat"))
        XCTAssertFalse(ZoomNameFilter.isZoomMeetingWindow(title: "Settings"))
        XCTAssertFalse(ZoomNameFilter.isZoomMeetingWindow(title: ""))

        // Privacy pruning
        XCTAssertTrue(ZoomNameFilter.shouldPruneAXElement(role: "AXTextField", subrole: nil, title: nil, description: nil, identifier: nil))
        XCTAssertTrue(ZoomNameFilter.shouldPruneAXElement(role: "AXTextArea", subrole: nil, title: nil, description: nil, identifier: nil))
        XCTAssertTrue(ZoomNameFilter.shouldPruneAXElement(role: "AXWebArea", subrole: nil, title: nil, description: nil, identifier: nil))
        XCTAssertTrue(ZoomNameFilter.shouldPruneAXElement(role: "AXGroup", subrole: nil, title: "Meeting Chat", description: nil, identifier: nil))
        XCTAssertTrue(ZoomNameFilter.shouldPruneAXElement(role: "AXScrollArea", subrole: nil, title: nil, description: "Message list", identifier: nil))
        XCTAssertTrue(ZoomNameFilter.shouldPruneAXElement(role: "AXGroup", subrole: nil, title: nil, description: nil, identifier: "chat_panel_view"))
        XCTAssertFalse(ZoomNameFilter.shouldPruneAXElement(role: "AXOutline", subrole: nil, title: "Participants", description: nil, identifier: "participants_list"))
    }

    // MARK: - MeetingMonitor Behavioral Tests (Mocked Providers)

    func testMeetingMonitorEmitsOnlyOnMeaningfulChangeAndReadsTitleOnlyAfterConfirmation() {
        let lock = NSLock()
        var currentAudio: [AudioProcessSignal] = []
        var currentAssertions: [PowerAssertionSignal] = []
        let currentTitles: [String] = ["Zoom Workplace", "Zoom Meeting"]
        var titleLookupCount = 0
        var now = Date(timeIntervalSince1970: 1_700_000_000)

        let monitor = MeetingMonitor(
            confirmationCount: 2,
            minConfirmationInterval: 2.0,
            boundedPollInterval: 60.0,
            subscribeToSystemEvents: false,
            audioProcessesProvider: {
                lock.lock(); defer { lock.unlock() }
                return currentAudio
            },
            powerAssertionsProvider: {
                lock.lock(); defer { lock.unlock() }
                return currentAssertions
            },
            windowTitlesProvider: { _ in
                lock.lock(); defer { lock.unlock() }
                titleLookupCount += 1
                return currentTitles
            },
            safariRunningProvider: { true },
            resolveByPID: { _ in nil },
            resolveMainApp: { _ in nil },
            nowProvider: {
                lock.lock(); defer { lock.unlock() }
                return now
            }
        )

        var received: [DetectedMeeting?] = []
        let confirmedExp = expectation(description: "meeting confirmed")
        let clearedExp = expectation(description: "meeting cleared")

        monitor.onChange = { meeting in
            XCTAssertTrue(Thread.isMainThread)
            received.append(meeting)
            if meeting != nil && received.count == 1 {
                confirmedExp.fulfill()
            } else if meeting == nil {
                clearedExp.fulfill()
            }
        }

        // Start idle -> no title lookup, no emission
        monitor.start()

        // Single unconfirmed hit -> still no title lookup
        lock.lock()
        currentAudio = [AudioProcessSignal(bundleIdentifier: "us.zoom.xos", pid: 777, isRunningInput: true)]
        lock.unlock()
        monitor.evaluateNow()

        let preConfirmFlush = expectation(description: "wait for unconfirmed evaluation")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) {
            preConfirmFlush.fulfill()
        }
        wait(for: [preConfirmFlush], timeout: 2.0)

        lock.lock()
        let preConfirmLookups = titleLookupCount
        lock.unlock()
        XCTAssertEqual(preConfirmLookups, 0, "AX window titles must not be queried before meeting confirmation")
        XCTAssertTrue(received.isEmpty)

        // Add agreeing assertion -> immediate confirmation + AX title lookup
        lock.lock()
        currentAssertions = [PowerAssertionSignal(pid: 777, processName: "zoom.us", assertName: "Zoom", assertType: "PreventUserIdleDisplaySleep")]
        now = now.addingTimeInterval(0.2)
        lock.unlock()
        monitor.evaluateNow()

        wait(for: [confirmedExp], timeout: 2.0)
        XCTAssertEqual(received.count, 1)
        XCTAssertEqual(received[0]?.appName, "Zoom")
        XCTAssertEqual(received[0]?.title, "Zoom Meeting")
        XCTAssertEqual(received[0]?.signal, "mic+power_assertion")

        // Re-evaluating with same state must NOT emit duplicate onChange
        lock.lock()
        now = now.addingTimeInterval(5.0)
        lock.unlock()
        monitor.evaluateNow()

        // Clear all signals -> emits nil
        lock.lock()
        currentAudio = []
        currentAssertions = []
        now = now.addingTimeInterval(6.0)
        lock.unlock()
        monitor.evaluateNow()

        wait(for: [clearedExp], timeout: 2.0)
        XCTAssertEqual(received.count, 2)
        XCTAssertNil(received[1])

        lock.lock()
        let lookups = titleLookupCount
        lock.unlock()
        XCTAssertGreaterThanOrEqual(lookups, 1)
        monitor.stop()
    }

    // MARK: - MeetingSpeakerReader Behavioral Tests

    func testSpeakerReaderSamplesAccumulatesAndWritesDiagnosticDumps() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("zoom-ax-tests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let lock = NSLock()
        var tick = 0
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        var currentTime = baseDate

        let reader = MeetingSpeakerReader(
            initialDelay: 0.02,
            repeatInterval: 0.05,
            reader: { _, _ in
                lock.lock()
                defer { lock.unlock() }
                tick += 1
                switch tick {
                case 1:
                    currentTime = baseDate.addingTimeInterval(3)
                    return (["Dr. Elena"], "Zoom Meeting", "# dump start\n")
                case 2:
                    currentTime = baseDate.addingTimeInterval(125)
                    return (["Dr. Elena", "Andrey"], "Zoom Meeting", "# dump 2m\n")
                default:
                    currentTime = baseDate.addingTimeInterval(605)
                    return (["Dr. Elena", "Andrey"], "Zoom Meeting", "# dump 10m\n")
                }
            },
            processAliveCheck: { _ in true },
            nowProvider: {
                lock.lock()
                defer { lock.unlock() }
                return currentTime
            }
        )

        var speakerCallbacks: [[String]] = []
        let twoSpeakersExp = expectation(description: "received both speakers")

        reader.startSampling(recordingId: "rec-123", pid: 999, diagnosticsRoot: tmp) { speakers in
            XCTAssertTrue(Thread.isMainThread)
            speakerCallbacks.append(speakers)
            if speakers == ["Dr. Elena", "Andrey"] {
                twoSpeakersExp.fulfill()
            }
        }

        wait(for: [twoSpeakersExp], timeout: 2.0)

        // Wait briefly for the 3rd tick (10m dump checkpoint)
        let dump10mExp = expectation(description: "10m dump written")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.25) {
            dump10mExp.fulfill()
        }
        wait(for: [dump10mExp], timeout: 2.0)
        reader.stopSampling()

        XCTAssertEqual(speakerCallbacks, [["Dr. Elena"], ["Dr. Elena", "Andrey"]])
        XCTAssertEqual(try String(contentsOf: tmp.appendingPathComponent("rec-123-zoom-ax-start.txt")), "# dump start\n")
        XCTAssertEqual(try String(contentsOf: tmp.appendingPathComponent("rec-123-zoom-ax-2m.txt")), "# dump 2m\n")
        XCTAssertEqual(try String(contentsOf: tmp.appendingPathComponent("rec-123-zoom-ax-10m.txt")), "# dump 10m\n")
    }

    func testExtractFromRealZoomAXTreesDec21Dec22Dec23() {
        // Real Zoom Workplace AX tree from Dec 23 side-by-side gallery + screen share.
        let dec23Nodes: [ZoomAXNode] = [
            ZoomAXNode(role: "AXWindow", subrole: "AXStandardWindow", title: "Zoom Meeting", description: nil, value: nil, identifier: "zm.meeting.window.main", depth: 0, inParticipantContainer: false),
            ZoomAXNode(role: "AXTabGroup", subrole: nil, title: nil, description: "Antonio Casas, Computer audio unmuted, Video off", value: nil, identifier: nil, depth: 1, inParticipantContainer: false),
            ZoomAXNode(role: "AXImage", subrole: nil, title: nil, description: nil, value: nil, identifier: nil, depth: 2, inParticipantContainer: false),
            ZoomAXNode(role: "AXButton", subrole: nil, title: nil, description: "Antonio Casas", value: nil, identifier: nil, depth: 2, inParticipantContainer: false),
            ZoomAXNode(role: "AXTabGroup", subrole: nil, title: nil, description: "Andrey Tarantsov, Computer audio unmuted, Video off", value: nil, identifier: nil, depth: 1, inParticipantContainer: false),
            ZoomAXNode(role: "AXTabGroup", subrole: nil, title: nil, description: "Ram Bhupal, Computer audio unmuted, Video on", value: nil, identifier: nil, depth: 1, inParticipantContainer: false),
            ZoomAXNode(role: "AXButton", subrole: nil, title: nil, description: "Mute my audio", value: nil, identifier: "audio", depth: 1, inParticipantContainer: false),
            ZoomAXNode(role: "AXButton", subrole: nil, title: nil, description: "Open participants panel, closed, 3 participants", value: nil, identifier: "participant", depth: 1, inParticipantContainer: false),
            ZoomAXNode(role: "AXButton", subrole: nil, title: nil, description: "Bubble house discussion", value: nil, identifier: "MeetingTopBarInfoButton", depth: 1, inParticipantContainer: false),
            ZoomAXNode(role: "AXUnknown", subrole: nil, title: nil, description: "Ram Bhupal's screen, selected", value: nil, identifier: nil, depth: 1, inParticipantContainer: false),
            ZoomAXNode(role: "AXButton", subrole: nil, title: nil, description: "Ram Bhupal's screen, selected", value: nil, identifier: nil, depth: 2, inParticipantContainer: false),
            ZoomAXNode(role: "AXButton", subrole: nil, title: "Start AI Notes", description: "Open Notes pop-up; My Notes is off", value: nil, identifier: nil, depth: 1, inParticipantContainer: false),
            ZoomAXNode(role: "AXButton", subrole: nil, title: nil, description: "View options, Side-by-side: Gallery", value: nil, identifier: nil, depth: 1, inParticipantContainer: false),
        ]
        let dec23 = ZoomNameFilter.extractFromNodes(dec23Nodes, fallbackTitle: "Zoom Meeting")
        XCTAssertEqual(dec23.names, ["Antonio Casas", "Andrey Tarantsov", "Ram Bhupal"])
        XCTAssertEqual(dec23.title, "Bubble house discussion")

        // Real Zoom Workplace AX tree from Dec 22 with profile buttons & Bubbleroom title.
        let dec22Nodes: [ZoomAXNode] = [
            ZoomAXNode(role: "AXTabGroup", subrole: nil, title: nil, description: "Mia Choi, Computer audio muted, Video off", value: nil, identifier: nil, depth: 1, inParticipantContainer: false),
            ZoomAXNode(role: "AXButton", subrole: nil, title: nil, description: "View Mia Choi's profile", value: nil, identifier: nil, depth: 2, inParticipantContainer: false),
            ZoomAXNode(role: "AXTabGroup", subrole: nil, title: nil, description: "Brian Mao, Computer audio unmuted, Video off", value: nil, identifier: nil, depth: 1, inParticipantContainer: false),
            ZoomAXNode(role: "AXTabGroup", subrole: nil, title: nil, description: "Andrey Tarantsov, Computer audio unmuted, Video off", value: nil, identifier: nil, depth: 1, inParticipantContainer: false),
            ZoomAXNode(role: "AXTabGroup", subrole: nil, title: nil, description: "Rohan Sinha, Computer audio unmuted, Video off", value: nil, identifier: nil, depth: 1, inParticipantContainer: false),
            ZoomAXNode(role: "AXButton", subrole: nil, title: nil, description: "Bubbleroom", value: nil, identifier: "MeetingTopBarInfoButton", depth: 1, inParticipantContainer: false),
        ]
        let dec22 = ZoomNameFilter.extractFromNodes(dec22Nodes, fallbackTitle: "Zoom Meeting")
        XCTAssertEqual(dec22.names, ["Mia Choi", "Brian Mao", "Andrey Tarantsov", "Rohan Sinha"])
        XCTAssertEqual(dec22.title, "Bubbleroom")

        // Real Zoom Workplace AX tree from Dec 21 with 10 gallery tiles (including single-word and initial names).
        let dec21Descs = [
            "read.ai meeting notes, Computer audio unmuted, Video off",
            "Egor, Computer audio muted, Video off",
            "Alexey Baranov, Computer audio muted, Video off",
            "Tam Nguyen, Computer audio muted, Video off",
            "June Kim, Computer audio muted, Video off",
            "Brian Mao, Computer audio unmuted, Video off",
            "Mia Choi, Computer audio unmuted, Video off",
            "Anton K., Computer audio muted, Video off",
            "Rohan Sinha, Computer audio unmuted, Video off",
            "Andrey Tarantsov, Computer audio unmuted, Video off",
        ]
        let dec21Nodes = dec21Descs.map {
            ZoomAXNode(role: "AXTabGroup", subrole: nil, title: nil, description: $0, value: nil, identifier: nil, depth: 1, inParticipantContainer: false)
        }
        let dec21 = ZoomNameFilter.extractFromNodes(dec21Nodes, fallbackTitle: "Zoom Meeting")
        XCTAssertEqual(dec21.names, [
            "read.ai meeting notes", "Egor", "Alexey Baranov", "Tam Nguyen",
            "June Kim", "Brian Mao", "Mia Choi", "Anton K.", "Rohan Sinha", "Andrey Tarantsov",
        ])
        XCTAssertEqual(dec21.title, "Zoom Meeting")
    }

    func testSpeakerReaderPublishesNonGenericRoomTitleOnce() {
        let reader = MeetingSpeakerReader(
            initialDelay: 0.01,
            repeatInterval: 0.05,
            reader: { _, _ in (["Ram Bhupal"], "Bubble house discussion", nil) },
            processAliveCheck: { _ in true }
        )

        var titles: [String] = []
        let gotTitle = expectation(description: "got non-generic title")
        reader.startSampling(
            recordingId: "rec-title",
            pid: 999,
            writeDiagnostics: false,
            onTitle: { title in
                XCTAssertTrue(Thread.isMainThread)
                titles.append(title)
                if titles.count == 1 { gotTitle.fulfill() }
            },
            onSpeakers: { _ in }
        )
        wait(for: [gotTitle], timeout: 2.0)
        reader.stopSampling()
        XCTAssertEqual(titles, ["Bubble house discussion"])
    }

    func testMonitorSetRecordingActiveImmediatelyDetectsOngoingZoomCall() {
        let lock = NSLock()
        var currentAudio: [AudioProcessSignal] = []
        var currentAssertions: [PowerAssertionSignal] = []
        let now = Date(timeIntervalSince1970: 1_700_000_000)

        let monitor = MeetingMonitor(
            confirmationCount: 2,
            minConfirmationInterval: 2.5,
            boundedPollInterval: 5.0,
            subscribeToSystemEvents: false,
            audioProcessesProvider: { lock.lock(); defer { lock.unlock() }; return currentAudio },
            powerAssertionsProvider: { lock.lock(); defer { lock.unlock() }; return currentAssertions },
            windowTitlesProvider: { _ in ["Zoom Meeting"] },
            safariRunningProvider: { true },
            resolveByPID: { _ in nil },
            resolveMainApp: { _ in nil },
            nowProvider: { now }
        )

        let detected = expectation(description: "detected ongoing Zoom call when recording starts")
        var received: DetectedMeeting?
        monitor.onChange = { meeting in
            if let meeting {
                received = meeting
                detected.fulfill()
            }
        }

        monitor.start()

        // Zoom is already active in a call, but no CoreAudio callback arrived.
        lock.lock()
        currentAudio = [AudioProcessSignal(bundleIdentifier: "us.zoom.xos", pid: 28901, isRunningInput: true, isRunningOutput: true)]
        currentAssertions = [PowerAssertionSignal(pid: 28901, processName: "zoom.us", assertName: "Describe Activity Type", assertType: "NoDisplaySleepAssertion")]
        lock.unlock()

        monitor.setRecordingActive(true)
        wait(for: [detected], timeout: 2.0)
        XCTAssertEqual(received?.appName, "Zoom")
        XCTAssertEqual(received?.pid, 28901)
        monitor.setRecordingActive(false)
        monitor.stop()
    }
}
