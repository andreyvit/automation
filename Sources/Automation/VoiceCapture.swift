import AVFoundation
import CoreAudio

/// Call start and stop on the owner's serial queue. Both callbacks run on a
/// separate serial queue. Dispatch back to the owner asynchronously to stop.
final class VoiceCapture {
    private var active: (id: AudioDeviceID, proc: AudioDeviceIOProcID, stream: VoiceCaptureStream)?

    func start(onAudio: @escaping (Data, Float) -> Void,
               onError: @escaping (String) -> Void) throws -> String {
        guard active == nil else { throw CaptureError("Microphone already running.") }
        guard let mic = VoiceMicrophone.preferred(try VoiceMicrophone.inputs()) else {
            throw CaptureError("Connect a Studio Display or enable the Mac’s built-in microphone.")
        }
        let stream = try VoiceCaptureStream(format: mic.format(), onAudio: onAudio, onError: onError)
        // Register only on this device. Never open or follow the default input.
        var proc: AudioDeviceIOProcID?
        let status = AudioDeviceCreateIOProcIDWithBlock(&proc, mic.id, nil) { _, input, _, _, _ in
            stream.receive(input)
        }
        guard status == noErr, let proc else {
            throw CaptureError("Cannot open \(mic.name) (Core Audio \(status)).")
        }
        let result = AudioDeviceStart(mic.id, proc)
        guard result == noErr else {
            AudioDeviceDestroyIOProcID(mic.id, proc)
            stream.finish()
            throw CaptureError("Cannot start \(mic.name) (Core Audio \(result)).")
        }
        active = (mic.id, proc, stream)
        stream.watch(mic)
        return mic.name
    }

    func stop() {
        guard let (id, proc, stream) = active else { return }
        active = nil
        let result = AudioDeviceStop(id, proc)
        AudioDeviceDestroyIOProcID(id, proc)
        stream.finish(stopStatus: result)
    }

    deinit { stop() }
}

private struct CaptureError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

struct VoiceMicrophone {
    let id: AudioDeviceID
    let name: String
    let transport: UInt32
    let inputStream: AudioStreamID

    static func preferred(_ inputs: [Self]) -> Self? {
        let display = inputs.first {
            switch $0.transport {
            case kAudioDeviceTransportTypeUSB, kAudioDeviceTransportTypeThunderbolt,
                 kAudioDeviceTransportTypeDisplayPort:
                return $0.name.localizedCaseInsensitiveContains("Studio Display")
            default:
                return false
            }
        }
        return display ?? inputs.first { $0.transport == kAudioDeviceTransportTypeBuiltIn }
    }

    static func inputs() throws -> [Self] {
        guard let devices = ids(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices) else {
            throw CaptureError("Cannot list audio devices.")
        }
        return devices.compactMap { id in
            guard let stream = ids(id, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput)?.first,
                  read(id, kAudioDevicePropertyDeviceIsAlive, UInt32(0)) == 1,
                  let transport = read(id, kAudioDevicePropertyTransportType, UInt32(0)),
                  let name = read(id, kAudioObjectPropertyName, Optional<Unmanaged<CFString>>.none) ?? nil
            else { return nil }
            return Self(id: id, name: name.takeRetainedValue() as String, transport: transport, inputStream: stream)
        }
    }

    func format() throws -> AVAudioFormat {
        guard var asbd = Self.read(inputStream, kAudioStreamPropertyVirtualFormat, AudioStreamBasicDescription()),
              asbd.mFormatID == kAudioFormatLinearPCM, asbd.mSampleRate > 0, asbd.mBytesPerFrame > 0,
              let format = AVAudioFormat(streamDescription: &asbd),
              format.channelCount == 1 || format.isInterleaved else {
            throw CaptureError("Cannot read the input format of \(name).")
        }
        return format
    }

    private static func ids(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector,
                            _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [AudioObjectID]? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr else { return nil }
        guard size > 0 else { return [] }
        let stride = MemoryLayout<AudioObjectID>.stride
        var values = [AudioObjectID](repeating: 0, count: Int(size) / stride)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &values) == noErr else { return nil }
        return Array(values.prefix(Int(size) / stride))
    }

    private static func read<T>(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector, _ initial: T) -> T? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var value = initial
        var size = UInt32(MemoryLayout<T>.size)
        let status = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(id, &address, 0, nil, &size, $0)
        }
        return status == noErr ? value : nil
    }
}

/// One producer (the device IOProc), one consumer (queue). Copy the hardware's
/// short-lived buffer immediately. Never wait for conversion or application code.
final class VoiceCaptureStream {
    private let queue = DispatchQueue(label: "Automation.VoiceCapture", qos: .userInteractive)
    private let converter: AVAudioConverter
    private let output: AVAudioPCMBuffer
    private let buffers: [AVAudioPCMBuffer]
    private let available: DispatchSemaphore
    private let bytesPerFrame: UInt32
    private let channels: UInt32
    private var next = 0 // IOProc only
    private var overrun = false // IOProc only

