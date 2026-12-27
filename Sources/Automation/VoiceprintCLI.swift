import Foundation
import OSLog

enum VoiceprintCLI {
    static func runIfRequested(arguments: [String] = CommandLine.arguments) -> Never? {
        guard let command = arguments.dropFirst().first, command.hasPrefix("--voice-") else { return nil }
        do {
            try run(command, arguments: Array(arguments.dropFirst(2)))
            exit(0)
        } catch {
            fputs("Automation \(command): \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }

    static func run(_ command: String, arguments: [String]) throws {
        var args = arguments[...]
        func value(_ key: String) throws -> String {
            guard let arg = args.popFirst(), !arg.hasPrefix("--"), !arg.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { throw VoiceError("Missing value for \(key).") }
            return arg
        }
        let positional: String?
        let allowed: Set<String>
        switch command {
        case "--voice-setup":
            positional = nil
            allowed = ["--models"]
        case "--voice-match":
            positional = try value(command)
            allowed = ["--voices", "--models", "--output"]
        case "--voice-enroll":
            positional = try VoiceprintLibrary.trimmedName(value(command))
            allowed = ["--folder", "--remote", "--voices", "--models", "--setup-if-needed"]
        case "--voice-list":
            positional = nil
            allowed = ["--voices"]
        case "--voice-delete":
            positional = try value(command)
            allowed = ["--voices", "--recording", "--all-versions"]
        default: throw VoiceError("Unknown voice command.")
        }
        var options: [String: String] = [:]
        while let key = args.popFirst() {
            guard allowed.contains(key), options[key] == nil else { throw VoiceError("Unexpected option \(key).") }
            options[key] = (key == "--setup-if-needed" || key == "--all-versions") ? "yes" : try value(key)
        }
        func url(_ key: String) -> URL? { options[key].map { URL(fileURLWithPath: $0) } }
        let models = url("--models") ?? VoiceModels.directory
        var store = VoiceprintStore()
        if let path = url("--voices") {
            store.url = path
            try store.validateLocation()
        }

        switch command {
        case "--voice-setup":
            try VoiceModels.setup(in: models)
        case "--voice-list":
            for person in try store.snapshot().library.people {
                print("\(person.id) \(person.name)")
                for session in person.sessions {
                    let seconds = String(format: "%.2f", session.cleanSeconds)
                    print("  \(session.recordingId) Remote \(session.sourceRemoteNumbers) \(session.cleanTurnCount) turns, \(seconds)s")
                }
            }
        case "--voice-delete":
            try store.update {
                try $0.delete(positional!, recording: options["--recording"], allVersions: options["--all-versions"] != nil)
            }
        case "--voice-match":
            let folder = URL(fileURLWithPath: positional!)
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory), isDirectory.boolValue else {
                throw VoiceError("Recording folder does not exist or is not a directory: \(folder.path)")
            }
            let cache = VoiceEvidenceCache(folder: folder, store: store, output: url("--output"))
            try cache.generate(models: models)
        case "--voice-enroll":
            guard let folder = url("--folder"), let remote = options["--remote"] else {
                throw VoiceError("Use --voice-enroll <name> --folder <folder> --remote <N[,M,...]>.")
            }
            let numbers = try Set(remote.split(separator: ",", omittingEmptySubsequences: false).map {
                guard let n = Int($0), n > 0 else { throw VoiceError("Invalid Remote number.") }
                return n
            })
            let cache = VoiceEvidenceCache(folder: folder, store: store)
            let metadata = try MeetingStorage.readJSON(MeetingMetadata.self, from: cache.metadata)
            let turns = try VoiceEvidenceCache.turns(scribe: Data(contentsOf: cache.scribe),
                                                    transcript: Data(contentsOf: cache.transcript))
            if options["--setup-if-needed"] != nil && !VoiceModels.available(in: models) {
                try VoiceModels.setup(in: models)
            }
            let engine = try VoiceprintEngine(models: models)
            let source = try VoiceAudio(url: cache.audio)
            let session = try VoiceSession.enroll(metadata: metadata, turns: turns, numbers: numbers) { turn in
                try engine.analyze(source, start: turn.startSeconds, end: turn.endSeconds)
            }
            try store.update { try $0.upsert(name: positional!, session: session) }
            let seconds = String(format: "%.2f", session.cleanSeconds)
            print("Enrolled \(session.cleanTurnCount) turns, \(seconds)s.")
        default: throw VoiceError("Unknown voice command.")
        }
    }
}

struct VoiceprintRunner: Sendable {
    var store = VoiceprintStore()
    var models = VoiceModels.directory
    var executable = Bundle.main.executableURL
    var timeout: Duration = .seconds(120)
    private static let log = Logger(subsystem: "com.andreyvit.Automation", category: "Voiceprints")

    func prepareEvidenceIfAvailable(in folder: URL) async {
        do {
            let cache = VoiceEvidenceCache(folder: folder, store: store)
            guard try cache.pending() != nil, FileManager.default.isReadableFile(atPath: cache.audio.path),
                  VoiceModels.available(in: models), let executable else { return }
            try Task.checkCancellation()
            let process = Process()
            process.executableURL = executable
            var arguments = ["--voice-match", folder.path]
            if store.url != VoiceprintStore().url { arguments += ["--voices", store.url.path] }
            if models != VoiceModels.directory { arguments += ["--models", models.path] }
            process.arguments = arguments
            let (events, continuation) = AsyncStream<Int32>.makeStream()
            process.terminationHandler = {
                continuation.yield($0.terminationStatus)
                continuation.finish()
            }
            try process.run()
            let timer = Task {
                try await Task.sleep(for: timeout)
                continuation.finish()
            }
            defer { timer.cancel() }
            for await status in events {
                guard status == 0 else { throw VoiceError("Voice helper exited with status \(status).") }
                return
            }
            // AsyncStream also finishes when the waiting pipeline is cancelled.
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            throw VoiceError("Voice helper timed out or was cancelled.")
        } catch {
            Self.log.warning("Continuing without voice evidence: \(error.localizedDescription, privacy: .public)")
        }
    }
}
