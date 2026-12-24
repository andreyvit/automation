import AppKit
import Foundation
import SwiftUI

enum MeetingStartPromptAction: Equatable, Sendable {
    case none
    case showPrompt(meeting: DetectedMeeting, remainingSeconds: Int)
    case updatePrompt(meeting: DetectedMeeting, remainingSeconds: Int)
    case dismissPrompt
    case startRecording
}

/// Pure, deterministic state machine for the "Start recording?" 60-second auto-record prompt.
/// Cancels immediately if the detected call disappears before the countdown expires.
struct MeetingStartPromptStateMachine: Sendable {
    static let defaultCountdownSeconds: Int = 60

    let countdownSeconds: Int

    private(set) var activeMeeting: DetectedMeeting?
    private(set) var countdownDeadline: Date?
    private(set) var remainingSeconds = 0

    var isPromptOpen: Bool { activeMeeting != nil }

    init(countdownSeconds: Int = defaultCountdownSeconds) {
        self.countdownSeconds = countdownSeconds
    }

    mutating func meetingDetected(
        _ meeting: DetectedMeeting,
        isRecording: Bool,
        ignoredMeetingKey: String?,
        at now: Date
    ) -> MeetingStartPromptAction {
        if isRecording || ignoredMeetingKey == meeting.key {
            return dismissIfOpen()
        }
        if let current = activeMeeting, current.key == meeting.key {
            activeMeeting = meeting
            return .updatePrompt(meeting: meeting, remainingSeconds: remainingSeconds)
        }
        activeMeeting = meeting
        countdownDeadline = now.addingTimeInterval(TimeInterval(countdownSeconds))
        remainingSeconds = countdownSeconds
        return .showPrompt(meeting: meeting, remainingSeconds: countdownSeconds)
    }

    mutating func meetingEnded() -> MeetingStartPromptAction {
        dismissIfOpen()
    }

    mutating func recordingStarted() -> MeetingStartPromptAction {
        dismissIfOpen()
    }

    mutating func ignore() -> MeetingStartPromptAction {
        dismissIfOpen()
    }

    mutating func recordNow() -> MeetingStartPromptAction {
        guard isPromptOpen else { return .none }
        clear()
        return .startRecording
    }

    mutating func tickCountdown(at now: Date) -> MeetingStartPromptAction {
        guard let meeting = activeMeeting, let deadline = countdownDeadline else { return .none }
        let next = max(0, Int(ceil(deadline.timeIntervalSince(now))))
        if next == 0 {
            clear()
            return .startRecording
        }
        guard next < remainingSeconds else { return .none }
        remainingSeconds = next
        return .updatePrompt(meeting: meeting, remainingSeconds: next)
    }

    private mutating func dismissIfOpen() -> MeetingStartPromptAction {
        guard isPromptOpen else { return .none }
        clear()
        return .dismissPrompt
    }

    private mutating func clear() {
        activeMeeting = nil
        countdownDeadline = nil
        remainingSeconds = 0
    }
}

@MainActor
final class MeetingStartPromptModel: ObservableObject {
    @Published var meeting: DetectedMeeting?
    @Published var remainingSeconds: Int = MeetingStartPromptStateMachine.defaultCountdownSeconds
    @Published var totalSeconds: Int = MeetingStartPromptStateMachine.defaultCountdownSeconds

    var onIgnore: () -> Void = {}
    var onRecord: () -> Void = {}

    var progress: Double {
        guard totalSeconds > 0 else { return 0 }
        return min(1, max(0, Double(remainingSeconds) / Double(totalSeconds)))
    }

    var subtitle: String {
        guard let meeting else { return "Meeting detected" }
        return MeetingStatusPresentation.meetingLine(meeting)
    }
}

@MainActor
final class MeetingStartPromptPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    let model: MeetingStartPromptModel

    init(model: MeetingStartPromptModel) {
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
        let host = StartPromptHostingView(rootView: MeetingStartPromptView(model: model))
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

private final class StartPromptHostingView: NSHostingView<MeetingStartPromptView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var needsPanelToBecomeKey: Bool { false }
}

private struct MeetingStartPromptView: View {
    @ObservedObject var model: MeetingStartPromptModel

    private let accent = Color(red: 1, green: 0.42, blue: 0.40)

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 11) {
                Image(systemName: "record.circle.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(accent)
                    .frame(width: 34, height: 34)
                    .background(accent.opacity(0.15), in: RoundedRectangle(cornerRadius: 9, style: .continuous))

                VStack(alignment: .leading, spacing: 3) {
                    Text("Start recording?")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Atlas.ink)
                    Text(verbatim: model.subtitle)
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
                    Text("Auto-records at 0:00 · cancels if call ends")
                        .font(.system(size: 11))
                        .foregroundStyle(Atlas.secondary.opacity(0.85))
                    Spacer()
                    Text(verbatim: MeetingStopPromptStateMachine.formatCountdown(model.remainingSeconds))
                        .font(.system(size: 11, weight: .semibold).monospacedDigit())
                        .foregroundStyle(Atlas.secondary)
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
                .help("Ignore this call and don't record")

                Button(action: { model.onRecord() }) {
                    HStack(spacing: 6) {
                        Text("Record")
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
                .help("Start recording now")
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
            .overlay(shape.strokeBorder(accent.opacity(0.38), lineWidth: 1))
        }
    }
}
