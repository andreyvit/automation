import Foundation

public enum AgentSpeed {
    private static let legacyKey = "mobile.speakingSpeedTenths"

    public static func read(for id: String?, defaults: UserDefaults = .standard) -> Int {
        let saved = id.flatMap { defaults.object(forKey: legacyKey + "." + $0) as? Int }
        return min(20, max(5, saved ?? defaults.object(forKey: legacyKey) as? Int ?? 15))
    }

    public static func save(_ value: Int, for id: String, defaults: UserDefaults = .standard) {
        defaults.set(min(20, max(5, value)), forKey: legacyKey + "." + id)
    }
}
