import AppKit
import Foundation
import os
import OSLog

/// One title decision for the pending start, live UI and both files. Only Join & Record
/// supplies calendar data. A calendar invitation alone is never a detected call.
struct RecordingMeetingContext {
    private var calendarTitle: String?
    private var zoomRoom: String?
    private var recordingTabTitle: String?
    private var windowTitle: String?
    private var genericTitle: String?
    private var invitees: [CalendarInvitee]?
    private var detectedMeeting: DetectedMeeting?

    var meeting: RecordingMeetingInfo? {
        guard detectedMeeting != nil || title != nil else { return nil }
        return RecordingMeetingInfo(detected: detectedMeeting, title: title)
    }

    var title: String? { calendarTitle ?? zoomRoom ?? recordingTabTitle ?? windowTitle ?? genericTitle }

    func apply(to metadata: inout MeetingMetadata) {
        metadata.appName = detectedMeeting?.appName
        metadata.bundleIdentifier = detectedMeeting?.bundleIdentifier
        metadata.meetingTitle = title
        metadata.calendarInvitees = invitees
    }

    func apply(to manifest: inout LiveRecordingManifest) {
        manifest.appName = detectedMeeting?.appName
        manifest.bundleIdentifier = detectedMeeting?.bundleIdentifier
        manifest.meetingTitle = title
        manifest.calendarInvitees = invitees
    }

    mutating func join(_ event: UpcomingCalendarMeeting) {
        let candidate = event.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !WindowTitleEvidence.isGeneric(candidate) {
            calendarTitle = candidate
        } else if !candidate.isEmpty {
            genericTitle = candidate
        }
        invitees = CalendarInvitee.merged(invitees ?? [], event.invitees)
    }

    mutating func detect(_ detected: DetectedMeeting) {
        if let candidate = detected.title, !candidate.isEmpty {
            if WindowTitleEvidence.isGeneric(candidate) {
                genericTitle = candidate
            } else if detected.titleEvidence == .activeMediaRecordingBrowserTab {
                recordingTabTitle = candidate
            } else {
                windowTitle = candidate
            }
        }
        detectedMeeting = detected
    }

    mutating func readZoomRoom(_ room: String) {
        guard !WindowTitleEvidence.isGeneric(room) else { return }
        zoomRoom = room
    }
}

@MainActor
final class MeetingCoordinator {
    let store: MeetingStore
    private let recorder = MeetingRecorder()
    private let monitor: MeetingMonitor
    private let calendarMonitor = CalendarMeetingMonitor()
    private let speakerReader = MeetingSpeakerReader()
    let t3MCP: T3MCPClient
    private let pipeline: MeetingPipeline
    private let metadataQueue = DispatchQueue(label: "Automation.Meeting.Metadata", qos: .userInitiated)
    private let log = Logger(subsystem: "com.andreyvit.Automation", category: "Meeting")

    private var activeDestination: URL?
    private var activeLiveDir: URL?
    private var activeRecordingId: String?
    private var samplingKey: String?
    private var recordingContext = RecordingMeetingContext()
    private var isStarting = false
    private var meetingEndedDuringStart = false
    private var cancelPendingStart = false
    private var pendingTerminateSender: NSApplication?
    private let calendarPromptModel = CalendarMeetingPromptModel()
    private var calendarPromptPanel: CalendarMeetingPromptPanel?
    private var suppressStartPromptUntil: Date?
    private var startPromptState: MeetingStartPromptStateMachine
    private let startPromptModel = MeetingStartPromptModel()
    private var startPromptPanel: MeetingStartPromptPanel?
    private var startCountdownTask: Task<Void, Never>?
    private var stopPromptState: MeetingStopPromptStateMachine
    private let stopPromptModel = MeetingStopPromptModel()
    private var stopPromptPanel: MeetingStopPromptPanel?
    private let stopPromptSound = MeetingStopPromptSound()
    private let now: () -> Date
    private let beepHandler: (() -> Void)?
    private let showPromptPanel: Bool
    private var timeoutTask: Task<Void, Never>?
    private var countdownTask: Task<Void, Never>?
    private var openRecordingsHandler: () -> Void = {}

