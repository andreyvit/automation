import AppKit
import Foundation
import SwiftUI

@MainActor
final class CalendarMeetingPromptModel: ObservableObject {
    @Published var meeting: UpcomingCalendarMeeting?

    var onIgnore: () -> Void = {}
    var onJoinAndRecord: () -> Void = {}
    var onJoinWithoutRecording: () -> Void = {}

    func updateAndShouldShow(_ upcoming: UpcomingCalendarMeeting) -> Bool {
        let isNewOffer = meeting?.id != upcoming.id
        meeting = upcoming
        return isNewOffer
    }

    func timingLine(now: Date = Date()) -> String {
        guard let meeting else { return "" }
        let secondsUntil = Int(round(meeting.startDate.timeIntervalSince(now)))
        let timing: String
        if secondsUntil > 45 {
            let mins = max(1, Int(ceil(Double(secondsUntil) / 60.0)))
            timing = "Starts in \(mins)m"
        } else if secondsUntil >= -20 {
            timing = "Starting now"
        } else {
            let minsAgo = max(1, Int(round(Double(-secondsUntil) / 60.0)))
            timing = "Started \(minsAgo)m ago"
        }
        var parts = [meeting.provider.displayName, timing]
        if !meeting.calendarName.isEmpty {
            parts.append(meeting.calendarName)
        }
        return parts.joined(separator: " · ")
    }
}

@MainActor
final class CalendarMeetingPromptPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    let model: CalendarMeetingPromptModel

    init(model: CalendarMeetingPromptModel) {
        self.model = model
        let size = NSSize(width: 416, height: 138)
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
        let host = CalendarPromptHostingView(rootView: CalendarMeetingPromptView(model: model))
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

private final class CalendarPromptHostingView: NSHostingView<CalendarMeetingPromptView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var needsPanelToBecomeKey: Bool { false }
}

/// Native dropdown chevron segment for the split "Join & Record | ▾" button.
/// Uses `NSMenu.popUp` so it opens reliably on the first click inside a non-activating NSPanel.
private struct SplitMenuChevronButton: NSViewRepresentable {
    let accentNSColor: NSColor
    let onJoinWithoutRecording: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onJoinWithoutRecording: onJoinWithoutRecording)
    }

    func makeNSView(context: Context) -> NSButton {
        let button = FirstMouseButton()
        button.isBordered = false
        button.title = ""
        button.image = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: "More join options")?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .bold))
        button.contentTintColor = NSColor.black.withAlphaComponent(0.85)
        button.target = context.coordinator
        button.action = #selector(Coordinator.showMenu(_:))
        button.toolTip = "More join options"
        return button
    }

    func updateNSView(_ nsView: NSButton, context: Context) {
        context.coordinator.onJoinWithoutRecording = onJoinWithoutRecording
    }

    @MainActor
    final class Coordinator: NSObject {
        var onJoinWithoutRecording: () -> Void

        init(onJoinWithoutRecording: @escaping () -> Void) {
            self.onJoinWithoutRecording = onJoinWithoutRecording
        }

        @objc func showMenu(_ sender: NSButton) {
            let menu = NSMenu()
            let item = NSMenuItem(
                title: "Join without recording",
                action: #selector(joinWithoutRecording),
                keyEquivalent: ""
            )
            item.target = self
            item.image = NSImage(systemSymbolName: "video", accessibilityDescription: nil)
            menu.addItem(item)
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 4), in: sender)
        }

        @objc private func joinWithoutRecording() {
            onJoinWithoutRecording()
        }
    }
}

private final class FirstMouseButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private struct CalendarMeetingPromptView: View {
    @ObservedObject var model: CalendarMeetingPromptModel

    private var accent: Color {
        switch model.meeting?.provider {
        case .googleMeet: Color(red: 0.42, green: 0.96, blue: 0.75)
        case .teams: Atlas.violet
        case .zoom, nil: Atlas.blue
        }
    }

    private var symbolName: String {
        switch model.meeting?.provider {
        case .zoom: "video.fill"
        case .googleMeet: "video.bubble.fill"
        case .teams: "person.2.wave.2.fill"
        case nil: "calendar"
        }
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        TimelineView(.periodic(from: Date(), by: 15)) { context in
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .top, spacing: 11) {
                    Image(systemName: symbolName)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(accent)
                        .frame(width: 34, height: 34)
                        .background(accent.opacity(0.16), in: RoundedRectangle(cornerRadius: 9, style: .continuous))

                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: model.meeting?.title ?? "Upcoming meeting")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(Atlas.ink)
                            .lineLimit(1)
                        Text(verbatim: model.timingLine(now: context.date))
                            .font(.system(size: 12))
                            .foregroundStyle(Atlas.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }

                HStack(spacing: 10) {
                    Button(action: { model.onIgnore() }) {
                        Text("Ignore")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(Atlas.ink)
                            .frame(width: 112, height: 34)
                            .background(Color.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .strokeBorder(Color.white.opacity(0.12), lineWidth: 0.5)
                            )
                            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .help("Dismiss this meeting reminder")

                    // Split primary button: Join & Record | ▾ (Join without recording)
                    HStack(spacing: 0) {
                        Button(action: { model.onJoinAndRecord() }) {
                            HStack(spacing: 6) {
                                Image(systemName: "record.circle.fill")
                                    .font(.system(size: 12, weight: .semibold))
                                Text("Join & Record")
                                    .font(.system(size: 13, weight: .semibold))
                            }
                            .foregroundStyle(Color.black.opacity(0.92))
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(model.meeting?.provider.opensInChrome == true
                              ? "Open in Google Chrome and start recording"
                              : "Join in Zoom and start recording")

                        Rectangle()
                            .fill(Color.black.opacity(0.22))
                            .frame(width: 1, height: 18)

                        SplitMenuChevronButton(
                            accentNSColor: NSColor(accent),
                            onJoinWithoutRecording: { model.onJoinWithoutRecording() }
                        )
                        .frame(width: 32, height: 34)
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 34)
                    .background(accent, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
            }
            .padding(16)
            .frame(width: 416, height: 138)
            .background {
                shape.fill(LinearGradient(
                    colors: [
                        Color(red: 38 / 255, green: 41 / 255, blue: 49 / 255),
                        Color(red: 26 / 255, green: 28 / 255, blue: 34 / 255),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                ))
                .overlay(shape.strokeBorder(accent.opacity(0.42), lineWidth: 1))
            }
        }
    }
}
