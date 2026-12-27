import Foundation

struct VoiceTurnEvidence: Codable, Sendable {
    enum Status: String, Codable, Sendable { case untimed, short, quiet, match, unknown }
    let line: Int
    let turnIndex: Int
    let startSeconds: Double
    let endSeconds: Double
    let remoteNumber: Int
    let rawSpeakerId: String
    let durationSeconds: Double
    var activeFrameRatio: Double?
    var status: Status
    var matchedName: String?
    var score: Float?
    var runnerUpName: String?
    var runnerUpScore: Float?
    var margin: Float?

    // Round each timestamp before subtraction, including at exact gate boundaries.
    private static func milliseconds(_ seconds: Double) -> Int {
        // Keep malformed timestamps within the range of exact integers in Double.
        let limit = 0x1p53
        return Int(min(max(seconds * 1000, -limit), limit).rounded())
    }

    var durationMs: Int { max(0, Self.milliseconds(endSeconds) - Self.milliseconds(startSeconds)) }

    static func timed(_ words: [ScribeWord]) -> Bool {
        guard !words.isEmpty else { return false }
        var previous = -Double.infinity
        for word in words {
            guard let a = word.start, let b = word.end, a.isFinite, b.isFinite, b >= a, a >= previous else {
                return false
            }
            previous = a
        }
        func start(_ i: Int) -> Int { milliseconds(words[i].start!) }
        func end(_ i: Int) -> Int { milliseconds(words[i].end!) }
        if words.count >= 3 {
            for i in [0, words.count - 3] where end(i + 2) - start(i) <= 150 { return false }
        }
        if words.count >= 2 {
            for i in [0, words.count - 2] {
                if end(i) <= start(i), end(i + 1) <= start(i + 1), abs(start(i + 1) - start(i)) <= 20 {
                    return false
                }
            }
        }
        return true
    }

    static func aligned(_ response: ScribeBatchResponse, transcript: String) throws -> [Self] {
        let turns = TranscriptMerger.utterances(response, remote: true).sorted { $0.start < $1.start }
        let lines = transcript.split(separator: "\n", omittingEmptySubsequences: false).enumerated().filter {
            $0.element.hasPrefix("[") && $0.element.contains("] **Remote ")
        }
        guard turns.count == lines.count else { throw VoiceError("Remote turn count differs from transcript.md.") }
        return try turns.enumerated().map { i, turn in
            let (offset, line) = lines[i]
            guard let number = turn.remoteNumber, line.hasPrefix(turn.prefix) else {
                throw VoiceError("Remote turn differs from transcript.md at line \(offset + 1).")
            }
            let end = turn.words.last?.end.flatMap { $0.isFinite ? $0 : nil } ?? turn.start
            let durationMs = max(0, milliseconds(end) - milliseconds(turn.start))
            let status: Status = !timed(turn.words) ? .untimed : durationMs < 1500 ? .short : .unknown
            return Self(line: offset + 1, turnIndex: i, startSeconds: turn.start, endSeconds: end,
                        remoteNumber: number, rawSpeakerId: turn.words.first?.speakerId ?? "",
                        durationSeconds: Double(durationMs) / 1000, status: status)
        }
    }

    mutating func score(_ scores: [String: Float]) {
        let ranked = scores.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
        guard let best = ranked.first else { return }
        score = best.value
        let match: Bool
        if ranked.count > 1 {
            let second = ranked[1]
            runnerUpName = second.key
            runnerUpScore = second.value
            let delta = best.value - second.value
            margin = delta
            // Compare before subtracting so exactly 0.50 vs 0.40 passes in Float.
            match = best.value >= 0.50 && best.value >= second.value + 0.10
        } else {
            match = best.value >= 0.65
        }
        status = match ? .match : .unknown
        matchedName = match ? best.key : nil
    }
}

struct VoiceSpeakerSummary: Codable, Sendable {
    struct Counts: Codable, Sendable {
        var total = 0, match = 0, unknown = 0, untimed = 0, short = 0, quiet = 0
    }
    let remoteNumber: Int
    let rawSpeakerId: String
    var counts = Counts()
    var matchedCounts: [String: Int] = [:]
    var mixed = false

    init(number: Int, id: String) {
        remoteNumber = number
        rawSpeakerId = id
    }

    struct Accumulator {
        var summary: VoiceSpeakerSummary
        private var minima: [String: Float] = [:]

        init(_ turn: VoiceTurnEvidence) {
            summary = VoiceSpeakerSummary(number: turn.remoteNumber, id: turn.rawSpeakerId)
        }

