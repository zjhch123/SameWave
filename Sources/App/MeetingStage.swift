import SwiftUI

enum FloatingSubtitleWorkspaceMode: Equatable {
    case activeOrDraft
    case ended(UUID)
    case empty

    init(selectedRecord: MeetingRecord?, workspaceRecord: MeetingRecord?, isRunning: Bool) {
        if let selectedRecord, !isRunning {
            self = .ended(selectedRecord.id)
        } else if selectedRecord == nil && workspaceRecord == nil && !isRunning {
            self = .empty
        } else {
            self = .activeOrDraft
        }
    }
}

func shouldAutoHideFloatingSubtitles(
    from oldMode: FloatingSubtitleWorkspaceMode,
    to newMode: FloatingSubtitleWorkspaceMode
) -> Bool {
    guard newMode != oldMode else { return false }
    switch newMode {
    case .ended, .empty:
        return true
    case .activeOrDraft:
        return false
    }
}

struct MeetingStage: View {
    let coordinator: CaptureCoordinator
    @Binding var sidebarOpen: Bool
    @Binding var inspectorOpen: Bool
    @Binding var selectedRecord: MeetingRecord?
    @State private var dismissedRefinementErrorRecordID: UUID?
    @Environment(AISettings.self) private var aiSettings
    @Environment(FloatingSubtitlePanelController.self) private var floatingSubtitles: FloatingSubtitlePanelController?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var searchState: TranscriptSearchState { coordinator.uiState.transcriptSearch }

    private var floatingSubtitleWorkspaceMode: FloatingSubtitleWorkspaceMode {
        FloatingSubtitleWorkspaceMode(
            selectedRecord: selectedRecord,
            workspaceRecord: coordinator.workspaceRecord,
            isRunning: coordinator.isRunning
        )
    }

    private var canShowTranscriptSearch: Bool {
        if let record = selectedRecord { return !record.lines.isEmpty }
        if coordinator.workspaceRecord?.meetingStatus == .draft { return false }
        return coordinator.store.hasContent
    }

    private var showsFloatingDock: Bool {
        selectedRecord != nil || coordinator.workspaceRecord != nil
    }

