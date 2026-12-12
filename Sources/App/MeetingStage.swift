import SwiftUI

struct MeetingStage: View {
    let coordinator: CaptureCoordinator
    @Binding var sidebarOpen: Bool
    @Binding var inspectorOpen: Bool
    @Binding var selectedRecord: MeetingRecord?
    @State private var showRefined = true
    @Environment(AISettings.self) private var aiSettings

    var body: some View {
        VStack(spacing: 0) {
            StageHeader(
                coordinator: coordinator,
                sidebarOpen: $sidebarOpen,
                inspectorOpen: $inspectorOpen,
                selectedRecord: $selectedRecord,
                showRefined: $showRefined
            )
            .frame(height: 48)
            .overlay(alignment: .bottom) {
                Rectangle().fill(SameWaveColors.borderSubtle).frame(height: 1)
            }

            if let record = selectedRecord {
                HistoryDetailView(
                    record: record,
                    showRefined: showRefined && record.hasRefinement,
                    paragraphConfig: coordinator.engineSettings.paragraphConfig
                )
                .id(record.id)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if coordinator.workspaceRecord == nil {
                ContentUnavailableView {
                    Label("No Meetings", systemImage: "rectangle.stack")
                } description: {
                    Text("Create a meeting to get started.")
                } actions: {
                    Button("New Meeting") { Task { await coordinator.startNewMeeting() } }
                        .buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 0) {
                    if !coordinator.modelManager.allRequiredModelsReady {
                        MissingModelsBanner(modelManager: coordinator.modelManager)
                    }
                    Group {
                        if let record = coordinator.workspaceRecord,
                           record.meetingStatus == .draft, let history = coordinator.history {
                            MeetingPreparationView(record: record, history: history,
                                editor: coordinator.vocabularyEditor(for: record, settings: aiSettings),
                                onTitleSaved: {
                                    if record.id == coordinator.activeRecordID {
                                        coordinator.pushLiveTopicUpdate()
                                    }
                                })
                                .id(record.id)
                        } else {
                            CaptionsView(
                                store: coordinator.store,
                                isListening: coordinator.isRunning,
                                statusMessage: coordinator.statusMessage,
                                hideSourceEcho: !coordinator.translateToChinese,
                                preferRefined: coordinator.prefersRefinedInLiveDisplay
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
    }
}

private struct StageHeader: View {
    let coordinator: CaptureCoordinator
    @Binding var sidebarOpen: Bool
    @Binding var inspectorOpen: Bool
    @Binding var selectedRecord: MeetingRecord?
    @Binding var showRefined: Bool
    @Environment(AISettings.self) private var aiSettings
    @Environment(SettingsNavigation.self) private var settingsNavigation
    @State private var showingPreparation = false

    var body: some View {
        HStack(spacing: 4) {
            if !sidebarOpen { Color.clear.frame(width: 64) }
            iconButton("sidebar.left", help: String(localized: "Toggle Sidebar"), active: sidebarOpen) {
                sidebarOpen.toggle()
            }
            if let record = coordinator.workspaceRecord, record.meetingStatus != .draft {
                iconButton("slider.horizontal.3", help: String(localized: "Meeting Preparation")) {
                    showingPreparation = true
                }
            }

            if let record = selectedRecord {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        Text(record.displayTitle)
                            .font(.system(size: 14.5, weight: .semibold))
                            .foregroundStyle(SameWaveColors.primaryText)
                            .help(record.displayTitle)
                        statusPill(String(localized: "Ended"), color: SameWaveColors.tertiaryText)
                    }
                    Text(record.displayMetaText)
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(SameWaveColors.tertiaryText)
                        .help(record.displayMetaText)
                }
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, 8)
                .padding(.trailing, 8)

                if record.hasRefinement {
                    Picker("", selection: $showRefined) {
                        Text("Refined").tag(true)
                        Text("Original").tag(false)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    .padding(.trailing, 4)
                }
                if let refinement = coordinator.refinements[record.id],
                   let message = refinement.errorMessage ?? refinement.titleErrorMessage {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(SameWaveColors.danger)
                        .help(message)
                        .accessibilityLabel(message)
                        .padding(.trailing, 2)
                }
                if aiSettings.isEnabled { refineButton(record) }
                iconButton("square.and.arrow.up", help: String(localized: "Export Meeting")) {
                    TranscriptExporter.exportRecord(record)
                }
            } else if let record = coordinator.workspaceRecord {
                HStack(spacing: 8) {
                    if record.hasTitle {
                        Text(record.displayTitle)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(SameWaveColors.primaryText)
                            .lineLimit(1)
                    }
                    sessionStatusPill(for: record)
                }
                .padding(.leading, 8)

                Spacer(minLength: 8)

                if coordinator.isRunning || !coordinator.statusMessage.isEmpty {
                    liveStatus
                }

                Spacer(minLength: 8)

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
                    .padding(.trailing, 4)
                    .accessibilityIdentifier("stage.liveRefinedPicker")
                }

                if coordinator.canShowLiveRollingRefinementControls {
                    let active = coordinator.engineSettings.liveRollingRefinementEnabled
                    iconButton(
                        "sparkles",
                        help: active
                            ? String(localized: "Live Auto-Refine: On")
                            : String(localized: "Live Auto-Refine: Off"),
                        active: active
                    ) {
                        Task { await coordinator.setLiveRollingRefinementEnabled(!active) }
                    }
                    .accessibilityIdentifier("stage.liveAutoRefineToggle")
                }

                iconButton("square.and.arrow.up", help: String(localized: "Export Transcript")) {
                    TranscriptExporter.exportWithPanel(
                        store: coordinator.store,
                        showsSourceEcho: coordinator.translateToChinese
                    )
                }
                .disabled(!coordinator.store.hasContent)
            } else {
                Spacer()
                if !coordinator.statusMessage.isEmpty { liveStatus }
                Spacer()
            }

            iconButton("sidebar.right", help: String(localized: "Toggle AI Insights"), active: inspectorOpen) {
                inspectorOpen.toggle()
            }
        }
        .padding(.horizontal, 14)
        .sheet(isPresented: $showingPreparation) {
            if let record = coordinator.workspaceRecord, let history = coordinator.history {
                MeetingPreparationView(record: record, history: history,
                    editor: coordinator.vocabularyEditor(for: record, settings: aiSettings),
                    onTitleSaved: {
                        if record.id == coordinator.activeRecordID {
                            coordinator.pushLiveTopicUpdate()
                        }
                    },
                    onDone: { showingPreparation = false })
                    .id(record.id)
                    .frame(width: 620, height: 640)
                    .modifier(SettingsSheet())
            }
        }
        .onChange(of: coordinator.selectedRecordID) { _, _ in showingPreparation = false }
        .onChange(of: selectedRecord?.id) { _, _ in showRefined = true }
        .onChange(of: selectedRecord?.refinedAt) { _, _ in showRefined = true }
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
        let label: String = switch state {
        case .refining(let done, let total): String(localized: "Refining \(done)/\(total)")
        case .error: String(localized: "Refinement Failed — Retry")
        case .idle:
            if failed { String(localized: "Refinement Failed — Retry") }
            else if !configured { aiSettings.settingsActionTitle }
            else if record.hasRefinement && !hasUnrefinedLines { String(localized: "Refine Again") }
            else { record.translateToChinese ? String(localized: "Refine Translation") : String(localized: "Refine Transcript") }
        }

        return Button {
            if configured {
                coordinator.refinement(for: record, settings: aiSettings)?.start(
                    forceAll: record.hasRefinement && !hasUnrefinedLines
                )
            } else {
                settingsNavigation.openAISettings()
            }
        } label: {
            Group {
                if busy {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: failed ? "exclamationmark.arrow.circlepath" : "wand.and.stars")
                        .font(.system(size: 14, weight: .medium))
                }
            }
            .frame(width: 28, height: 28)
            .foregroundStyle(failed ? SameWaveColors.danger : SameWaveColors.accent)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill((failed ? SameWaveColors.danger : SameWaveColors.accent).opacity(0.10))
            )
        }
        .buttonStyle(.plain)
        .help(refinement?.errorMessage ?? refinement?.titleErrorMessage ?? label)
        .accessibilityLabel(label)
        .accessibilityIdentifier("stage.refineButton")
        .disabled(busy)
        .padding(.trailing, 2)
    }

    private func iconButton(_ systemName: String, help: String, active: Bool = false,
                            action: @escaping () -> Void) -> some View {
        StageIconButton(systemName: systemName, help: help, active: active, action: action)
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
            HStack(spacing: 6) {
                translationControl
                divider
                captureControls
            }
            .fixedSize()
            VStack(spacing: 6) {
                translationControl
                captureControls
            }
            .fixedSize()
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(.regularMaterial, in: Capsule())
        .overlay(
            Capsule()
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
        .padding(.horizontal, 12)
        .disabled(coordinator.isTransitioning)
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
                HStack(spacing: 3) {
                    Image(systemName: audioSourceIcon)
                        .font(.system(size: 12.5, weight: .medium))
                    Text(coordinator.audioSource.localizedLabel)
                        .font(.system(size: 12, weight: .medium))
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(SameWaveColors.tertiaryText)
                }
                .foregroundStyle(SameWaveColors.primaryText)
                .padding(.horizontal, 8)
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
                    help: floatingSubtitles.isVisible ? String(localized: "Hide Floating Subtitles") : String(localized: "Show Floating Subtitles")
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
                    help: coordinator.isPaused ? String(localized: "Resume") : String(localized: "Pause")
                ) {
                    Task {
                        if coordinator.isPaused { await coordinator.resume() }
                        else { await coordinator.pause() }
                    }
                }
                .disabled(!coordinator.sessionState.acceptsCaptureControls)
                .accessibilityIdentifier("meeting.pauseResume")

                primaryButton(icon: "stop.fill", label: String(localized: "End"), color: SameWaveColors.danger) {
                    Task { await coordinator.stop() }
                }
                .accessibilityIdentifier("meeting.end")
            } else {
                primaryButton(icon: "play.fill", label: String(localized: "Start"), color: SameWaveColors.accent) {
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
    @State private var isDimmed = false

    var body: some View {
        Circle()
            .fill(SameWaveColors.danger)
            .frame(width: 6, height: 6)
            .opacity(isDimmed ? 0.35 : 1)
            .animation(.easeInOut(duration: 0.95).repeatForever(autoreverses: true), value: isDimmed)
            .onAppear { isDimmed = true }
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
