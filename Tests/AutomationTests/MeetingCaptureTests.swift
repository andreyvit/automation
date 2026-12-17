import AVFoundation
import XCTest
@testable import Automation

final class MeetingCaptureTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent("MeetingCapture-\(UUID())")
    private var liveRoot: URL { root.appendingPathComponent("Live") }
    private var live: URL { liveRoot.appendingPathComponent("meeting") }
    private var destination: URL { root.appendingPathComponent("finished", isDirectory: true) }
    private var manifest: LiveRecordingManifest {
        LiveRecordingManifest(id: "meeting", startedAt: Date(timeIntervalSince1970: 1_700_000_000),
            destinationFolder: destination.path, sampleRate: 16000, trigger: .manual, appName: "Zoom",
            meetingTitle: "Call", speakers: ["Sam"])
    }

    override func setUpWithError() throws {
        try MeetingStorage.writeAtomicJSON(manifest, to: live.appendingPathComponent("live.json"))
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    private func sine(_ count: Int) -> Data {
        let samples = (0..<count).map { Int16(24_000 * sin(Double($0) * 2 * .pi * 440 / 16_000)) }
        return samples.withUnsafeBytes { Data($0) }
    }

    private func decode(_ url: URL) throws -> Data {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: false)
        XCTAssertEqual(file.fileFormat.sampleRate, 16_000)
        XCTAssertEqual(file.fileFormat.channelCount, 1)
        XCTAssertEqual(file.fileFormat.streamDescription.pointee.mFormatID, kAudioFormatFLAC)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4096))
        var result = Data()
        repeat {
            try file.read(into: buffer)
            result.append(Data(bytes: try XCTUnwrap(buffer.int16ChannelData?[0]), count: Int(buffer.frameLength) * 2))
        } while file.framePosition < file.length && buffer.frameLength > 0
        XCTAssertEqual(file.length, Int64(result.count / 2))
        return result
    }

    func testFLACRoundTripReplacesExistingExport() throws {
        let pcm = live.appendingPathComponent("mic.pcm")
        let flac = live.appendingPathComponent("mic.flac")
        let original = sine(96_017)
        try original.write(to: pcm)
        try Data("stale".utf8).write(to: flac)
        let info = try MeetingFlacEncoder.encodePCMToFLAC(pcmURL: pcm, destinationURL: flac, sampleRate: 16_000)
        XCTAssertEqual(info.frameCount, 96_017)
        XCTAssertTrue(info.hadAudio)
        XCTAssertEqual(info.peakLevel, 24000 / 32768.0, accuracy: 0.0001)
        XCTAssertEqual(info.durationSeconds, 96_017 / 16_000.0, accuracy: 0.00001)
        XCTAssertEqual(try decode(flac), original)
    }

    func testDamagedPCMIsPreservedAndOtherTrackFinishes() throws {
        let damaged = Data([1, 0, 2])
        let mic = live.appendingPathComponent("mic.pcm")
        try damaged.write(to: mic)
        let remote = sine(4301)
        try remote.write(to: live.appendingPathComponent("remote.pcm"))
        let result = MeetingFlacEncoder.finalizeLiveFolder(live)
        XCTAssertEqual(result.remoteTrack?.filename, "remote.flac", result.warnings.joined())
        XCTAssertEqual(result.micTrack?.filename, "mic.pcm")
        XCTAssertNotNil(result.micTrack?.warning)
        XCTAssertFalse(result.warnings.isEmpty)
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("mic.pcm")), damaged)
        XCTAssertEqual(try decode(destination.appendingPathComponent("remote.flac")), remote)
    }

    func testMissingPCMDoesNotPreventSilentTrackExport() throws {
        let silent = Data(count: 32000)
        try silent.write(to: live.appendingPathComponent("mic.pcm"))
        let result = MeetingFlacEncoder.finalizeLiveFolder(live)
        XCTAssertNil(result.remoteTrack)
        XCTAssertTrue(result.warnings.contains { $0.contains("remote.pcm") })
        XCTAssertEqual(result.micTrack?.hadAudio, false)
        XCTAssertEqual(try decode(destination.appendingPathComponent("mic.flac")), silent)
    }

    private func ticks(_ seconds: Double) -> UInt64 {
        AudioConvertNanosToHostTime(UInt64((seconds * 1e9).rounded()))
    }

    func testWriterPadsLeadingSilenceGapAndShortRestartOnOneTimeline() throws {
        let url = live.appendingPathComponent("mic.pcm")
        let writer = try PCMTrackWriter(url: url, recordingStartHostTime: ticks(10))
        func write(_ value: Int16, at time: Double, restart: Bool = false) throws {
            try writer.beginBuffer(at: ticks(time), restart: restart)
            try [Int16](repeating: value, count: 160).withUnsafeBufferPointer { try writer.append($0) }
        }
        try write(0, at: 10.25)
        XCTAssertFalse(writer.health.hasNonZeroAudio)
        try write(-16384, at: 10.26)
        XCTAssertEqual(writer.health.peakLevel, 0.5)
        try write(Int16.min, at: 11.5)
        try write(7, at: 11.75, restart: true)
        try writer.close()
        XCTAssertEqual(writer.firstFrameHostTime, ticks(10.25))
        XCTAssertEqual(writer.health.callbacks, 4)
        XCTAssertTrue(writer.health.hasNonZeroAudio)
        XCTAssertEqual(writer.health.peakLevel, 1)
        var expected = [Int16](repeating: 0, count: 28160)
        for i in 0..<160 {
            expected[4160 + i] = -16384
            expected[24000 + i] = .min
            expected[28000 + i] = 7
        }
        XCTAssertEqual(try Data(contentsOf: url), expected.withUnsafeBytes { Data($0) })
    }

    func testDiagnosticDelayIsMicMinusRemote() throws {
        let early = ticks(2.5)
        let late = ticks(3.75)
        XCTAssertEqual(try XCTUnwrap(PCMTrackWriter.micDelaySeconds(mic: early, remote: late)), -1.25, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(PCMTrackWriter.micDelaySeconds(mic: late, remote: early)), 1.25, accuracy: 1e-6)
        XCTAssertNil(PCMTrackWriter.micDelaySeconds(mic: nil, remote: early))
    }

    func testHALBuffersResampleDrainAndRestartIntoSameFile() throws {
        let url = live.appendingPathComponent("remote.pcm")
        let writer = try PCMTrackWriter(url: url, recordingStartHostTime: ticks(1))
        for (index, rate) in [48_000.0, 44_100.0].enumerated() {
            let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1))
            let frames = UInt32(rate / 100)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
            buffer.frameLength = frames
            let data = try XCTUnwrap(buffer.floatChannelData?[0])
            for i in 0..<Int(frames) { data[i] = 0.5 }
            let stream = try MeetingInputStream(format: format, writer: writer) { XCTFail($0) }
            for i in 0..<10 {
                let start = 1.0 + Double(index) * 2 + (i < 5 ? 0 : 1.0)
                stream.receive(buffer.audioBufferList, at: ticks(start + Double(i) / 100))
            }
            stream.finish()
            stream.finish()
        }
        try writer.close()
        let bytes = try Data(contentsOf: url)
        XCTAssertEqual(bytes.count, 2 * 49600, accuracy: 2)
        let pcm = bytes.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
        for offset in [0, 16800, 32000, 48800] {
            XCTAssertEqual(pcm[offset + 400], 16384, accuracy: 16)
        }
        XCTAssertTrue(pcm[1000..<16800].allSatisfy { $0 == 0 })
        XCTAssertTrue(pcm[18000..<32000].allSatisfy { $0 == 0 })
        XCTAssertEqual(writer.health.callbacks, 20)
    }

    func testRecoveryFinalizesAndMergesExistingMetadata() throws {
        let mic = sine(16013)
        let remote = sine(32000)
        try mic.write(to: live.appendingPathComponent("mic.pcm"))
        try remote.write(to: live.appendingPathComponent("remote.pcm"))
        let existing = MeetingMetadata(id: manifest.id, startedAt: manifest.startedAt, appName: "Zoom",
                                       speakers: ["Lee"], t3ThreadId: "thread")
        let metadataURL = destination.appendingPathComponent("metadata.json")
        try MeetingStorage.writeAtomicJSON(existing, to: metadataURL)
        let results = MeetingRecorder.recoverOrphanedLiveSessions(liveRoot: liveRoot)
        XCTAssertEqual(results.count, 1)
        let result = try XCTUnwrap(results.first)
        XCTAssertEqual(result.warnings, [])
        XCTAssertEqual(result.endedAt, manifest.startedAt.addingTimeInterval(2))
        XCTAssertEqual(result.durationSeconds, 2)
        XCTAssertEqual(result.micTrack?.frameCount, 16013)
        XCTAssertEqual(result.remoteTrack?.frameCount, 32000)
        XCTAssertEqual(try decode(destination.appendingPathComponent("mic.flac")), mic)
        XCTAssertEqual(try decode(destination.appendingPathComponent("remote.flac")), remote)
        XCTAssertFalse(FileManager.default.fileExists(atPath: live.path))
        let metadata = try MeetingStorage.readJSON(MeetingMetadata.self, from: metadataURL)
        XCTAssertEqual(metadata.id, manifest.id)
        XCTAssertEqual(metadata.micTrack, result.micTrack)
        XCTAssertEqual(metadata.remoteTrack, result.remoteTrack)
        XCTAssertEqual(metadata.speakers, ["Lee", "Sam"])
        XCTAssertEqual(metadata.t3ThreadId, "thread")
        XCTAssertTrue(MeetingRecorder.recoverOrphanedLiveSessions(liveRoot: liveRoot).isEmpty)
    }

    func testRecoverySkipsActiveFolderAndPreservesPCMIfDestinationUnavailable() throws {
        let url = live.appendingPathComponent("mic.pcm")
        let original = sine(16000)
        try original.write(to: url)
        let fd = Darwin.open(live.path, O_RDONLY | O_DIRECTORY)
        XCTAssertGreaterThanOrEqual(fd, 0)
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
        XCTAssertTrue(MeetingRecorder.recoverOrphanedLiveSessions(liveRoot: liveRoot).isEmpty)
        Darwin.close(fd)
        XCTAssertTrue(FileManager.default.createFile(atPath: destination.path, contents: Data()))
        let result = try XCTUnwrap(MeetingRecorder.recoverOrphanedLiveSessions(liveRoot: liveRoot).first)
        XCTAssertFalse(result.warnings.isEmpty)
        XCTAssertEqual(try Data(contentsOf: url), original)
        try FileManager.default.removeItem(at: destination)
        let retry = try XCTUnwrap(MeetingRecorder.recoverOrphanedLiveSessions(liveRoot: liveRoot).first)
        XCTAssertEqual(retry.micTrack?.frameCount, 16000)
        XCTAssertFalse(FileManager.default.fileExists(atPath: live.path))
    }

    func testIOProcCopiesPlanarAudioAndUsesInputTimestamp() throws {
        let url = live.appendingPathComponent("mic.pcm")
        let writer = try PCMTrackWriter(url: url, recordingStartHostTime: ticks(10))
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 2))
        let input = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 160))
        input.frameLength = 160
        let channels = try XCTUnwrap(input.floatChannelData)
        let stream = try MeetingInputStream(format: format, writer: writer) { XCTFail($0) }
        var stamp = AudioTimeStamp()
        stamp.mFlags = .hostTimeValid
        stamp.mHostTime = ticks(10.125)
        var now = AudioTimeStamp()
        var output = AudioBufferList()
        for i in 0..<160 { channels[0][i] = 0.5; channels[1][i] = 0.5 }
        writer.queue.suspend()
        let status = MeetingInputStream.ioProc(0, &now, input.audioBufferList, &stamp, &output, &now,
                                               Unmanaged.passUnretained(stream).toOpaque())
        for i in 0..<160 { channels[0][i] = 0; channels[1][i] = 0 }
        writer.queue.resume()
        XCTAssertEqual(status, noErr)
        stream.finish()
        try writer.close()
        XCTAssertEqual(writer.firstFrameHostTime, stamp.mHostTime)
        XCTAssertTrue(writer.health.hasNonZeroAudio)
        let data = try Data(contentsOf: url)
        XCTAssertEqual(data.count, (2000 + 160) * 2)
        XCTAssertEqual(data.prefix(4000), Data(count: 4000))
    }

    func testOverrunDoesNotBlockAndDrainsAcceptedBuffers() throws {
        let url = live.appendingPathComponent("mic.pcm")
        let writer = try PCMTrackWriter(url: url, recordingStartHostTime: ticks(1))
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480))
        buffer.frameLength = 480
        let data = try XCTUnwrap(buffer.floatChannelData?[0])
        for i in 0..<480 { data[i] = 0 }
        var errors: [String] = []
        let stream = try MeetingInputStream(format: format, writer: writer) { errors.append($0) }
        writer.queue.suspend()
        for i in 0..<200 {
            stream.receive(buffer.audioBufferList, at: ticks(1 + Double(i) / 100))
        }
        writer.queue.resume()
        XCTAssertNotNil(stream.finish())
        try writer.close()
        XCTAssertEqual(errors.count, 1)
        XCTAssertFalse(writer.health.hasNonZeroAudio)
        XCTAssertGreaterThan(writer.health.callbacks, 0)
        XCTAssertLessThan(writer.health.callbacks, 200)
        XCTAssertEqual(try Data(contentsOf: url), Data(count: writer.health.callbacks * 320))
    }

    func testRecoveryFromLiveFilesAlone() throws {
        let original = sine(32000)
        for name in ["mic.pcm", "remote.pcm"] {
            try original.write(to: live.appendingPathComponent(name))
        }
        let result = try XCTUnwrap(MeetingRecorder.recoverOrphanedLiveSessions(liveRoot: liveRoot).first)
        XCTAssertEqual(result.warnings, [])
        XCTAssertEqual(result.destinationFolder, destination)
        let metadata = try MeetingStorage.readJSON(MeetingMetadata.self, from: destination.appendingPathComponent("metadata.json"))
        XCTAssertEqual(metadata.speakers, manifest.speakers)
        XCTAssertEqual(metadata.meetingTitle, manifest.meetingTitle)
        XCTAssertEqual(metadata.micTrack?.filename, "mic.flac")
        XCTAssertEqual(metadata.remoteTrack?.filename, "remote.flac")
        XCTAssertEqual(try decode(destination.appendingPathComponent("mic.flac")), original)
        XCTAssertEqual(try decode(destination.appendingPathComponent("remote.flac")), original)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: liveRoot.path).isEmpty)
    }

    func testInterruptedPublicationKeepsAlreadyFinalizedTrack() throws {
        let original = sine(32000)
        let mic = live.appendingPathComponent("mic.pcm")
        try original.write(to: mic)
        try original.write(to: live.appendingPathComponent("remote.pcm"))
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let info = try MeetingFlacEncoder.encodePCMToFLAC(pcmURL: mic, destinationURL: destination.appendingPathComponent("mic.flac"))
        let existing = MeetingMetadata(id: manifest.id, startedAt: manifest.startedAt, micTrack: info)
        try MeetingStorage.writeAtomicJSON(existing, to: destination.appendingPathComponent("metadata.json"))
        try FileManager.default.removeItem(at: mic)
        let result = try XCTUnwrap(MeetingRecorder.recoverOrphanedLiveSessions(liveRoot: liveRoot).first)
        XCTAssertTrue(result.warnings.isEmpty)
        XCTAssertEqual(result.micTrack, info)
        XCTAssertEqual(result.remoteTrack?.filename, "remote.flac")
        XCTAssertEqual(try decode(destination.appendingPathComponent("mic.flac")), original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: live.path))
    }
}
