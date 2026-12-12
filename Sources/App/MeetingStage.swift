import SwiftUI

struct MeetingStage: View {
    let coordinator: CaptureCoordinator
    @Binding var sidebarOpen: Bool
    @Binding var inspectorOpen: Bool
    @Binding var selectedRecord: MeetingRecord?
    @State private var dismissedRefinementErrorRecordID: UUID?
    @Environment(AISettings.self) private var aiSettings
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var searchState: TranscriptSearchState { coordinator.uiState.transcriptSearch }

    private var canShowTranscriptSearch: Bool {
        if let record = selectedRecord { return !record.lines.isEmpty }
        if coordinator.workspaceRecord?.meetingStatus == .draft { return false }
        return coordinator.store.hasContent
    }

    var body: some View {
        VStack(spacing: 0) {
            StageHeader(
                coordinator: coordinator,
                sidebarOpen: $sidebarOpen,
                inspectorOpen: $inspectorOpen,
                selectedRecord: $selectedRecord,
                canSearchTranscript: canShowTranscriptSearch
            )
            .frame(height: 48)
            .overlay(alignment: .bottom) {
                Rectangle().fill(SameWaveColors.borderSubtle).frame(height: 1)
            }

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
        .background(SameWaveColors.canvas)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: coordinator.uiState.isTranscriptSearchPresented)
        .onChange(of: coordinator.selectedRecordID) { _, _ in
            dismissedRefinementErrorRecordID = nil
            searchState.reset()
            coordinator.uiState.closeTranscriptSearch()
        }
        .onChange(of: coordinator.uiState.isTranscriptSearchPresented) { _, open in
            if !open { searchState.reset() }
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
            Text("Start a new meeting to capture live captions, or press ⌘K to open the Command Palette.")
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
                    Text("⌘N")
                        .font(.system(size: 10.5, weight: .medium, design: .rounded))
                        .opacity(0.75)
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(Capsule().fill(SameWaveColors.accent))
            }
            .buttonStyle(.plain)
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
    let canSearchTranscript: Bool
    @Environment(AISettings.self) private var aiSettings
    @Environment(SettingsNavigation.self) private var settingsNavigation
    @State private var headerWidth: CGFloat = 700

    private var showsActionLabels: Bool { headerWidth >= 560 }
    private var showsExportLabel: Bool { headerWidth >= 700 }

    var body: some View {
        HStack(spacing: 5) {
            if !sidebarOpen { Color.clear.frame(width: 64) }
            iconButton(
                "sidebar.left",
                help: String(localized: "Toggle Sidebar (⌘⌥S)"),
                active: sidebarOpen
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
                .padding(.leading, 6)
                .padding(.trailing, 4)

                if record.hasRefinement {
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
                }

                if aiSettings.isEnabled && !record.lines.isEmpty { refineButton(record) }

                if canSearchTranscript {
                    iconButton(
                        "magnifyingglass",
                        help: String(localized: "Find in Transcript (⌘F)"),
                        active: coordinator.uiState.isTranscriptSearchPresented
                    ) {
                        coordinator.uiState.isTranscriptSearchPresented.toggle()
                    }
                    .accessibilityIdentifier("stage.findButton")
                }

                labeledToolbarButton(
                    systemName: "slider.horizontal.3",
                    title: String(localized: "Setup"),
                    showLabel: showsActionLabels,
                    help: String(localized: "Meeting Setup (⌘⇧P)")
                ) {
                    coordinator.uiState.isMeetingSetupPresented = true
                }
                .accessibilityIdentifier("stage.setupButton")

                labeledToolbarButton(
                    systemName: "square.and.arrow.up",
                    title: String(localized: "Export"),
                    showLabel: showsExportLabel,
                    help: String(localized: "Export Meeting (⌘⇧E)")
                ) {
                    TranscriptExporter.exportRecord(record)
                }
                .accessibilityIdentifier("stage.exportButton")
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
                .padding(.leading, 6)

                Spacer(minLength: 8)

                if coordinator.isRunning || !coordinator.statusMessage.isEmpty {
                    liveStatus
                }

                Spacer(minLength: 8)

                if record.meetingStatus != .draft {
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
                        .accessibilityIdentifier("stage.liveRefinedPicker")
                    }

                    if coordinator.canShowLiveRollingRefinementControls {
                        let active = coordinator.engineSettings.liveRollingRefinementEnabled
                        labeledToolbarButton(
                            systemName: "wand.and.stars",
                            title: String(localized: "Auto-Refine"),
                            showLabel: showsActionLabels,
                            active: active,
                            help: active
                                ? String(localized: "Live Auto-Refine: On")
                                : String(localized: "Live Auto-Refine: Off")
                        ) {
                            Task { await coordinator.setLiveRollingRefinementEnabled(!active) }
                        }
                        .accessibilityIdentifier("stage.liveAutoRefineToggle")
                    }

                    if canSearchTranscript {
                        iconButton(
                            "magnifyingglass",
                            help: String(localized: "Find in Transcript (⌘F)"),
                            active: coordinator.uiState.isTranscriptSearchPresented
                        ) {
                            coordinator.uiState.isTranscriptSearchPresented.toggle()
                        }
                        .accessibilityIdentifier("stage.findButton")
                    }

                    labeledToolbarButton(
                        systemName: "slider.horizontal.3",
                        title: String(localized: "Setup"),
                        showLabel: showsActionLabels,
                        help: String(localized: "Meeting Setup (⌘⇧P)")
                    ) {
                        coordinator.uiState.isMeetingSetupPresented = true
                    }
                    .accessibilityIdentifier("stage.setupButton")

                    if coordinator.store.hasContent {
                        labeledToolbarButton(
                            systemName: "square.and.arrow.up",
                            title: String(localized: "Export"),
                            showLabel: showsExportLabel,
                            help: String(localized: "Export Transcript (⌘⇧E)")
                        ) {
                            TranscriptExporter.exportWithPanel(
                                store: coordinator.store,
                                showsSourceEcho: coordinator.translateToChinese
                            )
                        }
                        .accessibilityIdentifier("stage.exportButton")
                    }
                }
            } else {
                Spacer()
                if !coordinator.statusMessage.isEmpty { liveStatus }
                Spacer()
            }

            iconButton(
                "sidebar.right",
                help: String(localized: "Toggle AI Insights (⌘⇧I)"),
                active: inspectorOpen
            ) {
                inspectorOpen.toggle()
            }
            .accessibilityIdentifier("stage.inspectorToggle")
        }
        .padding(.horizontal, 14)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { _, width in
            headerWidth = width
        }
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
            coordinator.uiState.isMeetingSetupPresented = false
        }
        .onChange(of: selectedRecord?.id) { _, _ in coordinator.uiState.showEndedRefined = true }
        .onChange(of: selectedRecord?.refinedAt) { _, _ in coordinator.uiState.showEndedRefined = true }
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

