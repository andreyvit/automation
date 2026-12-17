import AVFoundation
import CoreAudio

/// Lifetime of one tap and its private, input-only aggregate. The recorder owns
/// the IOProc separately so that it can stop and drain it before tearing this down.
@available(macOS 14.2, *)
final class MeetingAudioTap {
    private var tap = AudioObjectID(kAudioObjectUnknown)
    private(set) var device = AudioDeviceID(kAudioObjectUnknown)

    init() throws {
        var pid = getpid()
        var process = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout.size(ofValue: process))
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
                                                UInt32(MemoryLayout<pid_t>.size), &pid, &size, &process)
        let excluded = status == noErr && process != kAudioObjectUnknown ? [process] : []
        let description = CATapDescription(monoGlobalTapButExcludeProcesses: excluded)
        description.name = "Automation meeting audio"
        description.isPrivate = true
        description.muteBehavior = .unmuted
        try MeetingAudioError.check(AudioHardwareCreateProcessTap(description, &tap), "Cannot tap system audio")

        let aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Automation meeting audio",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceTapAutoStartKey: false,
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapUIDKey: description.uuid.uuidString,
                kAudioSubTapDriftCompensationKey: true
            ]]
        ]
        try MeetingAudioError.check(AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &device),
                                    "Cannot create system audio device")
    }

    func format() throws -> AVAudioFormat {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamFormat,
            mScope: kAudioObjectPropertyScopeInput, mElement: kAudioObjectPropertyElementMain)
        var stream = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout.size(ofValue: stream))
        try MeetingAudioError.check(AudioObjectGetPropertyData(device, &address, 0, nil, &size, &stream),
                                    "Cannot read system audio format")
        guard stream.mFormatID == kAudioFormatLinearPCM, stream.mSampleRate > 0, stream.mBytesPerFrame > 0,
              let format = AVAudioFormat(streamDescription: &stream) else {
            throw MeetingAudioError("Unsupported system audio format.")
        }
        return format
    }

    deinit {
        if device != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(device) }
        if tap != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tap) }
    }
}

/// One HAL producer and one serial consumer. The IOProc only touches already
/// allocated memory, tries a free slot without waiting, and merges a wakeup.
/// Both the mic and the tap use this path, each with its own ring and converter.
final class MeetingInputStream {
    private final class Slot {
        let audio: AVAudioPCMBuffer
        let planes: [UnsafeMutableRawPointer]
        var hostTime: UInt64 = 0
        var frames: UInt32 = 0

