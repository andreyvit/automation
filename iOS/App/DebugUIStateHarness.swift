#if DEBUG
import AutomationMobileCore
import SwiftUI
import UIKit

/// Debug-only deterministic launch harness for automated iOS Simulator UI screenshots
/// and `ImageRenderer` WidgetKit PNG exports.
///
/// Launch arguments:
/// - `-uiState=<name>` (one of: `idle`, `play`, `agent_hud`, `listening_empty`, `listening_draft`, `holding`,
///   `working`, `queued`, `waiting_approval`, `speaking`, `paused_draft`, `undo_discard`,
///   `offline`, `urgent_alert`, `overflow_sheet`)
/// - `-renderWidgetsTo=<dir>` (writes 3x crisp PNGs of `PinnedBotsWidgetView` in standard dark
///   and tinted Liquid Glass modes, plus `TalkControlWidgetPreviewTile`)
///
/// Uses strictly synthetic bot names (`Planner`, `Journal`, `Support`, `Research`) and synthetic
/// thread IDs / hostnames with zero personal data.
@MainActor
enum DebugUIStateHarness {
    private static var hasRenderedWidgets = false

    static func makeAppStateIfRequested(
        arguments: [String] = ProcessInfo.processInfo.arguments
    ) -> AppState? {
        if let stateName = argumentValue(prefix: "-uiState=", in: arguments) {
            return makeFixtureAppState(for: stateName)
        }
        if argumentValue(prefix: "-renderWidgetsTo=", in: arguments) != nil {
            return makeFixtureAppState(for: "idle")
        }
        return nil
    }

    static func renderWidgetsIfRequested(
        arguments: [String] = ProcessInfo.processInfo.arguments
    ) {
        guard !hasRenderedWidgets,
              let rawTarget = argumentValue(prefix: "-renderWidgetsTo=", in: arguments),
              !rawTarget.isEmpty else {
            return
        }
        hasRenderedWidgets = true

        let outputDir = resolveOutputDirectory(rawTarget)
        try? FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)

        let snapshot = WidgetSnapshot.syntheticFallback

