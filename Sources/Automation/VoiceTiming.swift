import Foundation
import OSLog

/// One monotonic timeline per recording. No audio, transcript, clipboard or field values.
struct VoiceTiming: Sendable {
    private static let log = Logger(subsystem: "com.andreyvit.Automation", category: "VoiceTiming")
    private let id = String(UUID().uuidString.prefix(8))
    private let start = DispatchTime.now().uptimeNanoseconds

    func mark(_ stage: String, timestamp: UInt64 = DispatchTime.now().uptimeNanoseconds) {
        let ms = (Int64(timestamp) - Int64(start)) / 1_000_000
        Self.log.notice("\(id, privacy: .public) +\(ms)ms \(stage, privacy: .public)")
    }
}
