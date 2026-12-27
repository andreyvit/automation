import AVFoundation
import XCTest
@testable import Automation

final class VoiceprintTests: XCTestCase {
    private var folder: URL!
    private var store: VoiceprintStore { VoiceprintStore(url: folder.appendingPathComponent("private/voices.json")) }
    private var cache: VoiceEvidenceCache { VoiceEvidenceCache(folder: folder, store: store) }
    private let metadata = MeetingMetadata(id: "current", startedAt: Date(), meetingTitle: "Test", speakers: ["A"])

    override func setUpWithError() throws {
        folder = try VoiceprintStore.resolvedPath(FileManager.default.temporaryDirectory).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: folder) }

    private func word(_ a: Double?, _ b: Double?, _ id: String = "z") -> ScribeWord {
        ScribeWord(text: "Hi", type: "word", start: a, end: b, speakerId: id)
    }

    private func response(_ words: [ScribeWord]) -> ScribeBatchResponse {
        ScribeBatchResponse(text: "", languageCode: nil, words: words)
    }

    func testTimingValidityAndBoundaryWindows() {
        let timed = VoiceTurnEvidence.timed
        for w in [word(nil, 0), word(0, nil), word(.nan, 1), word(1, .infinity), word(1, 0.9999)] {
            XCTAssertFalse(timed([w]))
        }
        XCTAssertFalse(timed([]))
        XCTAssertFalse(timed([word(1, 2), word(0.99, 3)]))
        XCTAssertTrue(timed([word(1, 1)]))
        XCTAssertTrue(timed([word(1, 2), word(1.1, 3)]))
        let left = [word(0, 0.5), word(0.5, 1)]
        let right = [word(2, 3), word(3, 4)]
        let triple = [word(1, 1.05), word(1.05, 1.1), word(1.1, 1.150)]
        let pair = [word(1, 1), word(1.020, 1.020)]
        for cluster in [pair, triple] {
            XCTAssertFalse(timed(cluster + right))
            XCTAssertFalse(timed(left + cluster))
            XCTAssertTrue(timed(left + cluster + right))
        }
        XCTAssertTrue(timed([word(1, 1), word(1.021, 1.021)]))
        XCTAssertTrue(timed([word(1, 1), word(1.020, 1.021)]))
        XCTAssertTrue(timed([word(1, 1.05), word(1.05, 1.1), word(1.1, 1.151)]))
    }

    func testActualBoundaryAndSharedTranscriptLines() throws {
        let remote = response([
            word(2188.408, 2188.668), word(2189.188, 2189.388), word(2189.428, 2189.568),
            word(2190.508, 2191.588, "b"),
            word(2191.588, 2191.588), word(2191.588, 2191.588), word(2191.588, 2191.588),
            word(2191.588, 2191.608), word(2191.608, 2191.608), word(2191.608, 2191.608),
            word(2192.568, 2192.708), word(2192.848, 2192.968), word(2193.008, 2193.128), word(2193.208, 2193.348),
            word(2195, nil), word(3601, 3602.5)
        ])
        let markdown = TranscriptMerger.markdown(folder: folder, metadata: metadata, audioFiles: [],
                                                mic: response([word(2188.408, 2189), word(2191, 2192)]), remote: remote)
        let turns = try VoiceTurnEvidence.aligned(remote, transcript: markdown)
        XCTAssertEqual(turns.map(\.line), [13, 15, 19, 21, 23])
        XCTAssertEqual(turns.map(\.remoteNumber), [1, 2, 1, 1, 1])
        XCTAssertEqual(turns.map(\.turnIndex), [0, 1, 2, 3, 4])
        XCTAssertEqual(turns.map(\.status), [.short, .short, .untimed, .untimed, .unknown])
        XCTAssertTrue(markdown.components(separatedBy: "\n")[18].hasPrefix("[36:31] **Remote 1:** "))
        XCTAssertThrowsError(try VoiceTurnEvidence.aligned(remote, transcript: markdown.replacingOccurrences(of: "36:31", with: "36:30")))
        XCTAssertThrowsError(try VoiceTurnEvidence.aligned(remote, transcript: ""))
    }

    private func turn(_ i: Int = 0, duration: Double = 3, number: Int = 1) -> VoiceTurnEvidence {
        VoiceTurnEvidence(line: i + 1, turnIndex: i, startSeconds: 0, endSeconds: duration, remoteNumber: number,
                          rawSpeakerId: "z", durationSeconds: duration, status: .unknown)
    }

    func testThresholdsAndMixedSpeakers() {
        func scored(_ scores: [String: Float], duration: Double = 3) -> VoiceTurnEvidence {
            var t = turn(duration: duration)
            t.score(scores)
            return t
        }
        XCTAssertNil(scored(["A": 0.649]).matchedName)
        XCTAssertEqual(scored(["A": 0.65]).matchedName, "A")
        XCTAssertNil(scored(["A": 0.499, "B": 0.1]).matchedName)
        XCTAssertNil(scored(["A": 0.6, "B": 0.501]).matchedName)
        XCTAssertEqual(scored(["A": 0.5, "B": 0.4]).matchedName, "A")
        let match = scored(["A": 0.5, "B": 0.3])
        XCTAssertEqual(match.matchedName, "A")
        XCTAssertEqual(match.runnerUpName, "B")
        XCTAssertEqual(match.runnerUpScore, 0.3)
        XCTAssertEqual(match.margin ?? 0, 0.2, accuracy: 0.0001)

        func mixed(_ score: Float, _ duration: Double, _ other: Float) -> Bool {
            var result = VoiceSpeakerSummary.Accumulator(match)
            let scores = ["A": score, "B": other]
            result.add(scored(scores, duration: duration), scores: scores)
            result.add(match, scores: ["A": 0.5, "B": 0.3])
            XCTAssertEqual(result.summary.counts.total, 2)
            return result.summary.mixed
        }
        XCTAssertTrue(mixed(0.4, 1.5, 0.9))
        XCTAssertTrue(mixed(0.249, 2.5, 0.45))
        XCTAssertFalse(mixed(0.25, 2.5, 0.45))
        XCTAssertFalse(mixed(0.1, 2.499, 0.45))
        XCTAssertFalse(mixed(0.9, 3, 0.1))
    }

    private func vector(_ axis: Int = 0) -> [Float] {
        var v = [Float](repeating: 0, count: 256)
        v[axis] = 1
        return v
    }

    private func session(_ id: String, axis: Int = 0) -> VoiceSession {
        VoiceSession(recordingId: id, centroid: vector(axis), cleanTurnCount: 5, cleanSeconds: 15,
                     sourceTurnIndices: Array(0..<5), sourceRemoteNumbers: [1])
    }

    func testPooledEnrollmentAndBothGates() throws {
        func enroll(_ n: Int, duration: Double = 3, outlier: Bool = false) throws -> VoiceSession {
            var turns = (0..<n).map { turn($0, duration: duration, number: $0.isMultiple(of: 2) ? 4 : 6) }
            var bad = turn(90, number: 4)
            bad.status = .untimed
            turns += [bad, turn(91, number: 2), turn(92, duration: 2.49, number: 6), turn(93, number: 6)]
            return try VoiceSession.enroll(metadata: metadata, turns: turns, numbers: [4, 6]) { t in
                if t.turnIndex == 93 { return (0.349, self.vector()) }
                XCTAssertLessThan(t.turnIndex, n)
                return (0.35, self.vector(outlier && t.turnIndex == n - 1 ? 1 : 0))
            }
        }
        XCTAssertThrowsError(try enroll(4, duration: 10))
        XCTAssertThrowsError(try enroll(5, duration: 2.99))
        XCTAssertThrowsError(try enroll(5, duration: 5, outlier: true))
        XCTAssertThrowsError(try enroll(6, duration: 2.5, outlier: true))
        let pooled = try enroll(6, outlier: true)
        XCTAssertEqual(pooled.cleanSeconds, 15)
        XCTAssertEqual(pooled.cleanTurnCount, 5)
        XCTAssertEqual(pooled.sourceTurnIndices, Array(0..<5))
        XCTAssertEqual(pooled.sourceRemoteNumbers, [4, 6])
        XCTAssertEqual(pooled.centroid, vector())
        try store.update { try $0.upsert(name: "A", session: pooled) }
        try store.update { try $0.upsert(name: "a", session: pooled) }
        let people = try store.snapshot().library.people
        XCTAssertEqual(people.count, 1)
        XCTAssertEqual(people.first?.sessions.count, 1)
        XCTAssertEqual(people.first?.sessions.first?.sourceRemoteNumbers, [4, 6])
    }

    func testProfileWeightVersionsExclusionAndDeletes() throws {
        var library = VoiceprintLibrary()
        var long = session("one")
        long.cleanSeconds = 200
        long.cleanTurnCount = 60
        try library.upsert(name: "A", session: long)
        try library.upsert(name: "a", session: session("two", axis: 1))
        try library.upsert(name: "B", session: session("two"))
        var old = session("one", axis: 2)
        old.modelVersion = "old"
        try library.upsert(name: "A", session: old)
        var incompatible = session("two", axis: 3)
        incompatible.preprocessingVersion = "old"
        try library.upsert(name: "A", session: incompatible)
        let a = try XCTUnwrap(library.profiles(excludingRecordingId: "three")["A"])
        XCTAssertEqual(a[0], sqrt(0.5), accuracy: 0.00001)
        XCTAssertEqual(a[1], a[0])
        XCTAssertEqual(try library.profiles(excludingRecordingId: "two"), ["A": vector()])
        try library.delete("a", recording: "one")
        XCTAssertEqual(library.people[0].sessions.count, 3)
        XCTAssertTrue(library.people[0].sessions.contains(old))
        XCTAssertThrowsError(try library.delete("A", recording: "one"))
        try library.delete("A", recording: "two")
        XCTAssertEqual(library.people[0].sessions, [old, incompatible])
        try library.delete("A", recording: "one", allVersions: true)
        XCTAssertEqual(library.people[0].sessions, [incompatible])
        try library.delete(library.people[0].id.uuidString, recording: nil)
        try library.delete("b", recording: "two")
        XCTAssertTrue(library.people.isEmpty)
        XCTAssertThrowsError(try Voiceprint.unit([]))
        XCTAssertThrowsError(try Voiceprint.unit(Array(repeating: .nan, count: 256)))
        XCTAssertThrowsError(try Voiceprint.unit(Array(repeating: 0, count: 256)))
    }

    func testPrivateStoreRejectsUnsafeFileAndDirectory() throws {
        try store.update { try $0.upsert(name: "A", session: session("one")) }
        let dir = store.url.deletingLastPathComponent()
        func mode(_ url: URL) throws -> Int {
            try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int)
        }
        func rejected(_ target: VoiceprintStore) {
            XCTAssertThrowsError(try target.snapshot())
            XCTAssertThrowsError(try target.update { _ in })
        }
        XCTAssertEqual(try mode(dir), 0o700)
        XCTAssertEqual(try mode(store.url), 0o600)
        let alias = folder.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: dir)
        rejected(VoiceprintStore(url: alias.appendingPathComponent("voices.json")))
        XCTAssertEqual(chmod(dir.path, 0o755), 0)
        rejected(store)
        XCTAssertEqual(chmod(dir.path, 0o700), 0)
        XCTAssertEqual(chmod(store.url.path, 0o644), 0)
        rejected(store)
        let other = dir.appendingPathComponent("other")
        try FileManager.default.moveItem(at: store.url, to: other)
        XCTAssertEqual(chmod(other.path, 0o600), 0)
        try FileManager.default.createSymbolicLink(at: store.url, withDestinationURL: other)
        rejected(store)
    }

    private func prepare() throws {
        try store.update { try $0.upsert(name: "A", session: session("other")) }
        try MeetingStorage.writeAtomicJSON(metadata, to: cache.metadata)
        try Data("words".utf8).write(to: cache.scribe)
        try Data("transcript".utf8).write(to: cache.transcript)
        try Data().write(to: cache.audio)
    }

    func testCacheVersionsHashesAndMissingInputs() throws {
        try prepare()
        let valid = try XCTUnwrap(cache.pending()).evidence
        func save(_ evidence: VoiceEvidence) throws {
            try MeetingStorage.encoder().encode(evidence).write(to: cache.file)
        }
        try save(valid)
        try cache.generate(models: folder)
        XCTAssertNil(try cache.pending())
        XCTAssertTrue(FileManager.default.fileExists(atPath: cache.file.path))
        let mutations: [(inout VoiceEvidence) -> Void] = [
            { $0.schemaVersion += 1 }, { $0.modelVersion = "old" }, { $0.preprocessingVersion = "old" },
            { $0.scribeRemoteSHA256 = "" }, { $0.transcriptSHA256 = "" }, { $0.voicesSHA256 = "" }
        ]
        for mutate in mutations {
            var old = valid
            mutate(&old)
            try save(old)
            XCTAssertThrowsError(try cache.generate(models: folder))
            XCTAssertFalse(FileManager.default.fileExists(atPath: cache.file.path))
        }
        try save(valid)
        try store.update { $0.people = [] }
        XCTAssertNil(try cache.pending())
        XCTAssertFalse(FileManager.default.fileExists(atPath: cache.file.path))
        try save(valid)
        try store.update { try $0.upsert(name: "A", session: session("current")) }
        XCTAssertNil(try cache.pending())
        XCTAssertFalse(FileManager.default.fileExists(atPath: cache.file.path))
        try save(valid)
        try FileManager.default.removeItem(at: store.url)
        XCTAssertNil(try cache.pending())
        XCTAssertFalse(FileManager.default.fileExists(atPath: cache.file.path))
        try prepare()
        try save(valid)
        try FileManager.default.removeItem(at: cache.scribe)
        XCTAssertNil(try cache.pending())
        XCTAssertFalse(FileManager.default.fileExists(atPath: cache.file.path))
    }

    func testActivityAndResamplingNonzeroOffset() throws {
        var activity = VoiceActivity()
        activity.add(Array(repeating: 0.003, count: 320 * 65 + 1))
        activity.add(Array(repeating: 0.004, count: 320 * 35 - 1))
        XCTAssertEqual(activity.ratio, 0.35)
        let url = folder.appendingPathComponent("stereo.caf")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2))
        do {
            var settings = format.settings
            settings[AVLinearPCMIsNonInterleaved] = false
            let file = try AVAudioFile(forWriting: url, settings: settings)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 144000))
            buffer.frameLength = 144000
            for channel in 0..<2 {
                let ptr = buffer.floatChannelData![channel]
                ptr.update(repeating: 0, count: 48000)
                (ptr + 48000).update(repeating: 0.25, count: 96000)
            }
            try file.write(from: buffer)
        }
        let source = try VoiceAudio(url: url)
        XCTAssertEqual(try source.bounds(start: -2, end: 5), 0..<48000)
        XCTAssertThrowsError(try source.bounds(start: 5, end: 6))
        let samples = try source.samples(16000..<48000)
        XCTAssertEqual(samples.count, 32000)
        XCTAssertEqual(samples[100], 0.25, accuracy: 0.001)
        XCTAssertEqual(try source.samples(0..<16000)[100], 0, accuracy: 0.001)
    }
}