    var body: some View {
        VStack(spacing: 0) {
            StageHeader(
                coordinator: coordinator,
                sidebarOpen: $sidebarOpen,
                inspectorOpen: $inspectorOpen,
                selectedRecord: $selectedRecord
            )
            .frame(height: 48)
            .background(SameWaveColors.canvas)
            .overlay(alignment: .bottom) {
                Rectangle().fill(SameWaveColors.borderSubtle).frame(height: 1)
            }
            .zIndex(1)

            if let record = selectedRecord,
               let refinement = coordinator.refinements[record.id],
               let message = refinement.errorMessage ?? refinement.titleErrorMessage,
               dismissedRefinementErrorRecordID != record.id {
                refinementErrorBanner(record: record, message: message, refinement: refinement)
            }

            if coordinator.uiState.isTranscriptSearchPresented && canShowTranscriptSearch {
                TranscriptSearchBar(search: searchState) {
                    coordinator.uiState.closeTranscriptSearch()
                    searchState.reset()
                }
                .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
            }

            if let record = selectedRecord {
                ZStack(alignment: .bottom) {
                    HistoryDetailView(
                        record: record,
                        showRefined: coordinator.uiState.showEndedRefined && record.hasRefinement,
                        paragraphConfig: coordinator.engineSettings.paragraphConfig,
                        searchState: coordinator.uiState.isTranscriptSearchPresented ? searchState : nil,
                        onNewMeeting: { Task { await coordinator.startNewMeeting() } },
                        onDeleteMeeting: { coordinator.requestDelete(record) }
                    )
                    .id(record.id)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                    EndedMeetingDock(
                        coordinator: coordinator,
                        record: record,
                        canSearchTranscript: canShowTranscriptSearch
                    )
                    .padding(.bottom, 22)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if coordinator.workspaceRecord == nil {
                noMeetingsEmptyState
            } else {
                VStack(spacing: 0) {
                    if !coordinator.modelManager.allRequiredModelsReady {
                        MissingModelsBanner(modelManager: coordinator.modelManager)
                    }
                    Group {
                        if let record = coordinator.workspaceRecord,
                           record.meetingStatus == .draft, let history = coordinator.history {
                            MeetingPreparationView(
                                record: record,
                                history: history,
                                editor: coordinator.vocabularyEditor(for: record, settings: aiSettings),
                                undoCenter: coordinator.undoCenter,
                                onTitleSaved: {
                                    if record.id == coordinator.activeRecordID {
                                        coordinator.pushLiveTopicUpdate()
                                    }
                                }
                            )
                            .id(record.id)
                        } else {
                            CaptionsView(
                                store: coordinator.store,
                                isListening: coordinator.isRunning,
                                statusMessage: coordinator.statusMessage,
                                hideSourceEcho: !coordinator.translateToChinese,
                                preferRefined: coordinator.prefersRefinedInLiveDisplay,
                                audioSource: coordinator.audioSource,
                                canSwitchAudioSource: coordinator.canSwitchAudioSource,
                                onSelectAudioSource: { mode in
                                    Task { await coordinator.setAudioSource(mode) }
                                },
                                searchState: coordinator.uiState.isTranscriptSearchPresented ? searchState : nil
                            )
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    MeetingControlDock(coordinator: coordinator)
                        .padding(.top, 10)
                        .padding(.bottom, 22)
                        .frame(maxWidth: .infinity)
                }
            }
        }
        .overlay(alignment: .bottom) {
            UndoToastView(center: coordinator.undoCenter)
                .padding(.horizontal, 16)
                .padding(.bottom, showsFloatingDock ? 84 : 22)
                .allowsHitTesting(coordinator.undoCenter.currentToast != nil)
        }
        .background(SameWaveColors.canvas)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: coordinator.uiState.isTranscriptSearchPresented)
        .sheet(isPresented: Binding(
            get: { coordinator.uiState.isMeetingSetupPresented },
            set: { coordinator.uiState.isMeetingSetupPresented = $0 }
        )) {
            if let record = coordinator.workspaceRecord, let history = coordinator.history {
                MeetingPreparationView(
                    record: record,
                    history: history,
                    editor: coordinator.vocabularyEditor(for: record, settings: aiSettings),
                    onTitleSaved: {
                        if record.id == coordinator.activeRecordID {
                            coordinator.pushLiveTopicUpdate()
                        }
                    },
                    onDone: { coordinator.uiState.isMeetingSetupPresented = false }
                )
                .id(record.id)
                .frame(width: 620, height: 640)
                .modifier(SettingsSheet())
            }
        }
        .onChange(of: coordinator.selectedRecordID) { _, _ in
            dismissedRefinementErrorRecordID = nil
            coordinator.uiState.isMeetingSetupPresented = false
            searchState.reset()
            coordinator.uiState.closeTranscriptSearch()
        }
        .onChange(of: selectedRecord?.id) { _, _ in coordinator.uiState.showEndedRefined = true }
        .onChange(of: selectedRecord?.refinedAt) { _, _ in coordinator.uiState.showEndedRefined = true }
        .onChange(of: coordinator.uiState.isTranscriptSearchPresented) { _, open in
            if !open { searchState.reset() }
        }
        .onChange(of: floatingSubtitleWorkspaceMode) { oldMode, newMode in
            if shouldAutoHideFloatingSubtitles(from: oldMode, to: newMode),
               let floatingSubtitles,
               floatingSubtitles.isVisible {
                floatingSubtitles.hide()
            }
        }
    }

    private func refinementErrorBanner(
        record: MeetingRecord,
        message: String,
        refinement: MeetingRefinementController
    ) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12.5))
                .foregroundStyle(SameWaveColors.danger)
            Text(message)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(SameWaveColors.primaryText)
                .lineLimit(2)
            Spacer(minLength: 8)
            if aiSettings.isAvailable {
                Button("Retry") {
                    dismissedRefinementErrorRecordID = nil
                    let hasUnrefined = record.lines.contains { $0.refinedSource == nil && !$0.sourceText.trimmed.isEmpty }
                    refinement.start(forceAll: record.hasRefinement && !hasUnrefined)
                }
                .controlSize(.small)
                .buttonStyle(.bordered)
                .accessibilityIdentifier("stage.refinementRetryButton")
            }
            Button {
                dismissedRefinementErrorRecordID = record.id
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(SameWaveColors.secondaryText)
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(String(localized: "Dismiss"))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(SameWaveColors.danger.opacity(0.08))
        .overlay(alignment: .bottom) {
            Rectangle().fill(SameWaveColors.danger.opacity(0.20)).frame(height: 1)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("stage.refinementErrorBanner")
    }

    private var noMeetingsEmptyState: some View {
        VStack(spacing: 14) {
            Spacer()
            ZStack {
                Circle()
                    .fill(SameWaveColors.subtlePillFill)
                    .frame(width: 60, height: 60)
                Image(systemName: "waveform.and.mic")
                    .font(.system(size: 24, weight: .medium))
                    .foregroundStyle(SameWaveColors.accent)
            }
            Text("No Meetings")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(SameWaveColors.primaryText)
            Text("Start a new meeting to capture live captions.")
                .font(.system(size: 13))
                .foregroundStyle(SameWaveColors.secondaryText)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 340)
            Button {
                Task { await coordinator.startNewMeeting() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "plus")
                        .font(.system(size: 12, weight: .semibold))
                    Text("New Meeting")
                        .font(.system(size: 13, weight: .semibold))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(Capsule().fill(SameWaveColors.accent))
            }
            .buttonStyle(.plain)
            .help(String(localized: "New Meeting"))
            .padding(.top, 4)
            .accessibilityIdentifier("stage.emptyNewMeetingButton")
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct StageHeader: View {
    let coordinator: CaptureCoordinator
    @Binding var sidebarOpen: Bool
    @Binding var inspectorOpen: Bool
    @Binding var selectedRecord: MeetingRecord?
    @Environment(SettingsNavigation.self) private var settingsNavigation

    var body: some View {
        HStack(spacing: 4) {
            if !sidebarOpen { Color.clear.frame(width: 64) }
            StageIconButton(
                systemName: "sidebar.left",
                label: String(localized: "Toggle Sidebar"),
                help: String(localized: "Toggle Sidebar")
            ) {
                sidebarOpen.toggle()
            }
            .accessibilityIdentifier("stage.sidebarToggle")

            if let record = selectedRecord {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 7) {
                        Text(record.displayTitle)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(SameWaveColors.primaryText)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .help(record.displayTitle)
                        statusPill(String(localized: "Ended"), color: SameWaveColors.tertiaryText)
                            .fixedSize()
                    }
                    Text(record.displayMetaText)
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(SameWaveColors.tertiaryText)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(record.displayMetaText)
                }
                .layoutPriority(1)
                .frame(minWidth: 130, maxWidth: .infinity, alignment: .leading)
                .padding(.leading, 8)
                .padding(.trailing, 8)
            } else if let record = coordinator.workspaceRecord {
                HStack(spacing: 8) {
                    if record.hasTitle {
                        Text(record.displayTitle)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(SameWaveColors.primaryText)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    sessionStatusPill(for: record)
                        .fixedSize()
                }
                .layoutPriority(1)
                .padding(.leading, 8)

                Spacer(minLength: 8)

                if coordinator.isRunning || !coordinator.statusMessage.isEmpty {
                    liveStatus
                }

                Spacer(minLength: 8)
            } else {
                Spacer()
                if !coordinator.statusMessage.isEmpty { liveStatus }
                Spacer()
            }

            HStack(spacing: 4) {
                StageIconButton(
                    systemName: "gearshape",
                    label: String(localized: "Settings"),
                    help: String(localized: "Settings")
                ) {
                    settingsNavigation.openSettings()
                }
                .accessibilityIdentifier("Settings")

                StageIconButton(
                    systemName: "sidebar.right",
                    label: String(localized: "Toggle AI Insights"),
                    help: String(localized: "Toggle AI Insights")
                ) {
                    inspectorOpen.toggle()
                }
                .accessibilityIdentifier("stage.inspectorToggle")
            }
        }
        .padding(.horizontal, 14)
    }

    @ViewBuilder
    private func sessionStatusPill(for record: MeetingRecord) -> some View {
        if coordinator.sessionState == .recording {
            HStack(spacing: 5) {
                RecordingDot()
                Text("Recording")
                    .font(.system(size: 10.5, weight: .semibold))
            }
            .foregroundStyle(SameWaveColors.danger)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Capsule().fill(SameWaveColors.danger.opacity(0.12)))
        } else if coordinator.isPaused {
            statusPill(String(localized: "Paused"), color: SameWaveColors.warning)
        } else if record.meetingStatus == .draft {
            statusPill(String(localized: "Draft"), color: SameWaveColors.accent)
        }
    }

    private func statusPill(_ title: String, color: Color) -> some View {
        Text(title)
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 7)
            .padding(.vertical, 2.5)
            .background(Capsule().fill(color.opacity(0.12)))
    }

    private var displayedStatusMessage: String {
        let message = coordinator.statusMessage
        if coordinator.isPaused && message == String(localized: "Paused") {
            return ""
        }
        return message
    }

    private var liveStatus: some View {
        let message = displayedStatusMessage
        return HStack(spacing: 8) {
            if coordinator.isRunning {
                MeetingTimer(coordinator: coordinator)
            }
            if coordinator.isRunning && !message.isEmpty {
                Circle()
                    .fill(SameWaveColors.borderStrong)
                    .frame(width: 3, height: 3)
            }
            if !message.isEmpty {
                Text(message)
                    .font(.system(size: 11.5))
                    .foregroundStyle(SameWaveColors.secondaryText)
                    .lineLimit(1)
                    .help(message)
            }
        }
    }
}

private struct StageIconButton: View {
    let systemName: String
    let label: String
    let help: String
    var active: Bool = false
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(active ? SameWaveColors.accent : SameWaveColors.secondaryText)
                .frame(width: 28, height: 28)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(
                            active ? SameWaveColors.accent.opacity(0.11)
                            : (isHovered ? SameWaveColors.hoverFill : .clear)
                        )
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(help)
        .accessibilityLabel(label)
    }
}

