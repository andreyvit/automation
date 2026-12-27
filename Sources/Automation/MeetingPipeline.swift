import AVFoundation
import Foundation
import os

final class MeetingPipeline: Sendable {
    typealias MetadataUpdater = (URL, (inout MeetingMetadata) -> Void) -> MeetingMetadata?
    typealias Progress = @Sendable (MeetingProcessingStage) -> Void

    private let scribe: ScribeBatchClient
    private let t3MCP: T3MCPClient
    private let voiceprints: VoiceprintRunner
    private let active = OSAllocatedUnfairLock(initialState: Set<URL>())

    init(scribe: ScribeBatchClient = ScribeBatchClient(), t3MCP: T3MCPClient = T3MCPClient(),
         voiceprints: VoiceprintRunner = VoiceprintRunner()) {
        self.voiceprints = voiceprints
        self.scribe = scribe
        self.t3MCP = t3MCP
    }

    func process(folder: URL, forceT3: Bool = false, metadataUpdater: @escaping MetadataUpdater,
                 onProgress: @escaping Progress) async {
        await run(folder: folder, transcribe: true, forceT3: forceT3, update: metadataUpdater, onProgress: onProgress)
    }

    func launchT3Only(folder: URL, metadataUpdater: @escaping MetadataUpdater, onProgress: @escaping Progress) async {
        await run(folder: folder, transcribe: false, forceT3: true, update: metadataUpdater, onProgress: onProgress)
    }

    private func run(folder: URL, transcribe: Bool, forceT3: Bool, update: MetadataUpdater, onProgress: Progress) async {
        let key = folder.standardizedFileURL
        guard active.withLock({ $0.insert(key).inserted }) else { return }
        defer { active.withLock { _ = $0.remove(key) } }

        let transcript = folder.appendingPathComponent("transcript.md")
        let metadataFile = folder.appendingPathComponent("metadata.json")
        let saveError = Failure("Could not save metadata.json in \(folder.lastPathComponent).")
        do {
            var metadata = try MeetingStorage.readJSON(MeetingMetadata.self, from: metadataFile)
            let record = RecordingRecord(folder: folder, metadata: metadata, ingest: nil)
            let transcriptExists = FileManager.default.fileExists(atPath: transcript.path)
            let needsRetryTrack = transcribe && (
                Self.hasUncachedEligibleTrack(record: record, folder: folder)
                || (metadata.lastError != nil && Self.hasAnyEligibleTrack(record: record))
            )
            var warnings: [String] = []
            if !transcriptExists || needsRetryTrack {
                guard transcribe else { throw Failure("Missing transcript.md. Retry transcription first.") }
                onProgress(.transcribing)
                async let mic = track("mic", file: record.micAudioURL, info: record.metadata.micTrack, folder: folder)
                async let remote = track("remote", file: record.remoteAudioURL, info: record.metadata.remoteTrack, folder: folder)
                let (local, others) = await (mic, remote)
                warnings = [local.warning, others.warning].compactMap { $0 }
                guard local.response != nil || others.response != nil else {
                    throw Failure(warnings.isEmpty ? "No usable mic or remote audio." : warnings.joined(separator: " "))
                }
                let markdown = TranscriptMerger.markdown(
                    folder: folder, metadata: metadata, audioFiles: [record.micAudioURL, record.remoteAudioURL].compactMap { $0 },
                    mic: local.response, remote: others.response
                )
                try markdown.write(to: transcript, atomically: true, encoding: .utf8)
                let failedMessages = [local.failed ? local.warning : nil, others.failed ? others.warning : nil].compactMap { $0 }
                if !failedMessages.isEmpty {
                    _ = update(folder) { current in
                        current.rawTranscriptFile = transcript.lastPathComponent
                        for warning in warnings where !current.warnings.contains(warning) { current.warnings.append(warning) }
                    }
                    throw Failure(failedMessages.joined(separator: " "))
                }
            }
            if metadata.rawTranscriptFile != transcript.lastPathComponent || !warnings.isEmpty || metadata.lastError != nil {
                guard let saved = update(folder, { current in
                    current.rawTranscriptFile = transcript.lastPathComponent
                    for warning in warnings where !current.warnings.contains(warning) { current.warnings.append(warning) }
                    current.lastError = nil
                }) else { throw saveError }
                metadata = saved
            }

            guard metadata.t3ThreadId == nil else { return }
            if !forceT3 {
                guard (metadata.durationSeconds ?? 0) >= 60,
                      !FileManager.default.fileExists(atPath: folder.appendingPathComponent("ingest.json").path) else { return }
            }
            onProgress(.launchingT3)
            // Persist the replay key before any request can reach T3, even on manual retries.
            guard let saved = update(folder, { current in
                if current.t3ThreadId == nil && current.t3ClientRequestId == nil {
                    current.t3ClientRequestId = UUID().uuidString
                }
            }) else { throw saveError }
            guard saved.t3ThreadId == nil else { return }
            guard let requestId = saved.t3ClientRequestId else { throw saveError }
            await voiceprints.prepareEvidenceIfAvailable(in: folder)
            let threadId = try await t3MCP.launchMeetingIngestion(folder: folder, metadata: saved, clientRequestId: requestId)
            guard update(folder, { current in
                current.t3ThreadId = threadId
                current.t3LaunchedAt = Date()
                current.lastError = nil
            }) != nil else { throw saveError }
        } catch {
            let message = error.localizedDescription
            _ = update(folder) { $0.lastError = message }
            onProgress(.failed(message))
        }
    }

