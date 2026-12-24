import XCTest
@testable import Automation

final class SkillSyncTests: XCTestCase {
    private let fm = FileManager.default
    private let home = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
    private var sync: SkillSync!
    private let destinations = [".agents/skills/", ".claude/skills/"]

    override func setUpWithError() throws {
        try mkdir("env")
        sync = SkillSync(home: home)
    }

    override func tearDownWithError() throws {
        sync.stop()
        try fm.removeItem(at: home)
    }

    private func url(_ path: String) -> URL { home.appending(path: path) }
    private func mkdir(_ path: String) throws {
        try fm.createDirectory(at: url(path), withIntermediateDirectories: true)
    }
    private func skill(_ path: String) throws {
        try mkdir(path)
        try Data("fixture".utf8).write(to: url(path + "/SKILL.md"))
    }
    private func link(_ path: String, _ target: String) throws {
        try fm.createSymbolicLink(atPath: url(path).path, withDestinationPath: target)
    }
    private func target(_ path: String) -> String? {
        try? fm.destinationOfSymbolicLink(atPath: url(path).path)
    }
    private func expect(_ name: String, _ source: String?, file: StaticString = #filePath, line: UInt = #line) {
        let deadline = Date().addingTimeInterval(4)
        let expected = source.map { url($0).path }
        while Date() < deadline {
            if destinations.allSatisfy({ target($0 + name) == expected }) { return }
            Thread.sleep(forTimeInterval: 0.04)
        }
        XCTFail("Expected \(name) -> \(expected ?? "absent"), saw \(destinations.map { target($0 + name) })", file: file, line: line)
    }

    func testLiveEvents() throws {
        try skill("env/skills/first")
        sync.start()
        expect("first", "env/skills/first")
        try mkdir("env/skills.d")
        try link("env/skills.d/b", "../../external")
        try mkdir("external/test")
        try skill("external/test")
        expect("test", "env/skills.d/b/test")
        try fm.moveItem(at: url("external/test"), to: url("external/new"))
        expect("new", "env/skills.d/b/new")
        expect("test", nil)
        try skill("env/skills/new")
        expect("new", "env/skills/new")
        try fm.removeItem(at: url("env/skills/new/SKILL.md"))
        expect("new", "env/skills.d/b/new")
        try skill("other/new")
        try link("env/skills.d/a", "../../other")
        expect("new", "env/skills.d/a/new")
        try fm.removeItem(at: url("env/skills.d"))
        expect("new", nil)
        try fm.removeItem(at: url("env/skills"))
        expect("first", nil)
        try skill("env/skills/back")
        expect("back", "env/skills/back")
    }

    func testMissingTargetAndLateManifest() throws {
        try mkdir("env/skills.d")
        try link("env/skills.d/linked", "../../future")
        try skill("env/skills/ready")
        sync.start()
        expect("ready", "env/skills/ready")
        try mkdir("future/late")
        try skill("future/check")
        expect("check", "env/skills.d/linked/check")
        try skill("future/late")
        expect("late", "env/skills.d/linked/late")
        try mkdir("standalone")
        try link("future/alias", "../standalone")
        try skill("future/barrier")
        expect("barrier", "env/skills.d/linked/barrier")
        try skill("standalone")
        expect("alias", "env/skills.d/linked/alias")
        try fm.removeItem(at: url("future"))
        expect("alias", nil)
        try skill("future/reborn")
        expect("reborn", "env/skills.d/linked/reborn")
    }

    func testPreservesUnrelatedEntriesAndCleansStaleLinksOnStartup() throws {
        for name in ["keep", "file", "dir", "same", "synced", "nested/child", "ready"] {
            try skill("env/skills/" + name)
        }
        for root in destinations {
            try mkdir(root + "dir")
            try mkdir(root + ".trash")
            try Data("keep".utf8).write(to: url(root + "file"))
            try link(root + "keep", "../../unrelated")
            try link(root + "same", "../../env/skills/same")
            try link(root + "gone", url("env/skills.d/removed/gone").path)
        }
        sync.start()
        expect("ready", "env/skills/ready")
        expect("gone", nil)
        for root in destinations {
            XCTAssertEqual(target(root + "same"), "../../env/skills/same")
            XCTAssertEqual(target(root + "keep"), "../../unrelated")
            XCTAssertEqual(try String(contentsOf: url(root + "file"), encoding: .utf8), "keep")
            for name in ["dir", ".trash"] { XCTAssertNoThrow(try fm.contentsOfDirectory(atPath: url(root + name).path)) }
            for name in ["synced", "child", "nested"] { XCTAssertNil(target(root + name)) }
        }
    }
}
