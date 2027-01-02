import AppKit
import ApplicationServices
import CoreAudio
import Foundation
import IOKit.pwr_mgt
import os
import OSLog

// MARK: - Signal Models

enum MeetingDetectorAvailability: Equatable, Sendable {
    case available
    case unavailable(reason: String)

    var isAvailable: Bool {
        if case .available = self { return true }
        return false
    }

    var unavailableReason: String? {
        if case .unavailable(let reason) = self { return reason }
        return nil
    }
}

struct AudioProcessSignal: Equatable, Sendable {
    var bundleIdentifier: String
    var pid: Int32
    var isRunningInput: Bool
    var isRunningOutput: Bool

    init(bundleIdentifier: String, pid: Int32, isRunningInput: Bool, isRunningOutput: Bool = false) {
        self.bundleIdentifier = bundleIdentifier
        self.pid = pid
        self.isRunningInput = isRunningInput
        self.isRunningOutput = isRunningOutput
    }
}

struct PowerAssertionSignal: Equatable, Sendable {
    var pid: Int32
    var processName: String
    var assertName: String
    var assertType: String
}

struct MeetingSignalSource: OptionSet, Equatable, Sendable {
    let rawValue: Int

    static let mic = MeetingSignalSource(rawValue: 1 << 0)
    static let powerAssertion = MeetingSignalSource(rawValue: 1 << 1)

    var label: String {
        switch (contains(.mic), contains(.powerAssertion)) {
        case (true, true): return "mic+power_assertion"
        case (true, false): return "mic"
        case (false, true): return "power_assertion"
        case (false, false): return "unknown"
        }
    }
}

struct MeetingCandidate: Equatable, Sendable {
    var appName: String
    var bundleIdentifier: String
    var pid: Int32
    var sources: MeetingSignalSource
    var isBrowser: Bool

    var key: String { "\(bundleIdentifier):\(pid)" }
    var hasStrongAgreement: Bool { sources.contains(.mic) && sources.contains(.powerAssertion) }
}

struct ResolvedAppIdentity: Equatable, Sendable {
    var bundleIdentifier: String
    var pid: Int32
    var appName: String?
}

// MARK: - Pure Signal Matcher

struct MeetingSignalMatcher {
    struct MicAppRule: Sendable {
        let appName: String
        let canonicalBundleIdentifier: String
        let bundleIdentifiers: [String]
        let matchesHelpers: Bool
        let isBrowser: Bool
        let isDedicatedMeetingApp: Bool

        func matches(bundleIdentifier: String) -> Bool {
            bundleIdentifiers.contains { base in
                bundleIdentifier == base || (matchesHelpers && bundleIdentifier.hasPrefix(base + "."))
            }
        }
    }

    struct BrowserProcessRule: Sendable {
        let appName: String
        let bundleIdentifier: String
        let processPrefixes: [String]
    }

    static let micRules: [MicAppRule] = [
        MicAppRule(
            appName: "Zoom",
            canonicalBundleIdentifier: "us.zoom.xos",
            bundleIdentifiers: ["us.zoom.xos"],
            matchesHelpers: true,
            isBrowser: false,
            isDedicatedMeetingApp: true
        ),
        MicAppRule(
            appName: "Microsoft Teams",
            canonicalBundleIdentifier: "com.microsoft.teams2",
            bundleIdentifiers: ["com.microsoft.teams2", "com.microsoft.teams"],
            matchesHelpers: true,
            isBrowser: false,
            isDedicatedMeetingApp: true
        ),
        MicAppRule(
            appName: "Webex",
            canonicalBundleIdentifier: "Cisco-Systems.Spark",
            bundleIdentifiers: ["Cisco-Systems.Spark", "com.cisco.webexmeetingsapp"],
            matchesHelpers: true,
            isBrowser: false,
            isDedicatedMeetingApp: true
        ),
        MicAppRule(
            appName: "WhatsApp",
            canonicalBundleIdentifier: "net.whatsapp.WhatsApp",
            bundleIdentifiers: ["net.whatsapp.WhatsApp"],
            matchesHelpers: false,
            isBrowser: false,
            isDedicatedMeetingApp: false
        ),
        MicAppRule(
            appName: "FaceTime",
            canonicalBundleIdentifier: "com.apple.FaceTime",
            bundleIdentifiers: ["com.apple.FaceTime", "com.apple.avconferenced"],
            matchesHelpers: false,
            isBrowser: false,
            isDedicatedMeetingApp: false
        ),
        MicAppRule(
            appName: "Slack",
            canonicalBundleIdentifier: "com.tinyspeck.slackmacgap",
            bundleIdentifiers: ["com.tinyspeck.slackmacgap"],
            matchesHelpers: true,
            isBrowser: false,
            isDedicatedMeetingApp: false
        ),
        MicAppRule(
            appName: "Discord",
            canonicalBundleIdentifier: "com.hnc.Discord",
            bundleIdentifiers: ["com.hnc.Discord"],
            matchesHelpers: true,
            isBrowser: false,
            isDedicatedMeetingApp: false
        ),
        MicAppRule(
            appName: "Telegram",
            canonicalBundleIdentifier: "ru.keepcoder.Telegram",
            bundleIdentifiers: ["ru.keepcoder.Telegram", "com.tdesktop.Telegram"],
            matchesHelpers: true,
            isBrowser: false,
            isDedicatedMeetingApp: false
        ),
        MicAppRule(
            appName: "Google Chrome",
            canonicalBundleIdentifier: "com.google.Chrome",
            bundleIdentifiers: ["com.google.Chrome", "com.google.Chrome.canary"],
            matchesHelpers: true,
            isBrowser: true,
            isDedicatedMeetingApp: false
        ),
        MicAppRule(
            appName: "Brave Browser",
            canonicalBundleIdentifier: "com.brave.Browser",
            bundleIdentifiers: ["com.brave.Browser"],
            matchesHelpers: true,
            isBrowser: true,
            isDedicatedMeetingApp: false
        ),
        MicAppRule(
            appName: "Arc",
            canonicalBundleIdentifier: "company.thebrowser.Browser",
            bundleIdentifiers: ["company.thebrowser.Browser"],
            matchesHelpers: true,
            isBrowser: true,
            isDedicatedMeetingApp: false
        ),
        MicAppRule(
            appName: "Microsoft Edge",
            canonicalBundleIdentifier: "com.microsoft.edgemac",
            bundleIdentifiers: ["com.microsoft.edgemac"],
            matchesHelpers: true,
            isBrowser: true,
            isDedicatedMeetingApp: false
        ),
        MicAppRule(
            appName: "Chromium",
            canonicalBundleIdentifier: "org.chromium.Chromium",
            bundleIdentifiers: ["org.chromium.Chromium"],
            matchesHelpers: true,
            isBrowser: true,
            isDedicatedMeetingApp: false
        ),
        MicAppRule(
            appName: "Safari",
            canonicalBundleIdentifier: "com.apple.Safari",
            bundleIdentifiers: ["com.apple.Safari", "com.apple.WebKit.GPU"],
            matchesHelpers: false,
            isBrowser: true,
            isDedicatedMeetingApp: false
        ),
    ]