    init(
        store: MeetingStore? = nil,
        monitor: MeetingMonitor = MeetingMonitor(),
        t3MCP: T3MCPClient = T3MCPClient(),
        initialTimeout: TimeInterval = MeetingStopPromptStateMachine.defaultInitialTimeout,
        snoozeTimeout: TimeInterval = MeetingStopPromptStateMachine.defaultSnoozeTimeout,
        countdownSeconds: Int = MeetingStopPromptStateMachine.defaultCountdownSeconds,
        startCountdownSeconds: Int = MeetingStartPromptStateMachine.defaultCountdownSeconds,
        now: @escaping () -> Date = Date.init,
        beep: (() -> Void)? = nil,
        showPromptPanel: Bool = true
    ) {
        self.store = store ?? MeetingStore()
        self.monitor = monitor
        self.t3MCP = t3MCP
        self.pipeline = MeetingPipeline(t3MCP: t3MCP)
        self.startPromptState = MeetingStartPromptStateMachine(countdownSeconds: startCountdownSeconds)
        self.stopPromptState = MeetingStopPromptStateMachine(
            initialTimeout: initialTimeout,
            snoozeTimeout: snoozeTimeout,
            countdownSeconds: countdownSeconds
        )
        self.now = now
        self.beepHandler = beep
        self.showPromptPanel = showPromptPanel
        self.startPromptModel.totalSeconds = startCountdownSeconds
        self.stopPromptModel.totalSeconds = countdownSeconds
        wireActions()
    }