private struct DockActionIconButton: View {
    let systemName: String
    let label: String
    let help: String
    var active: Bool = false
    var isBusy: Bool = false
    var isFailed: Bool = false
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Group {
                if isBusy {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: systemName)
                        .font(.system(size: 13.5, weight: .medium))
                }
            }
            .foregroundStyle(
                isFailed ? SameWaveColors.danger
                : (active ? SameWaveColors.accent : SameWaveColors.secondaryText)
            )
            .frame(width: 30, height: 30)
            .background(
                Circle().fill(
                    isFailed ? SameWaveColors.danger.opacity(0.12)
                    : (active ? SameWaveColors.accent.opacity(0.14)
                       : (isHovered ? SameWaveColors.hoverFill : .clear))
                )
            )
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(help)
        .accessibilityLabel(label)
    }
}

private struct DockUnlockFloatingSubtitlesButton: View {
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "lock.open.fill")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(SameWaveColors.warning)
                .frame(width: 30, height: 30)
                .background(
                    Circle().fill(SameWaveColors.warning.opacity(isHovered ? 0.24 : 0.16))
                )
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(String(localized: "Unlock Floating Subtitles"))
        .accessibilityLabel(String(localized: "Unlock Floating Subtitles"))
    }
}

private struct FloatingDockChrome<S: InsettableShape>: ViewModifier {
    let shape: S
    var horizontalPadding: CGFloat = 8

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, horizontalPadding)
            .padding(.vertical, 6)
            .background(.regularMaterial, in: shape)
            .overlay(
                shape
                    .strokeBorder(
                        LinearGradient(
                            colors: [SameWaveColors.dockHighlightTop, SameWaveColors.dockHighlightBottom],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 1
                    )
            )
            .shadow(color: SameWaveColors.dockShadow, radius: 18, y: 8)
    }
}

