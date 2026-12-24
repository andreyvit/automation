import XCTest
@testable import Automation

final class PanelTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_735_689_600) // 2025-01-01 UTC

    private func limits(_ rows: String) throws -> PanelLimits {
        try PanelLimits.decode(Data(#"{"result":{"structuredContent":{"providers":[\#(rows)]}}}"#.utf8))
    }

    func testLayoutAndWeeklyPace() throws {
        let snapshot = try limits("""
        {"id":"codex","state":"ok","observed_at":"2025-01-01T03:59:59.123456+04:00",
         "remaining_percent":0,"resets_at":"2025-01-04T12:00:00Z"},
        {"id":"claude","state":"ok","observed_at":"2025-01-01T00:00:00Z",
         "remaining_percent":25,"fable":{"remaining_percent":100,"resets_at":"2025-01-09T00:00:00Z"}},
        {"id":"gemini","state":"ok","observed_at":"2025-01-01T00:00:00Z","remaining_percent":53.7},
        {"id":"grok","state":"ok","observed_at":"2025-01-01T00:00:00Z","remaining_percent":40}
        """)
        XCTAssertEqual(PanelTile.allCases.map(\.rawValue), ["Astra", "Opus", "Neon", "Sol", "Fable", "Grok"])
        let values = PanelTile.allCases.map { snapshot.reading(for: $0, now: now) }
        XCTAssertEqual(values.map { $0?.percent }, [0, 25, 54, 0, 100, 40])
        XCTAssertEqual(values[0]?.pace, 0.5)
        XCTAssertNil(values[1]?.pace)
        XCTAssertNil(values[2]?.pace)
        XCTAssertEqual(values[4]?.pace, 1)
    }

    func testFableIsIndependent() throws {
        let snapshot = try limits("""
        {"id":"claude","state":"unavailable","observed_at":"2025-01-01T00:00:00Z",
         "fable":{"remaining_percent":10,"resets_at":"2025-01-02T00:00:00Z"}}
        """)
        XCTAssertEqual(snapshot.reading(for: .fable, now: now)?.percent, 10)
        XCTAssertNil(snapshot.reading(for: .opus, now: now))
        let shared = try limits("""
        {"id":"claude","state":"ok","observed_at":"2025-01-01T00:00:00Z","remaining_percent":75}
        """)
        XCTAssertNil(shared.reading(for: .fable, now: now))
    }

    func testUnavailableData() throws {
        let snapshot = try limits("""
        {"id":"codex","state":"stale","observed_at":"2025-01-01T00:00:00Z","remaining_percent":75},
        {"id":"grok","state":"ok","observed_at":"2024-12-31T23:49:59Z","remaining_percent":30},
        {"id":"gemini","state":"ok","observed_at":"2025-01-01T00:00:00Z",
         "remaining_percent":42,"resets_at":"2025-01-01T00:00:00Z"}
        """)
        for tile in PanelTile.allCases {
            XCTAssertNil(snapshot.reading(for: tile, now: now))
        }
    }

    @MainActor func testImmediateFallback() async {
        let panels = Panels()
        var indices = [Int]()
        panels.start { image, index in
            XCTAssertTrue(Thread.isMainThread)
            XCTAssertEqual(image.width, 60)
            XCTAssertEqual(image.height, 60)
            indices.append(index)
        }
        panels.stop()
        await Task.yield()
        XCTAssertEqual(indices, Array(0..<6))
    }
}
