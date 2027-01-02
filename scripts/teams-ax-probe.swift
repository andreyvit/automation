#!/usr/bin/env swift
// Read-only Teams accessibility tree. Show structure only. Never print window titles,
// page content, AX values, identifiers or URLs. Does not enable Chrome accessibility.
//
//   swift scripts/teams-ax-probe.swift                # one snapshot
//   swift scripts/teams-ax-probe.swift --seconds 30   # repeat until the deadline

import AppKit
import ApplicationServices
import Foundation

// Keep this standalone script in sync with MeetingWindowTitlePicker. Only inspect
// a Teams page itself, never search results or another tab mentioning Teams.
func isTeamsChromeWindow(_ title: String) -> Bool {
    var text = title.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    let browser = #" [-–—] Google Chrome(?: [-–—] (?:(?! [-–—] ).)+)?$"#
    if let suffix = text.range(of: browser, options: .regularExpression) {
        text.removeSubrange(suffix)
    }
    let status = #" [-–—] (?:Camera and microphone recording|Camera recording|Microphone recording|High memory usage [-–—] \d+(?:[.,]\d+)? [A-Za-z]+|Memory Saver|Audio playing|Audio muted|Tab content shared|Desktop content shared|Video playing in picture-in-picture mode|Pinned|Split view|Split tab)$"#
    let group = #" [-–—] Part of group [^|]+$"#
    let unrelatedPage = #" [-–—|] (?:gmail|google docs|github|google search)$"#
    while let suffix = text.range(of: status, options: .regularExpression)
            ?? text.range(of: group, options: .regularExpression) {
        guard text.range(of: unrelatedPage, options: [.regularExpression, .caseInsensitive]) == nil else { return false }
        text.removeSubrange(suffix)
    }
    let idleTeams = #"^(?:\(\d+\) )?(?:calls|chat|calendar|activity|teams|files)(?: \| .+)? \| microsoft teams$"#
    guard text.lowercased().range(of: idleTeams, options: .regularExpression) == nil else { return false }
    return text == "Microsoft Teams" || text.hasSuffix(" | Microsoft Teams")
}

struct Probe {
    let deadline: ContinuousClock.Instant
    let maxNodes = 3000
    let maxDepth = 24
    var visited = 0
    var webAreas = 0
    var emptyWebAreas = 0
    var unreadableWebAreas = 0
    var reachedDepthLimit = false

    private var withinBudget: Bool { .now < deadline && visited < maxNodes }

    private func copyAttr(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        guard ContinuousClock.now < deadline else { return nil }
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }

    private func targetWindow() -> (window: AXUIElement, chrome: Bool)? {
        for bundle in ["com.google.Chrome", "com.microsoft.teams2", "com.microsoft.teams"] {
            let chrome = bundle == "com.google.Chrome"
            for app in NSRunningApplication.runningApplications(withBundleIdentifier: bundle) where !app.isTerminated {
                let element = AXUIElementCreateApplication(app.processIdentifier)
                guard let windows = copyAttr(element, kAXWindowsAttribute) as? [AXUIElement] else { continue }
                for window in windows {
                    guard withinBudget else { return nil }
                    if !chrome { return (window, false) }
                    let title = copyAttr(window, kAXTitleAttribute) as? String
                    if let title, isTeamsChromeWindow(title) {
                        return (window, true)
                    }
                }
            }
        }
        return nil
    }

    private mutating func walk(_ element: AXUIElement, depth: Int) {
        guard withinBudget else { return }
        visited += 1
        let role = copyAttr(element, kAXRoleAttribute) as? String ?? "?"
        // Only standard role tokens go to stdout, even for custom web controls.
        let label = role.hasPrefix("AX") && role.count <= 48 && role.allSatisfy({ $0.isASCII && $0.isLetter })
            ? role : "?"
        let children = copyAttr(element, kAXChildrenAttribute) as? [AXUIElement]
        let indent = String(repeating: "  ", count: depth)
        print("\(indent)\(label) children=\(children.map { String($0.count) } ?? "?")")
        if role == "AXWebArea" {
            webAreas += 1
            if children == nil { unreadableWebAreas += 1 }
            if children?.isEmpty == true { emptyWebAreas += 1 }
        }
        guard let children, !children.isEmpty else { return }
        guard depth < maxDepth else { reachedDepthLimit = true; return }
        for child in children {
            if !withinBudget { break }
            walk(child, depth: depth + 1)
        }
    }

    mutating func dump() {
        guard let target = targetWindow() else {
            print(withinBudget ? "No matching Teams window accessible." : "Window search timed out.")
            return
        }
        print(target.chrome ? "Teams in Chrome" : "Native Teams")
        walk(target.window, depth: 0)
        print("Nodes: \(visited), AXWebArea: \(webAreas), empty AXWebArea: \(emptyWebAreas)")
        if unreadableWebAreas > 0 { print("AXWebArea children unavailable: \(unreadableWebAreas)") }
        if !withinBudget || reachedDepthLimit { print("Partial tree (time, node or depth limit).") }
        if target.chrome && webAreas == emptyWebAreas + unreadableWebAreas {
            print("No populated AXWebArea found. Chrome web accessibility may be off.")
        }
    }
}

#if TEST_TEAMS_WINDOW_MATCHER
for title in CommandLine.arguments.dropFirst() { print(isTeamsChromeWindow(title)) }
#else
let args = Array(CommandLine.arguments.dropFirst())
let end: ContinuousClock.Instant?
if args.isEmpty {
    end = nil
} else if args.count == 2, args[0] == "--seconds", let seconds = Int(args[1]), seconds > 0 {
    end = .now + .seconds(seconds)
} else {
    fputs("Usage: teams-ax-probe.swift [--seconds N]\n", stderr)
    exit(2)
}

guard AXIsProcessTrusted() else {
    fputs("Accessibility permission is missing for this terminal or host.\n", stderr)
    exit(1)
}
guard AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.5) == .success else {
    fputs("Could not set the AX messaging timeout.\n", stderr)
    exit(1)
}
repeat {
    let limit = ContinuousClock.now + .seconds(3)
    var probe = Probe(deadline: min(limit, end ?? limit))
    probe.dump()
    guard let end, ContinuousClock.now + .seconds(1) < end else { break }
    Thread.sleep(forTimeInterval: 1)
} while true
#endif