extension VoiceprintTests {
    func testRunnerSkipsValidCacheAndMissingAudioThenCancelsRunningChild() async throws {
        try prepare()
        let models = folder.appendingPathComponent("models")
        for path in VoiceModels.manifest.keys {
            let url = models.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: url)
        }
        let helper = folder.appendingPathComponent("helper")
        let marker = folder.appendingPathComponent("started")
        let script = "#!/bin/sh\necho $$ > \"$2/started\"\nexec /bin/sleep 10\n"
        try Data(script.utf8).write(to: helper)
        XCTAssertEqual(chmod(helper.path, 0o700), 0)
        let runner = VoiceprintRunner(store: store, models: models, executable: helper, timeout: .seconds(3))
        let good = try XCTUnwrap(cache.pending()).evidence
        try MeetingStorage.encoder().encode(good).write(to: cache.file)
        await runner.prepareEvidenceIfAvailable(in: folder)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        try FileManager.default.removeItem(at: cache.audio)
        try Data("changed".utf8).write(to: cache.transcript)
        await runner.prepareEvidenceIfAvailable(in: folder)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: cache.file.path))

        try Data().write(to: cache.audio)
        let started = expectation(description: "child wrote PID")
        let fd = open(folder.path, O_EVTONLY)
        let watcher = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: .write, queue: .global())
        watcher.setEventHandler {
            if FileManager.default.fileExists(atPath: marker.path) { started.fulfill() }
        }
        watcher.setCancelHandler { close(fd) }
        watcher.resume()
        let task = Task { [folder = folder!] in await runner.prepareEvidenceIfAvailable(in: folder) }
        await fulfillment(of: [started], timeout: 2)
        watcher.cancel()
        let pid = try XCTUnwrap(Int32(String(contentsOf: marker).trimmingCharacters(in: .whitespacesAndNewlines)))
        let exited = expectation(description: "child exited")
        let process = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .global())
        process.setEventHandler { exited.fulfill() }
        process.resume()
        task.cancel()
        await task.value
        await fulfillment(of: [exited], timeout: 1)
        process.cancel()
    }

    func testCLIRejectsSetupOnMatchAndDeletesByRecordingThenUUID() throws {
        XCTAssertThrowsError(try VoiceprintCLI.run("--voice-match", arguments: [folder.path, "--setup-if-needed"]))
        try store.update {
            try $0.upsert(name: " Mia \n", session: session("one"))
            try $0.upsert(name: "Mia", session: session("two"))
            var old = session("one")
            old.preprocessingVersion = "old"
            try $0.upsert(name: "Mia ", session: old)
            old.modelVersion = "old"
            try $0.upsert(name: "mia", session: old)
        }
        XCTAssertEqual(try store.snapshot().library.people.map(\.name), ["Mia"])
        XCTAssertThrowsError(try store.update { try $0.upsert(name: " \n", session: session("three")) })
        XCTAssertThrowsError(try store.update { try $0.delete(" \n", recording: nil) })
        XCTAssertThrowsError(try VoiceprintCLI.run("--voice-enroll", arguments: [" \n"]))
        XCTAssertThrowsError(try VoiceprintCLI.run("--voice-delete", arguments: ["Mia", "--all-versions", "--voices", store.url.path]))
        let args = [" MIA \n", "--recording", "one", "--voices", store.url.path]
        try VoiceprintCLI.run("--voice-delete", arguments: args)
        let scoped = try XCTUnwrap(store.snapshot().library.people.first)
        XCTAssertEqual(scoped.sessions.map(\.recordingId), ["two", "one", "one"])
        XCTAssertEqual(scoped.sessions.suffix(2).map(\.preprocessingVersion), ["old", "old"])
        try VoiceprintCLI.run("--voice-delete", arguments: args + ["--all-versions"])
        let person = try XCTUnwrap(store.snapshot().library.people.first)
        XCTAssertEqual(person.sessions.map(\.recordingId), ["two"])
        try VoiceprintCLI.run("--voice-delete", arguments: [person.id.uuidString, "--voices", store.url.path])
        XCTAssertTrue(try store.snapshot().library.people.isEmpty)
    }
}