struct EndedMeetingDock: View {
    let coordinator: CaptureCoordinator
    let record: MeetingRecord
    let canSearchTranscript: Bool
    @Environment(AISettings.self) private var aiSettings
    @Environment(SettingsNavigation.self) private var settingsNavigation
    @Environment(FloatingSubtitlePanelController.self) private var floatingSubtitles: FloatingSubtitlePanelController?

    private var refinement: MeetingRefinementController? {
        coordinator.refinements[record.id]
    }

    private var showsRefinedPicker: Bool {
        record.hasRefinement || refinement?.isRefining == true
    }

    private var hasMultipleControls: Bool {
        showsRefinedPicker || !record.lines.isEmpty || floatingSubtitles?.isVisible == true
    }

    var body: some View {
        HStack(spacing: 4) {
            if showsRefinedPicker {
                Picker("", selection: Binding(
                    get: { coordinator.uiState.showEndedRefined },
                    set: { coordinator.uiState.showEndedRefined = $0 }
                )) {
                    Text("Refined").tag(true)
                    Text("Original").tag(false)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .disabled(!record.hasRefinement)
                .accessibilityIdentifier("stage.endedRefinedPicker")

                dockDivider
            }

            if aiSettings.isEnabled && !record.lines.isEmpty {
                refineButton
            }

            if canSearchTranscript {
                DockActionIconButton(
                    systemName: "magnifyingglass",
                    label: String(localized: "Find in Transcript"),
                    help: String(localized: "Find in Transcript"),
                    active: coordinator.uiState.isTranscriptSearchPresented
                ) {
                    coordinator.uiState.isTranscriptSearchPresented.toggle()
                }
                .accessibilityIdentifier("stage.findButton")
            }

            DockActionIconButton(
                systemName: "slider.horizontal.3",
                label: String(localized: "Setup"),
                help: String(localized: "Meeting Setup")
            ) {
                coordinator.uiState.isMeetingSetupPresented = true
            }
            .accessibilityIdentifier("stage.setupButton")

            if !record.lines.isEmpty {
                DockActionIconButton(
                    systemName: "square.and.arrow.up",
                    label: String(localized: "Export"),
                    help: String(localized: "Export Meeting")
                ) {
                    TranscriptExporter.exportRecord(record)
                }
                .accessibilityIdentifier("stage.exportButton")
            }

            if let floatingSubtitles, floatingSubtitles.isVisible {
                dockDivider

                DockActionIconButton(
                    systemName: "pip.fill",
                    label: String(localized: "Hide Floating Subtitles"),
                    help: String(localized: "Hide Floating Subtitles"),
                    active: true
                ) {
                    floatingSubtitles.hide()
                }
                .accessibilityIdentifier("stage.endedFloatingSubtitles")

                if floatingSubtitles.settings.overlayClickThrough {
                    DockUnlockFloatingSubtitlesButton {
                        floatingSubtitles.setClickThrough(false)
                    }
                    .accessibilityIdentifier("stage.endedUnlockFloatingSubtitles")
                }
            }
        }
        .fixedSize()
        .modifier(FloatingDockChrome(shape: Capsule(), horizontalPadding: hasMultipleControls ? 8 : 6))
        .padding(.horizontal, 12)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("stage.endedDock")
    }

    private var refineButton: some View {
        let configured = aiSettings.isAvailable
        let state = refinement?.refiner.state ?? .idle
        let busy = refinement?.isRefining == true
        let failed = refinement?.errorMessage != nil
        let hasUnrefinedLines = record.lines.contains {
            $0.refinedSource == nil && !$0.sourceText.trimmed.isEmpty
        }
        let accessibilityTitle: String = switch state {
        case .refining(let done, let total): String(localized: "Refining \(done)/\(total)")
        case .error: String(localized: "Refinement Failed — Retry")
        case .idle:
            if failed { String(localized: "Refinement Failed — Retry") }
            else if !configured { aiSettings.settingsActionTitle }
            else if record.hasRefinement && !hasUnrefinedLines { String(localized: "Refine Again") }
            else { record.translateToChinese ? String(localized: "Refine Translation") : String(localized: "Refine Transcript") }
        }

        return DockActionIconButton(
            systemName: failed ? "exclamationmark.arrow.circlepath" : "wand.and.stars",
            label: accessibilityTitle,
            help: refinement?.errorMessage ?? refinement?.titleErrorMessage ?? accessibilityTitle,
            isBusy: busy,
            isFailed: failed
        ) {
            if configured {
                coordinator.refinement(for: record, settings: aiSettings)?.start(
                    forceAll: record.hasRefinement && !hasUnrefinedLines
                )
            } else {
                settingsNavigation.openAISettings()
            }
        }
        .accessibilityIdentifier("stage.refineButton")
        .disabled(busy || record.lines.isEmpty)
    }

    private var dockDivider: some View {
        Rectangle()
            .fill(SameWaveColors.borderSubtle)
            .frame(width: 1, height: 18)
            .padding(.horizontal, 4)
    }
}

private struct MissingModelsBanner: View {
    let modelManager: ModelManager
    @Environment(SettingsNavigation.self) private var settingsNavigation

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(SameWaveColors.warning.opacity(0.16))
                    .frame(width: 28, height: 28)
                Image(systemName: "arrow.down.circle.fill")
                    .font(.system(size: 14))
                    .foregroundStyle(SameWaveColors.warning)
            }
            Text("Local speech or translation models are missing. Download them in Settings to start captioning.")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(SameWaveColors.primaryText)
                .lineLimit(2)
            Spacer(minLength: 8)
            Button("Open Models Settings") {
                settingsNavigation.openModelsSettings()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(SameWaveColors.warning.opacity(0.09))
        .overlay(alignment: .bottom) {
            Rectangle().fill(SameWaveColors.warning.opacity(0.22)).frame(height: 1)
        }
    }
}

