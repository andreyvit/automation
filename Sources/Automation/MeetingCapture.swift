import AVFoundation
import CoreAudio

/// One file per track, shared by successive IOProcs. All writes and timing
/// changes happen on this queue, including the old converter's final samples.
final class PCMTrackWriter {
    let queue: DispatchQueue
    private let file: FileHandle
    private let start: UInt64
    private let silence = Data(count: 32_000)
    private var frames: Int64 = 0
    private(set) var firstFrameHostTime: UInt64?
    private(set) var lastFrameHostTime: UInt64?
    private(set) var lastSoundHostTime: UInt64?
    private(set) var health = TrackHealth.idle

    init(url: URL, recordingStartHostTime: UInt64) throws {
        start = recordingStartHostTime
        queue = DispatchQueue(label: "Automation.Meeting.\(url.lastPathComponent)", qos: .userInitiated)
        try Data().write(to: url, options: .withoutOverwriting)
        file = try FileHandle(forWritingTo: url)
    }

    static func seconds(_ hostTime: UInt64, after earlier: UInt64) -> Double {
        if hostTime < earlier { return -seconds(earlier, after: hostTime) }
        return Double(AudioConvertHostTimeToNanos(hostTime - earlier)) / 1e9
    }

    static func micDelaySeconds(mic: UInt64?, remote: UInt64?) -> Double? {
        guard let mic, let remote else { return nil }
        return seconds(mic, after: remote)
    }

    func beginBuffer(at hostTime: UInt64, restart: Bool = false) throws {
        health.callbacks += 1
        if firstFrameHostTime == nil { firstFrameHostTime = hostTime }
        let gap = lastFrameHostTime.map { Self.seconds(hostTime, after: $0) > 0.5 } ?? true
        lastFrameHostTime = hostTime
        guard gap || restart else { return }
        // Never advance by the entire gap twice. Account for every frame
        // already in the file, including leading silence and resampler tails.
        let target = Int64((Self.seconds(hostTime, after: start) * 16_000).rounded())
        while frames < target {
            let count = min(Int(target - frames), silence.count / 2)
            try file.write(contentsOf: silence.prefix(count * 2))
            frames += Int64(count)
        }
    }

    func append(_ samples: UnsafeBufferPointer<Int16>) throws {
        try file.write(contentsOf: UnsafeRawBufferPointer(samples))
        frames += Int64(samples.count)
        var peak: UInt16 = 0
        for sample in samples { peak = max(peak, sample.magnitude) }
        if peak > 0 {
            lastSoundHostTime = lastFrameHostTime
            health.hasNonZeroAudio = true
            health.peakLevel = max(health.peakLevel, Float(peak) / 32768)
        }
    }

    func close() throws {
        try queue.sync {
            do { try file.synchronize() } catch {
                try? file.close()
                throw error
            }
            try file.close()
        }
    }
}

private final class MeetingAudioListener {
    private let id: AudioObjectID
    private var address: AudioObjectPropertyAddress
    private let queue: DispatchQueue
    private let listener: AudioObjectPropertyListenerBlock

    init(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector,
         scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, queue: DispatchQueue,
         changed: @escaping () -> Void) throws {
        self.id = id
        self.queue = queue
        address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        listener = { _, _ in changed() }
        try MeetingAudioError.check(AudioObjectAddPropertyListenerBlock(id, &address, queue, listener),
                                    "Cannot watch audio device")
    }

    deinit { AudioObjectRemovePropertyListenerBlock(id, &address, queue, listener) }
}

/// All device selection, registration, and teardown runs on the recorder's
/// control queue. Each stream can restart without touching the other device.
private final class MeetingTrack {
    enum Kind: String { case mic, remote }

    private let kind: Kind
    private let control: DispatchQueue
    private let report: (String) -> Void
    let writer: PCMTrackWriter
    private var route: MeetingAudioListener?
    private var listeners: [MeetingAudioListener] = []
    private var device: AudioDeviceID?
    private var proc: AudioDeviceIOProcID?
    private var stream: MeetingInputStream?
    private var tap: AnyObject? // MeetingAudioTap requires macOS 14.2.
    private var generation = 0
    private var started: UInt64 = 0
    private var failure: String?
    private var lastRestart: UInt64?
    private var retry: DispatchWorkItem?
    private var defaultOutput: AudioDeviceID?

