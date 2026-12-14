import AppKit
import XCTest
@testable import Automation

final class AppCommandsTests: XCTestCase {
    private let music: CGEventFlags = [.maskControl, .maskAlternate, .maskCommand]

    func testGlobalMusicBindings() {
        let expected: [Int: AppCommands.Action] = [
            37: .music(.favorite), 2: .music(.dislike),
            45: .music(.neutral), 35: .music(.nowPlaying)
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

    func testMusicScriptsCompileWithoutRunning() throws {
        for command in AppCommands.MusicCommand.allCases {
            let script = try XCTUnwrap(NSAppleScript(source: command.script))
            var error: NSDictionary?
            let compiled = script.compileAndReturnError(&error)
            XCTAssertTrue(compiled, "\(command): \(String(describing: error))")
        }
    }

    func testMusicActionsOnLocalTracks() throws {
        // Borrow Music's vocabulary, but run only the track action on a local record.
        let cases: [(AppCommands.MusicCommand, Bool, Bool, String, String)] = [
            (.favorite, true, false, "Added to favorites", "Already in favorites"),
            (.dislike, false, true, "Disliked", "Already disliked"),
            (.neutral, false, false, "Marked neutral", "Already neutral")
        ]
        for (command, favorite, dislike, changed, unchanged) in cases {
            for wasFavorite in [false, true] {
                for wasDisliked in [false, true] {
                    let script = try XCTUnwrap(NSAppleScript(source: """
                        using terms from application id "com.apple.Music"
                            on applyAction(activeTrack)
                                set trackName to name of activeTrack
                                \(command.trackAction)
                            end applyAction
                            set testTrack to {name:"Test", «class pLov»:\(wasFavorite), disliked:\(wasDisliked)}
                            set feedback to applyAction(testTrack)
                            return feedback & {«class pLov» of testTrack, disliked of testTrack}
                        end using terms from
                        """))
                    var error: NSDictionary?
                    let result = script.executeAndReturnError(&error)
                    XCTAssertNil(error)
                    let alreadySet = wasFavorite == favorite && wasDisliked == dislike
                    XCTAssertEqual(result.atIndex(1)?.stringValue, alreadySet ? unchanged : changed)
                    XCTAssertEqual(result.atIndex(2)?.stringValue, "Test")
                    XCTAssertEqual(result.atIndex(3)?.booleanValue, favorite)
                    XCTAssertEqual(result.atIndex(4)?.booleanValue, dislike)
                }
            }
        }
    }

    func testCatalog() {
        XCTAssertEqual(AppCommands.sections.map(\.title), ["Apple Music", "Workflowy"])
        XCTAssertEqual(AppCommands.sections.map { $0.rows.map(\.keys) },
                       [["⌃⌥⌘L", "⌃⌥⌘D", "⌃⌥⌘N", "⌃⌥⌘P"], ["⌃D", "⌃S", "⌃X", "⌃E", "⌃C"]])
    }
}