struct MeetingControlDock: View {
    let coordinator: CaptureCoordinator
    @Environment(FloatingSubtitlePanelController.self) private var floatingSubtitles: FloatingSubtitlePanelController?

    private var showsLiveSessionTools: Bool {
        coordinator.workspaceRecord?.meetingStatus != .draft
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) {
                translationControl
                divider
                captureSourceControls
                if showsLiveSessionTools {
                    divider
                    liveSessionTools
                }
                divider
                transportControls
            }
            .fixedSize()
            .modifier(FloatingDockChrome(shape: Capsule()))

            VStack(spacing: 6) {
                HStack(spacing: 6) {
                    translationControl
                    divider
                    captureSourceControls
                }
                HStack(spacing: 6) {
                    if showsLiveSessionTools {
                        liveSessionTools
                        divider
                    }
                    transportControls
                }
            }
            .fixedSize()
            .modifier(FloatingDockChrome(shape: RoundedRectangle(cornerRadius: 20, style: .continuous)))
        }
        .padding(.horizontal, 12)
        .disabled(coordinator.isTransitioning)
    }

    private var translationControl: some View {
        Button {
            coordinator.translateToChinese.toggle()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "character.bubble")
                    .font(.system(size: 12, weight: .semibold))
                Text(
                    coordinator.translateToChinese
                        ? String(localized: "Translate to Chinese")
                        : String(localized: "English Only")
                )
                .font(.system(size: 12, weight: .medium))
            }
            .foregroundStyle(coordinator.translateToChinese ? SameWaveColors.accent : SameWaveColors.secondaryText)
            .padding(.horizontal, 11)
            .frame(height: 30)
            .background(
                Capsule().fill(
                    coordinator.translateToChinese
                        ? SameWaveColors.accent.opacity(0.14)
                        : SameWaveColors.subtlePillFill
                )
            )
        }
        .buttonStyle(.plain)
        .disabled(coordinator.isRunning)
        .help(String(localized: "Toggle English to Simplified Chinese translation"))
        .accessibilityLabel(String(localized: "Translate to Chinese"))
        .accessibilityValue(coordinator.translateToChinese ? String(localized: "On") : String(localized: "Off"))
        .accessibilityIdentifier("meeting.translation")
    }

    private var captureSourceControls: some View {
        HStack(spacing: 5) {
            Menu {
                Picker("Audio Source", selection: Binding(
                    get: { coordinator.audioSource },
                    set: { mode in Task { await coordinator.setAudioSource(mode) } }
                )) {
                    ForEach(AudioSourceMode.allCases) { mode in
                        Label(mode.localizedLabel, systemImage: mode.symbolName).tag(mode)
                    }
                }
            } label: {
                Image(systemName: coordinator.audioSource.symbolName)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(SameWaveColors.secondaryText)
                    .frame(width: 30, height: 30)
                    .background(Circle().fill(SameWaveColors.subtlePillFill))
                    .contentShape(Circle())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .disabled(!coordinator.canSwitchAudioSource)
            .help(String(localized: "Audio Source: \(coordinator.audioSource.localizedLabel)"))
            .accessibilityLabel(String(localized: "Audio Source"))
            .accessibilityValue(coordinator.audioSource.localizedLabel)
            .accessibilityIdentifier("meeting.audioSource")

            if coordinator.audioSource != .system {
                dockCircleButton(
                    coordinator.captionMyMic ? "mic.fill" : "mic.slash.fill",
                    active: coordinator.captionMyMic,
                    help: coordinator.captionMyMic ? String(localized: "Mute Microphone") : String(localized: "Unmute Microphone")
                ) {
                    Task { await coordinator.setCaptionMyMic(!coordinator.captionMyMic) }
                }
                .disabled(!coordinator.canSwitchAudioSource)
                .accessibilityIdentifier("meeting.microphoneMute")
            }

            if let floatingSubtitles {
                dockCircleButton(
                    floatingSubtitles.isVisible ? "pip.fill" : "pip",
                    active: floatingSubtitles.isVisible,
                    help: floatingSubtitles.isVisible
                        ? String(localized: "Hide Floating Subtitles")
                        : String(localized: "Show Floating Subtitles")
                ) {
                    floatingSubtitles.toggle()
                }
                .accessibilityIdentifier("meeting.floatingSubtitles")

                if floatingSubtitles.isVisible && floatingSubtitles.settings.overlayClickThrough {
                    DockUnlockFloatingSubtitlesButton {
                        floatingSubtitles.setClickThrough(false)
                    }
                    .accessibilityIdentifier("meeting.unlockFloatingSubtitles")
                }
            }
        }
        .fixedSize()
    }

    private var liveSessionTools: some View {
        HStack(spacing: 4) {
            if coordinator.store.hasRefinedSections {
                Picker("", selection: Binding(
                    get: { coordinator.showLiveRefined },
                    set: { coordinator.showLiveRefined = $0 }
                )) {
                    Text("Refined").tag(true)
                    Text("Original").tag(false)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .padding(.trailing, 2)
                .accessibilityIdentifier("stage.liveRefinedPicker")
            }

            if coordinator.canShowLiveRollingRefinementControls {
                let active = coordinator.engineSettings.liveRollingRefinementEnabled
                DockActionIconButton(
                    systemName: "wand.and.stars",
                    label: String(localized: "Live Auto-Refine"),
                    help: active
                        ? String(localized: "Live Auto-Refine: On")
                        : String(localized: "Live Auto-Refine: Off"),
                    active: active
                ) {
                    Task { await coordinator.setLiveRollingRefinementEnabled(!active) }
                }
                .accessibilityIdentifier("stage.liveAutoRefineToggle")
            }

            if coordinator.store.hasContent {
                DockActionIconButton(
                    systemName: "magnifyingglass",
                    label: String(localized: "Find in Transcript"),
                    help: String(localized: "Find in Transcript"),
                    active: coordinator.uiState.isTranscriptSearchPresented
                ) {
                    coordinator.uiState.isTranscriptSearchPresented.toggle()
                }
                .accessibilityIdentifier("stage.findButton")
            }

            DockActionIconButton(
                systemName: "slider.horizontal.3",
                label: String(localized: "Setup"),
                help: String(localized: "Meeting Setup")
            ) {
                coordinator.uiState.isMeetingSetupPresented = true
            }
            .accessibilityIdentifier("stage.setupButton")

            if coordinator.store.hasContent {
                DockActionIconButton(
                    systemName: "square.and.arrow.up",
                    label: String(localized: "Export"),
                    help: String(localized: "Export Transcript")
                ) {
                    TranscriptExporter.exportWithPanel(
                        store: coordinator.store,
                        showsSourceEcho: coordinator.translateToChinese
                    )
                }
                .accessibilityIdentifier("stage.exportButton")
            }
        }
        .fixedSize()
    }

    private var transportControls: some View {
        HStack(spacing: 5) {
            if coordinator.isRunning {
                dockCircleButton(
                    coordinator.isPaused ? "play.fill" : "pause.fill",
                    active: true,
                    help: coordinator.isPaused ? String(localized: "Resume Recording") : String(localized: "Pause Recording")
                ) {
                    Task {
                        if coordinator.isPaused { await coordinator.resume() }
                        else { await coordinator.pause() }
                    }
                }
                .disabled(!coordinator.sessionState.acceptsCaptureControls)
                .accessibilityIdentifier("meeting.pauseResume")

                dockPrimaryIconButton(
                    icon: "stop.fill",
                    help: String(localized: "Finish Recording"),
                    color: SameWaveColors.danger
                ) {
                    Task { await coordinator.stop() }
                }
                .accessibilityIdentifier("meeting.end")
            } else {
                dockPrimaryIconButton(
                    icon: "play.fill",
                    help: String(localized: "Start Recording"),
                    color: SameWaveColors.accent,
                    opticalOffsetX: 1
                ) {
                    Task { await coordinator.startGlobal() }
                }
                .accessibilityIdentifier("meeting.start")
            }
        }
    }

    private func dockCircleButton(
        _ systemName: String,
        active: Bool,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(active ? SameWaveColors.accent : SameWaveColors.secondaryText)
                .frame(width: 30, height: 30)
                .background(
                    Circle().fill(active ? SameWaveColors.accent.opacity(0.14) : SameWaveColors.subtlePillFill)
                )
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
    }

    private var divider: some View {
        Rectangle().fill(SameWaveColors.borderSubtle)
            .frame(width: 1, height: 18)
            .padding(.horizontal, 2)
    }

    private func dockPrimaryIconButton(
        icon: String,
        help: String,
        color: Color,
        opticalOffsetX: CGFloat = 0,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 12.5, weight: .semibold))
                .offset(x: opticalOffsetX)
                .foregroundStyle(.white)
                .frame(width: 30, height: 30)
                .background(Circle().fill(color))
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
    }
}

private struct RecordingDot: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isDimmed = false

    var body: some View {
        Circle()
            .fill(SameWaveColors.danger)
            .frame(width: 6, height: 6)
            .opacity(isDimmed ? 0.35 : 1)
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.easeInOut(duration: 0.95).repeatForever(autoreverses: true)) {
                    isDimmed = true
                }
            }
    }
}

private struct MeetingTimer: View {
    let coordinator: CaptureCoordinator

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            let seconds = max(0, Int(coordinator.elapsedSeconds))
            Text(String(format: "%02d:%02d:%02d", seconds / 3_600,
                        (seconds % 3_600) / 60, seconds % 60))
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .foregroundStyle(SameWaveColors.secondaryText)
        }
    }
}
