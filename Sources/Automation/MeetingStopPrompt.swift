import AppKit
import Foundation
import SwiftUI

enum MeetingStopPromptReason: Hashable, Sendable {
    case meetingEnded
    case continuousTimeout
}

enum MeetingStopPromptAction: Equatable, Sendable {
    case none
    case showPrompt(reasons: Set<MeetingStopPromptReason>, remainingSeconds: Int)
    case updatePrompt(reasons: Set<MeetingStopPromptReason>, remainingSeconds: Int, shouldBeep: Bool)
    case dismissPrompt
    case finishRecording
}

/// Pure, deterministic state machine for the "Is the meeting finished?" auto-finish prompt.
/// Tracks the 2-hour continuous timeout (+1h snooze on Ignore), event-based meeting-end
/// re-arming (snoozes until another meeting starts and ends), 5-minute countdown, and
/// last-minute beep schedule.
struct MeetingStopPromptStateMachine: Sendable {
    static let defaultInitialTimeout: TimeInterval = 2 * 3600
    static let defaultSnoozeTimeout: TimeInterval = 1 * 3600
    static let defaultCountdownSeconds: Int = 300
    static let defaultMeetingEndedGrace: TimeInterval = 15

    let initialTimeout: TimeInterval
    let snoozeTimeout: TimeInterval
    let countdownSeconds: Int

    private(set) var isRecording = false
    private(set) var recordingStartedAt: Date?
    private(set) var nextTimeoutAt: Date?
    private(set) var recordingSawMeeting = false
    private(set) var activeReasons: Set<MeetingStopPromptReason> = []
    private(set) var countdownDeadline: Date?
    private(set) var remainingSeconds = 0

    var isPromptOpen: Bool { !activeReasons.isEmpty }

    init(
        initialTimeout: TimeInterval = defaultInitialTimeout,
        snoozeTimeout: TimeInterval = defaultSnoozeTimeout,
        countdownSeconds: Int = defaultCountdownSeconds
    ) {
        self.initialTimeout = initialTimeout
        self.snoozeTimeout = snoozeTimeout
        self.countdownSeconds = countdownSeconds
    }

    /// Beep during the final 60 seconds: every 5 seconds from 60 down to 15,
    /// then every second for the final 10 seconds (10 down to 1).
    static func shouldBeep(remainingSeconds: Int) -> Bool {
        guard remainingSeconds >= 1 && remainingSeconds <= 60 else { return false }
        if remainingSeconds <= 10 { return true }
        return remainingSeconds % 5 == 0
    }

    static func formatCountdown(_ seconds: Int) -> String {
        let clamped = max(0, seconds)
        return String(format: "%d:%02d", clamped / 60, clamped % 60)
    }

    static func formatElapsed(_ elapsed: TimeInterval) -> String {
        let totalMinutes = max(0, Int(elapsed / 60))
        let hours = totalMinutes / 60
        let minutes = totalMinutes % 60
        if hours > 0 {
            return minutes == 0 ? "\(hours)h" : "\(hours)h \(minutes)m"
        }
        return "\(minutes)m"
    }

    mutating func startRecording(at now: Date, hasActiveMeeting: Bool) {
        isRecording = true
        recordingStartedAt = now
        nextTimeoutAt = now.addingTimeInterval(initialTimeout)
        recordingSawMeeting = hasActiveMeeting
        activeReasons = []
        countdownDeadline = nil
        remainingSeconds = 0
    }

    mutating func stopRecording() -> MeetingStopPromptAction {
        let wasOpen = isPromptOpen
        isRecording = false
        recordingStartedAt = nil
        nextTimeoutAt = nil
        recordingSawMeeting = false
        activeReasons = []
        countdownDeadline = nil
        remainingSeconds = 0
        return wasOpen ? .dismissPrompt : .none
    }

    mutating func meetingDetected() -> MeetingStopPromptAction {
        guard isRecording else { return .none }
        recordingSawMeeting = true
        guard isPromptOpen else { return .none }
        // A newly detected meeting cancels an event-only "meeting ended" prompt,
        // but must not silently dismiss a 2-hour continuous recording timeout prompt.
        if activeReasons == [.meetingEnded] {
            activeReasons = []
            countdownDeadline = nil
            remainingSeconds = 0
            return .dismissPrompt
        }
        if activeReasons.remove(.meetingEnded) != nil {
            return .updatePrompt(reasons: activeReasons, remainingSeconds: remainingSeconds, shouldBeep: false)
        }
        return .none
    }

