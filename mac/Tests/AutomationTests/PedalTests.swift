import IOKit.hid
import XCTest
@testable import Automation

final class PedalTests: XCTestCase {
    func testPageKeysMapToFunctionKeys() {
        let pairs = Pedals.mapping.compactMap { row -> [UInt64]? in
            guard let from = row["HIDKeyboardModifierMappingSrc"],
                  let to = row["HIDKeyboardModifierMappingDst"] else { return nil }
            return [from, to]
        }
        XCTAssertEqual(pairs, [[0x70000004b, 0x70000006b], [0x70000004e, 0x70000003e]])
    }

    func testInstalledMappingWhenConnected() throws {
        guard ProcessInfo.processInfo.environment["CHECK_PEDALS"] == "1" else {
            throw XCTSkip("Opt in to read the installed app’s live pedal mapping")
        }
        let client = IOHIDEventSystemClientCreateSimpleClient(kCFAllocatorDefault)
        let services = try XCTUnwrap(IOHIDEventSystemClientCopyServices(client) as? [IOHIDServiceClient])
        let pedals = services.filter(Pedals.matches)
        XCTAssertFalse(pedals.isEmpty)
        for pedal in pedals {
            let actual = IOHIDServiceClientCopyProperty(pedal, "UserKeyMapping" as CFString)
            XCTAssertEqual(actual as? [[String: UInt64]], Pedals.mapping)
        }
    }
}