extension VoiceprintTests {
    func testMeetingSpecUsesDistinctVoiceprintID() throws {
        let spec = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("docs/spec")
        let files = try FileManager.default.contentsOfDirectory(at: spec, includingPropertiesForKeys: nil)
        let headings = try files.filter { $0.pathExtension == "md" }.flatMap {
            try String(contentsOf: $0, encoding: .utf8).split(separator: "\n").filter { $0.hasPrefix("## MAC-") }
        }
        XCTAssertEqual(headings.filter { $0.hasPrefix("## MAC-23 ") }.count, 1)
        XCTAssertEqual(headings.filter { $0.hasPrefix("## MAC-28 ") }, ["## MAC-28 · Suggest names for remote turns"])
    }

    func testMillisecondGatesAndUnmeasuredActivity() throws {
        let remote = response([word(0.518, 2.018), word(1.528, 4.028, "b"), word(6, 7), word(10, nil)])
        let markdown = TranscriptMerger.markdown(folder: folder, metadata: metadata, audioFiles: [], mic: nil, remote: remote)
        let turns = try VoiceTurnEvidence.aligned(remote, transcript: markdown)
        XCTAssertEqual(turns.map(\.status), [.unknown, .unknown, .short, .untimed])
        XCTAssertEqual(turns.map(\.durationMs), [1500, 2500, 1000, 0])
        var match = turn(number: 2)
        match.score(["Mia": 0.8])
        var accumulator = VoiceSpeakerSummary.Accumulator(match)
        accumulator.add(match, scores: ["Mia": 0.8])
        accumulator.add(turns[1], scores: ["Mia": 0.2])
        XCTAssertTrue(accumulator.summary.mixed)

        let candidates = [turns[1]] + (2...6).map { turn($0, duration: 2.5, number: 2) }
        let enrolled = try VoiceSession.enroll(metadata: metadata, turns: candidates, numbers: [2]) { _ in (1, self.vector()) }
        XCTAssertEqual(enrolled.cleanTurnCount, 6)
        XCTAssertEqual(enrolled.cleanSeconds, 15)

        // Summing the same durations in Double gives 14.999999999999998.
        let exact = [2.518, 2.518, 2.518, 3, 4.446].enumerated().map { turn($0.offset, duration: $0.element) }
        let total = try VoiceSession.enroll(metadata: metadata, turns: exact, numbers: [1]) { _ in (1, self.vector()) }
        XCTAssertEqual(total.cleanSeconds, 15)
        var quiet = turn()
        quiet.status = .quiet
        quiet.activeFrameRatio = 0
        let data = try MeetingStorage.encoder().encode([turns[2], turns[3], quiet])
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        XCTAssertNil(json[0]["activeFrameRatio"])
        XCTAssertNil(json[1]["activeFrameRatio"])
        XCTAssertEqual(json[2]["activeFrameRatio"] as? Double, 0)
    }