    mutating func meetingEndedGraceElapsed(at now: Date) -> MeetingStopPromptAction {
        guard isRecording, recordingSawMeeting else { return .none }
        return trigger(reason: .meetingEnded, at: now)
    }

    mutating func timeoutReached(at now: Date) -> MeetingStopPromptAction {
        guard isRecording else { return .none }
        nextTimeoutAt = nil
        return trigger(reason: .continuousTimeout, at: now)
    }

    mutating func tickCountdown(at now: Date) -> MeetingStopPromptAction {
        guard isRecording, isPromptOpen, let deadline = countdownDeadline else { return .none }
        let next = max(0, Int(ceil(deadline.timeIntervalSince(now))))
        if next == 0 {
            activeReasons = []
            countdownDeadline = nil
            remainingSeconds = 0
            return .finishRecording
        }
        guard next < remainingSeconds else { return .none }
        let beep = (next..<remainingSeconds).contains(where: Self.shouldBeep)
        remainingSeconds = next
        return .updatePrompt(reasons: activeReasons, remainingSeconds: next, shouldBeep: beep)
    }

    mutating func ignore(at now: Date, hasActiveMeeting: Bool) -> MeetingStopPromptAction {
        guard isRecording, isPromptOpen else { return .none }
        let hadMeetingEnded = activeReasons.contains(.meetingEnded)
        let hadTimeout = activeReasons.contains(.continuousTimeout)
        activeReasons = []
        countdownDeadline = nil
        remainingSeconds = 0
        if hadMeetingEnded {
            // Event-based detection snoozes until another meeting is detected and then ends.
            recordingSawMeeting = hasActiveMeeting
        }
        if hadTimeout {
            // Timeout snoozes for another 1 hour from Ignore.
            nextTimeoutAt = now.addingTimeInterval(snoozeTimeout)
        }
        return .dismissPrompt
    }

    private mutating func trigger(reason: MeetingStopPromptReason, at now: Date) -> MeetingStopPromptAction {
        if !isPromptOpen {
            activeReasons = [reason]
            countdownDeadline = now.addingTimeInterval(TimeInterval(countdownSeconds))
            remainingSeconds = countdownSeconds
            return .showPrompt(reasons: activeReasons, remainingSeconds: countdownSeconds)
        }
        let inserted = activeReasons.insert(reason).inserted
        guard inserted else { return .none }
        return .updatePrompt(reasons: activeReasons, remainingSeconds: remainingSeconds, shouldBeep: false)
    }
}

@MainActor
final class MeetingStopPromptSound {
    private let sound: NSSound?

    init(name: String = "Ping") {
        self.sound = NSSound(named: NSSound.Name(name))
    }

    func play() {
        if let sound {
            sound.stop()
            sound.play()
        } else {
            NSSound.beep()
        }
    }
}

@MainActor
final class MeetingStopPromptModel: ObservableObject {
    @Published var reasons: Set<MeetingStopPromptReason> = []
    @Published var remainingSeconds: Int = MeetingStopPromptStateMachine.defaultCountdownSeconds
    @Published var totalSeconds: Int = MeetingStopPromptStateMachine.defaultCountdownSeconds
    @Published var recordingStartedAt: Date = Date()
    @Published var meetingAppName: String?

    var onIgnore: () -> Void = {}
    var onFinish: () -> Void = {}

    var isFinalMinute: Bool {
        remainingSeconds > 0 && remainingSeconds <= 60
    }

    var progress: Double {
        guard totalSeconds > 0 else { return 0 }
        return min(1, max(0, Double(remainingSeconds) / Double(totalSeconds)))
    }

    func subtitle(now: Date = Date()) -> String {
        let elapsed = MeetingStopPromptStateMachine.formatElapsed(now.timeIntervalSince(recordingStartedAt))
        if reasons.contains(.meetingEnded) && reasons.contains(.continuousTimeout) {
            return "Meeting appears to have ended · Recording \(elapsed)"
        }
        if reasons.contains(.meetingEnded) {
            let source = meetingAppName ?? "Meeting"
            return "\(source) appears to have ended · Recording \(elapsed)"
        }
        return "Recording continuously for \(elapsed)"
    }