    fileprivate static let browserProcessRules: [BrowserProcessRule] = [
        BrowserProcessRule(appName: "Google Chrome", bundleIdentifier: "com.google.Chrome", processPrefixes: ["google chrome"]),
        BrowserProcessRule(appName: "Brave Browser", bundleIdentifier: "com.brave.Browser", processPrefixes: ["brave browser"]),
        BrowserProcessRule(appName: "Arc", bundleIdentifier: "company.thebrowser.Browser", processPrefixes: ["arc"]),
        BrowserProcessRule(appName: "Microsoft Edge", bundleIdentifier: "com.microsoft.edgemac", processPrefixes: ["microsoft edge"]),
        BrowserProcessRule(appName: "Chromium", bundleIdentifier: "org.chromium.Chromium", processPrefixes: ["chromium"]),
        BrowserProcessRule(appName: "Vivaldi", bundleIdentifier: "com.vivaldi.Vivaldi", processPrefixes: ["vivaldi"]),
        BrowserProcessRule(appName: "Opera", bundleIdentifier: "com.operasoftware.Opera", processPrefixes: ["opera"]),
        BrowserProcessRule(appName: "Dia", bundleIdentifier: "company.thebrowser.dia", processPrefixes: ["dia"]),
        BrowserProcessRule(appName: "Comet", bundleIdentifier: "ai.perplexity.comet", processPrefixes: ["comet"]),
        BrowserProcessRule(appName: "Firefox", bundleIdentifier: "org.mozilla.firefox", processPrefixes: ["firefox"]),
    ]

    private static let zoomAssertionTypes: Set<String> = [
        "PreventUserIdleDisplaySleep",
        "NoDisplaySleepAssertion",
    ]

    private static let teamsProcessNames: Set<String> = [
        "msteams",
        "microsoft teams",
        "microsoft teams webview",
        "microsoft teams (work or school)",
    ]

    private static let webexProcessNames: Set<String> = [
        "webex",
        "cisco webex meetings",
        "meeting center",
    ]

    private static let nativeClaimedProcessLowered: Set<String> = [
        "zoom.us",
        "msteams",
        "microsoft teams",
        "microsoft teams webview",
        "microsoft teams (work or school)",
        "webex",
        "cisco webex meetings",
        "meeting center",
        "whatsapp",
        "facetime",
        "avconferenced",
        "slack",
        "slack helper",
        "discord",
        "discord helper",
        "telegram",
    ]

    static func isCandidateAudioBundle(_ bundleIdentifier: String) -> Bool {
        guard !bundleIdentifier.isEmpty else { return false }
        return micRules.contains { $0.matches(bundleIdentifier: bundleIdentifier) }
    }

    static func isDedicatedMeetingAudioBundle(_ bundleIdentifier: String) -> Bool {
        guard !bundleIdentifier.isEmpty else { return false }
        return micRules.contains { $0.isDedicatedMeetingApp && $0.matches(bundleIdentifier: bundleIdentifier) }
    }

    static func isWatchedWorkspaceBundle(_ bundleIdentifier: String) -> Bool {
        isCandidateAudioBundle(bundleIdentifier)
    }

    static func matchMicProcess(
        _ process: AudioProcessSignal,
        safariRunning: Bool = true,
        resolveMainApp: ((_ bundleIdentifiers: [String]) -> ResolvedAppIdentity?)? = nil
    ) -> MeetingCandidate? {
        guard process.isRunningInput, !process.bundleIdentifier.isEmpty else { return nil }
        guard let rule = micRules.first(where: { $0.matches(bundleIdentifier: process.bundleIdentifier) }) else {
            return nil
        }

        // com.apple.WebKit.GPU is shared across all WKWebView apps; only attribute to Safari if Safari is running.
        if process.bundleIdentifier == "com.apple.WebKit.GPU", !safariRunning {
            return nil
        }

        let exactBundle = rule.bundleIdentifiers.first { $0 == process.bundleIdentifier }
        var resolvedBundle = exactBundle ?? rule.canonicalBundleIdentifier
        var resolvedPID = process.pid

        // For helper processes, WebKit.GPU, or avconferenced, map to the main GUI app when available
        // so AX window lookup and mic+assertion correlation share one key.
        let needsMainResolution = (exactBundle == nil)
            || process.bundleIdentifier == "com.apple.WebKit.GPU"
            || process.bundleIdentifier == "com.apple.avconferenced"

        if needsMainResolution, let resolved = resolveMainApp?(rule.bundleIdentifiers) {
            resolvedBundle = resolved.bundleIdentifier
            resolvedPID = resolved.pid
        } else if process.bundleIdentifier == "com.apple.WebKit.GPU" {
            resolvedBundle = "com.apple.Safari"
        } else if process.bundleIdentifier == "com.apple.avconferenced" {
            resolvedBundle = "com.apple.FaceTime"
        }

        return MeetingCandidate(
            appName: rule.appName,
            bundleIdentifier: resolvedBundle,
            pid: resolvedPID,
            sources: [.mic],
            isBrowser: rule.isBrowser
        )
    }