    func testCustomOutputOnlyReplacesEvidence() throws {
        for name in ["ingest.json", "mic.flac", "another.json"] {
            let output = folder.appendingPathComponent(name)
            let original = Data((name == "mic.flac" ? "fLaC" : #"{"schemaVersion":1,"turns":[]}"#).utf8)
            try original.write(to: output)
            let args = [folder.path, "--voices", store.url.path, "--output", output.path]
            XCTAssertThrowsError(try VoiceprintCLI.run("--voice-match", arguments: args)) { error in
                XCTAssertTrue(error.localizedDescription.contains("unrecognized voice evidence"))
            }
            XCTAssertEqual(try Data(contentsOf: output), original)
        }
        try prepare()
        var custom = cache
        custom.output = folder.appendingPathComponent("scratch.json")
        let valid = try XCTUnwrap(custom.pending()).evidence
        var future = valid
        future.schemaVersion += 1
        try MeetingStorage.writeAtomicJSON(future, to: custom.file)
        XCTAssertThrowsError(try custom.pending())
        XCTAssertTrue(FileManager.default.fileExists(atPath: custom.file.path))
        var legacy = valid
        var short = turn(duration: 1)
        short.status = .short
        short.activeFrameRatio = 0
        legacy.turns = [short]
        try MeetingStorage.writeAtomicJSON(legacy, to: custom.file)
        XCTAssertNotNil(try custom.pending())
        XCTAssertFalse(FileManager.default.fileExists(atPath: custom.file.path))
        try MeetingStorage.writeAtomicJSON(valid, to: custom.file)
        XCTAssertNil(try custom.pending())
        XCTAssertTrue(FileManager.default.fileExists(atPath: custom.file.path))
        try Data("different".utf8).write(to: cache.transcript)
        XCTAssertNotNil(try custom.pending())
        XCTAssertFalse(FileManager.default.fileExists(atPath: custom.file.path))
    }

    func testForbiddenVoiceRootsAndAncestorSymlinks() throws {
        let fm = FileManager.default
        for root in [MeetingPaths.recordingsRoot, MeetingPaths.meRoot] {
            let alias = folder.appendingPathComponent(UUID().uuidString)
            try fm.createSymbolicLink(at: alias, withDestinationURL: root)
            for parent in [root, alias] {
                let path = parent.appendingPathComponent("missing/../private/voices.json")
                XCTAssertThrowsError(try VoiceprintCLI.run("--voice-list", arguments: ["--voices", path.path])) {
                    XCTAssertTrue($0.localizedDescription.contains("outside MeetingRecordings and LifeBase"), $0.localizedDescription)
                }
            }
        }
        try prepare()
        let link = folder.appendingPathComponent("ancestor")
        try fm.createSymbolicLink(at: link, withDestinationURL: folder)
        for relative in ["private/voices.json", "missing/private/voices.json"] {
            let unsafe = VoiceprintStore(url: link.appendingPathComponent(relative))
            XCTAssertThrowsError(try unsafe.snapshot())
            XCTAssertThrowsError(try unsafe.update { _ in })
            XCTAssertThrowsError(try VoiceprintCLI.run("--voice-list", arguments: ["--voices", unsafe.url.path]))
        }
        XCTAssertFalse(fm.fileExists(atPath: folder.appendingPathComponent("missing").path))
    }

    func testMissingMatchFolderIsCLIErrorButRunnerContinues() async throws {
        let missing = folder.appendingPathComponent("missing")
        XCTAssertThrowsError(try VoiceprintCLI.run("--voice-match", arguments: [missing.path, "--voices", store.url.path])) {
            XCTAssertTrue($0.localizedDescription.contains("Recording folder does not exist"))
        }
        await VoiceprintRunner(store: store).prepareEvidenceIfAvailable(in: missing)
        XCTAssertFalse(FileManager.default.fileExists(atPath: missing.path))
    }

    func testEightKHzResamplingDrainsFinalFrames() throws {
        let url = folder.appendingPathComponent("tail.caf")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 8000, channels: 1))
        let frames = 72_015
        do {
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
            buffer.frameLength = buffer.frameCapacity
            let ptr = buffer.floatChannelData![0]
            ptr.update(repeating: 0, count: frames - 200)
            (ptr + frames - 200).update(repeating: 0.5, count: 200)
            try file.write(from: buffer)
        }
        let source = try VoiceAudio(url: url)
        for offset in [0, 16_000] {
            let samples = try source.samples(offset..<(frames * 2))
            XCTAssertEqual(samples.count, frames * 2 - offset)
            XCTAssertEqual(samples[samples.count - 100], 0.5, accuracy: 0.001)
            XCTAssertGreaterThan(try XCTUnwrap(samples.last), 0.1)
        }
    }
}
