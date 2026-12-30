import UIKit.UIGestureRecognizerSubclass
import AVKit
import AutomationMobileCore
import SwiftUI

struct TactileButtonStyle<S: Shape>: ButtonStyle {
    let shape: S
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        let pressed = isEnabled && configuration.isPressed
        configuration.label
            .overlay {
                shape.fill(.white.opacity(pressed ? 0.16 : 0))
                    .allowsHitTesting(false)
            }
            .scaleEffect(pressed && !reduceMotion ? 0.97 : 1)
            .animation(reduceMotion || pressed ? nil : .easeOut(duration: 0.14), value: pressed)
            .opacity(isEnabled ? 1 : 0.4)
    }
}

private struct DictationRow: View {
    let source: String
    let fontSize: CGFloat
    let pending: Bool
    let accepted: Bool
    let failure: String?
    let retry: (() -> Void)?
    let didCopy: () -> Void

    private var delivery: DictationText.Delivery {
        if failure != nil { return .history }
        if pending { return .sending }
        return accepted ? .accepted : .history
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            DictationText(source: source, fontSize: fontSize, delivery: delivery)
            if let failure {
                Text(verbatim: "Delivery unconfirmed. \(failure)")
                    .font(.subheadline)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 20) { actions }
                    VStack(alignment: .leading, spacing: 4) { actions }
                }
                .font(.subheadline.weight(.semibold))
            }
        }
    }

    @ViewBuilder private var actions: some View {
        if let retry {
            Button(action: retry) {
                Label("Retry", systemImage: "arrow.clockwise")
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityHint("Retries the same message")
        }
        Button {
            UIPasteboard.general.string = source
            UIAccessibility.post(notification: .announcement, argument: "Copied")
            didCopy()
        } label: {
            Label("Copy", systemImage: "doc.on.doc")
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("Copy full message")
    }
}

private struct RecoveryDrafts: View {
    let drafts: [String]
    let didCopy: () -> Void

    var body: some View {
        ForEach(Array(drafts.enumerated()), id: \.offset) { index, text in
            let number = drafts.count > 1 ? " \(index + 1) of \(drafts.count)" : ""
            VStack(alignment: .leading, spacing: 2) {
                Text("Unsent draft from previous chat\(number)")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.orange)
                HStack(spacing: 12) {
                    Text(verbatim: text)
                        .font(.subheadline)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button {
                        UIPasteboard.general.string = text
                        UIAccessibility.post(notification: .announcement, argument: "Copied")
                        didCopy()
                    } label: {
                        Label("Copy", systemImage: "doc.on.doc")
                            .font(.subheadline.weight(.semibold))
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .fixedSize()
                    .accessibilityLabel("Copy full draft\(number)")
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
        }
    }
}

private struct HistoryNotice: View {
    let state: VoiceHistoryState
    let isEmpty: Bool
    let retry: () -> Void

    var body: some View {
        if isEmpty {
            switch state {
            case .loaded:
                EmptyView()
            case .loading:
                Text("Loading history…").foregroundStyle(.secondary)
            case .failed:
                VStack(alignment: .leading, spacing: 4) {
                    Text("Couldn’t load history")
                    Button(action: retry) {
                        Text("Retry")
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                }
            }
        }
    }
}

private enum Keys {
    static let wide: CGFloat = 110
    static let middle: CGFloat = 64
    static let gap: CGFloat = 6
    static let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
    static let fill = Color.white.opacity(0.12)
    static let small = Font.system(size: 15, weight: .semibold)
    static let primary = Font.system(size: 17, weight: .semibold)
    static let left = UnevenRoundedRectangle(topLeadingRadius: 26, bottomTrailingRadius: 16)
    static let right = UnevenRoundedRectangle(bottomLeadingRadius: 16, topTrailingRadius: 26)
}

/// Polished true-black `#000000` portrait car-mount voice screen.
///
/// Designed for arm's-length legibility while driving:
/// - Zero typing box anywhere on the screen.
/// - Every interactive control meets Apple HIG 44×44pt minimum touch target sizing.
/// - Active agent name and two-finger switcher.
/// - Whisper-quiet status pill for 1-tap audio route switching and compact connection status.
/// - Pinned `UrgentAlertCard` when active (automatically compacting the orb zone to preserve
///   transcript legibility with smooth top and bottom fades).
/// - Scrollable current-session transcript (SF Pro secondary gray user turns, New York serif bot
///   replies with tap-to-replay and "Open in T3", crisp white live draft at bottom, concise
///   undo-discard banner).
/// - Bottom giant single orb tap zone with state-specific OLED `Canvas` animation strictly
///   paused whenever `scenePhase != .active` OR covered by any sheet (`AGENTS.md`).
struct VoiceScreenView: View {
    private enum Palette {
        static let urgentCoral = Color(red: 1.0, green: 0.271, blue: 0.227) // #FF453A
        static let approvalAmber = Color(red: 0.984, green: 0.749, blue: 0.141) // #FBBF24
        static let offlineSlate = Color(red: 0.557, green: 0.557, blue: 0.576) // #8E8E93
        static let staleHealthYellow = Color(red: 0.98, green: 0.80, blue: 0.08)
    }

    @Bindable var appState: AppState
    @Environment(\.scenePhase) private var scenePhase

    private enum Panel: String, Identifiable {
        case audio, settings, guide, camera, library, photos
        var id: String { rawValue }
    }
    @State private var panel: Panel?
    @State private var cameraLive = false

    // If a voice command replaces the camera, wait for the cover to dismiss
    // before presenting its destination. A late dismissal must not erase it.
    private var cameraPresented: Binding<Bool> {
        Binding(get: { panel == .camera }, set: { visible in
            if !visible && panel == .camera { panel = nil }
        })
    }

    private var sheetPanel: Binding<Panel?> {
        Binding(get: { cameraLive || panel == .camera ? nil : panel }, set: { destination in
            if panel != .camera { panel = destination }
        })
    }

    @State private var confirmStop = false
    @State private var showConnection = false
    @GestureState private var stopDrag: CGFloat?
    @State private var stopFired = false
    @State private var isPanelLive = false
    @State private var activeEnrollmentConfirmation: MobileEnrollInput?

    @ScaledMetric(relativeTo: .title2) private var replyFontSize: CGFloat = 24
    @ScaledMetric(relativeTo: .headline) private var orbLabelFontSize: CGFloat = 16

    private var voiceState: VoiceUIState {
        appState.voiceState
    }

    private var activeAccent: Color {
        if let hex = voiceState.activeBot?.accentHex {
            return Color(hex: hex)
        }
        return Color(hex: "#3B82F6")
    }

    private var isCoveredBySheet: Bool {
        panel != nil || isPanelLive || activeEnrollmentConfirmation != nil
    }

    private var alertObscured: Bool {
        isCoveredBySheet || showConnection || confirmStop || clearDraftBot != nil ||
            picker != nil || appState.pendingEnrollmentInput != nil
    }

    private var hasActiveUrgentAlert: Bool {
        appState.activeUrgentAlert != nil
    }

    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @State private var agentTouches = AgentTouchGate()
    @State private var picker: AgentPreview?
    @State private var previousID: String?

    private var agentGesturesEnabled: Bool {
        !voiceOver && !isTimerPaused && !showConnection && !confirmStop && clearDraftBot == nil
    }

    private var agentGestures: some View {
        AgentGestureHost(gate: agentTouches, enabled: agentGesturesEnabled,
                         ids: agents.map(\.id), active: voiceState.activeBot?.id,
                         preview: { picker = $0 }) { destination in
            guard agentGesturesEnabled else { return }
            switchAgent(to: destination ?? previousID)
        }
        .allowsHitTesting(false)
    }

    private var agents: [BotPillState] { voiceState.bots }

    private func switchAgent(to id: String?) {
        guard let id, id != voiceState.activeBot?.id,
              let pill = voiceState.bots.first(where: { $0.id == id }) else { return }
        appState.selectBot(pill.bot)
    }

    private var displayedPicker: AgentPreview? {
        #if DEBUG
        if let id = appState.debugAgentHoverID { return AgentPreview(id: id, direct: true, first: 0) }
        #endif
        return picker
    }

    @ViewBuilder private var agentHUD: some View {
        let ordered = agents
        if let picker = displayedPicker {
            GeometryReader { geometry in
                let layout = AgentGrid(size: geometry.size, count: ordered.count, direct: picker.direct)
                let start = min(layout.maxStart, picker.first)
                VStack(spacing: 0) {
                    ForEach(start..<(start + layout.visibleRows), id: \.self) { row in
                        HStack(spacing: 0) {
                            ForEach(0..<2) { column in
                                let index = row * 2 + column
                                if ordered.indices.contains(index) {
                                    agentCell(ordered[index], hovered: picker.id)
                                } else {
                                    Color.clear.frame(maxWidth: .infinity)
                                }
                            }
                        }
                        .frame(height: layout.row)
                    }
                }
                .padding(10).frame(width: layout.box.width)
                .background(.thickMaterial, in: RoundedRectangle(cornerRadius: 24))
                .position(x: layout.box.midX, y: layout.box.midY)
            }
            .allowsHitTesting(false).accessibilityHidden(true)
        }
    }

    private func agentCell(_ pill: BotPillState, hovered: String?) -> some View {
        let highlighted = pill.id == hovered
        let accent = Color(hex: pill.bot.accentHex)
        return HStack(spacing: 6) {
            Circle()
                .fill(pill.hasUnreadReply ? accent : .clear)
                .strokeBorder(accent, lineWidth: 2)
                .frame(width: 12, height: 12)
                .shadow(color: pill.hasUnreadReply ? accent.opacity(0.95) : .clear, radius: 5)
            Text(agentName(pill.bot))
                .font(.system(size: 25, weight: .bold)).lineLimit(1).minimumScaleFactor(0.55)
                .frame(maxWidth: .infinity, alignment: .leading)
                .opacity(highlighted ? 1 : 0.62)
            if pill.isSelected {
                Image(systemName: "checkmark").font(.subheadline.bold())
                    .opacity(highlighted ? 1 : 0.62)
            }
        }
        .padding(.horizontal, 8).frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(accent.opacity(highlighted ? 0.36 : 0), in: RoundedRectangle(cornerRadius: 16))
        .overlay { RoundedRectangle(cornerRadius: 16).strokeBorder(highlighted ? accent : .clear, lineWidth: 2) }
        .padding(2)
    }

    private var orbShouldAnimate: Bool {
        switch voiceState.phase {
        case .listening, .holding, .grace, .working, .queued, .waitingForApproval, .speaking:
            return true
        case .idle, .paused, .offline:
            return false
        }
    }

    private var frozenCaptureDate: Date? {
        #if DEBUG
        return appState.debugFrozenNow
        #else
        return nil
        #endif
    }

    private var isOrbPaused: Bool {
        scenePhase != .active || isCoveredBySheet || !orbShouldAnimate || frozenCaptureDate != nil
    }

    private var isTimerPaused: Bool {
        scenePhase != .active || isCoveredBySheet
    }

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                Color.black.ignoresSafeArea()

                VStack(spacing: 0) {
                    topBotStrip
                        .padding(.horizontal, 14)
                        .padding(.top, 4)

                    if let alert = appState.activeUrgentAlert {
                        let resolvedBot = appState.setupBundle?.bots.first(where: { $0.id == alert.botId })
                            ?? voiceState.bots.first(where: { $0.bot.id == alert.botId })?.bot
                        UrgentAlertCard(
                            alert: alert,
                            botName: resolvedBot?.name ?? alert.botId,
                            accentColor: resolvedBot.map { Color(hex: $0.accentHex) } ?? activeAccent,
                            validationError: appState.activeUrgentAlertValidationError,
                            response: appState.pageResponse(for: alert),
                            onRespond: { appState.respond(to: alert, decision: $0) },
                            onDismiss: { appState.closeUrgentAlert(displayed: alert) }
                        )
                        .task(id: appState.alertOpen.candidate) {
                            guard !Task.isCancelled, scenePhase == .active, !alertObscured,
                                  let id = alert.pageId, id == appState.alertOpen.candidate else { return }
                            appState.acknowledgeVisiblePage(id)
                        }
                        .padding(.horizontal, 16)
                        .padding(.top, 8)
                        .transition(.move(edge: .top).combined(with: .opacity))
                    }

                    inlineAlertBanner

                    if voiceState.canUndoDiscard {
                        undoDiscardBanner
                            .padding(.horizontal, 16)
                            .padding(.top, 8)
                    }

                    transcriptArea
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .overlay(alignment: .top) {
                            LinearGradient(
                                stops: [
                                    .init(color: .black, location: 0.0),
                                    .init(color: .black.opacity(0.88), location: 0.36),
                                    .init(color: .black.opacity(0.32), location: 0.68),
                                    .init(color: .clear, location: 1.0),
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                            .frame(height: 40)
                            .allowsHitTesting(false)
                        }
                    if let question = voiceState.question {
                        // Keep the question outside the transcript so incoming
                        // messages and a growing answer cannot scroll it away.
                        ScrollView {
                            Text(verbatim: question.text)
                                .font(.system(size: replyFontSize, weight: .medium, design: .serif))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(14)
                        }
                        .scrollBounceBehavior(.basedOnSize)
                        .scrollIndicators(.visible)
                        .frame(maxHeight: geometry.size.height * 0.23)
                        .fixedSize(horizontal: false, vertical: true)
                        .background(activeAccent.opacity(0.18), in: RoundedRectangle(cornerRadius: 16))
                        .padding(.horizontal, 12)
                        .padding(.bottom, 8)
                        .id(question.requestId)
                    }
                    let orbHeight = hasActiveUrgentAlert ? 148.0 : min(240, max(168, geometry.size.height * 0.25))
                    HStack(spacing: Keys.gap) {
                        topStatusPill
                        speedButtons
                        TorchKey(gate: agentTouches) { tap in
                            guard ActionButtonIntentCoordinator.shouldStopForFlash(at: tap) else { return }
                            Task { await appState.stopVoiceSession(signalStop: false) }
                        }
                    }.padding(.leading, 12).zIndex(3)
                    voiceBar.padding(.leading, 12).padding(.vertical, 6).zIndex(4)
                    orbZone(height: orbHeight, compact: hasActiveUrgentAlert)
                }
            }
        }
        .coordinateSpace(name: "voice-screen")
        .task(id: appState.alertOpen.openedAt) {
            guard let openedAt = appState.alertOpen.openedAt else { return }
            guard !alertObscured else {
                appState.alertOpen.leave(background: false)
                return
            }
            await appState.presentPendingPage(openedAt: openedAt)
        }
        .onDisappear { appState.alertOpen.leave(background: false) }
        .onChange(of: alertObscured) { _, covered in
            if covered { appState.alertOpen.leave(background: false) }
        }
        .background { agentGestures }
        .overlay { agentHUD }
        .onChange(of: photoOwner) { _, _ in
            if panel == .photos { panel = nil }
        }
        .onChange(of: voiceState.activeBot?.id) { old, new in
            if let old, old != new { previousID = old }
        }
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
        .preferredColorScheme(.dark)
        .animation(.easeOut(duration: 0.22), value: appState.activeUrgentAlert?.id)
        .animation(.easeOut(duration: 0.2), value: voiceState.canUndoDiscard)
        #if DEBUG
        .onAppear {
            if appState.debugPresentOverflowSheet {
                panel = .settings
            }
        }
        .onChange(of: appState.debugPresentOverflowSheet) { _, shouldShow in
            if shouldShow {
                panel = .settings
            }
        }
        #endif
        .onChange(of: appState.voicePresentation) { _, command in
            guard let command else { return }
            if savingPhoto {
                appState.voicePresentation = nil
                return
            }
            switch command {
            case .close: panel = nil
            case .help: panel = .guide
            case .audio: panel = .audio
            case .settings: panel = .settings
            default:
                panel = .settings
                return // Settings handles setup commands.
            }
            appState.voicePresentation = nil
        }
        .fullScreenCover(isPresented: cameraPresented, onDismiss: {
            cameraLive = false
            isPanelLive = false
            promotePendingEnrollmentIfReady()
        }) {
            PhotoComposer(appState: appState, camera: true)
                .onAppear {
                    cameraLive = true
                    isPanelLive = true
                }
        }
        .sheet(item: sheetPanel, onDismiss: {
            isPanelLive = false
            promotePendingEnrollmentIfReady()
        }) { destination in
            panelContent(destination).onAppear { isPanelLive = true }
        }
        .onAppear {
            promotePendingEnrollmentIfReady()
        }
        .onChange(of: appState.pendingEnrollmentInput) { _, incoming in
            if incoming != nil {
                guard !savingPhoto else { return }
                if panel != nil || isPanelLive {
                    panel = nil
                } else {
                    promotePendingEnrollmentIfReady()
                }
            } else {
                activeEnrollmentConfirmation = nil
            }
        }
        .sheet(item: $activeEnrollmentConfirmation, onDismiss: {
            if activeEnrollmentConfirmation == nil {
                appState.cancelPendingEnrollmentInput()
            }
        }) { pendingInput in
            EnrollmentConfirmationSheet(
                appState: appState,
                input: pendingInput
            )
        }
    }

    @ViewBuilder
    private func panelContent(_ destination: Panel) -> some View {
        switch destination {
        case .guide:
            NavigationStack { VoiceCommandGuide(bots: appState.setupBundle?.bots ?? []) }
        case .photos:
            let queue = photoQueue
            PhotoQueueView(queue: queue, retry: { id in
                guard photoOwner == queue.owner, voiceState.photoStatuses[id] == .failed else { return }
                appState.retryPhoto(id: id)
            }, discard: { id in
                guard photoOwner == queue.owner else { return }
                appState.discardPhoto(id: id)
            })
            .id(queue.owner)
        case .camera:
            EmptyView() // Presented by fullScreenCover.
        case .library:
            PhotoComposer(appState: appState, camera: false)
        case .settings:
            SettingsView(appState: appState)
        case .audio:
            NavigationStack {
                List {
                    Section("Quick routes") {
                        ForEach(quickRoutes, id: \.title) { choice in
                            Button {
                                chooseRoute(choice)
                                panel = nil
                            } label: {
                                HStack {
                                    Text(choice.title)
                                    Spacer()
                                    if choice.title == routeTitle { Image(systemName: "checkmark") }
                                }
                            }
                        }
                    }
                    AudioDeviceControls(appState: appState)
                }
                    .navigationTitle("Audio")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { Button("Done") { panel = nil } }
            }
            .presentationDetents([.medium, .large])
            .preferredColorScheme(.dark)
        }
    }

    private func promotePendingEnrollmentIfReady() {
        guard panel == nil,
              !isPanelLive else {
            return
        }
        if let pending = appState.pendingEnrollmentInput, activeEnrollmentConfirmation != pending {
            activeEnrollmentConfirmation = pending
        }
    }

    // MARK: - Active agent

    private func agentName(_ bot: BotProfile) -> String {
        switch bot.id {
        case "chief": "Chief"
        case "automation-mobile": "Automation"
        case "bh": "Bubblehouse"
        default: bot.name
        }
    }

    private var agentAccessibilityValue: String {
        let current = voiceState.activeBot.map(agentName) ?? "No agent"
        let unread = agents.filter(\.hasUnreadReply).map { agentName($0.bot) }
        return unread.isEmpty ? current : current + ". Unread replies from " + unread.formatted()
    }

    private var topBotStrip: some View {
        let ordered = agents
        let current = voiceState.activeBot
        let index = ordered.firstIndex { $0.id == current?.id }
        return HStack(spacing: 12) {
            Text(current.map(agentName) ?? "No agent")
                .font(.system(size: 38, weight: .bold))
                .lineLimit(1).minimumScaleFactor(0.5)
            if let index, ordered.count > 1 {
                VStack(spacing: 3) {
                    Image(systemName: "chevron.up").opacity(index > 0 ? 1 : 0.25)
                    Image(systemName: "chevron.down").opacity(index + 1 < ordered.count ? 1 : 0.25)
                }
                .font(.system(size: 15, weight: .heavy)).foregroundStyle(activeAccent)
            }
        }
        .frame(maxWidth: .infinity).frame(height: AgentGrid.headerHeight)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Agent")
        .accessibilityValue(agentAccessibilityValue)
        .accessibilityAdjustableAction { direction in
            guard let index else { return }
            let target = index + (direction == .increment ? 1 : -1)
            if ordered.indices.contains(target) { switchAgent(to: ordered[target].id) }
        }
        .accessibilityActions {
            if let previous = ordered.first(where: { $0.id == previousID }) {
                Button("Previous agent, " + agentName(previous.bot)) { switchAgent(to: previous.id) }
            }
        }
    }

    private var savingPhoto: Bool {
        (panel == .camera || panel == .library) && appState.preparingPhotos.values.contains { $0 > 0 }
    }

    private var photoOwner: PhotoQueue.Owner {
        .init(scope: appState.photoScope, botID: voiceState.activeBot?.id, routeID: voiceState.activeBot?.routeId)
    }

    private var photoQueue: PhotoQueue {
        let owner = photoOwner
        let preparing = owner.botID.flatMap { appState.preparingPhotos[$0] } ?? 0
        return PhotoQueue(state: voiceState, scope: owner.scope, preparing: preparing) { id in
            guard photoOwner == owner else { return nil }
            let data = await appState.photoThumbnail(id: id)
            return photoOwner == owner ? data : nil
        }
    }

    private var plusKey: some View {
        let stale = appState.healthSyncManager.isConfigured && appState.healthSyncManager.isStale
        let queue = photoQueue
        var actions: [(String, Panel)] = [("Settings", .settings), ("What can I say?", .guide)]
        if queue.count > 0 { actions.append(("Pending photos", .photos)) }
        actions += [("Photo Library", .library), ("Camera", .camera)]
        return Image(systemName: "plus")
            .font(.title3.weight(.semibold))
            .frame(width: Keys.middle, height: 56)
            .background {
                ZStack {
                    Keys.fill
                    PhotoQueueFill(queue: queue)
                }.clipShape(Keys.shape)
            }
            .overlay(alignment: .topTrailing) {
                if stale {
                    Circle().fill(Palette.staleHealthYellow).frame(width: 8, height: 8)
                        .offset(x: -6, y: 6)
                }
            }
            .padding(.trailing, 12)
            .modifier(SlideMenu(rows: actions.map { $0.0 }, selected: nil, trailing: true, queue: queue) { index in
                guard !agentTouches.blocked else { return }
                let destination = actions[index].1
                if destination == .camera || destination == .library {
                    guard voiceState.activeBot != nil else { return }
                }
                panel = destination
            })
            .id(queue.owner)
            .accessibilityValue(queue.count > 0 ? "\(queue.count) pending photos" : "")
            .accessibilityLabel(stale ? "More, health sync stale" : "More")
            .accessibilityHint("Choose a photo, help or settings.")
    }

    private var voiceBar: some View {
        HStack(spacing: Keys.gap) {
            playbackControls
            plusKey
        }
    }

    private var playbackControls: some View {
        HStack(spacing: Keys.gap) {
            ReplayKey(replay: voiceState.replayID, previous: voiceState.previousID,
                      next: voiceState.nextID, latest: voiceState.latestID, skip: {
                if !agentTouches.blocked { appState.skipAllReplies() }
            }) { id in
                guard !agentTouches.blocked else { return }
                replayTranscript(id)
            }
            .opacity(stopDrag == nil ? 1 : 0)
            if appState.isVoiceSessionActive {
                let available = !isTimerPaused
                Label("Stop", systemImage: "stop.fill")
                    .font(Keys.primary)
                    .lineLimit(1).minimumScaleFactor(0.75)
                    .foregroundStyle(.white)
                    .frame(width: Keys.wide, height: 56)
                    .background(Color(red: 0.76, green: 0.10, blue: 0.16), in: Keys.shape)
                    .contentShape(Keys.shape)
                    .gesture(stopSwipe, isEnabled: available)
                    .disabled(!available)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Stop voice session")
                    .accessibilityHint("Activate to confirm.")
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAction { confirmStop = true }
                    .confirmationDialog("Stop voice session?", isPresented: $confirmStop, titleVisibility: .visible) {
                        Button("Stop", role: .destructive, action: fireStop)
                        Button("Cancel", role: .cancel) {}
                    }
                    .onChange(of: available) { _, active in
                        if !active { confirmStop = false }
                    }
                    .onDisappear { confirmStop = false }
            } else {
                Button {
                    guard !agentTouches.blocked else { return }
                    Task { await appState.startPlayMode() }
                } label: {
                    Label("Play", systemImage: "play.fill")
                        .font(Keys.primary)
                        .frame(width: Keys.wide, height: 56)
                        .background(activeAccent.opacity(0.27), in: Keys.shape)
                        .contentShape(Keys.shape)
                }
                .buttonStyle(TactileButtonStyle(shape: Keys.shape))
                .accessibilityHint("Read new messages aloud with the microphone off.")
                .disabled(isTimerPaused || voiceState.activeBot == nil)
            }
        }
        .overlay {
            if let distance = stopDrag {
                slideTrack(progress: stopFired ? 1 : min(1, distance / stopDistance), clearing: false)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
        .onChange(of: stopDrag == nil) { _, idle in
            if idle { stopFired = false }
        }
    }

    private func slideTrack(progress: CGFloat, clearing: Bool) -> some View {
        GeometryReader { proxy in
            let size = proxy.size.height - 8
            let tint: Color = clearing ? .orange : .red
            let travel = max(0, proxy.size.width - size - 8)
            let position = (clearing ? progress : 1 - progress) * travel
            ZStack(alignment: .leading) {
                Keys.shape.fill(Color(white: 0.105))
                    .overlay(Keys.shape.strokeBorder(tint.opacity(0.45)))
                Keys.shape.fill(tint.opacity(0.28).gradient)
                    .frame(width: size + 8 + travel * progress)
                    .offset(x: clearing ? 0 : travel * (1 - progress))
                Text(clearing ? (progress >= 1 ? "Release to clear" : "Slide right to clear") : (progress >= 1 ? "Stopping…" : "Slide left to stop"))
                    .font(.subheadline.bold()).frame(maxWidth: .infinity)
                    .opacity(progress >= 1 ? 1 : max(0, 1 - progress * 3))
                RoundedRectangle(cornerRadius: 11).fill(tint.gradient)
                    .overlay(Image(systemName: progress >= 1 ? "checkmark" : (clearing ? "chevron.right.2" : "chevron.left.2")).font(.headline.bold()))
                    .frame(width: size, height: size)
                    .shadow(color: tint.opacity(0.35), radius: 6)
                    .offset(x: 4 + position)
            }
        }
    }

    private let stopDistance: CGFloat = 150

    private var stopSwipe: some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .global)
            .updating($stopDrag) { value, distance, _ in
                distance = max(0, -value.translation.width)
            }
            .onChanged { value in
                checkStopSwipe(value.translation)
            }
            .onEnded { value in
                guard !agentTouches.blocked else { return }
                // A quick flick can cross the threshold in the final sample.
                checkStopSwipe(value.translation)
            }
    }

    private func checkStopSwipe(_ translation: CGSize) {
        guard !agentTouches.blocked, !stopFired, -translation.width >= stopDistance,
              abs(translation.height) < stopDistance / 2 else { return }
        stopFired = true
        fireStop()
    }

    private func fireStop() {
        guard !isTimerPaused, appState.isVoiceSessionActive else { return }
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        Task { await appState.stopVoiceSession(signalStop: true) }
    }

    // MARK: - Whisper-Quiet Top Status Pill (44pt+ Tap Target)

    private var speedTenths: Int { appState.currentSpeed }

    @GestureState private var speedDrag: Int?
    @GestureState private var clearDrag: CGFloat?

    private func speed(at translation: CGFloat) -> Int {
        min(20, max(5, speedTenths - Int((translation / 16).rounded())))
    }

    private var speedButtons: some View {
        let current = speedDrag ?? speedTenths
        return Text("\(Double(current) / 10, specifier: "%.1f")×")
            .font(Keys.small.monospacedDigit())
            .frame(width: Keys.middle, height: 48)
            .background(Keys.fill, in: Keys.shape)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .global)
                .updating($speedDrag) { event, value, _ in value = speed(at: event.translation.height) }
                .onEnded { event in
                    guard !agentTouches.blocked else { return }
                    if abs(event.translation.height) >= 8 { appState.setVoiceSpeed(speed(at: event.translation.height)) }
                })
            .sensoryFeedback(.selection, trigger: current)
            .overlay(alignment: .bottom) {
                if speedDrag != nil {
                    VStack(spacing: 10) {
                        Image(systemName: "chevron.up")
                        Text("\(Double(current) / 10, specifier: "%.1f")×").font(.title2.bold().monospacedDigit())
                        Image(systemName: "chevron.down")
                    }.padding(14).fixedSize().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20))
                        .offset(y: -56).allowsHitTesting(false)
                }
            }
            .accessibilityLabel("Playback speed")
            .accessibilityValue("\(Double(current)/10, specifier: "%.1f") times")
            .accessibilityAdjustableAction { direction in
                appState.setVoiceSpeed(min(20, max(5, speedTenths + (direction == .increment ? 1 : -1))))
            }
    }

    private var quickRoutes: [QuickAudioRoute] {
        (appState.microphoneRoute ?? AudioRouteSnapshot(preference: .phone, availableRoutes: [.phone], activeDescription: "Phone Speaker")).quickChoices
    }

    private var routeTitle: String {
        if frozenCaptureDate != nil && voiceState.phase.isListeningLike { return "Speaker" }
        return appState.microphoneRoute?.compactLabel ?? "Audio"
    }

    private func chooseRoute(_ choice: QuickAudioRoute) {
        appState.liveAudioSession.selectQuickRoute(choice)
    }

    private var routeControl: some View {
        let choices = quickRoutes
        let rows = ["Audio settings…"] + choices.reversed().map(\.title)
        return Text(routeTitle).font(Keys.small)
            .lineLimit(1).minimumScaleFactor(0.7)
            .padding(.horizontal, 10).frame(maxWidth: .infinity, minHeight: 48)
            .modifier(SlideMenu(rows: rows, selected: routeTitle, trailing: false) { index in
                guard !agentTouches.blocked else { return }
                if index == 0 { panel = .audio }
                else { chooseRoute(choices[choices.count - index]) }
            })
            .accessibilityLabel("Audio route, " + routeTitle)
    }

    private var topStatusPill: some View {
        HStack(spacing: 0) {
            routeControl
            Rectangle()
                .fill(Color.white.opacity(0.14))
                .frame(width: 1, height: 12)

            Button {
                handleConnectionPillTap()
            } label: {
                HStack(spacing: 3) {
                    Circle()
                        .fill(compactConnectionColor)
                        .frame(width: 6.5, height: 6.5)
                }
                .frame(width: 44)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(TactileButtonStyle(shape: Keys.shape))
            .popover(isPresented: $showConnection) {
                Text(compactConnectionLabel).padding()
                    .presentationCompactAdaptation(.popover)
            }
            .accessibilityLabel("Connection status: \(compactConnectionLabel)")
        }
        .frame(maxWidth: .infinity)
        .background(Keys.fill, in: Keys.shape)
    }

    private var compactConnectionColor: Color {
        if case .offline = voiceState.phase {
            return Palette.offlineSlate
        }
        switch appState.connectionStatus {
        case .connected:
            return .green
        case .connecting:
            return Palette.approvalAmber
        case .paired:
            return .blue
        case .authExpired:
            return Palette.urgentCoral
        case .disconnected, .error:
            return Palette.offlineSlate
        }
    }

    private var compactConnectionLabel: String {
        if case .offline = voiceState.phase {
            return "Offline"
        }
        switch appState.connectionStatus {
        case .connected:
            return "Connected"
        case .connecting:
            return "Connecting"
        case .paired:
            return "Ready"
        case .authExpired:
            return "Re-pair"
        case .disconnected, .error:
            return "Offline"
        }
    }

    private func handleConnectionPillTap() {
        if appState.connectionStatus.needsRepair {
            panel = .settings
        } else if case .connected = appState.connectionStatus {
            showConnection = true
        } else {
            Task { await appState.connectToServer() }
        }
    }

    // MARK: - Inline Banners

    @ViewBuilder
    private var inlineAlertBanner: some View {
        if let keychainError = appState.keychainError {
            bannerRow(text: keychainError, tint: Palette.urgentCoral, icon: "exclamationmark.triangle.fill")
                .padding(.horizontal, 16)
                .padding(.top, 8)
        } else if let error = appState.photoError {
            Button {
                appState.photoError = nil
            } label: {
                bannerRow(text: error, tint: Palette.urgentCoral, icon: "exclamationmark.triangle.fill")
            }
            .buttonStyle(.plain)
            .accessibilityHint("Dismiss photo error")
            .padding(.horizontal, 16)
            .padding(.top, 8)
        } else if let error = appState.navigationError {
            bannerRow(text: error, tint: Palette.urgentCoral, icon: "location.slash")
                .padding(.horizontal, 16)
                .onTapGesture { appState.navigationError = nil }
        } else if let enrollLinkError = appState.pendingEnrollmentLinkError {
            bannerRow(text: enrollLinkError, tint: Palette.urgentCoral, icon: "link.badge.plus")
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .onTapGesture {
                    appState.pendingEnrollmentLinkError = nil
                }
        } else if let activeError = voiceState.activeError {
            bannerRow(text: activeError, tint: Palette.urgentCoral, icon: "exclamationmark.circle.fill")
                .padding(.horizontal, 16)
                .padding(.top, 8)
        } else if let statusBanner = voiceState.statusBanner,
                  !voiceState.canUndoDiscard,
                  !isOfflinePhase {
            bannerRow(text: statusBanner, tint: Palette.approvalAmber, icon: "info.circle.fill")
                .padding(.horizontal, 16)
                .padding(.top, 8)
        }
    }

    private var isOfflinePhase: Bool {
        if case .offline = voiceState.phase { return true }
        return false
    }

    private var undoDiscardBanner: some View {
        Button {
            appState.undoDiscard()
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "arrow.uturn.backward.circle.fill")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(activeAccent)
                Text("Draft discarded")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                Spacer()
                Text("Undo")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Color.white, in: Capsule())
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(minHeight: 48)
            .background(Color.white.opacity(0.11), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(activeAccent.opacity(0.45), lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(TactileButtonStyle(shape: RoundedRectangle(cornerRadius: 14)))
        .accessibilityLabel("Draft discarded. Tap to undo.")
    }

    private func bannerRow(text: String, tint: Color, icon: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(tint)
            Text(text)
                .font(.footnote)
                .foregroundStyle(tint)
                .lineLimit(2)
            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: - Scrollable Current-Session Transcript

    @State private var replayRequest: UUID?

    private func replayTranscript(_ id: String) {
        replayRequest = UUID()
        appState.replayTurn(id: id)
    }

    private var transcriptPlayback: TranscriptScroll.Playback {
        guard case .speaking(let id) = voiceState.phase else { return .idle }
        return voiceState.playingTurnID == id ? .playing(id) : .preparing
    }

    @State private var copyConfirmation: UUID?

    private var transcriptArea: some View {
        Group {
            let transcript = voiceState.currentSessionTurns.filter { turn in
                guard let status = voiceState.photoStatuses[turn.id] else { return true }
                return status == .sent && turn.botId == voiceState.activeBot?.id
            }
            TranscriptScrollView(playback: transcriptPlayback, replayRequest: replayRequest) {
                VStack(alignment: .leading, spacing: 18) {
                    HistoryNotice(state: voiceState.historyState,
                                  isEmpty: transcript.isEmpty && voiceState.liveDraftPreview.isEmpty
                                      && voiceState.recoveryDrafts.isEmpty,
                                  retry: { appState.retryHistory() })

                    ForEach(transcript) { turn in
                        if voiceState.photoStatuses[turn.id] == .sent {
                            Label("Photo sent", systemImage: "checkmark")
                                .font(.body.weight(.medium))
                                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                .id(turn.id)
                        } else if turn.role == .user {
                            let id = turn.userMessageId ?? turn.id
                            DictationRow(source: turn.fullText, fontSize: replyFontSize,
                                         pending: voiceState.pendingVoiceIDs.contains(id),
                                         accepted: voiceState.acceptedVoiceIDs.contains(id),
                                         failure: voiceState.failedVoiceMessages[id],
                                         retry: voiceState.retryableVoiceIDs.contains(id)
                                             ? { appState.retryVoiceMessage(id: id) } : nil,
                                         didCopy: { copyConfirmation = UUID() })
                                .id(turn.id)
                        } else {
                            botReplyRow(turn)
                                .transcriptRow(turn.id)
                                .id(turn.id)
                        }
                    }

                    RecoveryDrafts(drafts: voiceState.recoveryDrafts, didCopy: { copyConfirmation = UUID() })

                    if !voiceState.liveDraftPreview.isEmpty {
                        DictationText(source: voiceState.liveDraftPreview, fontSize: replyFontSize, delivery: .draft)
                            .id("live-draft")
                    }

                }
                .padding(.horizontal, 22)
                .padding(.top, 44)
                .padding(.bottom, 20)
            }
            .id(voiceState.activeBot?.id)
            .overlay(alignment: .top) {
                if let confirmation = copyConfirmation {
                    Label("Copied", systemImage: "checkmark")
                        .font(.caption.bold())
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(.regularMaterial, in: Capsule())
                        .padding(.top, 44)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                        .task(id: confirmation) {
                            try? await Task.sleep(for: .seconds(1))
                            if !Task.isCancelled { copyConfirmation = nil }
                        }
                }
            }
        }
    }

    private func botReplyRow(_ turn: VoiceTurn) -> some View {
        AssistantReplyLine(source: turn.fullText, fontSize: replyFontSize,
                           speaking: isSpeakingTurn(turn.id),
                           didCopy: { copyConfirmation = UUID() },
                           replay: { replayTranscript(turn.id) })
    }

    // MARK: - Bottom Giant Single Tap Zone (Orb)

    private var orbHoldDuration: Double? {
        switch voiceState.phase {
        case .holding, .listening, .paused(true, nil): return 0.6
        default: return nil
        }
    }

    @State private var clearDraftBot: String?
    @State private var micActionPending = false

    private var showsMicAction: Bool {
        voiceState.canTurnMicOn || voiceState.isCapturing
    }

    private func micActionKey(compact: Bool) -> some View {
        let micOn = voiceState.canTurnMicOn
        let sendOnce = voiceState.isCapturing && !voiceState.liveDraftText.isEmpty
        let shape = Keys.right
        return Button {
            guard !agentTouches.blocked, !micActionPending, !isTimerPaused else { return }
            micActionPending = true
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            Task {
                defer { micActionPending = false }
                if micOn { await appState.turnMicOn() }
                else if sendOnce { await appState.sendAndStop() }
                else { await appState.turnMicOff() }
                try? await Task.sleep(for: .milliseconds(300))
            }
        } label: {
            Label(micOn ? "Mic on" : sendOnce ? "Send once" : "Mic off", systemImage: micOn ? "mic.fill" : sendOnce ? "1.circle" : "mic.slash.fill")
                .font(Keys.small)
                .frame(width: 124, height: compact ? 44 : 48)
                .background(activeAccent.opacity(0.27), in: shape)
                .contentShape(shape)
        }
        .buttonStyle(TactileButtonStyle(shape: shape))
        .accessibilityLabel(micOn ? "Turn on microphone" : sendOnce ? "Send, mute microphone and read new messages aloud" : "Mute microphone and read new messages aloud")
        .disabled(isTimerPaused || micActionPending)
        // A press that started on Mic off must not send if words arrive mid-press.
        .id(micOn ? "micOn" : sendOnce ? "sendOnce" : "micOff")
    }

    private func orbZone(height: CGFloat, compact: Bool) -> some View {
        // Keep the stack centered in the whole tap target. Size it for both corners
        // even when neither is visible, so their appearance never moves the label.
        let cornerHeight: CGFloat = compact ? 44 : 48
        let titleHeight: CGFloat = compact ? 22 : 26
        let hintHeight: CGFloat = compact ? 18 : 21
        let room = height - 2 * (cornerHeight + 3) - titleHeight - hintHeight
        let spacing = min(10, max(2, (room - 30) / 2))
        return VStack(spacing: spacing) {
            HStack {
                Image(systemName: orbSymbolName).foregroundStyle(orbSymbolColor)
                orbStateLabelView
            }
            .font(compact ? .headline : .title2)
            .frame(height: titleHeight)
            if let hint = orbSubhint {
                Text(hint).foregroundStyle(.secondary)
                    .font(compact ? .subheadline : .body)
                    .frame(height: hintHeight)
            }
            MicWaveform(meter: appState.liveAudioSession.micMeter,
                        accent: activeAccent, paused: frozenCaptureDate != nil ? !voiceState.phase.isListeningLike : isTimerPaused || !voiceState.isCapturing,
                        preview: frozenCaptureDate != nil)
                .frame(height: min(30, room - 2 * spacing))
                .allowsHitTesting(false)
        }
        .lineLimit(1)
        .minimumScaleFactor(0.5)
        .padding(.horizontal, 24)
        .frame(maxWidth: .infinity, minHeight: height, maxHeight: height)
        .background {
            TimelineView(.animation(minimumInterval: 1/24, paused: isOrbPaused)) { context in
                let pulse = sin(context.date.timeIntervalSinceReferenceDate * 2.4)
                RoundedRectangle(cornerRadius: 26)
                    .fill(activeAccent.opacity(0.10 + 0.026 * pulse))
                    .strokeBorder(activeAccent.opacity(0.32 + 0.08 * pulse))
                    .padding(.horizontal, 12)
            }
        }
        .contentShape(Rectangle())
        .overlay {
            HoldSurface(gate: agentTouches, duration: orbHoldDuration, tint: activeAccent, inset: 12, release: { _ in
                appState.replyWithOrb()
            }, fire: appState.longPressOrb)
            .disabled(isTimerPaused)
            .id(isTimerPaused)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityAction { appState.replyWithOrb() }
        .accessibilityActions {
            if orbHoldDuration != nil {
                if case .paused = voiceState.phase {
                    Button("Discard draft") { appState.longPressOrb() }
                } else {
                    Button("Pause listening") { appState.longPressOrb() }
                }
            }
        }
        .accessibilityLabel(formattedOrbLabel)
        .accessibilityHint(orbAccessibilityHint)
        .accessibilityAddTraits(.isButton)
        .overlay(alignment: .topLeading) {
            if let bot = voiceState.activeBot, !voiceState.liveDraftText.isEmpty {
                Label("Clear", systemImage: "trash")
                    .font(Keys.small)
                    .frame(width: 124, height: compact ? 44 : 48)
                    .background(activeAccent.opacity(0.27), in: Keys.left)
                    .contentShape(Keys.left)
                    .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .global)
                        .updating($clearDrag) { event, value, _ in value = max(0, event.translation.width) }
                        .onEnded { event in
                            guard !agentTouches.blocked else { return }
                            guard event.translation.width >= stopDistance, abs(event.translation.height) < 75 else { return }
                            Task { await appState.clearVisibleDraft(botID: bot.id) }
                        }, isEnabled: !isTimerPaused)
                    .id(bot.id)
                    .accessibilityElement(children: .ignore)
                    .accessibilityAddTraits(.isButton)
                    .accessibilityLabel("Clear unsent dictation")
                    .accessibilityHint("Swipe right to clear")
                    .accessibilityAction { clearDraftBot = bot.id }
                    .padding(.leading, 12)
                    .confirmationDialog("Clear unsent dictation for " + bot.name + "?", isPresented: Binding(
                    get: { clearDraftBot == bot.id }, set: { if !$0 { clearDraftBot = nil } }
                ), titleVisibility: .visible) {
                    Button("Clear draft", role: .destructive) {
                        Task { await appState.clearVisibleDraft(botID: bot.id) }
                    }
                }
            }
        }
        .overlay(alignment: .topTrailing) {
            if showsMicAction && clearDrag == nil {
                micActionKey(compact: compact)
                    .padding(.trailing, 12)
            }
        }
        .overlay(alignment: .top) {
            if let distance = clearDrag {
                slideTrack(progress: min(1, distance / stopDistance), clearing: true)
                    .frame(height: compact ? 44 : 48).padding(.horizontal, 12)
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
        }

    }

    @ViewBuilder
    private var orbStateLabelView: some View {
        if case .working(_, let startedAt) = voiceState.phase {
            if let frozen = frozenCaptureDate {
                Text("Working \(VoiceUIState.formatElapsed(frozen.timeIntervalSince(startedAt)))")
                    .font(.system(size: orbLabelFontSize, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(orbLabelColor)
            } else {
                TimelineView(.animation(minimumInterval: 1.0, paused: isTimerPaused)) { context in
                    let elapsed = context.date.timeIntervalSince(startedAt)
                    Text("Working \(VoiceUIState.formatElapsed(elapsed))")
                        .font(.system(size: orbLabelFontSize, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(orbLabelColor)
                }
            }
        } else {
            Text(formattedOrbLabel)
                .font(.system(size: orbLabelFontSize, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(orbLabelColor)
                .multilineTextAlignment(.center)
        }
    }

    private var formattedOrbLabel: String {
        switch voiceState.phase {
        case .idle where voiceState.isPlayMode:
            return "Play · Mic off"
        case .holding:
            return "Holding · say “go ahead” or tap"
        case .paused where voiceState.canUndoDiscard:
            return "Undo available"
        default:
            return voiceState.orbLabel
        }
    }

    private var orbLabelColor: Color {
        switch voiceState.phase {
        case .waitingForApproval:
            return Palette.approvalAmber
        case .paused, .offline:
            return Color.white.opacity(0.78)
        default:
            return Color.white.opacity(0.94)
        }
    }

    private var orbSymbolColor: Color {
        switch voiceState.phase {
        case .waitingForApproval:
            return Palette.approvalAmber
        case .offline:
            return Palette.offlineSlate
        case .paused:
            return Color.white.opacity(0.76)
        default:
            return Color.white.opacity(0.96)
        }
    }

    private var orbAccessibilityHint: String {
        switch voiceState.phase {
        case .listening(false): return "Keeps listening. Use the Pause listening action to pause."
        case .listening(true), .holding: return "Sends the draft. Use the Pause listening action to keep it."
        case .speaking: return "Interrupts playback and turns on the microphone."
        default: return orbSubhint ?? ""
        }
    }

    private var orbSubhint: String? {
        if voiceState.hasUnconfirmedSpeech { return "Unconfirmed speech · Tap to send" }
        switch voiceState.phase {
        case .idle:
            return voiceState.isPlayMode ? "Tap to talk" : nil
        case .listening(let hasDraft):
            return hasDraft ? "Tap to send · Hold to pause" : "Hold to pause"
        case .holding:
            return "Tap to send · Hold to pause"
        case .grace:
            return "Sending…"
        case .working, .queued:
            return voiceState.isPlayMode ? "Mic off · Tap to talk" : "Tap to add follow-up"
        case .waitingForApproval:
            return "Approval needed on desktop"
        case .speaking:
            return "Tap to interrupt and talk"
        case .paused(let hasDraft, _):
            if voiceState.canUndoDiscard {
                return "Tap to restore draft"
            }
            return hasDraft ? "Tap to resume · Hold to discard" : "Tap to resume"
        case .offline:
            return "Tap to retry"
        }
    }

    private var orbSymbolName: String {
        switch voiceState.phase {
        case .idle:
            return "mic.fill"
        case .listening(let hasDraft):
            return hasDraft ? "arrow.up" : "mic.fill"
        case .holding, .grace:
            return "arrow.up"
        case .working:
            return "ellipsis"
        case .queued:
            return "clock"
        case .waitingForApproval:
            return "arrow.up.forward.app"
        case .speaking:
            return "mic.fill"
        case .paused:
            return voiceState.canUndoDiscard ? "arrow.uturn.backward" : "pause.fill"
        case .offline:
            return "wifi.slash"
        }
    }

    private func isSpeakingTurn(_ turnId: String) -> Bool {
        if case .speaking(let replyId) = voiceState.phase {
            return replyId == turnId
        }
        return false
    }
}

// MARK: - OLED Voice Orb Canvas

private struct MicWaveform: View {
    let meter: MicMeter
    let accent: Color
    let paused: Bool
    let preview: Bool
    @State private var samples = Array(repeating: Float.zero, count: 36)

    var body: some View {
        HStack(spacing: 10) {
            Canvas { context, size in
                let step = size.width / CGFloat(samples.count)
                for (i, level) in samples.enumerated() {
                    let height = max(2, size.height * CGFloat(level))
                    let rect = CGRect(x: CGFloat(i) * step, y: (size.height - height) / 2,
                                      width: step * 0.62, height: height)
                    let color = level > 0.95 ? Color.orange : accent.opacity(level > 0.05 ? 0.95 : 0.35)
                    context.fill(Path(roundedRect: rect, cornerRadius: 2), with: .color(color))
                }
            }
            .frame(width: 160)
            .accessibilityHidden(true)
        }
        .frame(maxWidth: 370)
        .task(id: paused) {
            if preview && !paused {
                samples = (0..<36).map { Float(abs(sin(Double($0) * 0.37) * cos(Double($0) * 1.9))) }
                return
            }
            samples = Array(repeating: 0, count: 36)
            guard !paused else { return }
            for await level in meter.levels() {
                samples.removeFirst()
                samples.append(level)
            }
        }
    }
}

struct AudioDeviceControls: View {
    @Bindable var appState: AppState

    @State private var presentingRoutes = false
    @State private var pickerAttempt: UUID?
    @State private var showOutputHelp = false

    var body: some View {
        let route = appState.microphoneRoute
        Section("Output") {
            HStack {
                Text(route?.activeDescription ?? "No output")
                Spacer()
                SystemOutputPicker(presenting: $presentingRoutes)
                    .frame(width: 48, height: 48)
                    .simultaneousGesture(TapGesture().onEnded {
                        showOutputHelp = false
                        if !presentingRoutes { pickerAttempt = UUID() }
                    })
                    .onChange(of: presentingRoutes) { _, _ in
                        pickerAttempt = nil
                        showOutputHelp = false
                    }
                    .task(id: pickerAttempt) {
                        guard pickerAttempt != nil else { return }
                        do { try await Task.sleep(for: .milliseconds(750)) } catch { return }
                        if !presentingRoutes { showOutputHelp = true }
                        pickerAttempt = nil
                    }
                    .background(Color.blue.opacity(presentingRoutes || pickerAttempt != nil ? 0.35 : 0.12), in: Circle())
                    .overlay(Circle().stroke(Color.blue.opacity(presentingRoutes ? 1 : 0.4)).allowsHitTesting(false))
            }
            if showOutputHelp || presentingRoutes {
                Text("If the picker didn’t open, choose an audio output in Control Center.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        Section {
            Button {
                appState.liveAudioSession.selectMicrophone(nil)
            } label: {
                HStack {
                    Text("Automatic")
                    Spacer()
                    if route?.preferredInputID == nil { Image(systemName: "checkmark") }
                }
            }
            ForEach(route?.inputs ?? [], id: \.uid) { input in
                Button {
                    appState.liveAudioSession.selectMicrophone(input.uid)
                } label: {
                    HStack {
                        Text(input.name)
                        Spacer()
                        if route?.activeInput?.uid == input.uid { Text("In use").foregroundStyle(.secondary) }
                        if route?.preferredInputID == input.uid { Image(systemName: "checkmark") }
                    }
                }
            }
        } header: {
            Text("Microphone")
        } footer: {
            if route?.activeInput == nil { Text("Tap Talk to see all available microphones.") }
        }
    }
}

private struct SystemOutputPicker: UIViewRepresentable {
    @Binding var presenting: Bool

    final class Coordinator: NSObject, AVRoutePickerViewDelegate {
        @Binding var presenting: Bool
        init(_ presenting: Binding<Bool>) { _presenting = presenting }
        func routePickerViewWillBeginPresentingRoutes(_ routePickerView: AVRoutePickerView) { presenting = true }
        func routePickerViewDidEndPresentingRoutes(_ routePickerView: AVRoutePickerView) { presenting = false }
    }

    func makeCoordinator() -> Coordinator { Coordinator($presenting) }

    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.delegate = context.coordinator
        picker.tintColor = .systemBlue
        return picker
    }

    func updateUIView(_ view: AVRoutePickerView, context: Context) {}
}

/// One recognizer owns each press. Only a successful short release can become a tap.
private struct HoldSurface: View {
    let gate: AgentTouchGate
    let duration: Double?
    let tint: Color
    var inset: CGFloat = 0
    var engage: () -> Void = {}
    var countdown: (() async -> Void)?
    let release: (Double) -> Void
    let fire: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var enabled
    @GestureState private var pressing = false
    @State private var consumed = false
    @State private var start: ContinuousClock.Instant?

    var body: some View {
        Rectangle().fill(tint.opacity(pressing && !consumed ? 0.24 : 0))
            .overlay(alignment: .bottom) {
                if let start, pressing, let duration {
                    TimelineView(.animation(minimumInterval: reduceMotion ? 0.1 : 1 / 30)) { _ in
                        let fraction = min(1, start.duration(to: .now) / Duration.seconds(duration))
                        GeometryReader { proxy in
                            Rectangle().fill(.white.opacity(0.24))
                                .frame(width: proxy.size.width * fraction)
                        }
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 26))
            .padding(.horizontal, inset)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .global)
                .updating($pressing) { _, state, _ in state = true }
                .onChanged { event in
                    guard !gate.blocked, enabled, !consumed else { return }
                    if hypot(event.translation.width, event.translation.height) > 35 {
                        consumed = true
                        finish(cancelled: true)
                    } else if start == nil {
                        start = .now
                        engage()
                    }
                }
                .onEnded { event in
                    finish(cancelled: hypot(event.translation.width, event.translation.height) > 35)
                    consumed = false
                })
            .onChange(of: pressing) { _, down in
                if !down {
                    finish(cancelled: true)
                    consumed = false
                }
            }
            .onChange(of: duration) { _, _ in if pressing { consumed = true; start = nil } }
            .onDisappear { start = nil }
            .task(id: enabled && pressing ? start : nil) {
                guard enabled, pressing, let start, let duration, !Task.isCancelled else { return }
                do {
                    try await Task.sleep(until: start + .seconds(duration), clock: .continuous)
                } catch { return }
                guard !gate.blocked, !Task.isCancelled, self.start == start, pressing, enabled,
                      UIApplication.shared.applicationState == .active else { return }
                consumed = true
                self.start = nil
                fire()
            }
            .task(id: start) {
                guard let start, let countdown, enabled, !Task.isCancelled else { return }
                await countdown()
                do { try await Task.sleep(until: start + .seconds(1), clock: .continuous) } catch { return }
                guard !Task.isCancelled, self.start == start else { return }
                await countdown()
            }
    }

    private func finish(cancelled: Bool) {
        guard let start else { return }
        self.start = nil
        guard !gate.blocked, enabled, !cancelled || countdown != nil else { return }
        release(start.duration(to: .now) / .seconds(1))
    }
}

private struct ReplayKey: View {
    enum Target: Int {
        case previous = -1, replay = 0, next = 1, latest = 2, skip = 3

        static func at(_ y: CGFloat) -> Self? {
            switch y {
            case -64..<0: .previous
            case 0...56: .replay
            case 56..<100: .next
            case 100..<148: .latest
            case 148...196: .skip
            default: nil
            }
        }
    }

    let replay: String?
    let previous: String?
    let next: String?
    let latest: String?
    let skip: () -> Void
    let play: (String) -> Void
    @GestureState private var drag: CGFloat?

    private func position(_ event: DragGesture.Value) -> CGFloat? {
        // A fast vertical flick can finish beyond the visible choice between samples.
        let y = event.location.y
        guard abs(event.translation.width) < 100 else { return nil }
        if y < -64 && event.velocity.height < -500 { return -64 }
        // A quick single-step flick can overshoot Next. Settling on the
        // second key selects Latest, even when Next is unavailable.
        if next != nil && y >= 100 && event.velocity.height > 500 { return 88 }
        return y
    }

    private func wing(_ target: Target, _ title: String, _ symbol: String, _ enabled: Bool) -> some View {
        Label(title, systemImage: symbol)
            .font(Keys.small)
            .lineLimit(1).minimumScaleFactor(0.7)
            .foregroundStyle(.white.opacity(enabled ? 1 : 0.45))
            .frame(maxWidth: 116, minHeight: 44)
            .background(enabled && drag.flatMap(Target.at) == target ? Color.blue : Color(white: 0.19), in: Keys.shape)
            .overlay(Keys.shape.strokeBorder(.white.opacity(0.25)))
            .shadow(radius: 6)
            .offset(y: target == .previous ? -60 : CGFloat(target.rawValue) * 48)
    }

    var body: some View {
        let target = drag.flatMap(Target.at)
        Label("Replay", systemImage: "arrow.counterclockwise")
            .font(Keys.primary)
            .lineLimit(1).minimumScaleFactor(0.75)
            .frame(maxWidth: .infinity, minHeight: 56)
            .background(target == .replay ? Color.blue : Keys.fill, in: Keys.shape)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .updating($drag) { event, value, _ in value = position(event) }
                .onEnded { event in
                    // Resolve the final sample even when a flick skips the hover update.
                    let id: String? = switch position(event).flatMap(Target.at) {
                    case .previous: previous
                    case .next: next
                    case .latest: latest
                    case .skip: nil
                    case .replay: replay
                    case nil: nil
                    }
                    if position(event).flatMap(Target.at) == .skip { skip() }
                    else if let id { play(id) }
                })
            .overlay {
                if drag != nil {
                    ZStack {
                        wing(.previous, "Previous", "backward.end.fill", previous != nil)
                        wing(.next, "Next", "forward.end.fill", next != nil)
                        wing(.latest, "Latest", "forward.end.alt.fill", latest != nil)
                        wing(.skip, "Skip all", "forward.fill", true)
                    }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
            }
            .sensoryFeedback(.selection, trigger: target) { _, new in new != nil }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Replay")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { if let replay { play(replay) } }
            .accessibilityActions {
                if let previous { Button("Previous reply") { play(previous) } }
                if let next { Button("Next reply") { play(next) } }
                if let latest { Button("Latest reply") { play(latest) } }
                Button("Skip all") { skip() }
            }
            .disabled(replay == nil)
            .opacity(replay == nil ? 0.4 : 1)
    }
}

private struct SlideMenu: ViewModifier {
    let rows: [String]
    let selected: String?
    let trailing: Bool
    var queue: PhotoQueue? = nil
    let choose: (Int) -> Void
    @GestureState private var drag: CGPoint?
    @State private var top: CGFloat?
    @State private var accessibleMenu = false
    @State private var pressedRows: [String]?

    private var rowHeight: CGFloat {
        let ideal: CGFloat = trailing ? 56 : 48
        guard let top, !rows.isEmpty else { return ideal }
        return min(ideal, max(1, floor((top - 8) / CGFloat(rows.count))))
    }

    // Rows are listed top to bottom. The menu opens 8 points above its key.
    private func index(_ point: CGPoint) -> Int? {
        let left: CGFloat = trailing ? Keys.middle - 224 : 0
        // Keep an edge press selectable when the thumb slides straight up.
        let right: CGFloat = trailing ? Keys.middle + 12 : 224
        guard (left...right).contains(point.x) else { return nil }
        let row = rows.count - 1 - Int(floor((-point.y - 8) / rowHeight))
        return rows.indices.contains(row) ? row : nil
    }

    func body(content: Content) -> some View {
        let hovered = drag.flatMap(index)
        content
            .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named("voice-screen")).minY } action: { top = $0 }
            .overlay {
                if drag != nil {
                    Keys.shape.fill(.white.opacity(0.16))
                        .padding(.trailing, trailing ? 12 : 0).allowsHitTesting(false)
                }
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .updating($drag) { event, value, _ in value = event.location }
                .onChanged { event in
                    if pressedRows == nil { pressedRows = rows }
                }
                .onEnded { event in
                    // Never activate a different command if the queue drains mid-slide.
                    guard pressedRows == rows else { return }
                    if let row = index(event.location) { choose(row) }
                })
            .onChange(of: drag == nil) { _, idle in if idle { pressedRows = nil } }
            .overlay(alignment: trailing ? .topTrailing : .topLeading) {
                if drag != nil {
                    VStack(spacing: 0) {
                        ForEach(rows.indices, id: \.self) { i in
                            Group {
                                if let queue, queue.count > 0, i == 2 {
                                    PhotoQueueStrip(queue: queue)
                                } else {
                                    HStack {
                                        Text(rows[i]).lineLimit(1).minimumScaleFactor(0.75)
                                        Spacer()
                                        if rows[i] == selected { Image(systemName: "checkmark") }
                                    }.padding(.horizontal, 14)
                                }
                            }.frame(height: rowHeight).clipped()
                                .background(hovered == i ? Color.blue : .clear, in: RoundedRectangle(cornerRadius: 12))
                        }
                    }
                    .frame(width: 224).fixedSize().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                    .offset(x: trailing ? -12 : 0, y: -8 - rowHeight * CGFloat(rows.count))
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
            }
            .sensoryFeedback(.selection, trigger: hovered) { _, new in new != nil }
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { accessibleMenu = true }
            .confirmationDialog(trailing ? "More" : "Audio route", isPresented: $accessibleMenu) {
                ForEach(rows.indices, id: \.self) { index in
                    Button(rows[index]) { choose(index) }
                }
            }
    }
}

private struct EdgeKeyStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.overlay {
            Keys.shape.fill(.white.opacity(configuration.isPressed ? 0.16 : 0))
                .padding(.trailing, 12).allowsHitTesting(false)
        }
    }
}

private struct TorchKey: View {
    let gate: AgentTouchGate
    let onEnable: (ContinuousClock.Instant) -> Void
    @Environment(\.scenePhase) private var phase
    @State private var lit = false
    @State private var unavailable = false
    private var camera: AVCaptureDevice? {
        AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
    }

    var body: some View {
        Button {
            guard !gate.blocked else { return }
            let tap = ContinuousClock.now
            guard let device = camera, device.hasTorch, device.isTorchAvailable else {
                unavailable = true
                return
            }
            do {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }
                device.torchMode = device.torchMode == .on ? .off : .on
                lit = device.torchMode == .on
                if lit { onEnable(tap) }
            } catch { unavailable = true }
        } label: {
            Image(systemName: lit ? "flashlight.on.fill" : "flashlight.off.fill")
                .font(.title3)
                .foregroundStyle(lit ? Color.black : Color.white)
                .frame(width: Keys.wide, height: 48)
                .background(lit ? Color.yellow : Keys.fill, in: Keys.shape)
                .padding(.trailing, 12)
                .contentShape(Rectangle())
        }
        .buttonStyle(EdgeKeyStyle())
        .accessibilityLabel("Flashlight")
        .accessibilityValue(lit ? "On" : "Off")
        .sensoryFeedback(.selection, trigger: lit)
        .onChange(of: phase, initial: true) { _, state in
            if state == .active { lit = camera?.torchMode == .on }
        }
        .alert("Flashlight unavailable", isPresented: $unavailable) { Button("OK") {} }
    }
}

// SwiftUI may end an already-started drag after UIKit cancels its touches.
// Keep the veto through both lifts, until the next independent touch begins.
@MainActor private final class AgentTouchGate {
    var blocked = false
}

private struct AgentPreview {
    var id: String?
    var direct: Bool
    var first: Int
}

private struct AgentGestureHost: UIViewRepresentable {
    let gate: AgentTouchGate
    let enabled: Bool
    let ids: [String]
    let active: String?
    let preview: (AgentPreview?) -> Void
    let commit: (String?) -> Void

    final class Anchor: UIView {
        let recognizer = AgentRecognizer(target: nil, action: nil)

        override func didMoveToWindow() {
            super.didMoveToWindow()
            recognizer.view?.removeGestureRecognizer(recognizer)
            window?.addGestureRecognizer(recognizer)
        }
    }

    func makeUIView(context: Context) -> Anchor {
        let anchor = Anchor()
        anchor.recognizer.anchor = anchor
        anchor.recognizer.delaysTouchesBegan = false
        anchor.recognizer.delaysTouchesEnded = false
        anchor.recognizer.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        return anchor
    }

    func updateUIView(_ anchor: Anchor, context: Context) {
        let recognizer = anchor.recognizer
        let old = recognizer.host
        recognizer.host = self
        if !enabled || ids != old?.ids || active != old?.active {
            recognizer.invalidateSequence()
        }
        recognizer.isEnabled = enabled
        if !enabled { gate.blocked = false }
    }

    static func dismantleUIView(_ anchor: Anchor, coordinator: ()) {
        let recognizer = anchor.recognizer
        recognizer.view?.removeGestureRecognizer(recognizer)
        recognizer.host = nil
    }
}

private final class AgentRecognizer: UIGestureRecognizer {
    weak var anchor: UIView?
    var host: AgentGestureHost?
    private var fingers: [UITouch: CGPoint] = [:]
    private var scrub: AgentGridScrub?
    private var firstDown = 0.0
    private var lastTap: (time: Double, center: CGPoint)?
    private var center = CGPoint.zero
    private var tapPossible = false
    private var starts: [UITouch: CGPoint] = [:]
    private var direct = false
    private var first = 0
    private var hovered: Int?
    private var edgeTask: Task<Void, Never>?
    private var edge = 0
    private let feedback = UISelectionFeedbackGenerator()

    // A zero-distance orb or slider drag can already be tracking finger one.
    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }

    func invalidateSequence() {
        lastTap = nil
        if scrub != nil || direct {
            endDirect()
            scrub = nil
            DispatchQueue.main.async { [weak self] in self?.host?.preview(nil) }
        }
        if !fingers.isEmpty { state = state == .possible ? .failed : .cancelled }
    }

    override func reset() {
        super.reset()
        fingers.removeAll()
        starts.removeAll()
        if scrub != nil || direct { host?.preview(nil) }
        endDirect()
        scrub = nil
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let host, let anchor, let window = anchor.window,
              window.rootViewController?.presentedViewController == nil,
              touches.allSatisfy({ anchor.bounds.contains($0.location(in: anchor)) }) else {
            if fingers.isEmpty { state = .failed }
            invalidateSequence()
            return
        }
        if fingers.isEmpty {
            host.gate.blocked = false
            firstDown = event.timestamp
        }
        for touch in touches { fingers[touch] = touch.location(in: window) }
        if fingers.count == 1, let touch = touches.first,
           touch.location(in: anchor).y <= AgentGrid.headerHeight + 4 {
            direct = true
            host.gate.blocked = true
            state = .began
            host.preview(AgentPreview(id: nil, direct: true, first: 0))
            feedback.prepare()
            return
        }
        guard fingers.count >= 2 else { return }
        host.gate.blocked = true
        guard scrub == nil, fingers.count == 2, let origin = host.ids.firstIndex(where: { $0 == host.active }) else {
            invalidateSequence()
            return
        }
        if direct { endDirect() } else { state = .began }
        center = CGPoint(x: fingers.values.reduce(0) { $0 + $1.x / 2 },
                         y: fingers.values.reduce(0) { $0 + $1.y / 2 })
        tapPossible = event.timestamp - firstDown <= 0.16
        for (touch, start) in fingers {
            let point = touch.location(in: window)
            if hypot(point.x - start.x, point.y - start.y) > 14 { tapPossible = false }
            fingers[touch] = point
        }
        starts = fingers
        scrub = AgentGridScrub(origin: origin, count: host.ids.count)
        previewRelative(origin)
        feedback.prepare()
    }

    private func previewRelative(_ index: Int) {
        guard let host, let anchor else { return }
        let layout = AgentGrid(size: anchor.bounds.size, count: host.ids.count, direct: false)
        first = layout.start(showing: index, from: first)
        host.preview(AgentPreview(id: host.ids[index], direct: false, first: first))
    }

    private func endDirect() {
        edgeTask?.cancel()
        edgeTask = nil
        edge = 0
        first = 0
        hovered = nil
        direct = false
    }

    private func trackTitle(_ touch: UITouch) {
        guard let host, let anchor else { return }
        let layout = AgentGrid(size: anchor.bounds.size, count: host.ids.count, direct: true)
        first = min(first, layout.maxStart)
        let point = touch.location(in: anchor)
        let index = layout.hit(point, firstRow: first)
        if index != hovered {
            hovered = index
            host.preview(AgentPreview(id: index.map { host.ids[$0] }, direct: true, first: first))
            if index != nil { feedback.selectionChanged() }
        }
        let direction = !layout.box.insetBy(dx: 10, dy: 10).contains(point) ? 0 :
            point.y < layout.box.minY + 28 && first > 0 ? -1 :
            point.y > layout.box.maxY - 28 && first < layout.maxStart ? 1 : 0
        scrollAtEdge(direction)
    }

    private func scrollAtEdge(_ direction: Int) {
        guard direction != edge else { return }
        edge = direction
        edgeTask?.cancel()
        guard direction != 0 else { return }
        edgeTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
                guard let self, let touch = self.fingers.keys.first else { return }
                if self.direct {
                    self.first += direction
                    self.trackTitle(touch)
                } else {
                    guard self.moveRelative(CGPoint(x: 0, y: 44 * CGFloat(direction))) else { return }
                }
            }
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        if direct, let touch = touches.first { trackTitle(touch); return }
        guard scrub != nil, !fingers.isEmpty else { return }
        var delta = CGPoint.zero
        let divisor = CGFloat(fingers.count)
        for (touch, previous) in fingers {
            let point = touch.location(in: view)
            if let start = starts[touch], hypot(point.x - start.x, point.y - start.y) > 14 { tapPossible = false }
            delta.x += (point.x - previous.x) / divisor
            delta.y += (point.y - previous.y) / divisor
            fingers[touch] = point
        }
        moveRelative(delta)
        updateRelativeEdge()
    }

    private func updateRelativeEdge() {
        guard let anchor, !tapPossible, !fingers.isEmpty else { scrollAtEdge(0); return }
        let ys = fingers.keys.map { $0.location(in: anchor).y }
        let top = ys.contains { $0 < 36 }
        let bottom = ys.contains { $0 > anchor.bounds.height - 36 }
        scrollAtEdge(top == bottom ? 0 : (top ? -1 : 1))
    }

    @discardableResult
    private func moveRelative(_ delta: CGPoint) -> Bool {
        guard var drag = scrub else { return false }
        let before = drag.index
        drag.move(by: delta)
        scrub = drag
        guard before != drag.index else { return false }
        previewRelative(drag.index)
        feedback.selectionChanged()
        feedback.prepare()
        return true
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        if direct, let host, let touch = touches.first {
            trackTitle(touch)
            let target = hovered
            endDirect()
            lastTap = nil
            host.preview(nil)
            state = .ended
            if let target, UIApplication.shared.applicationState == .active, !UIAccessibility.isVoiceOverRunning {
                host.commit(host.ids[target])
            }
            return
        }
        guard let host, scrub != nil else {
            lastTap = nil
            state = .failed
            return
        }
        touchesMoved(touches, with: event)
        for touch in touches { fingers.removeValue(forKey: touch) }
        updateRelativeEdge()
        guard fingers.isEmpty, let drag = scrub else { return }
        scrub = nil
        host.preview(nil)
        state = .ended
        let previous = lastTap
        lastTap = nil
        guard UIApplication.shared.applicationState == .active, !UIAccessibility.isVoiceOverRunning else { return }
        if drag.index != drag.origin {
            host.commit(host.ids[drag.index])
        } else if tapPossible && event.timestamp - firstDown <= 0.28 {
            if let previous, firstDown - previous.time <= 0.35,
               hypot(center.x - previous.center.x, center.y - previous.center.y) <= 70 {
                host.commit(nil)
            } else {
                lastTap = (event.timestamp, center)
            }
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        lastTap = nil
        state = .cancelled
    }
}