        renderPNG(
            view: PinnedBotsWidgetView(snapshot: snapshot, simulatedTintedMode: false)
                .frame(width: 364, height: 170)
                .background(Color.black)
                .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 24, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.14), lineWidth: 1)
                )
                .padding(20)
                .background(Color(white: 0.06))
                .preferredColorScheme(.dark),
            to: outputDir.appendingPathComponent("widget_medium_dark_preview.png")
        )

        renderPNG(
            view: PinnedBotsWidgetView(snapshot: snapshot, simulatedTintedMode: true)
                .frame(width: 364, height: 170)
                .background(
                    LinearGradient(
                        colors: [Color(red: 0.08, green: 0.11, blue: 0.17), Color(white: 0.05)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 24, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.24), lineWidth: 1)
                )
                .padding(20)
                .background(Color(white: 0.06))
                .preferredColorScheme(.dark),
            to: outputDir.appendingPathComponent("widget_medium_tinted_preview.png")
        )

        renderPNG(
            view: TalkControlWidgetPreviewTile()
                .padding(20)
                .background(Color(white: 0.04))
                .preferredColorScheme(.dark),
            to: outputDir.appendingPathComponent("widget_control_talk_preview.png")
        )
    }

    // MARK: - Synthetic Fixtures

    private static let frozenReferenceDate = Date(timeIntervalSince1970: 1_760_100_000)

    private static var syntheticBots: [BotProfile] {
        [
            BotProfile(
                id: "planner",
                name: "Planner",
                threadId: "thr_planner_01",
                environmentId: "env_demo_01",
                voiceId: "voice_planner_01",
                accentHex: "#3B82F6",
                turnPolicy: .brisk,
                pinned: true
            ),
            BotProfile(
                id: "journal",
                name: "Journal",
                threadId: "thr_journal_01",
                environmentId: "env_demo_01",
                voiceId: "voice_journal_01",
                accentHex: "#10B981",
                turnPolicy: .patient,
                pinned: true
            ),
            BotProfile(
                id: "support",
                name: "Support",
                threadId: "thr_support_01",
                environmentId: "env_demo_01",
                voiceId: "voice_support_01",
                accentHex: "#F59E0B",
                turnPolicy: .brisk,
                pinned: true
            ),
            BotProfile(
                id: "research",
                name: "Research",
                threadId: "thr_research_01",
                environmentId: "env_demo_01",
                voiceId: "voice_research_01",
                accentHex: "#A855F7",
                turnPolicy: .brisk,
                pinned: false
            ),
        ]
    }

    private static var syntheticBundle: SetupBundle {
        SetupBundle(
            t3BaseURL: "https://t3.example.test",
            skirosBaseURL: "https://server.example.test",
            skirosToken: "tok_synthetic_preview",
            elevenLabsKey: "el_synthetic_preview",
            jevKey: "jev_synthetic_preview",
            bots: syntheticBots
        )
    }

    private static func makeFixtureAppState(for stateName: String) -> AppState {
        let appState = AppState(debugFixturePlaceholder: true)
        appState.setupBundle = syntheticBundle
        appState.connectionStatus = .connected(label: "Home Server")
        appState.audioRoutePreference = .phone
        appState.activeRouteDescription = "Phone Speaker"
        appState.voiceBargeInEnabled = true
        appState.debugFrozenNow = frozenReferenceDate

        let bots = syntheticBots
        let planner = bots[0]
        let journal = bots[1]
        let support = bots[2]

        func pills(
            selectedId: String,
            parkedDraftIds: Set<String> = [],
            unreadReplyIds: Set<String> = [],
            busyIds: Set<String> = []
        ) -> [BotPillState] {
            bots.map { bot in
                BotPillState(
                    bot: bot,
                    isSelected: bot.id == selectedId,
                    hasParkedDraft: parkedDraftIds.contains(bot.id),
                    hasUnreadReply: unreadReplyIds.contains(bot.id),
                    isBusy: busyIds.contains(bot.id)
                )
            }
        }

        let sampleUserTurn = VoiceTurn(
            id: "turn_user_01",
            role: .user,
            botId: planner.id,
            fullText: "What does my afternoon look like before the airport drive?",
            spokenText: "What does my afternoon look like before the airport drive?",
            createdAt: frozenReferenceDate.addingTimeInterval(-95)
        )

        let sampleBotReply = VoiceTurn(
            id: "turn_bot_01",
            role: .assistant,
            botId: planner.id,
            fullText: "You have a design review at 1:30 PM and a thirty-minute buffer before leaving at 3:15 PM. Traffic toward the terminal is light right now, so you are right on schedule.",
            spokenText: "You have a design review at 1:30 PM and a thirty-minute buffer before leaving at 3:15 PM.",
            createdAt: frozenReferenceDate.addingTimeInterval(-82)
        )

        switch stateName.lowercased() {
        case "idle", "play", "agent_hud":
            let showHUD = stateName.lowercased() == "agent_hud"
            if showHUD { appState.debugAgentHoverID = journal.id }
            appState.selectedBotId = planner.id
            appState.voiceState = VoiceUIState(
                activeBot: planner,
                bots: pills(selectedId: planner.id, unreadReplyIds: showHUD ? [journal.id, support.id] : [support.id]),
                phase: .idle,
                orbLabel: "Tap to talk",
                currentSessionTurns: [],
                liveDraftText: "",
                statusBanner: nil,
                isBusy: false,
                canUndoDiscard: false,
                activeError: nil,
                canTurnMicOn: stateName.lowercased() == "play",
                isPlayMode: stateName.lowercased() == "play"
            )

        case "listening_empty":
            appState.selectedBotId = planner.id
            appState.voiceState = VoiceUIState(
                activeBot: planner,
                bots: pills(selectedId: planner.id),
                phase: .listening(hasDraft: false),
                orbLabel: "Listening",
                currentSessionTurns: [],
                liveDraftText: "",
                statusBanner: nil,
                isBusy: false,
                canUndoDiscard: false,
                activeError: nil
            )

        case "listening_draft":
            appState.selectedBotId = planner.id
            appState.voiceState = VoiceUIState(
                activeBot: planner,
                bots: pills(selectedId: planner.id),
                phase: .listening(hasDraft: true),
                orbLabel: "Listening",
                currentSessionTurns: [sampleUserTurn, sampleBotReply],
                liveDraftText: "Great, push the evening groceries reminder to tomorrow morning and set a ten-minute departure alert",
                statusBanner: nil,
                isBusy: false,
                canUndoDiscard: false,
                activeError: nil, lastSpokenTurnID: sampleBotReply.id, isCapturing: true
            )

        case "holding":
            appState.selectedBotId = journal.id
            appState.voiceState = VoiceUIState(
                activeBot: journal,
                bots: pills(selectedId: journal.id, parkedDraftIds: [planner.id]),
                phase: .holding,
                orbLabel: "Holding · say “go ahead” or tap",
                currentSessionTurns: [
                    VoiceTurn(
                        id: "turn_j_01",
                        role: .assistant,
                        botId: journal.id,
                        fullText: "Take your time. What stood out most about how this morning unfolded?",
                        spokenText: "Take your time. What stood out most about how this morning unfolded?",
                        createdAt: frozenReferenceDate.addingTimeInterval(-140)
                    ),
                ],
                liveDraftText: "Honestly the first hour felt rushed, and then once I stepped outside for coffee everything slowed down and got much clearer…",
                statusBanner: nil,
                isBusy: false,
                canUndoDiscard: false,
                activeError: nil
            )

        case "working":
            appState.selectedBotId = planner.id
            appState.voiceState = VoiceUIState(
                activeBot: planner,
                bots: pills(selectedId: planner.id, busyIds: [planner.id]),
                phase: .working(runId: "run_demo_01", startedAt: frozenReferenceDate.addingTimeInterval(-23)),
                orbLabel: "Working 0:23",
                currentSessionTurns: [
                    sampleUserTurn,
                    sampleBotReply,
                    VoiceTurn(
                        id: "turn_user_02",
                        role: .user,
                        botId: planner.id,
                        fullText: "Check tomorrow’s weather along the coastal route and block a quiet hour before noon.",
                        spokenText: "Check tomorrow’s weather along the coastal route and block a quiet hour before noon.",
                        createdAt: frozenReferenceDate.addingTimeInterval(-23)
                    ),
                ],
                liveDraftText: "",
                statusBanner: nil,
                isBusy: true,
                canUndoDiscard: false,
                activeError: nil, isCapturing: true
            )

        case "queued":
            appState.selectedBotId = support.id
            appState.voiceState = VoiceUIState(
                activeBot: support,
                bots: pills(selectedId: support.id, busyIds: [support.id]),
                phase: .queued(runId: "run_demo_02", position: 1, startedAt: frozenReferenceDate.addingTimeInterval(-8)),
                orbLabel: "Queued",
                currentSessionTurns: [
                    VoiceTurn(
                        id: "turn_s_01",
                        role: .user,
                        botId: support.id,
                        fullText: "Summarize the three open onboarding tickets from today.",
                        spokenText: "Summarize the three open onboarding tickets from today.",
                        createdAt: frozenReferenceDate.addingTimeInterval(-42)
                    ),
                    VoiceTurn(
                        id: "turn_s_02",
                        role: .user,
                        botId: support.id,
                        fullText: "Also flag any customer still waiting on DNS verification.",
                        spokenText: "Also flag any customer still waiting on DNS verification.",
                        createdAt: frozenReferenceDate.addingTimeInterval(-8)
                    ),
                ],
                liveDraftText: "",
                statusBanner: nil,
                isBusy: true,
                canUndoDiscard: false,
                activeError: nil
            )

        case "waiting_approval":
            appState.selectedBotId = planner.id
            appState.voiceState = VoiceUIState(
                activeBot: planner,
                bots: pills(selectedId: planner.id, busyIds: [planner.id]),
                phase: .waitingForApproval(runId: "run_demo_03"),
                orbLabel: "Needs you in T3",
                currentSessionTurns: [
                    VoiceTurn(
                        id: "turn_w_01",
                        role: .user,
                        botId: planner.id,
                        fullText: "Reschedule Thursday’s vendor sync to Friday at 10 AM and notify everyone.",
                        spokenText: "Reschedule Thursday’s vendor sync to Friday at 10 AM and notify everyone.",
                        createdAt: frozenReferenceDate.addingTimeInterval(-31)
                    ),
                    VoiceTurn(
                        id: "turn_w_02",
                        role: .assistant,
                        botId: planner.id,
                        fullText: "I prepared the calendar update and invite note for four attendees. Approve the send action in T3 when ready.",
                        spokenText: "I prepared the calendar update and invite note for four attendees. Approve the send action in T3 when ready.",
                        createdAt: frozenReferenceDate.addingTimeInterval(-12)
                    ),
                ],
                liveDraftText: "",
                statusBanner: nil,
                isBusy: true,
                canUndoDiscard: false,
                activeError: nil
            )

        case "speaking":
            appState.selectedBotId = planner.id
            appState.voiceState = VoiceUIState(
                activeBot: planner,
                bots: pills(selectedId: planner.id),
                phase: .speaking(replyId: sampleBotReply.id),
                orbLabel: "Speaking",
                currentSessionTurns: [sampleUserTurn, sampleBotReply],
                liveDraftText: "",
                statusBanner: nil,
                isBusy: false,
                canUndoDiscard: false,
                activeError: nil
            )

        case "paused_draft":
            appState.selectedBotId = journal.id
            appState.voiceState = VoiceUIState(
                activeBot: journal,
                bots: pills(selectedId: journal.id, unreadReplyIds: [planner.id], busyIds: [support.id]),
                phase: .paused(hasDraft: true, undoDiscardDeadline: nil),
                orbLabel: "Paused · draft kept",
                currentSessionTurns: [
                    VoiceTurn(
                        id: "turn_p_01",
                        role: .assistant,
                        botId: journal.id,
                        fullText: "Whenever you’re ready, we can capture the three highlights from your week.",
                        spokenText: "Whenever you’re ready, we can capture the three highlights from your week.",
                        createdAt: frozenReferenceDate.addingTimeInterval(-120)
                    ),
                ],
                liveDraftText: "First highlight was wrapping up the mountain trail loop before sunrise, and second was finally finishing the workbench shelves.",
                statusBanner: nil,
                isBusy: false,
                canUndoDiscard: false,
                activeError: nil
            )

        case "undo_discard":
            appState.selectedBotId = journal.id
            appState.voiceState = VoiceUIState(
                activeBot: journal,
                bots: pills(selectedId: journal.id),
                phase: .paused(hasDraft: false, undoDiscardDeadline: frozenReferenceDate.addingTimeInterval(4.5)),
                orbLabel: "Undo available",
                currentSessionTurns: [
                    VoiceTurn(
                        id: "turn_u_01",
                        role: .assistant,
                        botId: journal.id,
                        fullText: "Whenever you’re ready, we can capture the three highlights from your week.",
                        spokenText: "Whenever you’re ready, we can capture the three highlights from your week.",
                        createdAt: frozenReferenceDate.addingTimeInterval(-120)
                    ),
                ],
                liveDraftText: "",
                statusBanner: nil,
                isBusy: false,
                canUndoDiscard: true,
                activeError: nil
            )

        case "offline":
            appState.selectedBotId = planner.id
            appState.connectionStatus = .disconnected
            appState.voiceState = VoiceUIState(
                activeBot: planner,
                bots: pills(selectedId: planner.id),
                phase: .offline(reason: .networkDown, hasDraft: true),
                orbLabel: "Offline · draft kept",
                currentSessionTurns: [sampleUserTurn, sampleBotReply],
                liveDraftText: "Remind me to pick up espresso beans on the way back from the station",
                statusBanner: nil,
                isBusy: false,
                canUndoDiscard: false,
                activeError: nil
            )

        case "urgent_alert", "urgent_sending", "urgent_declining", "urgent_retry", "urgent_terminal":
            switch stateName.lowercased() {
            case "urgent_sending": appState.debugPageResponse = .sending(.accepted)
            case "urgent_declining": appState.debugPageResponse = .sending(.declined)
            case "urgent_retry": appState.debugPageResponse = .retry(.accepted, "No confirmation.")
            case "urgent_terminal": appState.debugPageResponse = .terminal("This page expired. Close with X.")
            default: break
            }
            appState.selectedBotId = planner.id
            appState.unreadUrgentAlertBotIds = [support.id]
            appState.activeUrgentAlert = UrgentAlert(
                id: "alt_demo_01",
                botId: planner.id,
                pageId: String(repeating: "a", count: 32),
                environmentId: "env_demo_01",
                threadId: planner.threadId,
                title: "Schedule Conflict",
                body: "Your 2:00 PM check-in overlaps with airport transit. Press the orb to reschedule.",
                receivedAt: frozenReferenceDate
            )
            appState.voiceState = VoiceUIState(
                activeBot: planner,
                bots: pills(selectedId: planner.id),
                phase: .idle,
                orbLabel: "Tap to talk",
                currentSessionTurns: [sampleBotReply],
                liveDraftText: "",
                statusBanner: nil,
                isBusy: false,
                canUndoDiscard: false,
                activeError: nil
            )

        case "overflow_sheet":
            appState.selectedBotId = planner.id
            appState.debugPresentOverflowSheet = true
            appState.audioRoutePreference = .car
            appState.activeRouteDescription = "Car Bluetooth"
            appState.voiceBargeInEnabled = true
            appState.voiceState = VoiceUIState(
                activeBot: planner,
                bots: pills(selectedId: planner.id, parkedDraftIds: ["research"]),
                phase: .idle,
                orbLabel: "Tap to talk",
                currentSessionTurns: [sampleUserTurn, sampleBotReply],
                liveDraftText: "",
                statusBanner: nil,
                isBusy: false,
                canUndoDiscard: false,
                activeError: nil
            )

        default:
            appState.selectedBotId = planner.id
            appState.voiceState = VoiceUIState.empty(bots: bots, selectedBotId: planner.id)
        }

        return appState
    }

    // MARK: - Helpers

    private static func argumentValue(prefix: String, in arguments: [String]) -> String? {
        for arg in arguments where arg.hasPrefix(prefix) {
            return String(arg.dropFirst(prefix.count))
        }
        return nil
    }

    private static func resolveOutputDirectory(_ raw: String) -> URL {
        if raw.hasPrefix("/") {
            return URL(fileURLWithPath: raw, isDirectory: true)
        }
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent(raw, isDirectory: true)
    }

    private static func renderPNG<V: View>(view: V, to url: URL) {
        let renderer = ImageRenderer(content: view)
        renderer.scale = 3.0
        if let image = renderer.uiImage, let data = image.pngData() {
            try? data.write(to: url, options: [.atomic])
        }
    }
}
#endif

