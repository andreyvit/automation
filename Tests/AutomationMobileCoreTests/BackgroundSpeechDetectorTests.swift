import Foundation
import XCTest
@testable import AutomationMobileCore

final class BackgroundSpeechDetectorTests: XCTestCase {
    func testSilenceAndFrameTimesAcross64msChunks() throws {
        let detector = try XCTUnwrap(BackgroundSpeechDetector())
        let origin = Date(timeIntervalSinceReferenceDate: 100)
        for i in 1...20 {
            let event = detector.process(Data(count: 2048), endingAt: origin.addingTimeInterval(Double(i) * 0.064))
            if i < 5 { XCTAssertNil(event); continue }
            guard case .speechClassification(let confidence, let start, let end) = event else {
                return XCTFail("Expected a complete window")
            }
            XCTAssertEqual(confidence, 0)
            XCTAssertEqual(end.timeIntervalSince(start), 0.3, accuracy: 0.0001)
            XCTAssertEqual(end.timeIntervalSince(origin), Double(i * 64 / 20) * 0.020, accuracy: 0.0001)
        }
    }
}
