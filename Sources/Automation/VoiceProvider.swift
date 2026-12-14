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

    static let secrets = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".secrets")

    func keyURL(in directory: URL = VoiceProvider.secrets) -> URL {
        directory.appending(path: rawValue + ".key")
    }

    func readKey(in directory: URL = VoiceProvider.secrets) -> String? {
        guard let value = try? String(contentsOf: keyURL(in: directory), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value
    }

    var modelName: String {
        switch self {
        case .zoom: "Zoom Scribe Pro"
        case .elevenLabs: "ElevenLabs Scribe v3 Live"
        case .function: "Function Transcribe 1.2"
        }
    }
}

struct VoicePlan {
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
        let raw = defaults.string(forKey: "RawProvider")
        let selected = VoiceProvider(rawValue: raw ?? "") ?? (raw == "Both" ? .elevenLabs : .function)
        primary = polish ? .function : selected
        rawProviders = !polish && defaults.bool(forKey: "CompareRaw") ? VoiceProvider.allCases : [primary]
    }
}

struct VoiceResults {
    let plan: VoicePlan
    var raw = [VoiceProvider: String]()
    var polished: String?
    var failed = Set<VoiceProvider>()
    var complete: Bool {
        raw.count == plan.rawProviders.count && (!plan.polish || polished != nil)
    }

    var rawChoice: VoiceProvider? {
        guard let primary = raw[plan.primary] else { return nil }
        if !primary.isEmpty { return plan.primary }
        return VoiceProvider.allCases.first { raw[$0]?.isEmpty == false }
    }

    var record: VoiceRecord {
        let clean = polished.flatMap { $0.isEmpty ? nil : $0 }
        return VoiceRecord(raw: Dictionary(uniqueKeysWithValues: raw.map { ($0.key.rawValue, $0.value) }),
                           polished: clean.map { ["Function": $0] } ?? [:],
                           primary: (rawChoice ?? plan.primary).rawValue, polishPrimary: clean == nil ? nil : "Function")
    }
}