    private func refineButton(_ record: MeetingRecord) -> some View {
        let configured = aiSettings.isAvailable
        let refinement = coordinator.refinements[record.id]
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
        let shortTitle: String = switch state {
        case .refining(let done, let total): "\(done)/\(total)"
        case .error: String(localized: "Retry")
        case .idle: failed ? String(localized: "Retry") : String(localized: "Refine")
        }
        let tint = failed ? SameWaveColors.danger : SameWaveColors.accent

        return Button {
            if configured {
                coordinator.refinement(for: record, settings: aiSettings)?.start(
                    forceAll: record.hasRefinement && !hasUnrefinedLines
                )
            } else {
                settingsNavigation.openAISettings()
            }
        } label: {
            HStack(spacing: 5) {
                if busy {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: failed ? "exclamationmark.arrow.circlepath" : "wand.and.stars")
                        .font(.system(size: 12, weight: .semibold))
                }
                if showsActionLabels || busy || failed {
                    Text(shortTitle)
                        .font(.system(size: 11.5, weight: .semibold))
                        .lineLimit(1)
                }
            }
            .foregroundStyle(tint)
            .padding(.horizontal, showsActionLabels || busy || failed ? 9 : 7)
            .frame(height: 28)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(tint.opacity(0.11))
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(tint.opacity(0.20), lineWidth: 0.75)
                    )
            )
        }
        .buttonStyle(.plain)
        .help(refinement?.errorMessage ?? refinement?.titleErrorMessage ?? "\(accessibilityTitle) (⌘⇧T)")
        .accessibilityLabel(accessibilityTitle)
        .accessibilityIdentifier("stage.refineButton")
        .disabled(busy || record.lines.isEmpty)
    }

    private func labeledToolbarButton(
        systemName: String,
        title: String,
        showLabel: Bool,
        active: Bool = false,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        StageToolbarButton(
            systemName: systemName,
            title: title,
            showLabel: showLabel,
            active: active,
            help: help,
            action: action
        )
    }

    private func iconButton(_ systemName: String, help: String, active: Bool = false,
                            action: @escaping () -> Void) -> some View {
        StageIconButton(systemName: systemName, help: help, active: active, action: action)
    }
}