    init(_ kind: Kind, writer: PCMTrackWriter, control: DispatchQueue, report: @escaping (String) -> Void) {
        self.kind = kind
        self.writer = writer
        self.control = control
        self.report = report
    }

    private func readProperty(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout.size(ofValue: value))
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }

    func start() {
        do {
            let system = AudioObjectID(kAudioObjectSystemObject)
            let property = kind == .mic ? kAudioHardwarePropertyDevices : kAudioHardwarePropertyDefaultOutputDevice
            route = try MeetingAudioListener(system, property, queue: control) {
                [weak self] in
                guard let self, route != nil else { return }
                if kind == .mic {
                    // Adding/removing our private aggregate also changes the device list.
                    guard let inputs = try? VoiceMicrophone.inputs(),
                          VoiceMicrophone.preferred(inputs)?.id != device else { return }
                } else {
                    let output = readProperty(system, property)
                    guard output != defaultOutput else { return }
                    defaultOutput = output
                }
                restart()
            }
            if kind == .remote { defaultOutput = readProperty(system, property) }
        } catch { report("\(kind.rawValue): \(error.localizedDescription)") }
        open()
    }

    private func open(retryOnFailure: Bool = false) {
        let current = generation
        do {
            let id: AudioDeviceID
            let format: AVAudioFormat
            let formatObject: AudioObjectID
            let formatSelector: AudioObjectPropertySelector
            let readFormat: () throws -> AVAudioFormat
            switch kind {
            case .mic:
                guard let mic = VoiceMicrophone.preferred(try VoiceMicrophone.inputs()) else {
                    throw MeetingAudioError("No Studio Display or built-in microphone available.")
                }
                id = mic.id
                formatObject = mic.inputStream
                formatSelector = kAudioStreamPropertyVirtualFormat
                readFormat = mic.format
            case .remote:
                guard #available(macOS 14.2, *) else { throw MeetingAudioError("System audio requires macOS 14.2.") }
                let source = try MeetingAudioTap()
                tap = source
                id = source.device
                formatObject = id
                formatSelector = kAudioDevicePropertyStreamFormat
                readFormat = source.format
            }
            format = try readFormat()
            let input = try MeetingInputStream(format: format, writer: writer) { [weak self] error in
                self?.control.async { [weak self] in
                    guard let self, current == generation else { return }
                    restart(error)
                }
            }
            var token: AudioDeviceIOProcID?
            try MeetingAudioError.check(AudioDeviceCreateIOProcID(id, MeetingInputStream.ioProc,
                Unmanaged.passUnretained(input).toOpaque(), &token), "Cannot open audio device")
            guard let token else { throw MeetingAudioError("Missing audio IOProc.") }
            device = id
            proc = token
            stream = input
            try MeetingAudioError.check(AudioDeviceStart(id, token), "Cannot start audio device")
            started = mach_absolute_time()
            failure = nil
            let checkFormat = { [weak self] in
                guard let self, current == generation else { return }
                if (try? readFormat()) != format { restart() }
            }
            do {
                listeners.append(try MeetingAudioListener(formatObject, formatSelector,
                    scope: kind == .mic ? kAudioObjectPropertyScopeGlobal : kAudioObjectPropertyScopeInput,
                    queue: control, changed: checkFormat))
            } catch { report("\(kind.rawValue): \(error.localizedDescription)") }
            do {
                listeners.append(try MeetingAudioListener(id, kAudioDevicePropertyDeviceIsAlive, queue: control) {
                    [weak self] in
                    guard let self, current == generation,
                          readProperty(id, kAudioDevicePropertyDeviceIsAlive) != 1 else { return }
                    restart()
                })
            } catch { report("\(kind.rawValue): \(error.localizedDescription)") }
            checkFormat()
        } catch {
            disconnect()
            let message = "\(kind.rawValue): \(error.localizedDescription)"
            failure = message
            report(message)
            // The new route may still be coming up. One retry, never a loop
            // on an unavailable or permission-denied system tap.
            if retryOnFailure { scheduleRetry() }
        }
    }

    private func restart(_ reason: String? = nil) {
        if let reason { report("\(kind.rawValue): \(reason)") }
        disconnect()
        let now = mach_absolute_time()
        if let lastRestart, PCMTrackWriter.seconds(now, after: lastRestart) < 1 {
            // Coalesce bursts of device/format notifications during a route change.
            scheduleRetry()
        } else {
            lastRestart = now
            open(retryOnFailure: true)
        }
    }

    private func scheduleRetry() {
        let current = generation
        let item = DispatchWorkItem { [weak self] in
            guard let self, generation == current else { return }
            lastRestart = mach_absolute_time()
            open()
        }
        retry = item
        control.asyncAfter(deadline: .now() + 1, execute: item)
    }

    func stopIO() {
        generation += 1
        retry?.cancel()
        retry = nil
        listeners.removeAll()
        if let device, let proc {
            let stopped = AudioDeviceStop(device, proc)
            let destroyed = AudioDeviceDestroyIOProcID(device, proc)
            if stopped != noErr || destroyed != noErr {
                report("\(kind.rawValue): Core Audio stop \(stopped), unregister \(destroyed).")
            }
            self.proc = nil
        }
    }

    private func disconnect() {
        stopIO()
        finishInput()
    }

    private func finishInput() {
        if let error = stream?.finish() { report("\(kind.rawValue): \(error)") }
        stream = nil
        device = nil
        tap = nil
    }

    func health() -> TrackHealth {
        var (health, last, sound) = writer.queue.sync {
            (writer.health, writer.lastFrameHostTime, writer.lastSoundHostTime)
        }
        health.active = stream != nil
        health.warning = failure
        if health.active, PCMTrackWriter.seconds(mach_absolute_time(), after: max(started, last ?? 0)) > 2 {
            if kind == .mic {
                health.warning = "Microphone stopped delivering audio."
                restart(health.warning)
            } else if !health.hasNonZeroAudio {
                health.warning = "No system audio callbacks."
            }
        } else if health.active, health.callbacks > 0 {
            if kind == .mic {
                if !health.hasNonZeroAudio || PCMTrackWriter.seconds(mach_absolute_time(), after: sound ?? started) > 5 {
                    health.warning = "Microphone is silent."
                }
            } else if !health.hasNonZeroAudio, PCMTrackWriter.seconds(mach_absolute_time(), after: started) > 5 {
                health.warning = "System audio is silent."
            }
        }
        return health
    }

    func finish() {
        route = nil
        finishInput()
        do { try writer.close() } catch { report("\(kind.rawValue): \(error.localizedDescription)") }
    }
}

