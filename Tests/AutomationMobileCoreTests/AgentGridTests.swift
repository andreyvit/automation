import XCTest
@testable import AutomationMobileCore

final class AgentGridTests: XCTestCase {
    func testStableRowsAndNoHitInOddGap() {
        let grid = AgentGrid(size: CGSize(width: 390, height: 710), count: 7, direct: true)
        XCTAssertEqual(grid.visibleRows, 4)
        XCTAssertEqual(grid.maxStart, 0)
        for index in 0..<8 {
            let point = CGPoint(x: grid.box.midX + (index.isMultiple(of: 2) ? -1 : 1),
                                y: grid.box.minY + 10 + grid.row * (CGFloat(index / 2) + 0.5))
            XCTAssertEqual(grid.hit(point, firstRow: 0), index < 7 ? index : nil)
        }
        XCTAssertNil(grid.hit(.zero, firstRow: 0))
    }

    func testScrollByWholeRowsOnlyAtBoundary() {
        let grid = AgentGrid(size: CGSize(width: 390, height: 230), count: 11, direct: true)
        XCTAssertEqual(grid.visibleRows, 3)
        XCTAssertEqual(grid.start(showing: 5, from: 0), 0)
        XCTAssertEqual(grid.start(showing: 6, from: 0), 1)
        XCTAssertEqual(grid.start(showing: 10, from: 1), 3)
        XCTAssertEqual(grid.start(showing: 5, from: 3), 2)
        XCTAssertEqual(grid.hit(CGPoint(x: grid.box.midX, y: grid.box.minY + 15), firstRow: 2), 5)
    }

    func testRelativeNavigationKeepsSecondColumnAcrossOddRowAndHandoff() {
        var drag = AgentGridScrub(origin: 0, count: 7)
        drag.move(by: CGPoint(x: 56, y: 44))
        XCTAssertEqual(drag.index, 3)
        drag.move(by: .zero)
        XCTAssertEqual(drag.index, 3)
        drag.move(by: CGPoint(x: 0, y: 88))
        XCTAssertEqual(drag.index, 6)
        drag.move(by: CGPoint(x: 0, y: -44))
        XCTAssertEqual(drag.index, 5)
        drag.move(by: CGPoint(x: -56, y: -44))
        XCTAssertEqual(drag.index, 2)
    }

    func testBoundsReversalAndHysteresis() {
        var drag = AgentGridScrub(origin: 3, count: 4)
        drag.move(by: CGPoint(x: 400, y: 400))
        XCTAssertEqual(drag.index, 3)
        drag.move(by: CGPoint(x: -32, y: -26))
        XCTAssertEqual(drag.index, 0)
        drag.move(by: CGPoint(x: 2, y: 2))
        XCTAssertEqual(drag.index, 0)
    }
}