    var ignoreHelpText: String {
        if reasons.contains(.continuousTimeout) && reasons.contains(.meetingEnded) {
            return "Snooze timeout for 1 hour and keep recording until another meeting ends"
        }
        if reasons.contains(.continuousTimeout) {
            return "Keep recording and ask again in 1 hour"
        }
        return "Keep recording until another meeting is detected and ends"
    }
}

@MainActor
final class MeetingStopPromptPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    let model: MeetingStopPromptModel

    init(model: MeetingStopPromptModel) {
        self.model = model
        let size = NSSize(width: 392, height: 158)
        super.init(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        level = .floating
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        animationBehavior = .utilityWindow
        let host = StopPromptHostingView(rootView: MeetingStopPromptView(model: model))
        host.sizingOptions = []
        contentView = host
    }

    func showCentered() {
        let screen = NSScreen.main?.visibleFrame ?? NSScreen.screens.first?.visibleFrame
        if let screen {
            let x = (screen.midX - frame.width / 2).rounded()
            let y = (screen.maxY - 96).rounded()
            setFrameTopLeftPoint(NSPoint(x: x, y: y))
        }
        orderFrontRegardless()
    }
}

private final class StopPromptHostingView: NSHostingView<MeetingStopPromptView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var needsPanelToBecomeKey: Bool { false }
}

private struct MeetingStopPromptView: View {
    @ObservedObject var model: MeetingStopPromptModel

    private var accent: Color {
        model.isFinalMinute ? Color(red: 1, green: 0.36, blue: 0.34) : Atlas.apricot
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 11) {
                Image(systemName: model.isFinalMinute ? "bell.and.waves.left.and.right.fill" : "record.circle.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(accent)
                    .frame(width: 34, height: 34)
                    .background(accent.opacity(0.15), in: RoundedRectangle(cornerRadius: 9, style: .continuous))

                VStack(alignment: .leading, spacing: 3) {
                    Text("Is the meeting finished?")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Atlas.ink)
                    Text(verbatim: model.subtitle())
                        .font(.system(size: 12))
                        .foregroundStyle(Atlas.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }

            VStack(alignment: .leading, spacing: 5) {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(Color.white.opacity(0.10))
                        Capsule()
                            .fill(accent)
                            .frame(width: max(0, geo.size.width * model.progress))
                            .animation(.linear(duration: 0.25), value: model.remainingSeconds)
                    }
                }
                .frame(height: 4)

                HStack {
                    Text(model.isFinalMinute
                         ? (model.remainingSeconds <= 10 ? "Auto-finishing now…" : "Final minute — auto-finishing soon")
                         : "Auto-finishes when countdown reaches 0:00")
                        .font(.system(size: 11))
                        .foregroundStyle(model.isFinalMinute ? accent : Atlas.secondary.opacity(0.85))
                    Spacer()
                    Text(verbatim: MeetingStopPromptStateMachine.formatCountdown(model.remainingSeconds))
                        .font(.system(size: 11, weight: .semibold).monospacedDigit())
                        .foregroundStyle(model.isFinalMinute ? accent : Atlas.secondary)
                }
            }

            HStack(spacing: 10) {
                Button(action: { model.onIgnore() }) {
                    Text("Ignore")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Atlas.ink)
                        .frame(maxWidth: .infinity)
                        .frame(height: 32)
                        .background(Color.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.12), lineWidth: 0.5)
                        )
                        .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(.plain)
                .help(model.ignoreHelpText)

                Button(action: { model.onFinish() }) {
                    HStack(spacing: 6) {
                        Text("Finish")
                        Text(verbatim: "(\(MeetingStopPromptStateMachine.formatCountdown(model.remainingSeconds)))")
                            .monospacedDigit()
                            .opacity(0.88)
                    }
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color.black.opacity(0.92))
                    .frame(maxWidth: .infinity)
                    .frame(height: 32)
                    .background(accent, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(.plain)
                .help("Finish recording now")
            }
        }
        .padding(16)
        .frame(width: 392, height: 158)
        .background {
            shape.fill(LinearGradient(
                colors: [
                    Color(red: 38 / 255, green: 41 / 255, blue: 49 / 255),
                    Color(red: 26 / 255, green: 28 / 255, blue: 34 / 255),
                ],
                startPoint: .top,
                endPoint: .bottom
            ))
            .overlay(shape.strokeBorder(accent.opacity(model.isFinalMinute ? 0.65 : 0.35), lineWidth: 1))
        }
    }
}