    private let onAudio: (Data, Float) -> Void
    private let onError: (String) -> Void
    private var closed = false // queue only
    private var watchdog: DispatchSourceTimer?
    private var formatListener: (AudioStreamID, AudioObjectPropertyListenerBlock)?
    private var formatAddress = AudioObjectPropertyAddress(mSelector: kAudioStreamPropertyVirtualFormat,
        mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)

    init(format: AVAudioFormat, onAudio: @escaping (Data, Float) -> Void,
         onError: @escaping (String) -> Void) throws {
        // Native Int16 is little-endian on macOS.
        guard let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000,
                                         channels: 1, interleaved: true),
              let converter = AVAudioConverter(from: format, to: target),
              let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: 2048) else {
            throw CaptureError("Cannot convert microphone audio to 16 kHz.")
        }
        converter.downmix = true
        self.converter = converter
        self.output = output
        self.onAudio = onAudio
        self.onError = onError
        bytesPerFrame = format.streamDescription.pointee.mBytesPerFrame
        channels = format.channelCount
        buffers = try (0..<16).map { _ in
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096) else {
                throw CaptureError("Cannot allocate microphone buffers.")
            }
            return buffer
        }
        available = DispatchSemaphore(value: buffers.count)
    }

    func receive(_ input: UnsafePointer<AudioBufferList>) {
        guard !overrun, input.pointee.mNumberBuffers > 0 else { return }
        let source = input.pointee.mBuffers
        guard let data = source.mData, source.mDataByteSize > 0 else { return }
        let buffer = buffers[next]
        let frames = source.mDataByteSize / bytesPerFrame
        guard source.mNumberChannels == channels, frames <= buffer.frameCapacity,
              frames * bytesPerFrame == source.mDataByteSize,
              available.wait(timeout: .now()) == .success else {
            overrun = true
            queue.async { self.fail("Microphone format changed or capture fell behind.") }
            return
        }
        next = (next + 1) % buffers.count
        buffer.frameLength = frames
        memcpy(buffer.mutableAudioBufferList.pointee.mBuffers.mData!, data, Int(source.mDataByteSize))
        queue.async {
            defer { self.available.signal() }
            guard !self.closed else { return }
            self.watchdog?.schedule(deadline: .now() + 1)
            self.convert(buffer)
        }
    }

    func watch(_ mic: VoiceMicrophone) {
        // Some drivers simply stop calling the IOProc on unplug.
        queue.sync {
            let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                guard let self, !closed else { return }
                if (try? mic.format()) != converter.inputFormat {
                    fail("\(mic.name) changed format.")
                }
            }
            if AudioObjectAddPropertyListenerBlock(mic.inputStream, &formatAddress, queue, listener) == noErr {
                formatListener = (mic.inputStream, listener)
            }
            // Check once after registration to close the gap since device selection.
            guard (try? mic.format()) == converter.inputFormat else {
                return fail("\(mic.name) changed format or disconnected.")
            }
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + 1)
            timer.setEventHandler { [weak self] in
                self?.fail("\(mic.name) stopped delivering audio.")
            }
            watchdog = timer
            timer.resume()
        }
    }

    /// Called after unregistering the IOProc. Drain all enqueued work, then
    /// signal end of stream to recover the sample rate converter's final frames.
    func finish(stopStatus: OSStatus = noErr) {
        queue.sync {
            if let (id, listener) = formatListener {
                AudioObjectRemovePropertyListenerBlock(id, &formatAddress, queue, listener)
                formatListener = nil
            }
            watchdog?.cancel()
            watchdog = nil
            guard !closed else { return }
            convert(nil)
            if stopStatus != noErr { fail("Microphone stopped unexpectedly (Core Audio \(stopStatus)).") }
            closed = true
        }
    }

    private func fail(_ message: String) {
        guard !closed else { return }
        closed = true
        onError(message)
    }

    private func convert(_ input: AVAudioPCMBuffer?) {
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
            guard status != .error else {
                fail(error?.localizedDescription ?? "Microphone conversion failed.")
                return
            }
            let count = Int(output.frameLength)
            if count > 0, let samples = output.int16ChannelData?[0] {
                var peak: UInt16 = 0
                for i in 0..<count { peak = max(peak, samples[i].magnitude) }
                onAudio(Data(bytes: samples, count: count * 2), Float(peak) / 32768)
            }
            guard status == .haveData, count > 0 else { return }
        }
    }
}