    static func matchPowerAssertion(
        _ assertion: PowerAssertionSignal,
        resolveByPID: ((Int32) -> ResolvedAppIdentity?)? = nil,
        resolveMainApp: ((_ bundleIdentifiers: [String]) -> ResolvedAppIdentity?)? = nil
    ) -> MeetingCandidate? {
        let procTrimmed = assertion.processName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !procTrimmed.isEmpty else { return nil }
        let procLower = procTrimmed.lowercased()
        let nameLower = assertion.assertName.lowercased()
        let typeTrimmed = assertion.assertType.trimmingCharacters(in: .whitespacesAndNewlines)

        // 1. Zoom
        if procLower == "zoom.us" {
            let matches = nameLower.contains("zoom")
                || zoomAssertionTypes.contains(typeTrimmed)
                || nameLower.contains("preventuseridledisplaysleep")
                || nameLower.contains("nodisplaysleepassertion")
            guard matches else { return nil }
            let resolved = resolveMainApp?(["us.zoom.xos"])
            return MeetingCandidate(
                appName: "Zoom",
                bundleIdentifier: resolved?.bundleIdentifier ?? "us.zoom.xos",
                pid: resolved?.pid ?? assertion.pid,
                sources: [.powerAssertion],
                isBrowser: false
            )
        }

        // 2. Microsoft Teams (keyword-only; WebView holds idle display-sleep wake locks)
        if teamsProcessNames.contains(procLower) {
            guard nameLower.contains("call in progress") else { return nil }
            let resolved = resolveByPID?(assertion.pid) ?? resolveMainApp?(["com.microsoft.teams2", "com.microsoft.teams"])
            return MeetingCandidate(
                appName: "Microsoft Teams",
                bundleIdentifier: resolved?.bundleIdentifier ?? "com.microsoft.teams2",
                pid: resolved?.pid ?? assertion.pid,
                sources: [.powerAssertion],
                isBrowser: false
            )
        }

        // 3. Webex (keyword-only)
        if webexProcessNames.contains(procLower) {
            guard nameLower.contains("webex") || nameLower.contains("on a call") else { return nil }
            let resolved = resolveByPID?(assertion.pid)
                ?? resolveMainApp?(["Cisco-Systems.Spark", "com.cisco.webexmeetingsapp"])
            return MeetingCandidate(
                appName: "Webex",
                bundleIdentifier: resolved?.bundleIdentifier ?? "Cisco-Systems.Spark",
                pid: resolved?.pid ?? assertion.pid,
                sources: [.powerAssertion],
                isBrowser: false
            )
        }

        // 4. Chromium / browser WebRTC
        guard nameLower.contains("webrtc") || nameLower.contains("peerconnection") else {
            return nil
        }

        // Never classify a native meeting client as a Chromium browser meeting.
        if isNativeClaimedProcess(procLower) {
            return nil
        }

        if let rule = matchBrowserProcess(procLower) {
            let resolved = resolveMainApp?([rule.bundleIdentifier]) ?? resolveByPID?(assertion.pid)
            return MeetingCandidate(
                appName: rule.appName,
                bundleIdentifier: resolved?.bundleIdentifier ?? rule.bundleIdentifier,
                pid: resolved?.pid ?? assertion.pid,
                sources: [.powerAssertion],
                isBrowser: true
            )
        }

        // Fallback for Chromium forks whose process name includes "browser" or "chrome" or "chromium".
        if procLower.contains("browser") || procLower.contains("chrome") || procLower.contains("chromium") {
            let resolved = resolveByPID?(assertion.pid)
            let cleanedName = stripHelperSuffix(from: procTrimmed)
            let bundle = resolved?.bundleIdentifier ?? "browser.\(cleanedName.lowercased().replacingOccurrences(of: " ", with: "-"))"
            return MeetingCandidate(
                appName: resolved?.appName ?? cleanedName,
                bundleIdentifier: bundle,
                pid: resolved?.pid ?? assertion.pid,
                sources: [.powerAssertion],
                isBrowser: true
            )
        }

        return nil
    }

    static func collectCandidates(
        audioProcesses: [AudioProcessSignal],
        powerAssertions: [PowerAssertionSignal],
        safariRunning: Bool = true,
        resolveByPID: ((Int32) -> ResolvedAppIdentity?)? = nil,
        resolveMainApp: ((_ bundleIdentifiers: [String]) -> ResolvedAppIdentity?)? = nil
    ) -> [MeetingCandidate] {
        var mergedByBundle: [String: MeetingCandidate] = [:]

        func merge(_ candidate: MeetingCandidate) {
            if var existing = mergedByBundle[candidate.bundleIdentifier] {
                existing.sources.formUnion(candidate.sources)
                // Prefer positive PID; prefer non-helper/assertion PID if existing was invalid.
                if existing.pid <= 0 && candidate.pid > 0 {
                    existing.pid = candidate.pid
                }
                mergedByBundle[candidate.bundleIdentifier] = existing
            } else {
                mergedByBundle[candidate.bundleIdentifier] = candidate
            }
        }

        for process in audioProcesses {
            if let hit = matchMicProcess(process, safariRunning: safariRunning, resolveMainApp: resolveMainApp) {
                merge(hit)
            }
        }

        for assertion in powerAssertions {
            if let hit = matchPowerAssertion(assertion, resolveByPID: resolveByPID, resolveMainApp: resolveMainApp) {
                merge(hit)
            }
        }

        return mergedByBundle.values.sorted { lhs, rhs in
            candidateRank(lhs) < candidateRank(rhs)
        }
    }

    static func candidateRank(_ candidate: MeetingCandidate) -> (Int, Int, String) {
        (
            candidate.hasStrongAgreement ? 0 : 1,
            candidate.isBrowser ? 1 : 0,
            candidate.bundleIdentifier
        )
    }

    private static func isNativeClaimedProcess(_ procLower: String) -> Bool {
        if nativeClaimedProcessLowered.contains(procLower) { return true }
        for prefix in ["slack helper", "discord helper", "microsoft teams", "zoom.us", "webex", "whatsapp", "telegram"] {
            if procLower.hasPrefix(prefix) { return true }
        }
        return false
    }

    private static func matchBrowserProcess(_ procLower: String) -> BrowserProcessRule? {
        for rule in browserProcessRules {
            for prefix in rule.processPrefixes {
                if procLower == prefix
                    || procLower.hasPrefix(prefix + " ")
                    || procLower.hasPrefix(prefix + " helper") {
                    return rule
                }
            }
        }
        return nil
    }

