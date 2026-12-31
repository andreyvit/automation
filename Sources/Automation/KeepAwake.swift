import Foundation
import IOKit.pwr_mgt

struct KeepAwakeError: LocalizedError {
    enum Action { case enable, disable }
    let action: Action
    let status: IOReturn

    var errorDescription: String? {
        "Couldn’t turn \(action == .enable ? "on" : "off") Keep Awake (IOKit \(String(format: "0x%08X", status)))."
    }
}

@MainActor
final class KeepAwake {
    private static let key = "keepAwake"
    private let defaults: UserDefaults
    private let acquire: (inout IOPMAssertionID) -> IOReturn
    private let release: (IOPMAssertionID) -> IOReturn
    private var assertionID: IOPMAssertionID?

    var isEnabled: Bool { assertionID != nil }

    init(defaults: UserDefaults = .standard,
         acquire: @escaping (inout IOPMAssertionID) -> IOReturn = { id in
             IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                                         IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                         "Automation Keep Awake" as CFString, &id)
         },
         release: @escaping (IOPMAssertionID) -> IOReturn = { IOPMAssertionRelease($0) }) {
        self.defaults = defaults
        self.acquire = acquire
        self.release = release
    }

    // A failed restore leaves the saved choice intact for the next launch.
    func start() -> Result<Bool, KeepAwakeError> {
        apply(defaults.bool(forKey: Self.key))
    }

    func setEnabled(_ enabled: Bool) -> Result<Bool, KeepAwakeError> {
        let result = apply(enabled)
        defaults.set(isEnabled, forKey: Self.key)
        return result
    }

    private func apply(_ enabled: Bool) -> Result<Bool, KeepAwakeError> {
        if !enabled {
            if let id = assertionID {
                let status = release(id)
                guard status == kIOReturnSuccess else {
                    return .failure(KeepAwakeError(action: .disable, status: status))
                }
                assertionID = nil
            }
        } else if assertionID == nil {
            var id: IOPMAssertionID = 0
            let status = acquire(&id)
            guard status == kIOReturnSuccess else {
                return .failure(KeepAwakeError(action: .enable, status: status))
            }
            assertionID = id
        }
        return .success(isEnabled)
    }

    func stop() {
        _ = apply(false)
    }

    isolated deinit { stop() }
}
