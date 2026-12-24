#!/usr/bin/env swift
// Read-only side experiment to inspect Zoom's live Accessibility tree and AXObserver notifications
// during an active call, without touching or restarting Automation.app.
//
// Usage:
//   swift scripts/zoom-ax-probe.swift            # 45s observation (default)
//   swift scripts/zoom-ax-probe.swift --seconds 90

import AppKit
import ApplicationServices
import Foundation

func copyAttr(_ el: AXUIElement, _ name: String) -> CFTypeRef? {
    var val: CFTypeRef?
    guard AXUIElementCopyAttributeValue(el, name as CFString, &val) == .success else { return nil }
    return val
}

func copyAttrNames(_ el: AXUIElement) -> [String] {
    var names: CFArray?
    guard AXUIElementCopyAttributeNames(el, &names) == .success, let arr = names as? [String] else { return [] }
    return arr
}

func copyElements(_ el: AXUIElement, _ name: String) -> [AXUIElement] {
    guard let raw = copyAttr(el, name), CFGetTypeID(raw) == CFArrayGetTypeID() else { return [] }
    let arr = unsafeBitCast(raw, to: CFArray.self)
    var out: [AXUIElement] = []
    let axType = AXUIElementGetTypeID()
    for i in 0 ..< CFArrayGetCount(arr) {
        guard let ptr = CFArrayGetValueAtIndex(arr, i) else { continue }
        let obj = Unmanaged<AnyObject>.fromOpaque(ptr).takeUnretainedValue()
        if CFGetTypeID(obj) == axType { out.append(unsafeBitCast(obj, to: AXUIElement.self)) }
    }
    return out
}

func describeValue(_ raw: CFTypeRef?) -> String {
    guard let raw else { return "<nil>" }
    if let s = raw as? String { return "\"\(s.replacingOccurrences(of: "\n", with: " "))\"" }
    if let b = raw as? Bool { return b ? "true" : "false" }
    if let n = raw as? NSNumber { return n.stringValue }
    if CFGetTypeID(raw) == AXValueGetTypeID() {
        let axVal = unsafeBitCast(raw, to: AXValue.self)
        switch AXValueGetType(axVal) {
        case .cgPoint:
            var p = CGPoint.zero; AXValueGetValue(axVal, .cgPoint, &p)
            return "(\(Int(p.x)),\(Int(p.y)))"
        case .cgSize:
            var s = CGSize.zero; AXValueGetValue(axVal, .cgSize, &s)
            return "\(Int(s.width))x\(Int(s.height))"
        case .cgRect:
            var r = CGRect.zero; AXValueGetValue(axVal, .cgRect, &r)
            return "(\(Int(r.origin.x)),\(Int(r.origin.y)) \(Int(r.size.width))x\(Int(r.size.height)))"
        default:
            return "<AXValue>"
        }
    }
    if CFGetTypeID(raw) == CFArrayGetTypeID() {
        return "<Array count=\(CFArrayGetCount(unsafeBitCast(raw, to: CFArray.self)))>"
    }
    return "<\(CFCopyTypeIDDescription(CFGetTypeID(raw)) as String? ?? "CFType")>"
}

func dumpTileSnapshot(_ window: AXUIElement, verboseAttrs: Bool) -> [String] {
    var summary: [String] = []
    let children = copyElements(window, kAXChildrenAttribute)
    let skipAttrs: Set<String> = ["AXParent", "AXChildren", "AXWindow", "AXTopLevelUIElement", "AXVisibleChildren"]
    for (idx, child) in children.enumerated() {
        let role = copyAttr(child, kAXRoleAttribute) as? String ?? "?"
        let desc = copyAttr(child, kAXDescriptionAttribute) as? String ?? ""
        let id = copyAttr(child, "AXIdentifier") as? String ?? ""
        guard role == "AXTabGroup" || id == "MeetingTopBarInfoButton" || desc.lowercased().contains("speak") || desc.lowercased().contains("talk") else {
            continue
        }
        var line = "[\(idx)] \(role) id=\(id) desc=\"\(desc)\""
        if let pos = copyAttr(child, kAXPositionAttribute), let sz = copyAttr(child, kAXSizeAttribute) {
            line += " frame=\(describeValue(pos)) \(describeValue(sz))"
        }
        if let sel = copyAttr(child, kAXSelectedAttribute) { line += " sel=\(describeValue(sel))" }
        if let foc = copyAttr(child, kAXFocusedAttribute) { line += " foc=\(describeValue(foc))" }
        if let val = copyAttr(child, kAXValueAttribute) { line += " val=\(describeValue(val))" }
        if let help = copyAttr(child, kAXHelpAttribute) { line += " help=\(describeValue(help))" }
        summary.append(line)

        if verboseAttrs {
            let names = copyAttrNames(child).filter { !skipAttrs.contains($0) }.sorted()
            print("  TILE \(line)")
            for attr in names {
                let v = copyAttr(child, attr)
                if v != nil { print("    .\(attr) = \(describeValue(v))") }
            }
            for (cIdx, grand) in copyElements(child, kAXChildrenAttribute).enumerated() {
                let gRole = copyAttr(grand, kAXRoleAttribute) as? String ?? "?"
                let gDesc = copyAttr(grand, kAXDescriptionAttribute) as? String ?? ""
                let gTitle = copyAttr(grand, kAXTitleAttribute) as? String ?? ""
                print("    child[\(cIdx)] \(gRole) title=\"\(gTitle)\" desc=\"\(gDesc)\" attrs=\(copyAttrNames(grand).filter { !skipAttrs.contains($0) }.sorted().joined(separator: ","))")
            }
        }
    }
    return summary
}