/// An advisory lock on the directory survives atomic live.json updates and
/// vanishes on process exit. Recovery can safely run beside a new recording.
private final class LiveFolderLock {
    private let descriptor: Int32

    init(_ folder: URL) throws {
        descriptor = Darwin.open(folder.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            throw MeetingAudioError("Recording folder in use.")
        }
    }

    deinit { if descriptor >= 0 { Darwin.close(descriptor) } }
}

private final class MeetingSession {
    let liveDir: URL
    private let lock: LiveFolderLock
    private let manifest: LiveRecordingManifest
    private let onEvent: @Sendable (MeetingCaptureEvent) -> Void
    private var activity: NSObjectProtocol?
    private var mic: MeetingTrack?
    private var remote: MeetingTrack?
    private var timer: DispatchSourceTimer?
    private var warnings: [String] = []

    init(manifest: LiveRecordingManifest, liveRoot: URL,
         onEvent: @escaping @Sendable (MeetingCaptureEvent) -> Void) throws {
        guard manifest.sampleRate == 16_000 else { throw MeetingAudioError("Recording requires 16 kHz PCM.") }
        self.manifest = manifest
        self.onEvent = onEvent
        liveDir = liveRoot.appendingPathComponent(manifest.id, isDirectory: true)
        try FileManager.default.createDirectory(at: liveRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: liveDir, withIntermediateDirectories: false)
        lock = try LiveFolderLock(liveDir)
        try MeetingStorage.writeAtomicJSON(manifest, to: liveDir.appendingPathComponent("live.json"))
    }

