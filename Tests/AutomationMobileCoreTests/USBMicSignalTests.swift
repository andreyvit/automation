import XCTest
@testable import AutomationMobileCore

final class USBMicSignalTests: XCTestCase {
    private var signal = USBMicSignal(monitorsSignal: true)

    func testLiveCaptureIgnoresSilenceAndMissingCallbacksButWarnsOnceOnRemoval() {
        signal = USBMicSignal()
        XCTAssertFalse(signal.monitorsSignal)
        healthy()
        XCTAssertNil(signal.deadline)
        for i in 10...40 { signal.observe(changing: false, now: Double(i) / 10) }
        XCTAssertNil(signal.checkLoss(now: 4))
        healthy(from: 5)
        XCTAssertNil(signal.deadline)
        XCTAssertNil(signal.checkLoss(now: 10))
        XCTAssertTrue(signal.disconnect())
        XCTAssertFalse(signal.disconnect())
    }

    private func healthy(from start: Double = 0, chunks: Int = 10) {
        for i in 0..<chunks { signal.observe(changing: true, now: start + Double(i) / 10) }
    }

    func testFlatSamplesAndQuietNoise() {
        var samples = [Int16](repeating: 0, count: 1600)
        XCTAssertFalse(USBMicSignal.varies(samples.withUnsafeBytes { Data($0) }))
        samples = Array(repeating: -7, count: 1600)
        XCTAssertFalse(USBMicSignal.varies(samples.withUnsafeBytes { Data($0) }))
        samples[1599] += 1
        XCTAssertTrue(USBMicSignal.varies(samples.withUnsafeBytes { Data($0) }))
        for i in 0..<100 {
            let now = Double(i) / 10
            signal.observe(changing: true, now: now)
            XCTAssertFalse(signal.check(now: now))
        }
    }

    func testStartupAndShortPause() {
        signal.observe(changing: false, now: 0)
        XCTAssertFalse(signal.check(now: 10))
        healthy(from: 11, chunks: 9)
        XCTAssertFalse(signal.check(now: 15))
        healthy(from: 16)
        signal.observe(changing: false, now: 17)
        signal.observe(changing: true, now: 18.8)
        XCTAssertFalse(signal.check(now: 19))
    }

    func testSilentOutageWarnsOnceUntilSustainedRecovery() {
        healthy()
        for i in 10...30 { signal.observe(changing: false, now: Double(i) / 10) }
        XCTAssertTrue(signal.check(now: 3))
        XCTAssertFalse(signal.check(now: 4))
        healthy(from: 5, chunks: 9)
        XCTAssertFalse(signal.check(now: 9))
        healthy(from: 10)
        XCTAssertTrue(signal.check(now: 13))
        XCTAssertFalse(signal.disconnect())
    }

    func testMissingCallbacksAndCaptureLifecycle() {
        healthy()
        XCTAssertFalse(signal.check(now: 2.8))
        XCTAssertTrue(signal.check(now: 2.9))
        signal.rebuild()
        XCTAssertFalse(signal.disconnect())
        healthy(from: 4)
        signal.rebuild()
        XCTAssertFalse(signal.check(now: 10))
        signal = USBMicSignal()
        XCTAssertFalse(signal.check(now: 11))
        XCTAssertTrue(signal.disconnect())
        XCTAssertFalse(signal.disconnect())
    }

    func testLossCauseAndTimeUntilRearmed() {
        healthy()
        signal.observe(changing: false, now: 2.8)
        XCTAssertEqual(signal.checkLoss(now: 3), .flatSamples)
        XCTAssertNil(signal.checkLoss(now: 4))
        signal.rebuild()
        for i in 0..<9 {
            XCTAssertNil(signal.observe(changing: true, now: 5 + Double(i) / 10))
        }
        XCTAssertEqual(signal.observe(changing: true, now: 5.9) ?? -1, 2.9, accuracy: 0.001)
        XCTAssertNil(signal.observe(changing: true, now: 6))
        XCTAssertEqual(signal.checkLoss(now: 8), .noCallbacks)
        XCTAssertFalse(signal.disconnect())
    }
}
