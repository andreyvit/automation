import XCTest
import AutomationMobileCore

final class PagerRetryStateTests: XCTestCase {
    func testReconnectDuringLastAttempt() {
        var retry = PagerRetryState()
        XCTAssertFalse(retry.pathChanged(online: true))
        XCTAssertEqual(retry.nextDelay(active: true), 5)
        XCTAssertFalse(retry.pathChanged(online: false))
        XCTAssertNil(retry.nextDelay(active: true))
        XCTAssertTrue(retry.pathChanged(online: true))
        XCTAssertFalse(retry.pathChanged(online: true))
        XCTAssertEqual(retry.nextDelay(active: true), 0)
        XCTAssertEqual(retry.nextDelay(active: true), 5)
    }

    func testServerOutageOnStablePath() {
        var retry = PagerRetryState()
        XCTAssertNil(retry.nextDelay(active: false))
        XCTAssertEqual((0..<6).map { _ in retry.nextDelay(active: true) }, [5, 10, 20, 40, 60, 60])
    }
}