    private struct TrackResult {
        var response: ScribeBatchResponse?
        var warning: String?
        var failed = false
    }

    private static func hasAnyEligibleTrack(record: RecordingRecord) -> Bool {
        let candidates: [(URL?, TrackCaptureInfo?)] = [
            (record.micAudioURL, record.metadata.micTrack),
            (record.remoteAudioURL, record.metadata.remoteTrack),
        ]
        for (file, info) in candidates {
            guard let file else { continue }
            if (try? hasAudio(file, info: info)) == true { return true }
        }
        return false
    }

    private static func hasUncachedEligibleTrack(record: RecordingRecord, folder: URL) -> Bool {
        let candidates: [(String, URL?, TrackCaptureInfo?)] = [
            ("mic", record.micAudioURL, record.metadata.micTrack),
            ("remote", record.remoteAudioURL, record.metadata.remoteTrack),
        ]
        for (name, file, info) in candidates {
            guard let file else { continue }
            let cache = folder.appendingPathComponent(".scribe-\(name).json")
            if FileManager.default.fileExists(atPath: cache.path) { continue }
            if (try? hasAudio(file, info: info)) == true { return true }
        }
        return false
    }

    private func track(_ name: String, file: URL?, info: TrackCaptureInfo?, folder: URL) async -> TrackResult {
        let cache = folder.appendingPathComponent(".scribe-\(name).json")
        if let response = try? MeetingStorage.readJSON(ScribeBatchResponse.self, from: cache) {
            return TrackResult(response: response)
        }
        guard let file else {
            return TrackResult(warning: info?.hadAudio == true ? "Missing \(name) audio file." : nil)
        }
        do {
            guard try Self.hasAudio(file, info: info) else { return TrackResult() }
            let response = try await scribe.transcribe(file: file, diarize: name == "remote")
            do {
                try MeetingStorage.writeAtomicJSON(response, to: cache)
                return TrackResult(response: response)
            } catch {
                return TrackResult(response: response, warning: "Cannot cache \(name) transcription. \(error.localizedDescription)")
            }
        } catch {
            return TrackResult(warning: "Scribe failed for \(name). \(error.localizedDescription)", failed: true)
        }
    }

    private static func hasAudio(_ file: URL, info: TrackCaptureInfo?) throws -> Bool {
        let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size > 0, file.pathExtension != "pcm" || size >= 3200 else { return false }
        if let info {
            return info.hadAudio && info.peakLevel > 0 && info.durationSeconds >= 0.1 && info.frameCount > 0
        }
        // A recovered recording may have no capture statistics. Stop at the first nonzero sample.
        if file.pathExtension == "pcm" {
            let input = try FileHandle(forReadingFrom: file)
            defer { try? input.close() }
            while let chunk = try input.read(upToCount: 65536), !chunk.isEmpty {
                if chunk.contains(where: { $0 != 0 }) { return true }
            }
            return false
        }
        let input = try AVAudioFile(forReading: file)
        guard Double(input.length) >= input.processingFormat.sampleRate * 0.1,
              let buffer = AVAudioPCMBuffer(pcmFormat: input.processingFormat, frameCapacity: 16384) else { return false }
        while input.framePosition < input.length {
            try input.read(into: buffer)
            guard buffer.frameLength > 0, let samples = buffer.floatChannelData else { break }
            if UnsafeBufferPointer(start: samples[0], count: Int(buffer.frameLength)).contains(where: { $0 != 0 }) {
                return true
            }
        }
        return false
    }

    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }
}