private struct StageToolbarButton: View {
    let systemName: String
    let title: String
    let showLabel: Bool
    var active: Bool = false
    let help: String
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: systemName)
                    .font(.system(size: 12, weight: .medium))
                if showLabel {
                    Text(title)
                        .font(.system(size: 11.5, weight: .medium))
                        .lineLimit(1)
                }
            }
            .foregroundStyle(active ? SameWaveColors.accent : SameWaveColors.secondaryText)
            .padding(.horizontal, showLabel ? 8 : 7)
            .frame(height: 28)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(
                        active ? SameWaveColors.accent.opacity(0.12)
                        : (isHovered ? SameWaveColors.hoverFill : .clear)
                    )
            )
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(help)
        .accessibilityLabel(title)
    }
}

private struct StageIconButton: View {
    let systemName: String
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
                        .fill(isHovered ? SameWaveColors.hoverFill : .clear)
                )
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(help)
        .accessibilityLabel(help)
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

    var body: some View {
        ViewThatFits(in: .horizontal) {
            dockChrome(shape: Capsule()) {
                HStack(spacing: 6) {
                    translationControl
                    divider
                    captureControls
                }
                .fixedSize()
            }
            dockChrome(shape: RoundedRectangle(cornerRadius: 20, style: .continuous)) {
                VStack(spacing: 6) {
                    translationControl
                    captureControls
                }
                .fixedSize()
            }
        }
        .padding(.horizontal, 12)
        .disabled(coordinator.isTransitioning)
    }

    private func dockChrome<S: InsettableShape, Content: View>(
        shape: S,
        @ViewBuilder content: () -> Content
    ) -> some View {
        content()
            .padding(.horizontal, 8)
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

    private var translationControl: some View {
        HStack(spacing: 5) {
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

            Menu {
                Picker("Audio Source", selection: Binding(
                    get: { coordinator.audioSource },
                    set: { mode in Task { await coordinator.setAudioSource(mode) } }
                )) {
                    ForEach(AudioSourceMode.allCases) { mode in
                        Text(mode.localizedLabel).tag(mode)
                    }
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: audioSourceIcon)
                        .font(.system(size: 12.5, weight: .medium))
                    Text(coordinator.audioSource.localizedLabel)
                        .font(.system(size: 12, weight: .medium))
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(SameWaveColors.tertiaryText)
                }
                .foregroundStyle(SameWaveColors.primaryText)
                .padding(.horizontal, 10)
                .frame(height: 30)
                .background(Capsule().fill(SameWaveColors.subtlePillFill))
                .accessibilityElement(children: .combine)
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .disabled(!coordinator.canSwitchAudioSource)
            .help(String(localized: "Audio Source: \(coordinator.audioSource.localizedLabel)"))
            .accessibilityLabel(String(localized: "Audio Source"))
            .accessibilityValue(coordinator.audioSource.localizedLabel)
            .accessibilityIdentifier("meeting.audioSource")
        }
        .fixedSize()
    }

    private var audioSourceIcon: String {
        switch coordinator.audioSource {
        case .system: "speaker.wave.2"
        case .microphone: "mic"
        case .both: "waveform.badge.mic"
        }
    }

    private var captureControls: some View {
        HStack(spacing: 5) {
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
                        ? String(localized: "Hide Floating Subtitles (⌘⇧F)")
                        : String(localized: "Show Floating Subtitles (⌘⇧F)")
                ) {
                    floatingSubtitles.toggle()
                }
                .accessibilityIdentifier("meeting.floatingSubtitles")
            }

            divider

            if coordinator.isRunning {
                dockCircleButton(
                    coordinator.isPaused ? "play.fill" : "pause.fill",
                    active: true,
                    help: coordinator.isPaused ? String(localized: "Resume Recording (⌘⇧R)") : String(localized: "Pause Recording (⌘⇧R)")
                ) {
                    Task {
                        if coordinator.isPaused { await coordinator.resume() }
                        else { await coordinator.pause() }
                    }
                }
                .disabled(!coordinator.sessionState.acceptsCaptureControls)
                .accessibilityIdentifier("meeting.pauseResume")

                primaryButton(icon: "stop.fill", label: String(localized: "Finish"), color: SameWaveColors.danger) {
                    Task { await coordinator.stop() }
                }
                .help(String(localized: "Finish Recording (⌘⇧.)"))
                .accessibilityIdentifier("meeting.end")
            } else {
                primaryButton(icon: "play.fill", label: String(localized: "Start Recording"), color: SameWaveColors.accent) {
                    Task { await coordinator.startGlobal() }
                }
                .help(String(localized: "Start Recording (⌘⇧R)"))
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

    private func primaryButton(icon: String, label: String, color: Color,
                               action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(label, systemImage: icon)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 15)
                .frame(height: 30)
                .background(Capsule().fill(color))
        }
        .buttonStyle(.plain)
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
