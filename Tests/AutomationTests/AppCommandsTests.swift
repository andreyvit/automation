import AppKit
import XCTest
@testable import Automation

final class AppCommandsTests: XCTestCase {
    private let music: CGEventFlags = [.maskControl, .maskAlternate, .maskCommand]

    func testGlobalMusicBindings() {
        let expected: [Int: AppCommands.Action] = [
            37: .shortcut("Apple Music Favorite"), 2: .shortcut("Apple Music Dislike"),
            45: .shortcut("Apple Music Neutral"), 35: .nowPlaying
        ]
        for key in 0..<128 {
            XCTAssertEqual(AppCommands.action(key: key, flags: music, bundle: nil), expected[key])
            XCTAssertEqual(AppCommands.action(key: key, flags: music.union(.maskAlphaShift),
                                              bundle: "com.workflowy.desktop"), expected[key])
            XCTAssertNil(AppCommands.action(key: key, flags: music.union(.maskShift), bundle: nil))
        }
    }

    func testWorkflowyKeysAndScope() {
        let arrows: CGEventFlags = [.maskCommand, .maskSecondaryFn, .maskNumericPad]
        let expected: [Int: AppCommands.Action] = [
            2: .keystroke(36, .maskCommand), 1: .keystroke(25, [.maskAlternate, .maskCommand]),
            7: .keystroke(51, [.maskCommand, .maskShift]), 14: .keystroke(125, arrows),
            8: .keystroke(126, arrows)
        ]
        let bundle = "com.workflowy.desktop"
        for key in 0..<128 {
            let action = AppCommands.action(key: key, flags: .maskControl, bundle: bundle)
            XCTAssertEqual(action, expected[key])
            if case .keystroke(let code, let flags) = action {
                XCTAssertNil(AppCommands.action(key: Int(code), flags: flags, bundle: bundle))
            }
            for other in [nil, "com.vivaldi.Vivaldi", "com.webcatalog.juli.workflowy", Keyboard.bundle] {
                XCTAssertNil(AppCommands.action(key: key, flags: .maskControl, bundle: other))
            }
            for extra in [CGEventFlags.maskCommand, .maskShift, .maskAlternate, .maskSecondaryFn] {
                XCTAssertNil(AppCommands.action(key: key, flags: extra.union(.maskControl), bundle: bundle))
            }
        }
    }

    func testMetadataScriptCompilesWithoutRunning() throws {
        let script = try XCTUnwrap(NSAppleScript(source: AppCommands.metadataScript))
        var error: NSDictionary?
        let compiled = script.compileAndReturnError(&error)
        XCTAssertTrue(compiled, String(describing: error))
    }

    func testCatalog() {
        XCTAssertEqual(AppCommands.sections.map(\.title), ["Apple Music", "Workflowy"])
        XCTAssertEqual(AppCommands.sections.map { $0.rows.map(\.keys) },
                       [["⌃⌥⌘L", "⌃⌥⌘D", "⌃⌥⌘N", "⌃⌥⌘P"], ["⌃D", "⌃S", "⌃X", "⌃E", "⌃C"]])
    }
}
