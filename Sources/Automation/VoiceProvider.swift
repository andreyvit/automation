import Foundation

protocol VoiceStream: AnyObject, Sendable {
    func start()
    func append(_ pcm: Data)
    func finish()
    func cancel()
}

extension FunctionStream: VoiceStream {}
extension ElevenStream: VoiceStream {}

enum VoiceProvider: String, CaseIterable, Sendable {
    case zoom = "Zoom"
    case elevenLabs = "ElevenLabs"
    case function = "Function"
    case aqua = "Aqua Voice"

    static let secrets = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".secrets")

    static let configuration = secrets.appending(path: "Automation")

    func keyURL(in directory: URL = VoiceProvider.secrets) -> URL {
        directory.appending(path: self == .aqua ? "Aqua.key" : rawValue + ".key")
    }

    func readKey(in directory: URL = VoiceProvider.secrets) -> String? {
        guard let value = try? String(contentsOf: keyURL(in: directory), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value
    }

    var modelName: String {
        switch self {
        case .aqua: "Aqua Avalon 2"
        case .zoom: "Zoom Scribe Pro"
        case .elevenLabs: "ElevenLabs Scribe v3 Live"
        case .function: "Function Transcribe 1.2"
        }
    }
}

enum PolishProvider: String, CaseIterable {
    case function = "Function"
    case aqua = "Aqua Voice"
}

struct VoicePlan {
    let polishPrimary: PolishProvider
    let polishProviders: [PolishProvider]
    let primary: VoiceProvider
    let polish: Bool
    let russianMessenger: Bool
    let rawProviders: [VoiceProvider]

    func terms(in directory: URL) -> [String] {
        let files = russianMessenger ? ["RussianMessengerDictionary.json", "Dictionary.json"] : ["Dictionary.json"]
        var seen = Set<String>()
        return files.flatMap { file -> [String] in
            guard let data = try? Data(contentsOf: directory.appending(path: file)) else { return [] }
            return (try? JSONDecoder().decode([String].self, from: data)) ?? []
        }.filter { seen.insert($0).inserted }
    }

    init(bundleID: String, name: String, defaults: UserDefaults = .standard) {
        russianMessenger = VoiceRules.russianMessenger(bundleID: bundleID, name: name)
        polish = VoiceRules.polish(bundleID: bundleID, name: name)
        let choice = PolishProvider(rawValue: defaults.string(forKey: "PolishProvider") ?? "") ?? .function
        polishPrimary = choice
        polishProviders = !polish ? [] : defaults.bool(forKey: "ComparePolish") ? PolishProvider.allCases : [choice]
        let raw = defaults.string(forKey: "RawProvider")
        let selected = VoiceProvider(rawValue: raw ?? "") ?? (raw == "Both" ? .elevenLabs : .function)
        primary = polish ? .function : selected
        if polish {
            rawProviders = russianMessenger && defaults.bool(forKey: "CompareMessengerRaw")
                ? [.function, .aqua] : [.function]
        } else {
            rawProviders = defaults.bool(forKey: "CompareRaw") ? VoiceProvider.allCases : [primary]
        }
    }
}

struct VoiceResults {
    let plan: VoicePlan
    var raw = [VoiceProvider: String]()
    var clean = [PolishProvider: String]()
    var polishChoice: PolishProvider? {
        guard let value = clean[plan.polishPrimary] else { return nil }
        if !value.isEmpty { return plan.polishPrimary }
        return plan.polishProviders.first { clean[$0]?.isEmpty == false }
    }

    var polished: String? {
        if let choice = polishChoice { return clean[choice] }
        return plan.polish && clean.count == plan.polishProviders.count ? "" : nil
    }
    var failed = Set<VoiceProvider>()
    var complete: Bool {
        raw.count == plan.rawProviders.count && clean.count == plan.polishProviders.count
    }

    var rawChoice: VoiceProvider? {
        guard let primary = raw[plan.primary] else { return nil }
        if !primary.isEmpty { return plan.primary }
        return VoiceProvider.allCases.first { raw[$0]?.isEmpty == false }
    }

    var record: VoiceRecord {
        return VoiceRecord(raw: Dictionary(uniqueKeysWithValues: raw.map { ($0.key.rawValue, $0.value) }),
                           polished: Dictionary(uniqueKeysWithValues: clean.map { ($0.key.rawValue, $0.value) }),
                           primary: (rawChoice ?? plan.primary).rawValue, polishPrimary: polishChoice?.rawValue)
    }
}