    func start(on control: DispatchQueue) throws {
        activity = ProcessInfo.processInfo.beginActivity(options: [
            .idleSystemSleepDisabled, .suddenTerminationDisabled, .automaticTerminationDisabled
        ], reason: "Meeting recording")
        let recordingStartHostTime = mach_absolute_time()
        func track(_ kind: MeetingTrack.Kind) -> MeetingTrack? {
            do {
                let writer = try PCMTrackWriter(url: liveDir.appendingPathComponent("\(kind.rawValue).pcm"),
                                                recordingStartHostTime: recordingStartHostTime)
                let track = MeetingTrack(kind, writer: writer, control: control) { [weak self] in self?.warn($0) }
                track.start()
                return track
            } catch {
                warn("\(kind.rawValue): \(error.localizedDescription)")
                return nil
            }
        }
        mic = track(.mic)
        remote = track(.remote)
        guard mic != nil || remote != nil else {
            shutdown()
            throw MeetingAudioError("Cannot open either meeting audio file.")
        }
        let timer = DispatchSource.makeTimerSource(queue: control)
        timer.setEventHandler { [weak self] in
            guard let self, self.timer != nil else { return }
            let health = RecordingHealth(mic: mic?.health() ?? .idle, remote: remote?.health() ?? .idle)
            onEvent(.health(health))
        }
        timer.schedule(deadline: .now(), repeating: 1, leeway: .milliseconds(100))
        self.timer = timer
        timer.resume()
    }

    private func warn(_ message: String) {
        guard !warnings.contains(message) else { return }
        warnings.append(message)
        onEvent(.warning(message))
    }

    func shutdown() {
        timer?.cancel()
        timer = nil
        mic?.stopIO()
        remote?.stopIO()
        mic?.finish()
        remote?.finish()
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
    }

    func finalize(stoppedAt: Date) -> MeetingCaptureResult {
        defer { withExtendedLifetime(lock) {} }
        let delay = PCMTrackWriter.micDelaySeconds(mic: mic?.writer.firstFrameHostTime,
                                                  remote: remote?.writer.firstFrameHostTime)
        // Use the latest speakers and calendar details learned during capture.
        var final = manifest
        if let latest = try? MeetingStorage.readJSON(LiveRecordingManifest.self,
            from: liveDir.appendingPathComponent("live.json")), latest.id == manifest.id {
            final.speakers = latest.speakers
            final.calendarInvitees = latest.calendarInvitees ?? manifest.calendarInvitees
            final.meetingTitle = latest.meetingTitle ?? manifest.meetingTitle
        }
        return MeetingFlacEncoder.finalizeLiveFolder(liveDir, manifest: final, stoppedAt: stoppedAt,
                                                     micDelaySeconds: delay, warnings: warnings)
    }
}

// The control queue serializes access to the active session.
final class MeetingRecorder: @unchecked Sendable {
    private let control = DispatchQueue(label: "Automation.Meeting.Control", qos: .userInitiated)
    private var active: MeetingSession?

    func start(manifest: LiveRecordingManifest, liveRoot: URL = MeetingPaths.liveRoot,
               onEvent: @escaping @Sendable (MeetingCaptureEvent) -> Void) throws {
        try control.sync {
            guard active == nil else { throw MeetingAudioError("Meeting already recording.") }
            let session = try MeetingSession(manifest: manifest, liveRoot: liveRoot, onEvent: onEvent)
            try session.start(on: control)
            active = session
        }
    }

    func stop() async -> MeetingCaptureResult {
        await withCheckedContinuation { continuation in
            control.async { [self] in
                guard let session = active else {
                    continuation.resume(returning: MeetingCaptureResult(id: "", destinationFolder: MeetingPaths.liveRoot,
                        endedAt: Date(), durationSeconds: 0, warnings: ["No active meeting recording."]))
                    return
                }
                active = nil
                let stoppedAt = Date()
                session.shutdown()
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(returning: session.finalize(stoppedAt: stoppedAt))
                }
            }
        }
    }

    static func recoverOrphanedLiveSessions(liveRoot: URL = MeetingPaths.liveRoot) -> [MeetingCaptureResult] {
        let fm = FileManager.default
        guard let folders = try? fm.contentsOfDirectory(at: liveRoot, includingPropertiesForKeys: nil,
                                                        options: .skipsHiddenFiles) else { return [] }
        return folders.compactMap { folder in
            guard fm.fileExists(atPath: folder.appendingPathComponent("live.json").path),
                  let lock = try? LiveFolderLock(folder),
                  ["mic.pcm", "remote.pcm"].contains(where: {
                      fm.fileExists(atPath: folder.appendingPathComponent($0).path)
                  }) else { return nil }
            return withExtendedLifetime(lock) { MeetingFlacEncoder.finalizeLiveFolder(folder) }
        }
    }

    deinit {
        if let active { control.async { active.shutdown() } }
    }
}
