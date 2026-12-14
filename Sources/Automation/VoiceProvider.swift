import Foundation

protocol VoiceStream: AnyObject, Sendable {
    func start()
    func append(_ pcm: Data)
    func finish()
    func cancel()
}

extension FunctionStream: VoiceStream {}
extension ElevenStream: VoiceStream {}

enum VoiceProvider: String, CaseIterable {
    static let preferenceKey = "RawProvider"

    case function = "Function"
    case elevenLabs = "ElevenLabs"

    // Only raw destinations participate in the experiment. Keep the archive and
    // cleanup on the same provider for polished destinations.
    static func select(polish: Bool, preference: String?) -> Self {
        !polish && preference == elevenLabs.rawValue ? .elevenLabs : .function
    }

    func stream(key: String, terms: [String], timing: VoiceTiming, cleanup: Bool,
                completion: @escaping (Result<String, Error>) -> Void) -> any VoiceStream {
        switch self {
        case .function:
            return FunctionStream(apiKey: key, model: cleanup ? "function/dictate-1.2" : "function/transcribe-1.2",
                                  terms: terms, timing: timing, completion: completion)
        case .elevenLabs:
            return ElevenStream(apiKey: key, terms: terms, timing: timing, completion: completion)
        }
    }
}