var durationSeconds = 45
let args = CommandLine.arguments
if let idx = args.firstIndex(of: "--seconds"), idx + 1 < args.count, let parsed = Int(args[idx + 1]), parsed > 0 {
    durationSeconds = parsed
}

guard AXIsProcessTrusted() else {
    fputs("ERROR: Accessibility permission not granted to this terminal/host.\n", stderr)
    exit(1)
}

guard let zoom = NSRunningApplication.runningApplications(withBundleIdentifier: "us.zoom.xos").first(where: { !$0.isTerminated }) else {
    fputs("Zoom (us.zoom.xos) is not running.\n", stderr)
    exit(1)
}

let pid = zoom.processIdentifier
let appEl = AXUIElementCreateApplication(pid)
AXUIElementSetMessagingTimeout(appEl, 1.0)
let windows = copyElements(appEl, kAXWindowsAttribute)
guard let meetingWindow = windows.first(where: {
    let t = (copyAttr($0, kAXTitleAttribute) as? String ?? "").lowercased()
    return t.contains("zoom meeting") || t.contains("zoom webinar")
}) ?? windows.first else {
    fputs("No Zoom Meeting window found (pid=\(pid), windows=\(windows.count)).\n", stderr)
    exit(1)
}

let winTitle = copyAttr(meetingWindow, kAXTitleAttribute) as? String ?? "<untitled>"
print("=== Zoom AX Active-Speaker Probe (pid=\(pid), window=\"\(winTitle)\", duration=\(durationSeconds)s) ===")
print("--- Initial full tile attribute dump ---")
var lastSummary = dumpTileSnapshot(meetingWindow, verboseAttrs: true)
print("--- Subscribing to AXObserver notifications + 1s tile diff ---")

let startTime = Date()
func stamp() -> String { String(format: "+%05.1fs", Date().timeIntervalSince(startTime)) }

var observer: AXObserver?
let createStatus = AXObserverCreate(pid, { _, element, notification, _ in
    let role = copyAttr(element, kAXRoleAttribute) as? String ?? "?"
    let title = copyAttr(element, kAXTitleAttribute) as? String ?? ""
    let desc = copyAttr(element, kAXDescriptionAttribute) as? String ?? ""
    let val = describeValue(copyAttr(element, kAXValueAttribute))
    print("[\(stamp())] NOTIFY \(notification as String) role=\(role) title=\"\(title)\" desc=\"\(desc)\" val=\(val)")
    fflush(stdout)
}, &observer)

let notifications: [String] = [
    kAXFocusedUIElementChangedNotification,
    kAXValueChangedNotification,
    kAXTitleChangedNotification,
    kAXSelectedChildrenChangedNotification,
    kAXLayoutChangedNotification,
    kAXUIElementDestroyedNotification,
    kAXCreatedNotification,
    "AXAnnouncementRequested",
    "AXLiveRegionChanged",
]

if createStatus == .success, let obs = observer {
    CFRunLoopAddSource(CFRunLoopGetCurrent(), AXObserverGetRunLoopSource(obs), .defaultMode)
    for note in notifications {
        let sApp = AXObserverAddNotification(obs, appEl, note as CFString, nil)
        let sWin = AXObserverAddNotification(obs, meetingWindow, note as CFString, nil)
        print("  subscribed \(note): app=\(sApp.rawValue) win=\(sWin.rawValue)")
    }
} else {
    print("WARNING: AXObserverCreate failed with status \(createStatus.rawValue)")
}
fflush(stdout)

let pollTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { _ in
    let current = dumpTileSnapshot(meetingWindow, verboseAttrs: false)
    if current != lastSummary {
        print("[\(stamp())] TILE DIFF (\(current.count) tiles):")
        for line in current { print("  \(line)") }
        lastSummary = current
        fflush(stdout)
    }
}

let stopDate = Date().addingTimeInterval(TimeInterval(durationSeconds))
RunLoop.current.run(until: stopDate)
pollTimer.invalidate()
print("=== Probe complete ===")