    private static func stripHelperSuffix(from processName: String) -> String {
        if let range = processName.range(of: " Helper", options: .caseInsensitive) {
            let trimmed = processName[..<range.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return processName
    }
}

// MARK: - Pure Debounce State

struct MeetingDebounceState: Equatable, Sendable {
    struct PendingHit: Equatable, Sendable {
        var hitCount: Int
        var firstHitAt: Date
        var lastCountedAt: Date
    }

    let confirmationCount: Int
    let minConfirmationInterval: TimeInterval

    private(set) var pending: [String: PendingHit] = [:]
    private(set) var confirmed: DetectedMeeting?

    init(confirmationCount: Int = 2, minConfirmationInterval: TimeInterval = 2.0) {
        self.confirmationCount = max(1, confirmationCount)
        self.minConfirmationInterval = max(0, minConfirmationInterval)
    }

    var hasPendingUnconfirmed: Bool {
        !pending.isEmpty
    }

    func nextConfirmationDelay(now: Date) -> TimeInterval? {
        var soonest: TimeInterval?
        for (_, hit) in pending where hit.hitCount < confirmationCount {
            let elapsed = now.timeIntervalSince(hit.lastCountedAt)
            let remaining = max(0.05, minConfirmationInterval - elapsed)
            if let current = soonest {
                soonest = min(current, remaining)
            } else {
                soonest = remaining
            }
        }
        return soonest
    }

    mutating func invalidate(pid: Int32? = nil, bundleIdentifier: String? = nil) {
        if let active = confirmed {
            let pidMatch = pid != nil && active.pid == pid
            let bundleMatch = bundleIdentifier != nil && active.bundleIdentifier == bundleIdentifier
            if pidMatch || bundleMatch {
                confirmed = nil
            }
        }
        pending = pending.filter { key, _ in
            if let bundleIdentifier, key.hasPrefix(bundleIdentifier + ":") { return false }
            if let pid, key.hasSuffix(":\(pid)") { return false }
            return true
        }
    }

    mutating func reset() {
        pending.removeAll()
        confirmed = nil
    }

    /// Evaluates one snapshot of currently observed candidates and returns the confirmed active meeting (if any).
    mutating func update(candidates: [MeetingCandidate], now: Date) -> DetectedMeeting? {
        let presentKeys = Set(candidates.map(\.key))

        // Immediately drop pending hits whose signal disappeared.
        for key in Array(pending.keys) where !presentKeys.contains(key) {
            pending.removeValue(forKey: key)
        }

        // If the currently confirmed meeting is still present, keep it active (stable detectedAt & no flapping).
        if var active = confirmed {
            if let stillPresent = candidates.first(where: { $0.key == active.key || $0.bundleIdentifier == active.bundleIdentifier }) {
                active.pid = stillPresent.pid
                active.appName = stillPresent.appName
                active.signal = stillPresent.sources.label
                confirmed = active
                pending.removeValue(forKey: stillPresent.key)
                return active
            } else {
                // Signal lost -> immediately clear!
                confirmed = nil
            }
        }

        // Update confirmation counters for present candidates.
        var ready: [MeetingCandidate] = []
        for candidate in candidates {
            if candidate.hasStrongAgreement {
                pending.removeValue(forKey: candidate.key)
                ready.append(candidate)
                continue
            }

            if var entry = pending[candidate.key] {
                if now.timeIntervalSince(entry.lastCountedAt) >= minConfirmationInterval {
                    entry.hitCount += 1
                    entry.lastCountedAt = now
                }
                pending[candidate.key] = entry
                if entry.hitCount >= confirmationCount {
                    ready.append(candidate)
                }
            } else {
                let entry = PendingHit(hitCount: 1, firstHitAt: now, lastCountedAt: now)
                pending[candidate.key] = entry
                if entry.hitCount >= confirmationCount {
                    ready.append(candidate)
                }
            }
        }

        guard let pick = ready.min(by: { MeetingSignalMatcher.candidateRank($0) < MeetingSignalMatcher.candidateRank($1) }) else {
            return nil
        }

        pending.removeValue(forKey: pick.key)
        let detected = DetectedMeeting(
            appName: pick.appName,
            bundleIdentifier: pick.bundleIdentifier,
            pid: pick.pid,
            signal: pick.sources.label,
            title: nil,
            detectedAt: now
        )
        confirmed = detected
        return detected
    }
}

// MARK: - Pure AX Window Title Picker

enum MeetingWindowTitlePicker {
    private static let exactIdleTitles: Set<String> = [
        "zoom",
        "zoom workplace",
        "zoom.us",
        "zoom cloud meetings",
        "zoom share statusbar window",
        "zoom client healthcheck",
        "zoom workplace - free account",
        "zoom workplace - pro account",
        "zoom workplace - licensed",
        "chat",
        "team chat",
        "zoom chat",
        "settings",
        "preferences",
        "notifications",
        "window",
        "about",
        "sign in",
        "log in",
        "home",
        "calendar",
        "activity",
        "files",
        "contacts",
        "search",
        "new tab",
        "untitled",
        "start page",
        "bookmarks",
        "history",
        "downloads",
        "microsoft teams",
        "microsoft teams classic",
        "webex",
        "cisco webex",
        "cisco webex meetings",
        "webex meetings",
        "slack",
        "discord",
        "whatsapp",
        "telegram",
        "facetime",
        "google chrome",
        "brave",
        "brave browser",
        "arc",
        "microsoft edge",
        "chromium",
        "safari",
    ]

    private static let idlePrefixes: [String] = [
        "zoom workplace -",
        "zoom workplace –",
        "zoom workplace —",
        "zoom chat",
        "zoom mail",
        "zoom calendar",
        "zoom docs",
        "zoom clips",
        "zoom notes",
        "zoom whiteboards",
        "zoom phone",
        "zoom scheduler",
        "zoom apps",
        "zoom settings",
        "zoom preferences",
        "zoom share statusbar",
    ]

    private static let teamsSuffix = " | Microsoft Teams"
    private static let idleTeams = #"^(?:\(\d+\) )?(?:calls|chat|calendar|activity|teams|files)(?: \| .+)? \| microsoft teams$"#
    private static let unrelatedPage = #" [-–—|] (?:gmail|google docs|github|google search)$"#
    private static let provider = #"\b(?:google meet|meet\.google\.com|zoom meeting|zoom webinar|teams meeting)\b|^meet [-–—] |(?:^| [-–—|] )(?:whereby|jitsi(?: meet)?|daily(?:\.co)?|riverside(?:\.fm)?|gather(?:\.town)?|huddle)(?:$| [-–—|] |: )"#
    private static let recordingSuffix = #" [-–—] (?:Camera and microphone recording|Camera recording|Microphone recording)$"#
    private static let statusSuffix = #" [-–—] (?:High memory usage [-–—] \d+(?:[.,]\d+)? [A-Za-z]+|Memory Saver|Audio playing|Audio muted|Tab content shared|Desktop content shared|Video playing in picture-in-picture mode|Pinned|Split view|Split tab)$"#
    // Group names can contain spaced dashes. Never strip through a provider separator.
    private static let groupSuffix = #" [-–—] Part of group [^|]+$"#

    private static func browserSuffix(for appName: String) -> String {
        let browser: String
        switch appName {
        case "Brave Browser", "Brave": browser = "Brave(?: Browser)?"
        case "Microsoft Edge", "Edge": browser = "(?:Microsoft )?Edge"
        default: browser = NSRegularExpression.escapedPattern(for: appName)
        }
        // Match just the final app and optional profile, never another app inside a title.
        return #" [-–—] \#(browser)(?: [-–—] (?:(?! [-–—] ).)+)?$"#
    }

    static func pickTitle(from rawTitles: [String], appName: String, bundleIdentifier: String) -> String? {
        pick(from: rawTitles, appName: appName, bundleIdentifier: bundleIdentifier)?.title
    }

    static func pick(from rawTitles: [String], appName: String, bundleIdentifier: String)
        -> (title: String, evidence: WindowTitleEvidence)? {
        let appLower = appName.lowercased()
        let isBrowser = MeetingSignalMatcher.micRules.contains { $0.isBrowser && $0.matches(bundleIdentifier: bundleIdentifier) }
            || MeetingSignalMatcher.browserProcessRules.contains { $0.bundleIdentifier == bundleIdentifier }
            || bundleIdentifier.hasPrefix("browser.")
        let browser = isBrowser ? browserSuffix(for: appName) : nil
        var best: (title: String, evidence: WindowTitleEvidence)?
        for raw in rawTitles {
            var text = raw.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            var recording = false
            if let browser {
                if let suffix = text.range(of: browser, options: .regularExpression) {
                    text.removeSubrange(suffix)
                }
                while true {
                    if let suffix = text.range(of: recordingSuffix, options: .regularExpression) {
                        recording = true
                        text.removeSubrange(suffix)
                    } else if let suffix = text.range(of: statusSuffix, options: .regularExpression) {
                        text.removeSubrange(suffix)
                    } else if let suffix = text.range(of: groupSuffix, options: .regularExpression),
                              text.range(of: unrelatedPage, options: [.regularExpression, .caseInsensitive]) == nil {
                        text.removeSubrange(suffix)
                    } else {
                        break
                    }
                }
            }
            let lower = text.lowercased()
            guard !isIdleTitle(lower, appLower: appLower) else { continue }
            if lower.hasSuffix(teamsSuffix.lowercased()) {
                guard lower.range(of: idleTeams, options: .regularExpression) == nil else { continue }
                text.removeLast(teamsSuffix.count)
            } else if isBrowser && !recording {
                guard lower.range(of: unrelatedPage, options: .regularExpression) == nil,
                      lower.range(of: provider, options: .regularExpression) != nil else { continue }
            }
            guard !text.isEmpty else { continue }
            let evidence: WindowTitleEvidence = WindowTitleEvidence.isGeneric(text) ? .generic
                : recording ? .activeMediaRecordingBrowserTab : .callWindow
            if evidence.rawValue > (best?.evidence.rawValue ?? -1) { best = (text, evidence) }
        }
        return best
    }

    private static func isIdleTitle(_ lower: String, appLower: String) -> Bool {
        if lower.isEmpty || lower == appLower { return true }
        if exactIdleTitles.contains(lower) { return true }
        if idlePrefixes.contains(where: { lower.hasPrefix($0) }) { return true }
        return false
    }
}

// MARK: - Event-Driven MeetingMonitor

final class MeetingMonitor {
    private let log = Logger(subsystem: "com.andreyvit.Automation", category: "MeetingMonitor")
    private let queue = DispatchQueue(label: "com.andreyvit.Automation.MeetingMonitor", qos: .utility)

    private let callbackLock = NSLock()
    private var _onChange: (@MainActor (DetectedMeeting?) -> Void)?

    var onChange: (@MainActor (DetectedMeeting?) -> Void)? {
        get {
            callbackLock.lock()
            defer { callbackLock.unlock() }
            return _onChange
        }
        set {
            callbackLock.lock()
            _onChange = newValue
            callbackLock.unlock()
        }
    }

    private let audioProcessesProvider: () -> [AudioProcessSignal]
    private let powerAssertionsProvider: () -> [PowerAssertionSignal]
    private let windowTitlesProvider: (Int32) -> [String]
    private let safariRunningProvider: () -> Bool
    private let resolveByPID: (Int32) -> ResolvedAppIdentity?
    private let resolveMainApp: ([String]) -> ResolvedAppIdentity?
    private let nowProvider: () -> Date
    private let boundedPollInterval: TimeInterval
    private let subscribeToSystemEvents: Bool

    struct MonitorState: Equatable, Sendable {
        var availability: MeetingDetectorAvailability
        var activeMeeting: DetectedMeeting?
    }

    private let stateLock = OSAllocatedUnfairLock<MonitorState>(
        initialState: MonitorState(
            availability: .unavailable(reason: "Meeting detector is not running."),
            activeMeeting: nil
        )
    )

    var availability: MeetingDetectorAvailability {
        stateLock.withLock { $0.availability }
    }

    var stateSnapshot: MonitorState {
        stateLock.withLock { $0 }
    }

    private var isRunning = false
    private var isRecordingActive = false
    private var debounce: MeetingDebounceState
    private var lastEmitted: DetectedMeeting?

    private var confirmationTimer: DispatchSourceTimer?
    private var boundedPollTimer: DispatchSourceTimer?

    private var workspaceObservers: [NSObjectProtocol] = []
    private var processListListener: AudioObjectPropertyListenerBlock?
    private var devicesListListener: AudioObjectPropertyListenerBlock?
    private var serviceRestartedListener: AudioObjectPropertyListenerBlock?
    private var processListeners: [AudioObjectID: [AudioObjectPropertySelector: AudioObjectPropertyListenerBlock]] = [:]
    private var inputDeviceListeners: [AudioObjectID: AudioObjectPropertyListenerBlock] = [:]

    convenience init() {
        self.init(
            confirmationCount: 2,
            minConfirmationInterval: 2.5,
            boundedPollInterval: 5.0,
            subscribeToSystemEvents: true
        )
    }

    init(
        confirmationCount: Int = 2,
        minConfirmationInterval: TimeInterval = 2.5,
        boundedPollInterval: TimeInterval = 5.0,
        subscribeToSystemEvents: Bool = true,
        audioProcessesProvider: @escaping () -> [AudioProcessSignal] = MeetingMonitor.readSystemAudioProcesses,
        powerAssertionsProvider: @escaping () -> [PowerAssertionSignal] = MeetingMonitor.readSystemPowerAssertions,
        windowTitlesProvider: @escaping (Int32) -> [String] = MeetingMonitor.readAXWindowTitles,
        safariRunningProvider: @escaping () -> Bool = MeetingMonitor.isSafariRunning,
        resolveByPID: @escaping (Int32) -> ResolvedAppIdentity? = MeetingMonitor.systemResolveByPID,
        resolveMainApp: @escaping ([String]) -> ResolvedAppIdentity? = MeetingMonitor.systemResolveMainApp,
        nowProvider: @escaping () -> Date = Date.init
    ) {
        self.debounce = MeetingDebounceState(
            confirmationCount: confirmationCount,
            minConfirmationInterval: minConfirmationInterval
        )
        self.boundedPollInterval = max(0.5, boundedPollInterval)
        self.subscribeToSystemEvents = subscribeToSystemEvents
        self.audioProcessesProvider = audioProcessesProvider
        self.powerAssertionsProvider = powerAssertionsProvider
        self.windowTitlesProvider = windowTitlesProvider
        self.safariRunningProvider = safariRunningProvider
        self.resolveByPID = resolveByPID
        self.resolveMainApp = resolveMainApp
        self.nowProvider = nowProvider
    }

    deinit {
        stopSync()
    }

    func start() {
        stateLock.withLock { state in
            if case .unavailable(let reason) = state.availability, reason == "Meeting detector is not running." {
                state.availability = .unavailable(reason: "Meeting detector is initializing.")
            }
        }
        queue.async { [weak self] in
            self?.startLocked()
        }
    }

    func stop() {
        stateLock.withLock { state in
            state.availability = .unavailable(reason: "Meeting detector is not running.")
            state.activeMeeting = nil
        }
        queue.async { [weak self] in
            self?.stopLocked()
        }
    }

    func evaluateNow() {
        queue.async { [weak self] in
            self?.evaluateLocked()
        }
    }

    func setRecordingActive(_ active: Bool) {
        queue.async { [weak self] in
            guard let self else { return }
            self.isRecordingActive = active
            guard self.isRunning else { return }
            if active && self.subscribeToSystemEvents {
                self.refreshAudioProcessListenersLocked()
            }
            self.evaluateLocked()
        }
    }

    // MARK: - Queue-Isolated Lifecycle

    private func startLocked() {
        guard !isRunning else { return }
        isRunning = true
        if subscribeToSystemEvents {
            installWorkspaceObserversLocked()
            installCoreAudioListenersLocked()
        }
        evaluateLocked()
        updateAvailabilityLocked()
    }

    private func stopLocked() {
        guard isRunning else { return }
        isRunning = false
        stateLock.withLock { state in
            state.availability = .unavailable(reason: "Meeting detector is not running.")
            state.activeMeeting = nil
        }
        cancelConfirmationTimerLocked()
        cancelBoundedPollTimerLocked()
        removeCoreAudioListenersLocked()
        removeWorkspaceObserversLocked()
        debounce.reset()
        lastEmitted = nil
    }

    private func updateAvailabilityLocked() {
        guard isRunning else {
            stateLock.withLock { state in
                state.availability = .unavailable(reason: "Meeting detector is not running.")
                state.activeMeeting = nil
            }
            return
        }
        if subscribeToSystemEvents {
            guard #available(macOS 14.2, *) else {
                stateLock.withLock { state in
                    state.availability = .unavailable(reason: "CoreAudio process monitoring requires macOS 14.2 or later.")
                    state.activeMeeting = nil
                }
                return
            }
            if processListListener == nil {
                stateLock.withLock { state in
                    state.availability = .unavailable(reason: "CoreAudio meeting process listener failed to subscribe.")
                    state.activeMeeting = nil
                }
                return
            }
        }
        let currentActive = lastEmitted
        stateLock.withLock { state in
            state.availability = .available
            state.activeMeeting = currentActive
        }
    }

    private func stopSync() {
        cancelConfirmationTimerLocked()
        cancelBoundedPollTimerLocked()
        removeCoreAudioListenersLocked()
        removeWorkspaceObserversLocked()
    }

    // MARK: - Evaluation & Timer Governance

    private func evaluateLocked() {
        guard isRunning else { return }

        let now = nowProvider()
        let audioProcesses = audioProcessesProvider()
        let powerAssertions = powerAssertionsProvider()
        let safariRunning = safariRunningProvider()

        let candidates = MeetingSignalMatcher.collectCandidates(
            audioProcesses: audioProcesses,
            powerAssertions: powerAssertions,
            safariRunning: safariRunning,
            resolveByPID: resolveByPID,
            resolveMainApp: resolveMainApp
        )

        var active = debounce.update(candidates: candidates, now: now)

        // Read AX window title ONLY after a meeting is confirmed (never while idle or unconfirmed).
        if var confirmed = active {
            let titles = windowTitlesProvider(confirmed.pid)
            let selection = MeetingWindowTitlePicker.pick(
                from: titles,
                appName: confirmed.appName,
                bundleIdentifier: confirmed.bundleIdentifier
            )
            confirmed.title = selection?.title
            confirmed.titleEvidence = selection?.evidence
            active = confirmed
        }

        emitIfChangedLocked(active)
        updateTimersLocked(active: active, audioProcesses: audioProcesses, now: now)
    }

    private func updateTimersLocked(active: DetectedMeeting?, audioProcesses: [AudioProcessSignal], now: Date) {
        // 1. Short one-shot confirmation timer ONLY when a candidate has 1 hit waiting for its 2nd hit.
        if active == nil, let delay = debounce.nextConfirmationDelay(now: now) {
            scheduleConfirmationTimerLocked(after: delay)
        } else {
            cancelConfirmationTimerLocked()
        }

        // 2. Bounded 5s assertion/state check ONLY while a meeting is active OR a candidate has active audio.
        let hasAudioActiveCandidate = audioProcesses.contains { process in
            if process.isRunningInput && MeetingSignalMatcher.isCandidateAudioBundle(process.bundleIdentifier) {
                return true
            }
            if process.isRunningOutput && MeetingSignalMatcher.isDedicatedMeetingAudioBundle(process.bundleIdentifier) {
                return true
            }
            return false
        }

        if active != nil || hasAudioActiveCandidate || isRecordingActive {
            ensureBoundedPollTimerLocked()
        } else {
            cancelBoundedPollTimerLocked()
        }
    }

    private func scheduleConfirmationTimerLocked(after delay: TimeInterval) {
        cancelConfirmationTimerLocked()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + delay, leeway: .milliseconds(100))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.cancelConfirmationTimerLocked()
            self.evaluateLocked()
        }
        confirmationTimer = timer
        timer.activate()
    }

    private func cancelConfirmationTimerLocked() {
        confirmationTimer?.cancel()
        confirmationTimer = nil
    }

    private func ensureBoundedPollTimerLocked() {
        guard boundedPollTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + boundedPollInterval, repeating: boundedPollInterval, leeway: .milliseconds(250))
        timer.setEventHandler { [weak self] in
            self?.evaluateLocked()
        }
        boundedPollTimer = timer
        timer.activate()
    }

    private func cancelBoundedPollTimerLocked() {
        boundedPollTimer?.cancel()
        boundedPollTimer = nil
    }

    private func emitIfChangedLocked(_ next: DetectedMeeting?) {
        stateLock.withLock { state in
            if state.availability.isAvailable {
                state.activeMeeting = next
            }
        }
        guard !Self.meaningfullyEqual(lastEmitted, next) else { return }
        lastEmitted = next
        if let next {
            log.notice("Meeting detected: \(next.appName, privacy: .public) (\(next.bundleIdentifier, privacy: .public), pid=\(next.pid), signal=\(next.signal, privacy: .public))")
        } else {
            log.notice("Meeting ended")
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.callbackLock.lock()
            let handler = self._onChange
            self.callbackLock.unlock()
            handler?(next)
        }
    }

    static func meaningfullyEqual(_ lhs: DetectedMeeting?, _ rhs: DetectedMeeting?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil):
            return true
        case let (a?, b?):
            return a.appName == b.appName
                && a.bundleIdentifier == b.bundleIdentifier
                && a.pid == b.pid
                && a.signal == b.signal
                && a.title == b.title
                && a.titleEvidence == b.titleEvidence
        default:
            return false
        }
    }

    // MARK: - NSWorkspace Observers

    private func installWorkspaceObserversLocked() {
        let center = NSWorkspace.shared.notificationCenter

        let launchObs = center.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            queue: nil
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let bundleID = app?.bundleIdentifier ?? ""
            guard MeetingSignalMatcher.isWatchedWorkspaceBundle(bundleID) else { return }
            self?.queue.async { [weak self] in
                guard let self, self.isRunning else { return }
                self.refreshAudioProcessListenersLocked()
                self.evaluateLocked()
            }
        }

        let termObs = center.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: nil
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let pid = app?.processIdentifier
            let bundleID = app?.bundleIdentifier
            self?.queue.async { [weak self] in
                guard let self, self.isRunning else { return }
                let matchesActive = (pid != nil && self.lastEmitted?.pid == pid)
                    || (bundleID != nil && self.lastEmitted?.bundleIdentifier == bundleID)
                let watched = bundleID.map { MeetingSignalMatcher.isWatchedWorkspaceBundle($0) } ?? false
                guard matchesActive || watched || self.debounce.hasPendingUnconfirmed else { return }
                self.debounce.invalidate(pid: pid, bundleIdentifier: bundleID)
                self.refreshAudioProcessListenersLocked()
                self.evaluateLocked()
            }
        }

        let wakeObs = center.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.queue.async { [weak self] in
                guard let self, self.isRunning else { return }
                self.reinstallCoreAudioListenersLocked()
                self.evaluateLocked()
            }
        }

        workspaceObservers = [launchObs, termObs, wakeObs]
    }

    private func removeWorkspaceObserversLocked() {
        let center = NSWorkspace.shared.notificationCenter
        for observer in workspaceObservers {
            center.removeObserver(observer)
        }
        workspaceObservers.removeAll()
    }

    // MARK: - Core Audio Process Listeners (macOS 14.2+)

    private func reinstallCoreAudioListenersLocked() {
        removeCoreAudioListenersLocked()
        installCoreAudioListenersLocked()
        updateAvailabilityLocked()
    }

    private func installCoreAudioListenersLocked() {
        guard #available(macOS 14.2, *) else { return }
        // 1. Hardware device list changes (plug/unplug AirPods, USB mics, Studio Display).
        var devicesAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let devicesBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self, self.isRunning else { return }
            self.refreshInputDeviceListenersLocked()
            self.evaluateLocked()
        }
        if AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &devicesAddr,
            queue,
            devicesBlock
        ) == noErr {
            devicesListListener = devicesBlock
        }

        // 2. coreaudiod restart recovery: reinstall all listeners automatically.
        var restartAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyServiceRestarted,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let restartBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self, self.isRunning else { return }
            self.reinstallCoreAudioListenersLocked()
            self.evaluateLocked()
        }
        if AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &restartAddr,
            queue,
            restartBlock
        ) == noErr {
            serviceRestartedListener = restartBlock
        }

        // 3. Process object list changes (new audio clients appearing/disappearing).
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self, self.isRunning else { return }
            self.refreshAudioProcessListenersLocked()
            self.evaluateLocked()
        }
        let status = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            queue,
            block
        )
        if status == noErr {
            processListListener = block
        } else {
            log.warning("Failed to subscribe to Core Audio process list: \(status)")
        }

        // 4. Per-input-device DeviceIsRunningSomewhere listeners (fires reliably on macOS 14-26
        // whenever any app opens/closes any microphone, unlike kAudioProcessPropertyIsRunningInput).
        refreshInputDeviceListenersLocked()
        refreshAudioProcessListenersLocked()
    }

    private func refreshInputDeviceListenersLocked() {
        let currentDevices = Self.readInputAudioDeviceIDs()
        let currentSet = Set(currentDevices)

        for (deviceID, block) in inputDeviceListeners where !currentSet.contains(deviceID) {
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            _ = AudioObjectRemovePropertyListenerBlock(deviceID, &address, queue, block)
            inputDeviceListeners.removeValue(forKey: deviceID)
        }

        for deviceID in currentDevices where inputDeviceListeners[deviceID] == nil {
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                guard let self, self.isRunning else { return }
                self.evaluateLocked()
            }
            if AudioObjectAddPropertyListenerBlock(deviceID, &address, queue, block) == noErr {
                inputDeviceListeners[deviceID] = block
            }
        }
    }

    private func refreshAudioProcessListenersLocked() {
        guard #available(macOS 14.2, *) else { return }
        let currentObjects = Self.readCandidateAudioProcessObjectIDs()
        let currentSet = Set(currentObjects)

        // Remove listeners for audio objects that disappeared.
        for (objectID, selectorMap) in processListeners where !currentSet.contains(objectID) {
            for (selector, block) in selectorMap {
                var address = AudioObjectPropertyAddress(
                    mSelector: selector,
                    mScope: kAudioObjectPropertyScopeGlobal,
                    mElement: kAudioObjectPropertyElementMain
                )
                _ = AudioObjectRemovePropertyListenerBlock(objectID, &address, queue, block)
            }
            processListeners.removeValue(forKey: objectID)
        }

        // Attach listeners to newly discovered candidate audio objects.
        for objectID in currentObjects where processListeners[objectID] == nil {
            var attached: [AudioObjectPropertySelector: AudioObjectPropertyListenerBlock] = [:]
            let selectors: [AudioObjectPropertySelector] = [
                kAudioProcessPropertyIsRunningInput,
                kAudioProcessPropertyIsRunningOutput,
            ]
            for selector in selectors {
                var address = AudioObjectPropertyAddress(
                    mSelector: selector,
                    mScope: kAudioObjectPropertyScopeGlobal,
                    mElement: kAudioObjectPropertyElementMain
                )
                let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                    guard let self, self.isRunning else { return }
                    self.evaluateLocked()
                }
                if AudioObjectAddPropertyListenerBlock(objectID, &address, queue, block) == noErr {
                    attached[selector] = block
                }
            }
            if !attached.isEmpty {
                processListeners[objectID] = attached
            }
        }
    }

    private func removeCoreAudioListenersLocked() {
        guard #available(macOS 14.2, *) else { return }
        if let block = devicesListListener {
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDevices,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            _ = AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, block)
            devicesListListener = nil
        }

        if let block = serviceRestartedListener {
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyServiceRestarted,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            _ = AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, block)
            serviceRestartedListener = nil
        }

        for (deviceID, block) in inputDeviceListeners {
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            _ = AudioObjectRemovePropertyListenerBlock(deviceID, &address, queue, block)
        }
        inputDeviceListeners.removeAll()

        if let block = processListListener {
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyProcessObjectList,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            _ = AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject),
                &address,
                queue,
                block
            )
            processListListener = nil
        }

        for (objectID, selectorMap) in processListeners {
            for (selector, block) in selectorMap {
                var address = AudioObjectPropertyAddress(
                    mSelector: selector,
                    mScope: kAudioObjectPropertyScopeGlobal,
                    mElement: kAudioObjectPropertyElementMain
                )
                _ = AudioObjectRemovePropertyListenerBlock(objectID, &address, queue, block)
            }
        }
        processListeners.removeAll()
    }

    // MARK: - Live System Readers (Off-Main, Fail-Open)

    static func readSystemAudioProcesses() -> [AudioProcessSignal] {
        guard #available(macOS 14.2, *) else { return [] }
        let ownPID = getpid()
        let ownBundle = Bundle.main.bundleIdentifier
        let objectIDs = readAudioProcessObjectIDs()

        return objectIDs.compactMap { objectID in
            guard let bundleID = cfStringProperty(objectID, selector: kAudioProcessPropertyBundleID),
                  !bundleID.isEmpty else {
                return nil
            }
            if let ownBundle, bundleID == ownBundle { return nil }
            let pid = int32Property(objectID, selector: kAudioProcessPropertyPID) ?? -1
            if pid == ownPID { return nil }
            let runningInput = (uint32Property(objectID, selector: kAudioProcessPropertyIsRunningInput) ?? 0) != 0
            let runningOutput = (uint32Property(objectID, selector: kAudioProcessPropertyIsRunningOutput) ?? 0) != 0
            return AudioProcessSignal(
                bundleIdentifier: bundleID,
                pid: pid,
                isRunningInput: runningInput,
                isRunningOutput: runningOutput
            )
        }
    }

    @available(macOS 14.2, *)
    private static func readCandidateAudioProcessObjectIDs() -> [AudioObjectID] {
        let ownPID = getpid()
        let ownBundle = Bundle.main.bundleIdentifier
        return readAudioProcessObjectIDs().filter { objectID in
            guard let bundleID = cfStringProperty(objectID, selector: kAudioProcessPropertyBundleID),
                  !bundleID.isEmpty else {
                return false
            }
            if let ownBundle, bundleID == ownBundle { return false }
            if let pid = int32Property(objectID, selector: kAudioProcessPropertyPID), pid == ownPID { return false }
            return MeetingSignalMatcher.isCandidateAudioBundle(bundleID)
        }
    }

    private static func readInputAudioDeviceIDs() -> [AudioObjectID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &dataSize
        ) == noErr, dataSize > 0 else {
            return []
        }
        let stride = MemoryLayout<AudioObjectID>.size
        let count = Int(dataSize) / stride
        guard count > 0 else { return [] }

        var deviceIDs = [AudioObjectID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &dataSize,
            &deviceIDs
        ) == noErr else {
            return []
        }

        let actualCount = min(count, Int(dataSize) / stride)
        return deviceIDs.prefix(actualCount).filter { deviceID in
            var streamAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyStreams,
                mScope: kAudioDevicePropertyScopeInput,
                mElement: kAudioObjectPropertyElementMain
            )
            var streamSize: UInt32 = 0
            return AudioObjectGetPropertyDataSize(deviceID, &streamAddr, 0, nil, &streamSize) == noErr && streamSize > 0
        }
    }

    @available(macOS 14.2, *)
    private static func readAudioProcessObjectIDs() -> [AudioObjectID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &dataSize
        ) == noErr, dataSize > 0 else {
            return []
        }

        let stride = MemoryLayout<AudioObjectID>.size
        guard stride > 0 else { return [] }
        let count = Int(dataSize) / stride
        guard count > 0 else { return [] }

        var objectIDs = [AudioObjectID](repeating: 0, count: count)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &dataSize,
            &objectIDs
        )
        guard status == noErr else { return [] }
        let actualCount = min(count, Int(dataSize) / stride)
        return Array(objectIDs.prefix(actualCount))
    }

    private static func cfStringProperty(_ objectID: AudioObjectID, selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: Unmanaged<CFString>?
        var dataSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = withUnsafeMutablePointer(to: &value) { ptr in
            AudioObjectGetPropertyData(objectID, &address, 0, nil, &dataSize, ptr)
        }
        guard status == noErr, let unmanaged = value else { return nil }
        return unmanaged.takeRetainedValue() as String
    }

    private static func uint32Property(_ objectID: AudioObjectID, selector: AudioObjectPropertySelector) -> UInt32? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: UInt32 = 0
        var dataSize = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(objectID, &address, 0, nil, &dataSize, &value) == noErr else {
            return nil
        }
        return value
    }

    private static func int32Property(_ objectID: AudioObjectID, selector: AudioObjectPropertySelector) -> Int32? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: Int32 = 0
        var dataSize = UInt32(MemoryLayout<Int32>.size)
        guard AudioObjectGetPropertyData(objectID, &address, 0, nil, &dataSize, &value) == noErr else {
            return nil
        }
        return value
    }

    static func readSystemPowerAssertions() -> [PowerAssertionSignal] {
        var unmanagedDict: Unmanaged<CFDictionary>?
        let status = IOPMCopyAssertionsByProcess(&unmanagedDict)
        guard status == kIOReturnSuccess, let raw = unmanagedDict else { return [] }

        return powerAssertions(from: raw.takeRetainedValue())
    }

    static func powerAssertions(from cfDict: CFDictionary) -> [PowerAssertionSignal] {
        let count = CFDictionaryGetCount(cfDict)
        guard count > 0 else { return [] }

        let keys = UnsafeMutablePointer<UnsafeRawPointer?>.allocate(capacity: count)
        let values = UnsafeMutablePointer<UnsafeRawPointer?>.allocate(capacity: count)
        defer {
            keys.deallocate()
            values.deallocate()
        }
        CFDictionaryGetKeysAndValues(cfDict, keys, values)

        let ownPID = getpid()
        var results: [PowerAssertionSignal] = []
        for index in 0 ..< count {
            guard let keyPtr = keys[index], let valPtr = values[index] else { continue }
            let keyObj = Unmanaged<AnyObject>.fromOpaque(keyPtr).takeUnretainedValue()
            let valObj = Unmanaged<AnyObject>.fromOpaque(valPtr).takeUnretainedValue()

            let pid: Int32
            if let number = keyObj as? NSNumber {
                pid = number.int32Value
            } else if let intVal = keyObj as? Int32 {
                pid = intVal
            } else {
                continue
            }
            if pid == ownPID { continue }

            guard let assertions = valObj as? [[String: Any]] else { continue }
            for item in assertions {
                guard let processName = item["Process Name"] as? String else { continue }
                let assertName = item["AssertName"] as? String ?? ""
                let assertType = item["AssertType"] as? String ?? ""
                results.append(PowerAssertionSignal(
                    pid: pid,
                    processName: processName,
                    assertName: assertName,
                    assertType: assertType
                ))
            }
        }
        return results
    }

    static func readAXWindowTitles(pid: Int32) -> [String] {
        guard pid > 0, AXIsProcessTrusted() else { return [] }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 1.0)

        var rawWindows: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &rawWindows) == .success,
              let windowsRef = rawWindows,
              CFGetTypeID(windowsRef) == CFArrayGetTypeID() else {
            return []
        }

        let cfArray = unsafeBitCast(windowsRef, to: CFArray.self)
        let total = min(CFArrayGetCount(cfArray), 20)
        guard total > 0 else { return [] }

        let deadline = Date().addingTimeInterval(1.5)
        let axTypeID = AXUIElementGetTypeID()
        var titles: [String] = []

        for index in 0 ..< total {
            if Date() >= deadline { break }
            guard let ptr = CFArrayGetValueAtIndex(cfArray, index) else { continue }
            let item = Unmanaged<AnyObject>.fromOpaque(ptr).takeUnretainedValue()
            guard CFGetTypeID(item) == axTypeID else { continue }
            let window = unsafeBitCast(item, to: AXUIElement.self)

            var rawTitle: CFTypeRef?
            if AXUIElementCopyAttributeValue(window, kAXTitleAttribute as CFString, &rawTitle) == .success,
               let title = rawTitle as? String {
                let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    titles.append(trimmed)
                }
            }
        }
        return titles
    }

    static func isSafariRunning() -> Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Safari").isEmpty
    }

    static func systemResolveByPID(_ pid: Int32) -> ResolvedAppIdentity? {
        guard pid > 0, let app = NSRunningApplication(processIdentifier: pid),
              let bundleID = app.bundleIdentifier, !bundleID.isEmpty else {
            return nil
        }
        return ResolvedAppIdentity(bundleIdentifier: bundleID, pid: app.processIdentifier, appName: app.localizedName)
    }

    static func systemResolveMainApp(_ bundleIdentifiers: [String]) -> ResolvedAppIdentity? {
        for bundleID in bundleIdentifiers {
            if let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first(where: { !$0.isTerminated }) {
                return ResolvedAppIdentity(
                    bundleIdentifier: app.bundleIdentifier ?? bundleID,
                    pid: app.processIdentifier,
                    appName: app.localizedName
                )
            }
        }
        return nil
    }
}
