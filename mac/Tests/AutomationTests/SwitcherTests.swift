import XCTest
@testable import Automation

final class SwitcherTests: XCTestCase {
    func testGlobalKeys() {
        XCTAssertEqual(AppShortcut.all.count, 26)
        for app in AppShortcut.all {
            XCTAssertEqual(AppShortcut.match(app.key, app.modifiers.union(.maskAlphaShift))?.name, app.name)
            XCTAssertNil(AppShortcut.match(app.key, app.modifiers.union(.maskCommand)))
            XCTAssertNil(Keyboard.command(app.key, app.modifiers))
        }
        XCTAssertEqual(AppShortcut.all.filter(\.switchBack).map(\.name), ["cmux", "Safari"])
        XCTAssertEqual(AppShortcut.all.filter(\.reopen).map(\.name), ["1Password", "Unforgetful", "WorkFlowy"])
        XCTAssertEqual(AppShortcut.all.filter(\.allWindows).map(\.name), ["1Password", "cmux", "WorkFlowy"])
    }

    func testCatalog() {
        let sections = ShortcutCatalog.sections
        XCTAssertEqual(sections.prefix(8).map { $0.rows.count }, [26, 7, 6, 4, 2, 12, 4, 5])
        let keys = sections.prefix(5).flatMap { $0.rows.map(\.keys) }
        XCTAssertEqual(Set(keys).count, 45)
        XCTAssertFalse(keys.contains { $0.contains("?") })
        XCTAssertEqual(sections[0].rows.first { $0.name == "T3 Code" }?.keys, "⌥J")
        XCTAssertEqual(sections[0].rows.first { $0.name == "ChatGPT" }?.keys, "⌃⌥J")
    }
}
