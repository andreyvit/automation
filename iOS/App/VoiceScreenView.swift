import AutomationMobileCore
import SwiftUI

/// Polished true-black `#000000` portrait car-mount voice screen.
///
/// Designed for arm's-length legibility while driving:
/// - Zero typing box anywhere on the screen.
/// - Every interactive control meets Apple HIG 44×44pt minimum touch target sizing.
/// - Top strip of pinned bot glass pills (accent dot, crisp active underline, coral-red urgent dot,
///   white unread dot, pulsing busy dot, parked-draft pencil badge) plus `⋯` controls and gear buttons.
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

    @State private var showSettings = false
    @State private var showControlsSheet = false
    @State private var isSettingsSheetLive = false
    @State private var isControlsSheetLive = false
    @State private var pendingOpenSettingsAfterControlsDismiss = false
    @State private var activeEnrollmentConfirmation: MobileEnrollInput?

    @ScaledMetric(relativeTo: .title2) private var replyFontSize: CGFloat = 24
    @ScaledMetric(relativeTo: .body) private var userFontSize: CGFloat = 16
    @ScaledMetric(relativeTo: .title3) private var draftFontSize: CGFloat = 19
    @ScaledMetric(relativeTo: .headline) private var orbLabelFontSize: CGFloat = 16
    @ScaledMetric(relativeTo: .title) private var emptyTitleFontSize: CGFloat = 30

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
        showSettings || showControlsSheet || isSettingsSheetLive || isControlsSheetLive || activeEnrollmentConfirmation != nil
    }

    private var hasActiveUrgentAlert: Bool {
        appState.activeUrgentAlert != nil
    }

    private var pinnedBotPills: [BotPillState] {
        let pinned = voiceState.bots.filter(\.bot.pinned)
        let source = pinned.isEmpty ? voiceState.bots : pinned
        return Array(source.prefix(3))
    }

    private var overflowBotPills: [BotPillState] {
        let pinnedIds = Set(pinnedBotPills.map(\.id))
        return voiceState.bots.filter { !pinnedIds.contains($0.id) }
    }

    private var latestBotTurnId: String? {
        voiceState.currentSessionTurns.last(where: { $0.role == .assistant })?.id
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

                    topStatusPill
                        .padding(.horizontal, 14)
                        .padding(.top, 2)

                    if let alert = appState.activeUrgentAlert {
                        let resolvedBot = appState.setupBundle?.bots.first(where: { $0.id == alert.botId })
                            ?? voiceState.bots.first(where: { $0.bot.id == alert.botId })?.bot
                        UrgentAlertCard(
                            alert: alert,
                            botName: resolvedBot?.name ?? alert.botId,
                            accentColor: resolvedBot.map { Color(hex: $0.accentHex) } ?? activeAccent,
                            isReadingAloud: appState.isReadingUrgentAlert,
                            validationError: appState.activeUrgentAlertValidationError,
                            onReadAloud: { appState.readActiveUrgentAlertAloud() },
                            onDismiss: { appState.dismissActiveUrgentAlert() }
                        )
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
                        .overlay(alignment: .bottom) {
                            LinearGradient(
                                stops: [
                                    .init(color: .clear, location: 0.0),
                                    .init(color: .black.opacity(0.68), location: 0.58),
                                    .init(color: .black, location: 1.0),
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                            .frame(height: 44)
                            .allowsHitTesting(false)
                        }

                    let orbHeight = hasActiveUrgentAlert
                        ? max(206, geometry.size.height * 0.33)
                        : max(264, geometry.size.height * 0.45)
                    orbZone(height: orbHeight, compact: hasActiveUrgentAlert)
                }
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
        .preferredColorScheme(.dark)
        .animation(.easeOut(duration: 0.22), value: appState.activeUrgentAlert?.id)
        .animation(.easeOut(duration: 0.2), value: voiceState.canUndoDiscard)
        #if DEBUG
        .onAppear {
            if appState.debugPresentOverflowSheet {
                showControlsSheet = true
            }
        }
        .onChange(of: appState.debugPresentOverflowSheet) { _, shouldShow in
            if shouldShow {
                showControlsSheet = true
            }
        }
        #endif
        .sheet(isPresented: $showControlsSheet, onDismiss: {
            isControlsSheetLive = false
            if appState.pendingEnrollmentInput != nil {
                pendingOpenSettingsAfterControlsDismiss = false
                promotePendingEnrollmentIfReady()
            } else if pendingOpenSettingsAfterControlsDismiss {
                pendingOpenSettingsAfterControlsDismiss = false
                showSettings = true
            }
        }) {
            VoiceControlsSheet(
                appState: appState,
                overflowBotPills: overflowBotPills,
                onOpenSettings: {
                    pendingOpenSettingsAfterControlsDismiss = true
                    showControlsSheet = false
                }
            )
            .onAppear {
                isControlsSheetLive = true
            }
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
            .presentationBackground(Color(white: 0.08))
        }
        .sheet(isPresented: $showSettings, onDismiss: {
            isSettingsSheetLive = false
            promotePendingEnrollmentIfReady()
        }) {
            SettingsView(appState: appState)
                .onAppear {
                    isSettingsSheetLive = true
                }
        }
        .onAppear {
            promotePendingEnrollmentIfReady()
        }
        .onChange(of: appState.pendingEnrollmentInput) { _, incoming in
            if incoming != nil {
                pendingOpenSettingsAfterControlsDismiss = false
                if showSettings || showControlsSheet || isSettingsSheetLive || isControlsSheetLive {
                    showSettings = false
                    showControlsSheet = false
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

    private func promotePendingEnrollmentIfReady() {
        guard !showSettings,
              !showControlsSheet,
              !isSettingsSheetLive,
              !isControlsSheetLive else {
            return
        }
        if let pending = appState.pendingEnrollmentInput, activeEnrollmentConfirmation != pending {
            activeEnrollmentConfirmation = pending
        }
    }

    // MARK: - Top Bot Strip

    private var topBotStrip: some View {
        HStack(spacing: 4) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(pinnedBotPills) { pill in
                        botPillButton(pill)
                    }
                }
                .padding(.leading, 2)
                .padding(.trailing, 16)
            }
            .mask {
                HStack(spacing: 0) {
                    Color.black
                    LinearGradient(
                        colors: [.black, .clear],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                    .frame(width: 20)
                }
            }

            Button {
                showControlsSheet = true
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.84))
                    .frame(width: 36, height: 36)
                    .background(Color.white.opacity(0.08), in: Circle())
                    .overlay(
                        Circle()
                            .strokeBorder(Color.white.opacity(0.10), lineWidth: 0.75)
                    )
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Audio and bot controls")

            Button {
                showSettings = true
            } label: {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: "gearshape.fill")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.84))
                        .frame(width: 36, height: 36)
                        .background(Color.white.opacity(0.08), in: Circle())
                        .overlay(
                            Circle()
                                .strokeBorder(Color.white.opacity(0.10), lineWidth: 0.75)
                        )

                    if appState.healthSyncManager.isConfigured && appState.healthSyncManager.isStale {
                        Circle()
                            .fill(Palette.staleHealthYellow)
                            .frame(width: 8, height: 8)
                            .overlay(
                                Circle()
                                    .stroke(Color.black, lineWidth: 1.5)
                            )
                            .offset(x: -1, y: 1)
                    }
                }
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(
                appState.healthSyncManager.isConfigured && appState.healthSyncManager.isStale
                    ? "Settings, health sync stale"
                    : "Settings"
            )
        }
    }

    private func botPillButton(_ pill: BotPillState) -> some View {
        let accent = Color(hex: pill.bot.accentHex)
        let hasUrgentAlert = appState.unreadUrgentAlertBotIds.contains(pill.bot.id)
        let isBackgroundBusy = !pill.isSelected && pill.isBusy

        return Button {
            appState.selectBot(pill.bot)
        } label: {
            VStack(spacing: 0) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(accent)
                        .frame(width: 8, height: 8)

                    // Intentionally fixed at 15pt so all 3 pinned pills stay readable on one line in a portrait car mount.
                    Text(pill.bot.name)
                        .font(.system(size: 15, weight: pill.isSelected ? .semibold : .medium))
                        .lineLimit(1)

                    if hasUrgentAlert {
                        Circle()
                            .fill(Palette.urgentCoral)
                            .frame(width: 7, height: 7)
                            .shadow(color: Palette.urgentCoral.opacity(0.8), radius: 3)
                    } else if isBackgroundBusy {
                        BusyPillPulseDot(
                            color: accent,
                            paused: scenePhase != .active || isCoveredBySheet || frozenCaptureDate != nil,
                            frozenDate: frozenCaptureDate
                        )
                    } else if pill.hasUnreadReply {
                        Circle()
                            .fill(Color.white)
                            .frame(width: 6, height: 6)
                    } else if pill.hasParkedDraft {
                        Image(systemName: "pencil")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(Color.white.opacity(0.86))
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 8)
                .padding(.bottom, pill.isSelected ? 6 : 8)

                if pill.isSelected {
                    Capsule()
                        .fill(accent)
                        .frame(width: 28, height: 2.5)
                        .padding(.bottom, 2)
                }
            }
            .background(
                pill.isSelected ? Color.white.opacity(0.13) : Color.white.opacity(0.055),
                in: Capsule()
            )
            .overlay(
                Capsule()
                    .strokeBorder(
                        pill.isSelected ? accent.opacity(0.45) : Color.white.opacity(0.09),
                        lineWidth: 0.75
                    )
            )
            .foregroundStyle(pill.isSelected ? Color.white : Color.white.opacity(0.68))
            .frame(minHeight: 44)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(pillAccessibilityLabel(pill, hasUrgentAlert: hasUrgentAlert))
    }

    private func pillAccessibilityLabel(_ pill: BotPillState, hasUrgentAlert: Bool) -> String {
        var parts = [pill.bot.name]
        if pill.isSelected { parts.append("selected") }
        if hasUrgentAlert { parts.append("unread urgent alert") }
        if !pill.isSelected && pill.isBusy { parts.append("working") }
        if pill.hasUnreadReply { parts.append("unread reply") }
        if pill.hasParkedDraft { parts.append("draft kept") }
        return parts.joined(separator: ", ")
    }

    // MARK: - Whisper-Quiet Top Status Pill (44pt+ Tap Target)

    private var topStatusPill: some View {
        HStack(spacing: 0) {
            Menu {
                ForEach(AudioRoutePreference.allCases) { route in
                    Button {
                        appState.selectAudioRoute(route)
                    } label: {
                        if route == appState.audioRoutePreference {
                            Label("\(route.displayName) (Active)", systemImage: "checkmark")
                        } else {
                            Label(route.displayName, systemImage: route.symbolName)
                        }
                    }
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: appState.audioRoutePreference.symbolName)
                        .font(.system(size: 11, weight: .semibold))
                    Text(appState.audioRoutePreference.displayName)
                        .font(.caption.weight(.medium))
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(0.42))
                }
                .foregroundStyle(Color.white.opacity(0.76))
                .padding(.leading, 12)
                .padding(.trailing, 10)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .accessibilityLabel("Audio route: \(appState.audioRoutePreference.displayName)")

            Rectangle()
                .fill(Color.white.opacity(0.14))
                .frame(width: 1, height: 12)

            Button {
                handleConnectionPillTap()
            } label: {
                HStack(spacing: 5) {
                    Circle()
                        .fill(compactConnectionColor)
                        .frame(width: 6.5, height: 6.5)
                    Text(compactConnectionLabel)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Color.white.opacity(0.58))
                        .lineLimit(1)
                }
                .padding(.leading, 10)
                .padding(.trailing, 12)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Connection status: \(compactConnectionLabel)")
        }
        .background(
            Capsule()
                .fill(Color.white.opacity(0.055))
                .frame(height: 30)
        )
        .overlay(
            Capsule()
                .strokeBorder(Color.white.opacity(0.08), lineWidth: 0.75)
                .frame(height: 30)
        )
        .frame(maxWidth: .infinity, alignment: .leading)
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
            showSettings = true
        } else if case .connected = appState.connectionStatus {
            return
        } else {
            Task { await appState.connectIfPaired() }
        }
    }

    // MARK: - Inline Banners

    @ViewBuilder
    private var inlineAlertBanner: some View {
        if let keychainError = appState.keychainError {
            bannerRow(text: keychainError, tint: Palette.urgentCoral, icon: "exclamationmark.triangle.fill")
                .padding(.horizontal, 16)
                .padding(.top, 8)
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
        .buttonStyle(.plain)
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

    private var transcriptArea: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if voiceState.currentSessionTurns.isEmpty && voiceState.liveDraftText.isEmpty {
                        emptyTranscriptView
                            .padding(.top, hasActiveUrgentAlert ? 8 : 24)
                    }

                    ForEach(voiceState.currentSessionTurns) { turn in
                        if turn.role == .user {
                            Text(turn.fullText)
                                .font(.system(size: userFontSize, weight: .regular))
                                .foregroundStyle(Color.white.opacity(0.55))
                                .lineSpacing(3)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .transition(.opacity)
                                .id(turn.id)
                        } else {
                            botReplyRow(turn)
                                .id(turn.id)
                        }
                    }

                    if case .waitingForApproval = voiceState.phase, latestBotTurnId == nil {
                        openInT3Pill(prominent: true)
                    }

                    if !voiceState.liveDraftText.isEmpty {
                        Text(voiceState.liveDraftText)
                            .font(.system(size: draftFontSize, weight: .medium))
                            .foregroundStyle(Color.white)
                            .lineSpacing(4)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.top, 4)
                            .transition(.opacity.combined(with: .move(edge: .bottom)))
                            .id("live-draft")
                    }

                    Color.clear
                        .frame(height: 28)
                        .id("transcript-bottom")
                }
                .padding(.horizontal, 22)
                .padding(.top, 24)
                .padding(.bottom, 12)
            }
            .scrollIndicators(.hidden)
            .onAppear {
                proxy.scrollTo("transcript-bottom", anchor: .bottom)
            }
            .onChange(of: voiceState.activeBot?.id) { _, _ in
                proxy.scrollTo("transcript-bottom", anchor: .bottom)
            }
            .onChange(of: voiceState.currentSessionTurns.count) { _, _ in
                withAnimation(.easeOut(duration: 0.22)) {
                    proxy.scrollTo("transcript-bottom", anchor: .bottom)
                }
            }
            .onChange(of: voiceState.liveDraftText) { _, _ in
                proxy.scrollTo("transcript-bottom", anchor: .bottom)
            }
        }
    }

    private var emptyTranscriptView: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let bot = voiceState.activeBot {
                Text(bot.name)
                    .font(.system(size: emptyTitleFontSize, weight: .regular, design: .serif))
                    .foregroundStyle(Color.white.opacity(0.92))
                Text(emptyTranscriptSubtitle)
                    .font(.system(size: 15, weight: .regular))
                    .foregroundStyle(Color.white.opacity(0.42))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var emptyTranscriptSubtitle: String {
        switch voiceState.phase {
        case .listening:
            return "Listening — speak naturally"
        case .working:
            return "Working on your request…"
        case .queued:
            return "Queued behind an active run…"
        case .waitingForApproval:
            return "Waiting for your approval in T3"
        case .offline:
            return "Connection unavailable"
        default:
            return "Tap the orb below to start talking"
        }
    }

    private func botReplyRow(_ turn: VoiceTurn) -> some View {
        let speaking = isSpeakingTurn(turn.id)
        let isLatestBotTurn = (turn.id == latestBotTurnId)
        let isApproval = {
            if case .waitingForApproval = voiceState.phase { return true }
            return false
        }()

        return VStack(alignment: .leading, spacing: 6) {
            Button {
                appState.replayTurn(id: turn.id)
            } label: {
                Text(turn.fullText)
                    .font(.system(size: replyFontSize, weight: .regular, design: .serif))
                    .foregroundStyle(Color.white.opacity(0.96))
                    .lineSpacing(6)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Tap to replay this reply aloud")

            if !speaking || isLatestBotTurn || isApproval {
                HStack(spacing: 12) {
                    if !speaking {
                        Button {
                            appState.replayTurn(id: turn.id)
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "play.circle")
                                    .font(.system(size: 13, weight: .semibold))
                                Text("Tap to replay")
                                    .font(.caption.weight(.medium))
                            }
                            .foregroundStyle(Color.white.opacity(0.46))
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }

                    if isLatestBotTurn || isApproval {
                        openInT3Pill(prominent: isApproval)
                    }

                    Spacer(minLength: 0)
                }
            }
        }
    }

    private func openInT3Pill(prominent: Bool) -> some View {
        Button {
            appState.openInT3()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "arrow.up.forward.app")
                    .font(.system(size: 12, weight: .semibold))
                Text("Open in T3")
                    .font(.caption.weight(.semibold))
            }
            .foregroundStyle(prominent ? Color.black : Color.white.opacity(0.84))
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(
                prominent ? Palette.approvalAmber : Color.white.opacity(0.10),
                in: Capsule()
            )
            .overlay(
                Capsule()
                    .strokeBorder(
                        prominent ? Palette.approvalAmber.opacity(0.95) : Color.white.opacity(0.14),
                        lineWidth: 0.75
                    )
            )
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Bottom Giant Single Tap Zone (Orb)

    private func orbZone(height: CGFloat, compact: Bool) -> some View {
        let canvasSide: CGFloat = compact ? 204 : 272
        let baseRadius: CGFloat = compact ? 62 : 84
        let symbolSize: CGFloat = compact ? 30 : 38

        return VStack(spacing: compact ? 8 : 14) {
            Spacer(minLength: 4)

            TimelineView(.animation(paused: isOrbPaused)) { context in
                let elapsedTime: TimeInterval = (frozenCaptureDate ?? context.date).timeIntervalSinceReferenceDate

                ZStack {
                    VoiceOrbCanvas(
                        phase: voiceState.phase,
                        accent: activeAccent,
                        baseRadius: baseRadius,
                        time: elapsedTime
                    )
                    .frame(width: canvasSide, height: canvasSide)

                    Image(systemName: orbSymbolName)
                        .font(.system(size: symbolSize, weight: .medium))
                        .foregroundStyle(orbSymbolColor)
                }
            }

            VStack(spacing: 4) {
                orbStateLabelView

                if let subhint = orbSubhint {
                    Text(subhint)
                        .font(.caption)
                        .foregroundStyle(Color.white.opacity(0.44))
                        .multilineTextAlignment(.center)
                }
            }
            .padding(.horizontal, 24)

            Spacer(minLength: compact ? 6 : 12)
        }
        .frame(maxWidth: .infinity)
        .frame(height: height)
        .contentShape(Rectangle())
        .onTapGesture {
            appState.tapOrb()
        }
        .onLongPressGesture(minimumDuration: 0.6) {
            appState.longPressOrb()
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(formattedOrbLabel)
        .accessibilityAddTraits(.isButton)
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

    private var orbSubhint: String? {
        switch voiceState.phase {
        case .idle:
            return nil
        case .listening(let hasDraft):
            return hasDraft ? "Tap to send · Hold to pause" : "Tap to stop"
        case .holding:
            return "Tap to send · Hold to pause"
        case .grace:
            return "Sending…"
        case .working, .queued:
            return "Tap to add follow-up"
        case .waitingForApproval:
            return "Tap to open in T3"
        case .speaking:
            return "Tap to interrupt · Hold to stop"
        case .paused(let hasDraft, _):
            if voiceState.canUndoDiscard {
                return "Tap orb to restore draft"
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
            return hasDraft ? "arrow.up" : "waveform"
        case .holding, .grace:
            return "arrow.up"
        case .working:
            return "ellipsis"
        case .queued:
            return "clock"
        case .waitingForApproval:
            return "arrow.up.forward.app"
        case .speaking:
            return "speaker.wave.2.fill"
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

// MARK: - Background Busy Pill Pulse Dot

private struct BusyPillPulseDot: View {
    let color: Color
    let paused: Bool
    let frozenDate: Date?

    var body: some View {
        TimelineView(.animation(minimumInterval: 0.12, paused: paused)) { context in
            let t = (frozenDate ?? context.date).timeIntervalSinceReferenceDate
            let pulse = 0.45 + 0.55 * (0.5 + 0.5 * sin(t * 3.4))
            ZStack {
                Circle()
                    .strokeBorder(color.opacity(pulse * 0.7), lineWidth: 1.2)
                    .frame(width: 9, height: 9)
                Circle()
                    .fill(color.opacity(0.65 + pulse * 0.35))
                    .frame(width: 4.5, height: 4.5)
            }
        }
    }
}

// MARK: - OLED Voice Orb Canvas

private struct VoiceOrbCanvas: View {
    private static let approvalAmber = Color(red: 0.984, green: 0.749, blue: 0.141) // #FBBF24
    private static let offlineSlate = Color(red: 0.557, green: 0.557, blue: 0.576) // #8E8E93

    let phase: VoicePhase
    let accent: Color
    let baseRadius: CGFloat
    let time: TimeInterval

    var body: some View {
        Canvas { context, size in
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            let scale = baseRadius / 84.0
            let glowMax = min(size.width, size.height) * 0.49

            switch phase {
            case .idle:
                drawGlow(context: &context, center: center, color: accent, innerOpacity: 0.34, outerRadius: glowMax * 0.88)
                drawRing(context: &context, center: center, radius: baseRadius, color: accent.opacity(0.70), lineWidth: 2.0)
                drawRing(context: &context, center: center, radius: baseRadius + 16 * scale, color: accent.opacity(0.18), lineWidth: 1.1)

            case .listening(let hasDraft):
                let breath = 0.5 + 0.5 * sin(time * 2.6)
                let haloRadius = min(glowMax, baseRadius + (38 + CGFloat(breath) * 14) * scale)
                drawGlow(context: &context, center: center, color: accent, innerOpacity: hasDraft ? 0.76 : 0.66, outerRadius: haloRadius)
                drawRing(context: &context, center: center, radius: baseRadius + CGFloat(breath) * 6 * scale, color: accent.opacity(0.92), lineWidth: 2.4)
                drawRing(context: &context, center: center, radius: baseRadius + (18 + CGFloat(breath) * 10) * scale, color: accent.opacity(0.32), lineWidth: 1.3)

            case .holding:
                // Keep the active bot's own accent color (calm steady double-ring glow, zero muddy orange).
                let steady = 0.5 + 0.5 * sin(time * 1.1)
                drawGlow(context: &context, center: center, color: accent, innerOpacity: 0.52 + steady * 0.12, outerRadius: min(glowMax, baseRadius + 40 * scale))
                drawRing(context: &context, center: center, radius: baseRadius, color: accent.opacity(0.92), lineWidth: 2.4)
                drawRing(context: &context, center: center, radius: baseRadius + 15 * scale, color: accent.opacity(0.45), lineWidth: 1.4)

            case .grace:
                let pulse = 0.5 + 0.5 * sin(time * 6.0)
                drawGlow(context: &context, center: center, color: accent, innerOpacity: 0.86, outerRadius: min(glowMax, baseRadius + 34 * scale))
                drawRing(context: &context, center: center, radius: baseRadius - 2 + CGFloat(pulse) * 3, color: Color.white.opacity(0.94), lineWidth: 2.8)
                drawRing(context: &context, center: center, radius: baseRadius + 12 * scale, color: accent.opacity(0.68), lineWidth: 1.6)

            case .working:
                let orbitAngle = time * 1.45
                let pulse = 0.5 + 0.5 * sin(time * 2.0)
                drawGlow(context: &context, center: center, color: accent, innerOpacity: 0.42 + pulse * 0.14, outerRadius: min(glowMax, baseRadius + 38 * scale))
                drawRing(context: &context, center: center, radius: baseRadius, color: accent.opacity(0.30), lineWidth: 1.6)
                drawOrbitalArc(
                    context: &context,
                    center: center,
                    radius: baseRadius + 12 * scale,
                    startAngle: orbitAngle,
                    sweep: .pi * 0.65,
                    color: accent
                )

            case .queued:
                let orbitAngle = time * 0.75
                drawGlow(context: &context, center: center, color: accent, innerOpacity: 0.34, outerRadius: min(glowMax, baseRadius + 36 * scale))
                drawRing(context: &context, center: center, radius: baseRadius, color: accent.opacity(0.32), lineWidth: 1.5)
                drawRing(context: &context, center: center, radius: baseRadius + 15 * scale, color: accent.opacity(0.22), lineWidth: 1.1)
                drawOrbitalArc(
                    context: &context,
                    center: center,
                    radius: baseRadius + 15 * scale,
                    startAngle: orbitAngle,
                    sweep: .pi * 0.42,
                    color: accent.opacity(0.84)
                )

            case .waitingForApproval:
                let beacon = 0.5 + 0.5 * sin(time * 2.4)
                let amber = Self.approvalAmber
                drawGlow(context: &context, center: center, color: amber, innerOpacity: 0.52 + beacon * 0.20, outerRadius: min(glowMax, baseRadius + 42 * scale))
                drawRing(context: &context, center: center, radius: baseRadius, color: amber.opacity(0.95), lineWidth: 2.6)
                drawRing(context: &context, center: center, radius: baseRadius + (15 + CGFloat(beacon) * 8) * scale, color: amber.opacity(0.46), lineWidth: 1.5)

            case .speaking:
                drawGlow(context: &context, center: center, color: accent, innerOpacity: 0.70, outerRadius: min(glowMax, baseRadius + 44 * scale))
                drawRing(context: &context, center: center, radius: baseRadius, color: accent.opacity(0.92), lineWidth: 2.4)
                for waveIndex in 0..<3 {
                    let phaseOffset = (time * 0.72 + Double(waveIndex) / 3.0).truncatingRemainder(dividingBy: 1.0)
                    let radius = baseRadius + (8 + CGFloat(phaseOffset) * 44) * scale
                    let opacity = max(0, (1.0 - phaseOffset) * 0.62)
                    drawRing(
                        context: &context,
                        center: center,
                        radius: radius,
                        color: accent.opacity(opacity),
                        lineWidth: 2.0 - CGFloat(phaseOffset) * 0.9
                    )
                }

            case .paused:
                drawGlow(context: &context, center: center, color: accent, innerOpacity: 0.20, outerRadius: min(glowMax, baseRadius + 28 * scale))
                drawDashedRing(
                    context: &context,
                    center: center,
                    radius: baseRadius,
                    color: Color.white.opacity(0.46),
                    lineWidth: 1.8,
                    dash: [8, 8]
                )

            case .offline:
                let slate = Self.offlineSlate
                drawGlow(context: &context, center: center, color: slate, innerOpacity: 0.22, outerRadius: min(glowMax, baseRadius + 28 * scale))
                drawDashedRing(
                    context: &context,
                    center: center,
                    radius: baseRadius,
                    color: slate.opacity(0.65),
                    lineWidth: 1.8,
                    dash: [6, 8]
                )
            }
        }
    }

    private func drawGlow(
        context: inout GraphicsContext,
        center: CGPoint,
        color: Color,
        innerOpacity: Double,
        outerRadius: CGFloat
    ) {
        let rect = CGRect(
            x: center.x - outerRadius,
            y: center.y - outerRadius,
            width: outerRadius * 2,
            height: outerRadius * 2
        )
        let gradient = Gradient(stops: [
            .init(color: color.opacity(innerOpacity), location: 0.0),
            .init(color: color.opacity(innerOpacity * 0.30), location: 0.55),
            .init(color: .clear, location: 1.0),
        ])
        context.fill(
            Path(ellipseIn: rect),
            with: .radialGradient(gradient, center: center, startRadius: 8, endRadius: outerRadius)
        )
    }

    private func drawRing(
        context: inout GraphicsContext,
        center: CGPoint,
        radius: CGFloat,
        color: Color,
        lineWidth: CGFloat
    ) {
        let rect = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
        context.stroke(Path(ellipseIn: rect), with: .color(color), lineWidth: lineWidth)
    }

    private func drawDashedRing(
        context: inout GraphicsContext,
        center: CGPoint,
        radius: CGFloat,
        color: Color,
        lineWidth: CGFloat,
        dash: [CGFloat]
    ) {
        let rect = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
        context.stroke(
            Path(ellipseIn: rect),
            with: .color(color),
            style: StrokeStyle(lineWidth: lineWidth, lineCap: .round, dash: dash)
        )
    }

    private func drawOrbitalArc(
        context: inout GraphicsContext,
        center: CGPoint,
        radius: CGFloat,
        startAngle: Double,
        sweep: Double,
        color: Color
    ) {
        var arc = Path()
        arc.addArc(
            center: center,
            radius: radius,
            startAngle: .radians(startAngle),
            endAngle: .radians(startAngle + sweep),
            clockwise: false
        )
        context.stroke(
            arc,
            with: .color(color.opacity(0.92)),
            style: StrokeStyle(lineWidth: 2.8, lineCap: .round)
        )

        let headAngle = startAngle + sweep
        let dotCenter = CGPoint(
            x: center.x + CGFloat(cos(headAngle)) * radius,
            y: center.y + CGFloat(sin(headAngle)) * radius
        )
        let dotRect = CGRect(x: dotCenter.x - 4.5, y: dotCenter.y - 4.5, width: 9, height: 9)
        context.fill(Path(ellipseIn: dotRect), with: .color(Color.white.opacity(0.96)))
    }
}

// MARK: - Overflow Controls Sheet (`⋯`)

struct VoiceControlsSheet: View {
    @Bindable var appState: AppState
    let overflowBotPills: [BotPillState]
    let onOpenSettings: () -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if !overflowBotPills.isEmpty {
                    Section("More Bots") {
                        ForEach(overflowBotPills) { pill in
                            Button {
                                appState.selectBot(pill.bot)
                                dismiss()
                            } label: {
                                HStack(spacing: 12) {
                                    Circle()
                                        .fill(Color(hex: pill.bot.accentHex))
                                        .frame(width: 10, height: 10)
                                    Text(pill.bot.name)
                                        .font(.body.weight(pill.isSelected ? .semibold : .regular))
                                        .foregroundStyle(.white)
                                    Spacer()
                                    if pill.isBusy {
                                        Text("Working")
                                            .font(.caption.weight(.medium))
                                            .foregroundStyle(Color(hex: pill.bot.accentHex))
                                    } else if pill.hasUnreadReply {
                                        HStack(spacing: 5) {
                                            Text("Unread")
                                                .font(.caption.weight(.medium))
                                                .foregroundStyle(Color.white.opacity(0.55))
                                            Circle()
                                                .fill(Color.white)
                                                .frame(width: 6, height: 6)
                                        }
                                    } else if pill.hasParkedDraft {
                                        HStack(spacing: 5) {
                                            Text("Draft kept")
                                                .font(.caption.weight(.medium))
                                                .foregroundStyle(Color.white.opacity(0.55))
                                            Image(systemName: "pencil")
                                                .font(.system(size: 11, weight: .bold))
                                                .foregroundStyle(Color.white.opacity(0.84))
                                        }
                                    }
                                    if pill.isSelected {
                                        Image(systemName: "checkmark")
                                            .font(.footnote.weight(.semibold))
                                            .foregroundStyle(Color(hex: pill.bot.accentHex))
                                    }
                                }
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                            }
                        }
                    }
                }

                Section {
                    Picker(
                        "Audio Route",
                        selection: Binding(
                            get: { appState.audioRoutePreference },
                            set: { appState.selectAudioRoute($0) }
                        )
                    ) {
                        ForEach(AudioRoutePreference.allCases) { route in
                            Text(route.displayName).tag(route)
                        }
                    }
                    .pickerStyle(.segmented)
                    .listRowBackground(Color.white.opacity(0.06))

                    HStack(spacing: 8) {
                        Image(systemName: appState.audioRoutePreference.symbolName)
                            .foregroundStyle(.secondary)
                        Text("Active: \(appState.activeRouteDescription)")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("Audio Route")
                }

                Section {
                    Toggle(
                        isOn: Binding(
                            get: { appState.voiceBargeInEnabled },
                            set: { appState.setVoiceBargeInEnabled($0) }
                        )
                    ) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Voice Barge-in")
                            Text("Interrupt bot by speaking · Turn off if road noise false-triggers")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    Text("Interruption")
                }

                Section {
                    Button {
                        onOpenSettings()
                    } label: {
                        Label("Open Full Settings", systemImage: "gearshape")
                            .foregroundStyle(.white)
                            .frame(minHeight: 44)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(Color(white: 0.08))
            .navigationTitle("Voice Controls")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}

extension AudioRoutePreference {
    var symbolName: String {
        switch self {
        case .phone:
            return "iphone"
        case .car:
            return "car.fill"
        case .airpods:
            return "airpodspro"
        }
    }
}