#if DEBUG && targetEnvironment(simulator)
import ActivityKit

extension DebugUIStateHarness {
    @MainActor
    static func checkWalkActivity() async {
        guard CommandLine.arguments.contains("-walkCheck") else { return }
        let url = URL.documentsDirectory.appending(path: "walk-check.txt")
        do {
            let initial = WalkAttributes.ContentState(status: "Listening", speed: 15)
            let activity = try Activity.request(attributes: WalkAttributes(),
                content: ActivityContent(state: initial, staleDate: nil), pushType: nil)
            let id = activity.id
            let result = await checkActivityUpdates(id: id)
            try result.write(to: url, atomically: true, encoding: .utf8)
        } catch {
            try? String(describing: error).write(to: url, atomically: true, encoding: .utf8)
        }
    }

    nonisolated private static func checkActivityUpdates(id: String) async -> String {
        guard let activity = Activity<WalkAttributes>.activities.first(where: { $0.id == id }) else { return "Missing activity" }
        let next = WalkAttributes.ContentState(status: "Speaking", speed: 16)
        await activity.update(ActivityContent(state: next, staleDate: nil))
        // ActivityKit publishes changes asynchronously, even after update returns.
        try? await Task.sleep(for: .seconds(1))
        let updated = activity.content.state == next
        await activity.end(nil, dismissalPolicy: .immediate)
        return "updated=\(updated) ended=\(activity.activityState)"
    }
}
#endif