        mutating func add(_ turn: VoiceTurnEvidence, scores: [String: Float]) {
            summary.count(turn)
            if turn.durationMs >= 2500, turn.status == .match || turn.status == .unknown {
                minima.merge(scores, uniquingKeysWith: min)
            }
            let names = summary.matchedCounts.keys
            summary.mixed = names.count > 1 || names.contains { (minima[$0] ?? 1) < 0.25 }
        }
    }

    private mutating func count(_ turn: VoiceTurnEvidence) {
        counts.total += 1
        switch turn.status {
        case .match:
            counts.match += 1
            if let name = turn.matchedName { matchedCounts[name, default: 0] += 1 }
        case .unknown: counts.unknown += 1
        case .short: counts.short += 1
        case .quiet: counts.quiet += 1
        case .untimed: counts.untimed += 1
        }
    }
}

struct VoiceEvidence: Codable, Sendable {
    var schemaVersion = Voiceprint.schemaVersion
    var modelVersion = Voiceprint.modelVersion
    var preprocessingVersion = Voiceprint.preprocessingVersion
    var generatedAt = Date()
    var recordingId: String
    var scribeRemoteSHA256: String
    var transcriptSHA256: String
    var voicesSHA256: String
    var enrolled: [String]
    var speakers: [VoiceSpeakerSummary] = []
    var turns: [VoiceTurnEvidence] = []

    func sameInputs(as other: Self) -> Bool {
        schemaVersion == other.schemaVersion && modelVersion == other.modelVersion &&
        preprocessingVersion == other.preprocessingVersion && recordingId == other.recordingId &&
        scribeRemoteSHA256 == other.scribeRemoteSHA256 && transcriptSHA256 == other.transcriptSHA256 &&
        voicesSHA256 == other.voicesSHA256 && enrolled == other.enrolled
    }

    mutating func match(profiles: [String: [Float]], engine: VoiceprintEngine, source: VoiceAudio) throws {
        var summaries: [Int: VoiceSpeakerSummary.Accumulator] = [:]
        for i in turns.indices {
            try autoreleasepool {
                var turn = turns[i]
                let n = turn.remoteNumber
                var scores: [String: Float] = [:]
                if turn.status == .unknown {
                    let result = try engine.analyze(source, start: turn.startSeconds, end: turn.endSeconds)
                    turn.activeFrameRatio = result.ratio
                    if let vector = result.vector {
                        scores = profiles.mapValues { Voiceprint.cosine(vector, $0) }
                        turn.score(scores)
                    } else {
                        turn.status = .quiet
                    }
                    turns[i] = turn
                }
                summaries[n, default: .init(turn)].add(turn, scores: scores)
            }
        }
        speakers = summaries.keys.sorted().compactMap { summaries[$0]?.summary }
    }
}

extension VoiceSession {
    static func enroll(metadata: MeetingMetadata, turns: [VoiceTurnEvidence], numbers: Set<Int>,
                       analyze: (VoiceTurnEvidence) throws -> (ratio: Double, vector: [Float]?)) throws -> Self {
        guard numbers.isSubset(of: Set(turns.map(\.remoteNumber))) else { throw VoiceError("Unknown Remote number.") }
        var candidates: [(turn: VoiceTurnEvidence, vector: [Float])] = []
        for turn in turns where numbers.contains(turn.remoteNumber) && turn.status != .untimed && turn.durationMs >= 2500 {
            let result = try autoreleasepool { try analyze(turn) }
            if result.ratio >= 0.35, let vector = result.vector { candidates.append((turn, vector)) }
        }
        var totalCleanMs: Int { candidates.reduce(0) { $0 + $1.turn.durationMs } }
        func checkedMean() throws -> [Float] {
            guard candidates.count >= 5, totalCleanMs >= 15_000 else {
                throw VoiceError("Enrollment needs at least 5 clean turns and 15 seconds of speech.")
            }
            return try Voiceprint.centroid(candidates.map(\.vector))
        }
        let initial = try checkedMean()
        candidates.removeAll { Voiceprint.cosine($0.vector, initial) < 0.30 }
        return try Self(recordingId: metadata.id, recordedAt: metadata.startedAt, centroid: checkedMean(),
                        cleanTurnCount: candidates.count, cleanSeconds: Double(totalCleanMs) / 1000,
                        sourceTurnIndices: candidates.map(\.turn.turnIndex), sourceRemoteNumbers: numbers.sorted())
    }
}

struct VoiceEvidenceCache: Sendable {
    let folder: URL
    let store: VoiceprintStore
    var output: URL?
    var file: URL { output ?? folder.appendingPathComponent("voice-evidence.json") }
    var audio: URL { folder.appendingPathComponent("remote.flac") }