    func start(openRecordings: @escaping () -> Void) {
        self.openRecordingsHandler = openRecordings
        refreshT3Status()

        monitor.onChange = { [weak self] meeting in
            self?.handleMeetingChange(meeting)
        }
        monitor.start()

        calendarMonitor.onChange = { [weak self] upcoming in
            Task { @MainActor [weak self] in
                self?.handleUpcomingCalendarMeeting(upcoming)
            }
        }
        calendarMonitor.start()

        // Recover any orphaned Live/<id>/ sessions from an abrupt crash off-main.
        Task.detached(priority: .utility) { [weak self] in
            let recovered = MeetingRecorder.recoverOrphanedLiveSessions()
            guard !recovered.isEmpty else { return }
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.store.bumpRevision()
                for result in recovered {
                    self.log.notice("Recovered orphaned meeting \(result.id, privacy: .public) -> \(result.destinationFolder.lastPathComponent, privacy: .public)")
                    self.startProcessing(folder: result.destinationFolder, recordingId: result.id, forceT3: false)
                }
            }
        }
    }

    func stop() {
        meetingEndedDuringStart = false
        dismissCalendarPrompt()
        cancelStartPrompt()
        cancelStopTimersAndPrompt()
        speakerReader.stopSampling()
        calendarMonitor.stop()
        monitor.stop()
        store.activeMeeting = nil
    }

    func meetingStatusSnapshot(machine: String) -> MeetingStatusSnapshot {
        let monitorState = monitor.stateSnapshot
        let availability = monitorState.availability
        let detected: MeetingStatusSnapshot.ActiveMeetingInfo?
        if availability.isAvailable, let active = monitorState.activeMeeting {
            detected = MeetingStatusSnapshot.ActiveMeetingInfo(
                appName: active.appName,
                bundleIdentifier: active.bundleIdentifier,
                signal: active.signal,
                title: active.title,
                detectedAt: active.detectedAt
            )
        } else {
            detected = nil
        }

        let recording: MeetingStatusSnapshot.RecordingInfo?
        if store.isRecording {
            recording = MeetingStatusSnapshot.RecordingInfo(
                id: store.recordingId,
                startedAt: store.recordingStartedAt,
                appName: store.recordingMeeting?.detected?.appName,
                bundleIdentifier: store.recordingMeeting?.detected?.bundleIdentifier,
                title: store.recordingMeeting?.title
            )
        } else {
            recording = nil
        }

        return MeetingStatusSnapshot(
            machine: machine,
            observedAt: now(),
            detectorAvailable: availability.isAvailable,
            detectorUnavailableReason: availability.unavailableReason,
            detectedMeeting: detected,
            isRecording: store.isRecording,
            recording: recording
        )
    }

    func refreshT3Status() {
        let client = t3MCP
        Task.detached(priority: .utility) { [weak self] in
            let status = client.connectionStatus()
            await MainActor.run { [weak self] in
                self?.store.t3Status = status
            }
        }
    }

    private func wireActions() {
        store.onStartRecording = { [weak self] in self?.startRecording(trigger: .manual) }
        store.onStopRecording = { [weak self] in self?.stopRecording() }
        store.onKeepRecording = { [weak self] in self?.keepRecording() }
        store.onIgnoreMeeting = { [weak self] in self?.ignoreCurrentMeeting() }
        store.onRetryProcessing = { [weak self] folder in
            guard let self else { return }
            let id = (try? MeetingStorage.readJSON(MeetingMetadata.self, from: folder.appendingPathComponent("metadata.json")))?.id ?? folder.lastPathComponent
            self.startProcessing(folder: folder, recordingId: id, forceT3: false)
        }
        store.onRetryT3 = { [weak self] folder in
            guard let self else { return }
            let id = (try? MeetingStorage.readJSON(MeetingMetadata.self, from: folder.appendingPathComponent("metadata.json")))?.id ?? folder.lastPathComponent
            self.startT3Only(folder: folder, recordingId: id)
        }
        store.onConnectT3 = { [weak self] in self?.connectT3() }
        store.onRefreshT3Status = { [weak self] in self?.refreshT3Status() }
        store.onOpenRecordings = { [weak self] in self?.openRecordingsHandler() }
        calendarPromptModel.onIgnore = { [weak self] in self?.ignoreCalendarPrompt() }
        calendarPromptModel.onJoinAndRecord = { [weak self] in self?.joinCalendarMeeting(record: true) }
        calendarPromptModel.onJoinWithoutRecording = { [weak self] in self?.joinCalendarMeeting(record: false) }
        startPromptModel.onIgnore = { [weak self] in self?.ignoreCurrentMeeting() }
        startPromptModel.onRecord = { [weak self] in
            guard let self else { return }
            self.applyStartPromptAction(self.startPromptState.recordNow(), trigger: .manual)
        }
        stopPromptModel.onIgnore = { [weak self] in self?.keepRecording() }
        stopPromptModel.onFinish = { [weak self] in self?.stopRecording() }
    }

    // MARK: - Meeting Detection & Stop Proposal

    func handleMeetingChange(_ meeting: DetectedMeeting?) {
        let previous = store.activeMeeting
        store.activeMeeting = meeting

        if let meeting {
            if store.ignoredMeetingKey != nil && store.ignoredMeetingKey != meeting.key {
                store.ignoredMeetingKey = nil
            }
            if store.isRecording {
                cancelStartPrompt()
                applyStopPromptAction(stopPromptState.meetingDetected())
                attachMeetingInfoToActiveRecording(meeting)
                if meeting.bundleIdentifier == "us.zoom.xos", let recId = activeRecordingId {
                    startZoomSpeakerSampling(recordingId: recId, pid: meeting.pid)
                } else {
                    stopZoomSpeakerSampling()
                }
            } else if isStarting {
                meetingEndedDuringStart = false
                recordingContext.detect(meeting)
            } else {
                if let suppressUntil = suppressStartPromptUntil, now() < suppressUntil {
                    store.ignoredMeetingKey = meeting.key
                    suppressStartPromptUntil = nil
                }
                let action = startPromptState.meetingDetected(
                    meeting,
                    isRecording: false,
                    ignoredMeetingKey: store.ignoredMeetingKey,
                    at: now()
                )
                applyStartPromptAction(action, trigger: .auto)
            }
        } else {
            store.ignoredMeetingKey = nil
            stopZoomSpeakerSampling()
            applyStartPromptAction(startPromptState.meetingEnded(), trigger: .auto)
            if isStarting && !cancelPendingStart && previous != nil {
                meetingEndedDuringStart = true
            } else if store.isRecording && stopPromptState.recordingSawMeeting && previous != nil {
                applyStopPromptAction(stopPromptState.meetingEnded(at: now()))
            }
        }
    }

    private func startStartCountdownLoop() {
        startCountdownTask?.cancel()
        startCountdownTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled, let self, !self.store.isRecording, !self.isStarting,
                      self.startPromptState.isPromptOpen else { return }
                let action = self.startPromptState.tickCountdown(at: self.now())
                self.applyStartPromptAction(action, trigger: .auto)
                if case .startRecording = action { return }
            }
        }
    }

    private func applyStartPromptAction(_ action: MeetingStartPromptAction, trigger: MeetingTrigger) {
        switch action {
        case .none:
            return
        case .showPrompt(let meeting, let remainingSeconds):
            startPromptModel.meeting = meeting
            startPromptModel.remainingSeconds = remainingSeconds
            startPromptModel.totalSeconds = startPromptState.countdownSeconds
            if showPromptPanel {
                let panel = startPromptPanel ?? MeetingStartPromptPanel(model: startPromptModel)
                startPromptPanel = panel
                panel.showCentered()
            }
            startStartCountdownLoop()
            log.notice("Proposing start recording for \(meeting.appName, privacy: .public) (\(remainingSeconds)s countdown)")
        case .updatePrompt(let meeting, let remainingSeconds):
            startPromptModel.meeting = meeting
            startPromptModel.remainingSeconds = remainingSeconds
        case .dismissPrompt:
            startCountdownTask?.cancel()
            startCountdownTask = nil
            startPromptPanel?.orderOut(nil)
        case .startRecording:
            startCountdownTask?.cancel()
            startCountdownTask = nil
            startPromptPanel?.orderOut(nil)
            log.notice("Starting meeting recording from start prompt (trigger=\(trigger.rawValue, privacy: .public))")
            startRecording(trigger: trigger)
        }
    }

    private func handleUpcomingCalendarMeeting(_ upcoming: UpcomingCalendarMeeting?) {
        guard let upcoming else {
            dismissCalendarPrompt()
            return
        }
        if calendarPromptModel.updateAndShouldShow(upcoming), showPromptPanel {
            let panel = calendarPromptPanel ?? CalendarMeetingPromptPanel(model: calendarPromptModel)
            calendarPromptPanel = panel
            panel.showCentered()
        }
    }

    private func dismissCalendarPrompt() {
        calendarPromptPanel?.orderOut(nil)
        calendarPromptModel.meeting = nil
    }

    private func ignoreCalendarPrompt() {
        guard let meeting = calendarPromptModel.meeting else { return }
        dismissCalendarPrompt()
        calendarMonitor.dismiss(meetingID: meeting.id)
        log.notice("Ignored upcoming calendar meeting")
    }

    private func joinCalendarMeeting(record: Bool) {
        guard let meeting = calendarPromptModel.meeting else { return }
        dismissCalendarPrompt()
        calendarMonitor.dismiss(meetingID: meeting.id)
        CalendarMeetingURL.open(provider: meeting.provider, url: meeting.joinURL)
        if record {
            joinAndRecord(meeting)
        } else {
            suppressStartPromptUntil = now().addingTimeInterval(90)
            if let active = store.activeMeeting {
                store.ignoredMeetingKey = active.key
            }
            cancelStartPrompt()
        }
        log.notice("Joined calendar meeting (provider=\(meeting.provider.displayName, privacy: .public), record=\(record))")
    }

    private func cancelStartPrompt() {
        startCountdownTask?.cancel()
        startCountdownTask = nil
        _ = startPromptState.recordingStarted()
        startPromptPanel?.orderOut(nil)
    }

    private func scheduleContinuousTimeout() {
        timeoutTask?.cancel()
        timeoutTask = nil
        guard store.isRecording, let deadline = stopPromptState.nextTimeoutAt else { return }
        timeoutTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, self.store.isRecording else { return }
                let remaining = deadline.timeIntervalSince(self.now())
                if remaining <= 0 {
                    let action = self.stopPromptState.timeoutReached(at: self.now())
                    if case .showPrompt = action {
                        self.log.notice("Proposing stop recording after continuous recording timeout")
                    }
                    self.applyStopPromptAction(action)
                    return
                }
                try? await Task.sleep(for: .seconds(min(remaining, 60)))
            }
        }
    }

    private func startCountdownLoop() {
        countdownTask?.cancel()
        countdownTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled, let self, self.store.isRecording, self.stopPromptState.isPromptOpen else { return }
                let action = self.stopPromptState.tickCountdown(at: self.now())
                self.applyStopPromptAction(action)
                if case .finishRecording = action { return }
            }
        }
    }

    private func applyStopPromptAction(_ action: MeetingStopPromptAction) {
        switch action {
        case .none:
            return
        case .showPrompt(let reasons, let remainingSeconds):
            stopPromptModel.reasons = reasons
            stopPromptModel.remainingSeconds = remainingSeconds
            stopPromptModel.totalSeconds = stopPromptState.countdownSeconds
            stopPromptModel.recordingStartedAt = store.recordingStartedAt ?? now()
            stopPromptModel.meetingAppName = store.recordingMeeting?.detected?.appName
            store.proposeStop = true
            if showPromptPanel {
                let panel = stopPromptPanel ?? MeetingStopPromptPanel(model: stopPromptModel)
                stopPromptPanel = panel
                panel.showCentered()
            }
            startCountdownLoop()
        case .updatePrompt(let reasons, let remainingSeconds, let shouldBeep):
            stopPromptModel.reasons = reasons
            stopPromptModel.remainingSeconds = remainingSeconds
            if shouldBeep {
                playStopPromptBeep()
            }
        case .dismissPrompt:
            countdownTask?.cancel()
            countdownTask = nil
            stopPromptPanel?.orderOut(nil)
            if store.proposeStop {
                store.proposeStop = false
            }
        case .finishRecording:
            countdownTask?.cancel()
            countdownTask = nil
            stopPromptPanel?.orderOut(nil)
            log.notice("Auto-finishing meeting recording after countdown expired")
            stopRecording()
        }
    }

    private func playStopPromptBeep() {
        if let beepHandler {
            beepHandler()
        } else {
            stopPromptSound.play()
        }
    }

    private func cancelStopTimersAndPrompt() {
        timeoutTask?.cancel()
        timeoutTask = nil
        countdownTask?.cancel()
        countdownTask = nil
        _ = stopPromptState.stopRecording()
        stopPromptPanel?.orderOut(nil)
        if store.proposeStop {
            store.proposeStop = false
        }
    }

    private func keepRecording() {
        let action = stopPromptState.ignore(at: now(), hasActiveMeeting: store.activeMeeting != nil)
        applyStopPromptAction(action)
        scheduleContinuousTimeout()
        log.notice("Ignored stop recording prompt; snoozed detection")
    }

    private func ignoreCurrentMeeting() {
        store.ignoredMeetingKey = store.activeMeeting?.key
        applyStartPromptAction(startPromptState.ignore(), trigger: .auto)
        log.notice("Ignored start recording prompt for current meeting")
    }

    // MARK: - Start / Stop Recording (Non-Toggle)

    func joinAndRecord(_ event: UpcomingCalendarMeeting) {
        if !store.isRecording && !isStarting {
            startRecording(trigger: .manual, calendarMeeting: event)
            return
        }
        recordingContext.join(event)
        // During startup the recorder still owns the initial writes. Publish once it returns.
        if store.isRecording { publishRecordingContext() }
    }

    func prepareRecording(trigger: MeetingTrigger, calendarMeeting: UpcomingCalendarMeeting?,
                          startedAt: Date, destination: URL) -> LiveRecordingManifest {
        isStarting = true
        meetingEndedDuringStart = false
        cancelPendingStart = false
        recordingContext = RecordingMeetingContext()
        if let meeting = store.activeMeeting { recordingContext.detect(meeting) }
        if let calendarMeeting { recordingContext.join(calendarMeeting) }
        var manifest = LiveRecordingManifest(id: UUID().uuidString, startedAt: startedAt,
                                             destinationFolder: destination.path, sampleRate: 16_000,
                                             trigger: trigger, speakers: [])
        recordingContext.apply(to: &manifest)
        return manifest
    }

    func recordingStarted(_ manifest: LiveRecordingManifest, liveRoot: URL = MeetingPaths.liveRoot) {
        isStarting = false
        activeRecordingId = manifest.id
        activeDestination = URL(fileURLWithPath: manifest.destinationFolder, isDirectory: true)
        activeLiveDir = liveRoot.appendingPathComponent(manifest.id, isDirectory: true)
        cancelStopTimersAndPrompt()

        if let meeting = store.activeMeeting { recordingContext.detect(meeting) }
        store.isRecording = true
        store.recordingId = manifest.id
        store.recordingStartedAt = manifest.startedAt
        store.recordingSpeakers = []
        store.recordingHealth = .idle
        // A second Join & Record or a detector callback may have arrived during startup.
        var latest = manifest
        recordingContext.apply(to: &latest)
        publishRecordingContext(persist: latest != manifest)
        let ended = meetingEndedDuringStart && store.activeMeeting == nil && !cancelPendingStart
        meetingEndedDuringStart = false
        stopPromptState.startRecording(at: manifest.startedAt, hasActiveMeeting: store.activeMeeting != nil || ended)
        if ended { applyStopPromptAction(stopPromptState.meetingEnded(at: now())) }
        scheduleContinuousTimeout()
        monitor.setRecordingActive(true)
    }

    func startRecording(trigger: MeetingTrigger = .manual, calendarMeeting: UpcomingCalendarMeeting? = nil) {
        cancelStartPrompt()
        guard !store.isRecording, !isStarting else {
            log.notice("Start recording ignored: already recording or starting")
            return
        }

        let startedAt = now()
        let destination = MeetingPaths.makeRecordingFolder(startedAt: startedAt)
        let manifest = prepareRecording(trigger: trigger, calendarMeeting: calendarMeeting,
                                        startedAt: startedAt, destination: destination)
        let id = manifest.id
        let recorder = self.recorder
        Task.detached(priority: .userInitiated) { [weak self] in
            try? MeetingStorage.writeAtomicJSON(manifest.initialMetadata, to: destination.appendingPathComponent("metadata.json"))
            do {
                try recorder.start(manifest: manifest) { [weak self] event in
                    Task { @MainActor [weak self] in
                        guard let self, self.activeRecordingId == id else { return }
                        switch event {
                        case .health(let health):
                            self.store.recordingHealth = health
                        case .warning(let warning):
                            self.log.warning("Capture warning: \(warning, privacy: .public)")
                        }
                    }
                }
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.recordingStarted(manifest)

                    if let sender = self.pendingTerminateSender {
                        self.pendingTerminateSender = nil
                        self.cancelPendingStart = false
                        self.stopAndTerminate(sender)
                        return
                    }
                    if self.cancelPendingStart {
                        self.cancelPendingStart = false
                        self.stopRecording()
                        return
                    }
                    if let zoomPID = self.currentZoomPID(preferred: self.store.activeMeeting) {
                        self.startZoomSpeakerSampling(recordingId: id, pid: zoomPID)
                    }
                    self.log.notice("Started meeting recording \(id, privacy: .public) -> \(destination.lastPathComponent, privacy: .public)")
                }
            } catch {
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.isStarting = false
                    self.meetingEndedDuringStart = false
                    self.recordingContext = RecordingMeetingContext()
                    self.cancelPendingStart = false
                    if let sender = self.pendingTerminateSender {
                        self.pendingTerminateSender = nil
                        sender.reply(toApplicationShouldTerminate: true)
                    }
                    self.log.error("Failed to start meeting capture: \(error.localizedDescription, privacy: .public)")
                    self.store.lastProcessingFailure = MeetingProcessingProgress(
                        recordingId: id,
                        folder: destination,
                        stage: .failed(error.localizedDescription)
                    )
                }
            }
        }
    }

    func stopRecording() {
        meetingEndedDuringStart = false
        if isStarting {
            cancelPendingStart = true
            return
        }
        guard store.isRecording, let id = activeRecordingId, let destination = activeDestination else {
            return
        }

        cancelStartPrompt()
        cancelStopTimersAndPrompt()
        stopZoomSpeakerSampling()
        monitor.setRecordingActive(false)
        if let active = store.activeMeeting {
            store.ignoredMeetingKey = active.key
        }

        let finalSpeakers = store.recordingSpeakers
        let finalContext = recordingContext
        recordingContext = RecordingMeetingContext()

        activeRecordingId = nil
        activeDestination = nil
        activeLiveDir = nil

        store.isRecording = false
        store.recordingId = nil
        store.recordingStartedAt = nil
        store.recordingMeeting = nil
        store.recordingSpeakers = []
        store.recordingHealth = .idle
        store.proposeStop = false

        setProcessingStage(recordingId: id, folder: destination, stage: .finalizingAudio)

        Task { [weak self] in
            guard let self else { return }
            let result = await self.recorder.stop()
            let folder = result.destinationFolder
            _ = self.updateMetadata(in: folder) { meta in
                meta.endedAt = result.endedAt
                meta.durationSeconds = result.durationSeconds
                meta.micDelaySeconds = result.micDelaySeconds
                meta.micTrack = result.micTrack
                meta.remoteTrack = result.remoteTrack
                finalContext.apply(to: &meta)
                meta.mergeSpeakers(finalSpeakers)
                for w in result.warnings where !meta.warnings.contains(w) { meta.warnings.append(w) }
            }
            await MainActor.run {
                self.store.bumpRevision()
                self.startProcessing(folder: folder, recordingId: result.id.isEmpty ? id : result.id, forceT3: false)
            }
        }
    }

    // MARK: - Zoom Speaker Sampling & Live Metadata

    private func currentZoomPID(preferred: DetectedMeeting?) -> Int32? {
        guard let preferred, preferred.bundleIdentifier == "us.zoom.xos" else { return nil }
        return preferred.pid
    }

    private func startZoomSpeakerSampling(recordingId: String, pid: Int32) {
        let key = "\(recordingId):\(pid)"
        guard samplingKey != key else { return }
        samplingKey = key
        let writeDiagnostics = UserDefaults.standard.bool(forKey: "ZoomAXDiagnostics")
        speakerReader.startSampling(
            recordingId: recordingId,
            pid: pid,
            writeDiagnostics: writeDiagnostics,
            onTitle: { [weak self] title in
                Task { @MainActor [weak self] in
                    guard let self, self.activeRecordingId == recordingId else { return }
                    guard self.samplingKey == key else { return }
                    self.updateZoomRoomTitle(title)
                }
            },
            onSpeakers: { [weak self] names in
                Task { @MainActor [weak self] in
                    guard let self, self.activeRecordingId == recordingId else { return }
                    var seen = Set(self.store.recordingSpeakers.map { $0.lowercased() })
                    var changed = false
                    for name in names {
                        let key = name.lowercased()
                        if seen.insert(key).inserted {
                            self.store.recordingSpeakers.append(name)
                            changed = true
                        }
                    }
                    guard changed else { return }
                    let speakersSnapshot = self.store.recordingSpeakers
                    if let dest = self.activeDestination {
                        _ = self.updateMetadata(in: dest) { $0.mergeSpeakers(speakersSnapshot) }
                    }
                    if let liveDir = self.activeLiveDir {
                        self.updateLiveManifest(in: liveDir) { $0.speakers = speakersSnapshot }
                    }
                    self.store.bumpRevision()
                }
            }
        )
    }

    func updateZoomRoomTitle(_ title: String) {
        let previous = recordingContext.title
        recordingContext.readZoomRoom(title)
        if previous != recordingContext.title { publishRecordingContext() }
    }

    private func stopZoomSpeakerSampling() {
        guard samplingKey != nil else { return }
        samplingKey = nil
        speakerReader.stopSampling()
    }

    private func attachMeetingInfoToActiveRecording(_ meeting: DetectedMeeting) {
        recordingContext.detect(meeting)
        publishRecordingContext()
    }

    private func publishRecordingContext(persist: Bool = true) {
        let context = recordingContext
        store.recordingMeeting = context.meeting
        if persist, let dest = activeDestination {
            _ = updateMetadata(in: dest) { context.apply(to: &$0) }
        }
        if persist, let liveDir = activeLiveDir {
            updateLiveManifest(in: liveDir) { context.apply(to: &$0) }
        }
        store.bumpRevision()
    }

    // MARK: - Pipeline & T3 MCP

    private func startProcessing(folder: URL, recordingId: String, forceT3: Bool) {
        setProcessingStage(recordingId: recordingId, folder: folder, stage: .transcribing)
        let failedLock = OSAllocatedUnfairLock<MeetingProcessingStage?>(initialState: nil)
        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            await self.pipeline.process(
                folder: folder,
                forceT3: forceT3,
                metadataUpdater: { [weak self] folder, mutate in
                    self?.updateMetadata(in: folder, mutate)
                },
                onProgress: { [weak self] stage in
                    if stage.isFailure { failedLock.withLock { $0 = stage } }
                    Task { @MainActor [weak self] in
                        self?.setProcessingStage(recordingId: recordingId, folder: folder, stage: stage)
                    }
                }
            )
            let failedStage = failedLock.withLock { $0 }
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.finishProcessing(recordingId: recordingId, folder: folder, failedStage: failedStage)
                self.refreshT3Status()
                self.store.bumpRevision()
            }
        }
    }

    private func startT3Only(folder: URL, recordingId: String) {
        setProcessingStage(recordingId: recordingId, folder: folder, stage: .launchingT3)
        let failedLock = OSAllocatedUnfairLock<MeetingProcessingStage?>(initialState: nil)
        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            await self.pipeline.launchT3Only(
                folder: folder,
                metadataUpdater: { [weak self] folder, mutate in
                    self?.updateMetadata(in: folder, mutate)
                },
                onProgress: { [weak self] stage in
                    if stage.isFailure { failedLock.withLock { $0 = stage } }
                    Task { @MainActor [weak self] in
                        self?.setProcessingStage(recordingId: recordingId, folder: folder, stage: stage)
                    }
                }
            )
            let failedStage = failedLock.withLock { $0 }
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.finishProcessing(recordingId: recordingId, folder: folder, failedStage: failedStage)
                self.refreshT3Status()
                self.store.bumpRevision()
            }
        }
    }

    func connectT3() {
        let client = t3MCP
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                try await client.authorize()
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.store.t3Status = .connected
                    if let failure = self.store.lastProcessingFailure,
                       case .failed(let msg) = failure.stage,
                       msg.localizedCaseInsensitiveContains("T3") {
                        self.store.lastProcessingFailure = nil
                        self.startT3Only(folder: failure.folder, recordingId: failure.recordingId)
                    }
                    self.log.notice("Connected Automation to T3 Code MCP")
                }
            } catch {
                await MainActor.run { [weak self] in
                    self?.store.t3Status = .unavailable(error.localizedDescription)
                    self?.log.error("T3 MCP authorization failed: \(error.localizedDescription, privacy: .public)")
                }
            }
        }
    }

    private func setProcessingStage(recordingId: String, folder: URL, stage: MeetingProcessingStage) {
        let progress = MeetingProcessingProgress(recordingId: recordingId, folder: folder, stage: stage)
        if stage.isFailure {
            store.activeProcessing.removeAll { $0.recordingId == recordingId }
            store.lastProcessingFailure = progress
        } else {
            if store.lastProcessingFailure?.recordingId == recordingId {
                store.lastProcessingFailure = nil
            }
            if let idx = store.activeProcessing.firstIndex(where: { $0.recordingId == recordingId }) {
                store.activeProcessing[idx] = progress
            } else {
                store.activeProcessing.append(progress)
            }
        }
    }

    private func finishProcessing(recordingId: String, folder: URL, failedStage: MeetingProcessingStage?) {
        store.activeProcessing.removeAll { $0.recordingId == recordingId }
        if let failedStage {
            store.lastProcessingFailure = MeetingProcessingProgress(recordingId: recordingId, folder: folder, stage: failedStage)
        } else if store.lastProcessingFailure?.recordingId == recordingId {
            store.lastProcessingFailure = nil
        }
    }

    // MARK: - Serialized Metadata Ownership

    nonisolated private func updateMetadata(in folder: URL, _ mutate: (inout MeetingMetadata) -> Void) -> MeetingMetadata? {
        metadataQueue.sync {
            let file = folder.appendingPathComponent("metadata.json")
            var meta: MeetingMetadata
            if FileManager.default.fileExists(atPath: file.path) {
                guard let existing = try? MeetingStorage.readJSON(MeetingMetadata.self, from: file) else {
                    log.error("Refusing to overwrite unreadable metadata.json in \(folder.lastPathComponent, privacy: .public)")
                    return nil
                }
                meta = existing
            } else {
                meta = MeetingMetadata(startedAt: Date())
            }
            mutate(&meta)
            do {
                try MeetingStorage.writeAtomicJSON(meta, to: file)
                return meta
            } catch {
                return nil
            }
        }
    }

    nonisolated private func updateLiveManifest(in liveDir: URL, _ mutate: (inout LiveRecordingManifest) -> Void) {
        metadataQueue.sync {
            let file = liveDir.appendingPathComponent("live.json")
            guard var manifest = try? MeetingStorage.readJSON(LiveRecordingManifest.self, from: file) else { return }
            mutate(&manifest)
            try? MeetingStorage.writeAtomicJSON(manifest, to: file)
        }
    }

    // MARK: - Quit Guard

    func confirmTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard store.isRecording || isStarting else { return .terminateNow }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "A meeting recording is in progress"
        alert.informativeText = "Stop and save the recording before quitting, or cancel to keep recording."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Stop, Save & Quit")
        let response = alert.runModal()
        guard response == .alertSecondButtonReturn else { return .terminateCancel }

        if isStarting {
            meetingEndedDuringStart = false
            cancelPendingStart = true
            pendingTerminateSender = sender
            return .terminateLater
        }
        stopAndTerminate(sender)
        return .terminateLater
    }

    private func stopAndTerminate(_ sender: NSApplication) {
        cancelStartPrompt()
        cancelStopTimersAndPrompt()
        stopZoomSpeakerSampling()
        monitor.setRecordingActive(false)
        let finalSpeakers = store.recordingSpeakers
        let finalContext = recordingContext
        recordingContext = RecordingMeetingContext()
        activeRecordingId = nil
        activeDestination = nil
        activeLiveDir = nil
        store.recordingMeeting = nil
        store.isRecording = false

        Task { [weak self] in
            guard let self else {
                sender.reply(toApplicationShouldTerminate: true)
                return
            }
            let result = await self.recorder.stop()
            _ = self.updateMetadata(in: result.destinationFolder) { meta in
                meta.endedAt = result.endedAt
                meta.durationSeconds = result.durationSeconds
                meta.micDelaySeconds = result.micDelaySeconds
                meta.micTrack = result.micTrack
                meta.remoteTrack = result.remoteTrack
                finalContext.apply(to: &meta)
                meta.mergeSpeakers(finalSpeakers)
                for w in result.warnings where !meta.warnings.contains(w) { meta.warnings.append(w) }
            }
            sender.reply(toApplicationShouldTerminate: true)
        }
    }
}
