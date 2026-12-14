import XCTest
@testable import Automation

final class DictationKeyTests: XCTestCase {
    func testOnlyOwnMappingChanges() {
        let other = Pedals.mapping
        let combined = other + [DictationKey.mapping]
        XCTAssertEqual(DictationKey.updated(other, enable: true, owned: false), combined)
        XCTAssertNil(DictationKey.updated(combined, enable: true, owned: true))
        XCTAssertNil(DictationKey.updated(combined, enable: false, owned: false))
        XCTAssertEqual(DictationKey.updated(combined, enable: false, owned: true), other)
        let custom = [[DictationKey.source: UInt64(0xC000000CF), "HIDKeyboardModifierMappingDst": 0x700000068]]
        XCTAssertNil(DictationKey.updated(custom, enable: true, owned: false))
        XCTAssertNil(DictationKey.updated(custom, enable: false, owned: true))
    }
}
