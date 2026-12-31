import IOKit.pwr_mgt
import XCTest
@testable import Automation

final class KeepAwakeTests: XCTestCase {
    private let suite = "KeepAwakeTests.\(UUID().uuidString)"
    private lazy var defaults = UserDefaults(suiteName: suite)!
    private var status: IOReturn = kIOReturnSuccess
    private var acquisitions: IOPMAssertionID = 0
    private var releases: [IOPMAssertionID] = []

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    @MainActor private func makeKeepAwake() -> KeepAwake {
        KeepAwake(defaults: defaults, acquire: { id in
            self.acquisitions += 1
            id = self.acquisitions
            return self.status
        }, release: { id in
            self.releases.append(id)
            return self.status
        })
    }

    @MainActor func testFreshInstallStartsOff() throws {
        let awake = makeKeepAwake()
        XCTAssertFalse(try awake.start().get())
        XCTAssertFalse(awake.isEnabled)
        awake.stop()
        XCTAssertEqual(acquisitions, 0)
        XCTAssertTrue(releases.isEmpty)
    }

    @MainActor func testRepeatedTogglesHoldAtMostOneAssertion() throws {
        let awake = makeKeepAwake()
        XCTAssertTrue(try awake.setEnabled(true).get())
        XCTAssertTrue(try awake.setEnabled(true).get())
        XCTAssertTrue(awake.isEnabled)
        XCTAssertEqual(acquisitions, 1)
        XCTAssertTrue(releases.isEmpty)
        XCTAssertFalse(try awake.setEnabled(false).get())
        XCTAssertFalse(try awake.setEnabled(false).get())
        XCTAssertFalse(defaults.bool(forKey: "keepAwake"))
        XCTAssertEqual(releases, [1])
        XCTAssertTrue(try awake.setEnabled(true).get())
        awake.stop()
        awake.stop()
        XCTAssertEqual(releases, [1, 2])
    }

    @MainActor func testFailedReleaseKeepsSameAssertionUntilRetry() throws {
        let awake = makeKeepAwake()
        XCTAssertTrue(try awake.setEnabled(true).get())
        status = kIOReturnError
        XCTAssertThrowsError(try awake.setEnabled(false).get()) { error in
            XCTAssertEqual((error as? KeepAwakeError)?.status, kIOReturnError)
            XCTAssertTrue(error.localizedDescription.contains("turn off Keep Awake"))
        }
        XCTAssertTrue(awake.isEnabled)
        XCTAssertTrue(defaults.bool(forKey: "keepAwake"))
        XCTAssertEqual(releases, [1])
        status = kIOReturnSuccess
        XCTAssertTrue(try awake.setEnabled(true).get())
        XCTAssertEqual(acquisitions, 1)
        XCTAssertFalse(try awake.setEnabled(false).get())
        XCTAssertEqual(releases, [1, 1])
        XCTAssertFalse(defaults.bool(forKey: "keepAwake"))
    }

    @MainActor func testQuitPreservesChoiceAndRestartReacquires() throws {
        let first = makeKeepAwake()
        XCTAssertTrue(try first.setEnabled(true).get())
        first.stop()
        XCTAssertFalse(first.isEnabled)
        XCTAssertEqual(releases, [1])
        XCTAssertTrue(defaults.bool(forKey: "keepAwake"))

        let second = makeKeepAwake()
        XCTAssertTrue(try second.start().get())
        XCTAssertTrue(try second.start().get())
        XCTAssertEqual(acquisitions, 2)
        XCTAssertFalse(try second.setEnabled(false).get())
        XCTAssertEqual(releases, [1, 2])
        XCTAssertFalse(try makeKeepAwake().start().get())
    }

    @MainActor func testDeinitReleasesHeldAssertion() throws {
        var awake: KeepAwake? = makeKeepAwake()
        XCTAssertTrue(try XCTUnwrap(awake).setEnabled(true).get())
        awake = nil
        XCTAssertEqual(releases, [1])
        XCTAssertTrue(defaults.bool(forKey: "keepAwake"))
    }

    @MainActor func testFailedClickStaysOffAndCanRetry() throws {
        let awake = makeKeepAwake()
        status = kIOReturnError
        XCTAssertThrowsError(try awake.setEnabled(true).get()) { error in
            XCTAssertEqual((error as? KeepAwakeError)?.status, kIOReturnError)
            XCTAssertTrue(error.localizedDescription.contains("Keep Awake"))
        }
        XCTAssertFalse(awake.isEnabled)
        XCTAssertFalse(defaults.bool(forKey: "keepAwake"))
        status = kIOReturnSuccess
        XCTAssertTrue(try awake.setEnabled(true).get())
        awake.stop()
        XCTAssertEqual(releases, [2])
    }

    @MainActor func testFailedRestoreKeepsPreferenceWithoutHoldingAnAssertion() {
        defaults.set(true, forKey: "keepAwake")
        status = kIOReturnError
        let awake = makeKeepAwake()
        XCTAssertThrowsError(try awake.start().get())
        XCTAssertFalse(awake.isEnabled)
        XCTAssertTrue(defaults.bool(forKey: "keepAwake"))
        awake.stop()
        XCTAssertTrue(releases.isEmpty)
    }

    func testMeetingMonitorSkipsOnlyOurPID() {
        let assertion = ["Process Name": "Automation", "AssertName": "Automation Keep Awake",
                         "AssertType": "PreventUserIdleDisplaySleep"]
        let otherPID = getpid() + 1
        let byPID = [getpid(): [assertion], otherPID: [assertion]] as CFDictionary
        XCTAssertEqual(MeetingMonitor.powerAssertions(from: byPID).map(\.pid), [otherPID])
    }
}