    struct Inputs {
        let evidence: VoiceEvidence
        let profiles: [String: [Float]]
        let scribe: Data
        let transcript: Data

        func turns() throws -> [VoiceTurnEvidence] {
            try VoiceEvidenceCache.turns(scribe: scribe, transcript: transcript)
        }
    }

    static func turns(scribe: Data, transcript: Data) throws -> [VoiceTurnEvidence] {
        let response = try MeetingStorage.decoder().decode(ScribeBatchResponse.self, from: scribe)
        return try VoiceTurnEvidence.aligned(response, transcript: String(decoding: transcript, as: UTF8.self))
    }

    var metadata: URL { folder.appendingPathComponent("metadata.json") }
    var scribe: URL { folder.appendingPathComponent(".scribe-remote.json") }
    var transcript: URL { folder.appendingPathComponent("transcript.md") }

    private func inputs() throws -> Inputs? {
        let snapshot = try store.snapshot()
        guard !snapshot.library.people.isEmpty,
              [metadata, scribe, transcript].allSatisfy({ FileManager.default.fileExists(atPath: $0.path) }) else {
            return nil
        }
        let id = try MeetingStorage.readJSON(MeetingMetadata.self, from: metadata).id
        let profiles = try snapshot.library.profiles(excludingRecordingId: id)
        guard !profiles.isEmpty else { return nil }
        let words = try Data(contentsOf: scribe)
        let markdown = try Data(contentsOf: transcript)
        let evidence = VoiceEvidence(recordingId: id, scribeRemoteSHA256: VoiceModels.hash(words),
                                     transcriptSHA256: VoiceModels.hash(markdown),
                                     voicesSHA256: VoiceModels.hash(snapshot.data), enrolled: profiles.keys.sorted())
        return Inputs(evidence: evidence, profiles: profiles, scribe: words, transcript: markdown)
    }

    /// A nil result means either a valid hit or nothing to score.
    func pending() throws -> Inputs? {
        if output != nil {
            let target = file.resolvingSymlinksInPath().path
            guard ![metadata, scribe, transcript, audio, store.url].contains(where: {
                $0.resolvingSymlinksInPath().path.caseInsensitiveCompare(target) == .orderedSame
            }) else { throw VoiceError("Evidence output conflicts with an input.") }
        }
        let current: Inputs?
        do {
            current = try inputs()
        } catch {
            _ = try validateOrRemove(expected: nil)
            throw error
        }
        return try validateOrRemove(expected: current?.evidence) ? nil : current
    }

    // The recording's fixed sidecar is disposable even after a truncated write.
    // An explicit --output is disposable only if we recognize the document.
    private func validateOrRemove(expected: VoiceEvidence?) throws -> Bool {
        var info = stat()
        guard lstat(file.path, &info) == 0 else {
            if errno == ENOENT { return false }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard info.st_mode & S_IFMT == S_IFREG else {
            throw VoiceError("Evidence output must be a regular file: \(file.path)")
        }
        let old = try? MeetingStorage.decoder().decode(VoiceEvidence.self, from: Data(contentsOf: file, options: .mappedIfSafe))
        if output != nil && old?.schemaVersion != Voiceprint.schemaVersion {
            throw VoiceError("Refusing to replace unrecognized voice evidence at \(file.path).")
        }
        if let old, let expected, old.sameInputs(as: expected),
           !old.turns.contains(where: { ($0.status == .short || $0.status == .untimed) && $0.activeFrameRatio != nil }) {
            return true
        }
        var current = stat()
        guard lstat(file.path, &current) == 0, current.st_dev == info.st_dev, current.st_ino == info.st_ino else {
            throw VoiceError("Evidence output changed during validation.")
        }
        if unlink(file.path) != 0 && errno != ENOENT { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return false
    }

    func generate(models: URL) throws {
        guard let job = try pending() else { return }
        var evidence = job.evidence
        let engine = try VoiceprintEngine(models: models)
        evidence.turns = try job.turns()
        try evidence.match(profiles: job.profiles, engine: engine, source: VoiceAudio(url: audio))
        guard let current = try inputs(), evidence.sameInputs(as: current.evidence) else {
            throw VoiceError("Voice inputs changed during matching.")
        }
        // Never overwrite a file created while inference was running.
        let temp = file.deletingLastPathComponent().appendingPathComponent(".evidence-\(UUID().uuidString)")
        let data = try MeetingStorage.encoder().encode(evidence)
        try data.write(to: temp, options: .withoutOverwriting)
        defer { unlink(temp.path) }
        guard renamex_np(temp.path, file.path, UInt32(RENAME_EXCL)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}