        init(format: AVAudioFormat) throws {
            guard let audio = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8192) else {
                throw MeetingAudioError("Cannot allocate meeting audio buffers.")
            }
            self.audio = audio
            planes = try UnsafeMutableAudioBufferListPointer(audio.mutableAudioBufferList).map { plane in
                guard let pointer = plane.mData else { throw MeetingAudioError("Missing audio buffer.") }
                memset(pointer, 0, Int(audio.frameCapacity * format.streamDescription.pointee.mBytesPerFrame))
                return pointer
            }
        }
    }

    private let writer: PCMTrackWriter
    private let converter: AVAudioConverter
    private let output: AVAudioPCMBuffer
    private let bytesPerFrame: UInt32
    private let channelsPerPlane: UInt32
    private let slots: [Slot]
    private let free: DispatchSemaphore
    private let ready = DispatchSemaphore(value: 0)
    private let wake: DispatchSourceUserDataOr
    private let onError: (String) -> Void
    private var next = 0                 // IOProc only
    private var overrun = false         // IOProc only until unregistered
    private var readIndex = 0           // writer queue only
    private var lastTime: UInt64?
    private var failure: String?
    private var finished = false

    init(format: AVAudioFormat, writer: PCMTrackWriter, onError: @escaping (String) -> Void) throws {
        guard format.commonFormat == .pcmFormatFloat32, (8_000...384_000).contains(format.sampleRate),
              (1...32).contains(format.channelCount),
              let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000,
                                         channels: 1, interleaved: true),
              let converter = AVAudioConverter(from: format, to: target),
              let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: 8192) else {
            throw MeetingAudioError("Cannot convert meeting audio to 16 kHz.")
        }
        converter.downmix = true
        self.writer = writer
        self.converter = converter
        self.output = output
        self.onError = onError
        bytesPerFrame = format.streamDescription.pointee.mBytesPerFrame
        channelsPerPlane = format.isInterleaved ? format.channelCount : 1
        slots = try (0..<128).map { _ in try Slot(format: format) }
        free = DispatchSemaphore(value: slots.count)
        wake = DispatchSource.makeUserDataOrSource(queue: writer.queue)
        wake.setEventHandler { [weak self] in
            guard let self, !finished else { return }
            let events = wake.data
            drain()
            if events & 2 != 0 { finishConversion(overrun: true) }
        }
        wake.resume()
    }

    static let ioProc: AudioDeviceIOProc = { _, _, input, time, _, _, context in
        guard let context else { return noErr }
        let stream = Unmanaged<MeetingInputStream>.fromOpaque(context).takeUnretainedValue()
        let stamp = time.pointee
        stream.receive(input, at: stamp.mFlags.contains(.hostTimeValid) ? stamp.mHostTime : mach_absolute_time())
        return noErr
    }

    func receive(_ input: UnsafePointer<AudioBufferList>, at hostTime: UInt64) {
        guard !overrun, input.pointee.mNumberBuffers > 0 else { return }
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        let bytes = buffers[0].mDataByteSize
        guard bytes > 0, buffers[0].mData != nil else { return }
        let slot = slots[next]
        let frames = bytes / bytesPerFrame
        guard buffers.count >= slot.planes.count, frames <= 8192, frames * bytesPerFrame == bytes,
              free.wait(timeout: .now()) == .success else { return signalOverrun() }
        for i in slot.planes.indices {
            let source = buffers[i]
            guard let data = source.mData else {
                free.signal()
                return
            }
            guard source.mNumberChannels == channelsPerPlane, source.mDataByteSize == bytes else {
                free.signal()
                return signalOverrun()
            }
            memcpy(slot.planes[i], data, Int(bytes))
        }
        slot.frames = frames
        slot.hostTime = hostTime
        next = (next + 1) % slots.count
        ready.signal()
        wake.or(data: 1)
    }

    private func signalOverrun() {
        overrun = true
        wake.or(data: 2)
    }

    /// Call after unregistering. A coalesced dispatch source may still have
    /// pending work, so drain the ring directly before flushing the resampler.
    @discardableResult
    func finish() -> String? {
        writer.queue.sync {
            guard !finished else { return failure }
            finished = true
            wake.cancel()
            drain()
            finishConversion(overrun: overrun)
            return failure
        }
    }

    private func finishConversion(overrun: Bool) {
        guard failure == nil else { return }
        if lastTime != nil {
            do { try convert(nil) } catch { fail(error.localizedDescription) }
        }
        if overrun { fail("Input format changed or audio capture fell behind.") }
    }

    private func drain() {
        while ready.wait(timeout: .now()) == .success {
            let slot = slots[readIndex]
            readIndex = (readIndex + 1) % slots.count
            defer { free.signal() }
            guard failure == nil else { continue }
            do {
                let gap = lastTime.map { PCMTrackWriter.seconds(slot.hostTime, after: $0) > 0.5 } ?? false
                if gap {
                    try convert(nil)
                    converter.reset()
                }
                try writer.beginBuffer(at: slot.hostTime, restart: lastTime == nil)
                lastTime = slot.hostTime
                slot.audio.frameLength = slot.frames
                try convert(slot.audio)
            } catch {
                fail(error.localizedDescription)
            }
        }
    }

    private func fail(_ message: String) {
        guard failure == nil else { return }
        failure = message
        onError(message)
    }

    private func convert(_ input: AVAudioPCMBuffer?) throws {
        var pending = input
        while true {
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { _, state in
                if let buffer = pending {
                    pending = nil
                    state.pointee = .haveData
                    return buffer
                }
                state.pointee = input == nil ? .endOfStream : .noDataNow
                return nil
            }
            guard status != .error else { throw error ?? MeetingAudioError("Audio conversion failed.") }
            let count = Int(output.frameLength)
            if count > 0, let samples = output.int16ChannelData?[0] {
                try writer.append(UnsafeBufferPointer(start: samples, count: count))
            }
            guard status == .haveData, count > 0 else { return }
        }
    }
}
