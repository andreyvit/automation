import AudioToolbox
import Foundation

struct MeetingAudioError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }

    static func check(_ status: OSStatus, _ operation: String) throws {
        guard status == noErr else { throw MeetingAudioError("\(operation) (Core Audio \(status)).") }
    }
}

enum MeetingFlacEncoder {
    private static let chunkFrames = 32_768

    // Keep the source until the caller has also committed metadata.json.
    static func encodePCMToFLAC(pcmURL: URL, destinationURL: URL, sampleRate: Int = 16_000) throws -> TrackCaptureInfo {
        let input = try FileHandle(forReadingFrom: pcmURL)
        defer { try? input.close() }
        let bytes = try input.seekToEnd()
        guard bytes > 0, bytes % 2 == 0, sampleRate > 0 else {
            throw MeetingAudioError("Empty or incomplete PCM in \(pcmURL.lastPathComponent).")
        }
        try input.seek(toOffset: 0)
        let expected = Int64(bytes / 2)
        let temporary = destinationURL.deletingLastPathComponent().appendingPathComponent(".\(UUID()).flac")
        defer { try? FileManager.default.removeItem(at: temporary) }

        var flac = AudioStreamBasicDescription()
        flac.mFormatID = kAudioFormatFLAC
        flac.mFormatFlags = kAppleLosslessFormatFlag_16BitSourceData
        flac.mSampleRate = Double(sampleRate)
        flac.mChannelsPerFrame = 1
        var size = UInt32(MemoryLayout.size(ofValue: flac))
        try MeetingAudioError.check(AudioFormatGetProperty(kAudioFormatProperty_FormatInfo, 0, nil, &size, &flac),
                                    "Cannot configure FLAC")
        // Core Audio can dispose successfully with an empty FLAC if no whole packet was written.
        flac.mFramesPerPacket = UInt32(min(Int64(flac.mFramesPerPacket), expected))
        var file: ExtAudioFileRef?
        try MeetingAudioError.check(ExtAudioFileCreateWithURL(temporary as CFURL, kAudioFileFLACType,
                                                              &flac, nil, 0, &file), "Cannot create FLAC")
        guard let file else { throw MeetingAudioError("No FLAC encoder.") }
        var peak: UInt16 = 0
        do {
            try setPCMFormat(file, sampleRate: sampleRate)
            while var chunk = try input.read(upToCount: chunkFrames * 2), !chunk.isEmpty {
                guard chunk.count % 2 == 0 else { throw MeetingAudioError("Incomplete PCM frame.") }
                try chunk.withUnsafeMutableBytes { raw in
                    for value in raw.bindMemory(to: Int16.self) { peak = max(peak, value.magnitude) }
                    var buffers = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                        mNumberChannels: 1, mDataByteSize: UInt32(raw.count), mData: raw.baseAddress))
                    try MeetingAudioError.check(ExtAudioFileWrite(file, UInt32(raw.count / 2), &buffers),
                                                "Cannot write FLAC")
                }
            }
        } catch {
            ExtAudioFileDispose(file)
            throw error
        }
        try MeetingAudioError.check(ExtAudioFileDispose(file), "Cannot finish FLAC")
        try verify(temporary, source: input, sampleRate: sampleRate, expected: expected)
        // Both paths are in the destination directory. rename atomically replaces an old export.
        guard rename(temporary.path, destinationURL.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return TrackCaptureInfo(filename: destinationURL.lastPathComponent, frameCount: expected,
                                sampleRate: sampleRate, durationSeconds: Double(expected) / Double(sampleRate),
                                peakLevel: Float(peak) / 32768, hadAudio: peak > 0)
    }

    private static func setPCMFormat(_ file: ExtAudioFileRef, sampleRate: Int) throws {
        var pcm = AudioStreamBasicDescription(mSampleRate: Double(sampleRate), mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 2, mFramesPerPacket: 1, mBytesPerFrame: 2, mChannelsPerFrame: 1,
            mBitsPerChannel: 16, mReserved: 0)
        try MeetingAudioError.check(ExtAudioFileSetProperty(file, kExtAudioFileProperty_ClientDataFormat,
            UInt32(MemoryLayout.size(ofValue: pcm)), &pcm), "Cannot configure PCM")
    }

    private static func verify(_ url: URL, source: FileHandle, sampleRate: Int, expected: Int64) throws {
        var reader: ExtAudioFileRef?
        try MeetingAudioError.check(ExtAudioFileOpenURL(url as CFURL, &reader), "Cannot reopen FLAC")
        guard let reader else { throw MeetingAudioError("No FLAC decoder.") }
        defer { ExtAudioFileDispose(reader) }
        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout.size(ofValue: format))
        try MeetingAudioError.check(ExtAudioFileGetProperty(reader, kExtAudioFileProperty_FileDataFormat,
                                                            &size, &format), "Cannot read FLAC format")
        guard format.mFormatID == kAudioFormatFLAC, format.mChannelsPerFrame == 1,
              format.mSampleRate == Double(sampleRate) else { throw MeetingAudioError("Unexpected FLAC format.") }
        try setPCMFormat(reader, sampleRate: sampleRate)
        try source.seek(toOffset: 0)
        var decoded = Data(count: chunkFrames * 2)
        var total: Int64 = 0
        while true {
            var frames = UInt32(chunkFrames)
            try decoded.withUnsafeMutableBytes { raw in
                var buffers = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                    mNumberChannels: 1, mDataByteSize: UInt32(raw.count), mData: raw.baseAddress))
                try MeetingAudioError.check(ExtAudioFileRead(reader, &frames, &buffers), "Cannot decode FLAC")
            }
            guard frames > 0 else { break }
            total += Int64(frames)
            let count = Int(frames) * 2
            guard try source.read(upToCount: count) == decoded.prefix(count) else {
                throw MeetingAudioError("Decoded FLAC samples differ from PCM.")
            }
        }
        guard total == expected else { throw MeetingAudioError("Decoded \(total) of \(expected) FLAC frames.") }
    }

    static func finalizeLiveFolder(_ liveDir: URL) -> MeetingCaptureResult {
        do {
            let manifest = try MeetingStorage.readJSON(LiveRecordingManifest.self,
                                                        from: liveDir.appendingPathComponent("live.json"))
            return finalizeLiveFolder(liveDir, manifest: manifest)
        } catch {
            return MeetingCaptureResult(id: liveDir.lastPathComponent, destinationFolder: liveDir, endedAt: Date(),
                durationSeconds: 0, warnings: ["Cannot recover \(liveDir.path): \(error.localizedDescription)"])
        }
    }

    static func finalizeLiveFolder(_ liveDir: URL, manifest: LiveRecordingManifest, stoppedAt: Date? = nil,
                                   micDelaySeconds: Double? = nil, warnings: [String] = []) -> MeetingCaptureResult {
        let fm = FileManager.default
        let folder = URL(fileURLWithPath: manifest.destinationFolder, isDirectory: true)
        let metadataURL = folder.appendingPathComponent("metadata.json")
        var result = MeetingCaptureResult(id: manifest.id, destinationFolder: folder,
            endedAt: stoppedAt ?? manifest.startedAt, durationSeconds: 0, micDelaySeconds: micDelaySeconds,
            warnings: warnings)
        var verified: [URL] = []
        var fallback: [(source: URL, destination: URL)] = []
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            var metadata = MeetingMetadata(id: manifest.id, startedAt: manifest.startedAt, trigger: manifest.trigger,
                appName: manifest.appName, bundleIdentifier: manifest.bundleIdentifier,
                meetingTitle: manifest.meetingTitle, speakers: manifest.speakers)
            if fm.fileExists(atPath: metadataURL.path) {
                do {
                    metadata = try MeetingStorage.readJSON(MeetingMetadata.self, from: metadataURL)
                } catch let error as DecodingError {
                    let backup = folder.appendingPathComponent("metadata-\(UUID()).json")
                    try fm.moveItem(at: metadataURL, to: backup)
                    result.warnings.append("Saved unreadable metadata as \(backup.lastPathComponent): \(error.localizedDescription)")
                }
                guard metadata.id == manifest.id else { throw MeetingAudioError("Recording folder already in use.") }
                metadata.mergeSpeakers(manifest.speakers)
                metadata.appName = metadata.appName ?? manifest.appName
                metadata.bundleIdentifier = metadata.bundleIdentifier ?? manifest.bundleIdentifier
                metadata.meetingTitle = metadata.meetingTitle ?? manifest.meetingTitle
            }

            func track(_ name: String, previous: TrackCaptureInfo?) -> TrackCaptureInfo? {
                let source = liveDir.appendingPathComponent("\(name).pcm")
                let raw = folder.appendingPathComponent("\(name).pcm")
                let rate = manifest.sampleRate
                guard fm.fileExists(atPath: source.path) else {
                    if let previous, fm.fileExists(atPath: folder.appendingPathComponent(previous.filename).path) {
                        return previous
                    }
                    result.warnings.append("Missing \(name).pcm.")
                    return nil
                }
                do {
                    let info = try encodePCMToFLAC(pcmURL: source,
                        destinationURL: folder.appendingPathComponent("\(name).flac"), sampleRate: rate)
                    verified.append(source)
                    if !info.hadAudio { result.warnings.append("No audible samples on \(name).") }
                    return info
                } catch {
                    let message = "\(name) FLAC failed: \(error.localizedDescription)"
                    result.warnings.append(message)
                    do {
                        let input = try FileHandle(forReadingFrom: source)
                        defer { try? input.close() }
                        var peak: UInt16 = 0
                        var frames: Int64 = 0
                        while let chunk = try input.read(upToCount: chunkFrames * 2), !chunk.isEmpty {
                            frames += Int64(chunk.count / 2)
                            chunk.withUnsafeBytes { raw in
                                for sample in raw.bindMemory(to: Int16.self) { peak = max(peak, sample.magnitude) }
                            }
                        }
                        guard !fm.fileExists(atPath: raw.path) else {
                            throw MeetingAudioError("Destination PCM already exists.")
                        }
                        fallback.append((source, raw))
                        return TrackCaptureInfo(filename: raw.lastPathComponent, frameCount: frames,
                            sampleRate: rate, durationSeconds: Double(frames) / Double(max(1, rate)),
                            peakLevel: Float(peak) / 32768, hadAudio: peak > 0, warning: message)
                    } catch {
                        result.warnings.append("Kept \(source.path): \(error.localizedDescription)")
                        return nil
                    }
                }
            }

            result.micTrack = track("mic", previous: metadata.micTrack)
            result.remoteTrack = track("remote", previous: metadata.remoteTrack)
            let duration = max(result.micTrack?.durationSeconds ?? 0, result.remoteTrack?.durationSeconds ?? 0)
            result.durationSeconds = max(duration, stoppedAt?.timeIntervalSince(manifest.startedAt) ?? 0)
            result.endedAt = stoppedAt ?? manifest.startedAt.addingTimeInterval(duration)
            result.micDelaySeconds = micDelaySeconds ?? metadata.micDelaySeconds
            metadata.endedAt = result.endedAt
            metadata.durationSeconds = result.durationSeconds
            metadata.micDelaySeconds = result.micDelaySeconds
            metadata.micTrack = result.micTrack
            metadata.remoteTrack = result.remoteTrack
            for warning in result.warnings where !metadata.warnings.contains(warning) {
                metadata.warnings.append(warning)
            }
            try MeetingStorage.writeAtomicJSON(metadata, to: metadataURL)
            // If the app dies before this point, every original is still in Live.
            // Move unencodable audio intact. Only verified FLACs let us discard PCM.
            for item in fallback { try fm.moveItem(at: item.source, to: item.destination) }
            for source in verified { try fm.removeItem(at: source) }
            let contents = try fm.contentsOfDirectory(atPath: liveDir.path)
            if contents == ["live.json"] {
                try fm.removeItem(at: liveDir.appendingPathComponent("live.json"))
                try fm.removeItem(at: liveDir)
            }
        } catch {
            result.warnings.append("Could not finish \(liveDir.path): \(error.localizedDescription)")
        }
        return result
    }
}
