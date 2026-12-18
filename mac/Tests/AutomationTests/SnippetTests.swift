import XCTest
@testable import Automation

final class SnippetTests: XCTestCase {
    private let items = Snippets.dates + Snippets.commits + Snippets.symbols + Snippets.coding

    func testEveryTrigger() {
        let all = items + Snippets.formLabels.map { Snippet($0.0, $0.1, "fixture") }
        XCTAssertEqual(Set(all.map(\.trigger)).count, all.count)
        for item in all {
            var matcher = TriggerMatcher(all)
            XCTAssertEqual(item.trigger.compactMap { matcher.feed($0)?.trigger }, [item.trigger])
            var other = TriggerMatcher(all)
            XCTAssertEqual(("x" + item.trigger).compactMap { other.feed($0)?.trigger }, item.boundary ? [] : [item.trigger])
        }
    }

    func testCaseAndOverlaps() {
        var matcher = TriggerMatcher(items)
        let string = ";ccF ;ccf ;DD ;dd ;shipr ;ccW ;ccw"
        XCTAssertEqual(string.compactMap { matcher.feed($0)?.text }, [
            "🎉 ", "🚀 ", "%ICUDateTime%yyyy-MM-dd EEE%", "%ICUDateTime%yyyy-MM-dd%", "🚢🏃‍➡️", "⚠️ ", "🚧 "
        ])
        _ = ";sh".map { matcher.feed($0) }
        matcher.reset()
        XCTAssertTrue("ipr".compactMap { matcher.feed($0) }.isEmpty)
    }

    func testDateRenderingAndPrivacy() {
        let date = Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 14, hour: 9, minute: 5))!
        XCTAssertEqual(Snippets.dates.map { $0.expanded(at: date) }, [
            "2026-12-14 09:05", "2026-12-14", "2026-12-14 Mon", "Mon Dec 14",
            "09:05", "W51: ", "[09:05] ", "[2026-12-14 09:05 Mon] "
        ])
        let rows = Snippets.sections(formKeys: Set(Snippets.formLabels.map(\.0))).first { $0.title == "Form fills" }?.rows
        XCTAssertEqual(rows?.count, 5)
        XCTAssertTrue(rows?.allSatisfy { $0.detail.isEmpty } == true)
    }
}

extension SnippetTests {
    func testReloadAfterReplacementInvalidEditAndDeletion() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let coding = dir.appending(path: "Coding.json")
        let forms = dir.appending(path: "Forms.json")
        var state = PersonalSnippets()
        func reload() { state = .load(from: dir, previous: state, includeForms: true) }
        try Data(#"[{"trigger":"abc","name":"Test","text":"one"}]"#.utf8).write(to: coding)
        try Data(#"{"eemm":"first"}"#.utf8).write(to: forms)
        reload()
        XCTAssertEqual(state.coding.first?.text, "one")
        XCTAssertEqual(state.forms.first?.text, "first")
        try Data("[".utf8).write(to: coding)
        try Data(#"{"eemm":"second"}"#.utf8).write(to: forms, options: .atomic)
        reload()
        XCTAssertEqual(state.coding.first?.text, "one")
        XCTAssertEqual(state.forms.first?.text, "second")
        try Data(#"[{"trigger":"abc","name":"Test","text":"two"}]"#.utf8).write(to: coding, options: .atomic)
        try FileManager.default.removeItem(at: forms)
        reload()
        XCTAssertEqual(state.coding.first?.text, "two")
        XCTAssertTrue(state.forms.isEmpty)
    }
}
