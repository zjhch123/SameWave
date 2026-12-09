import SwiftUI

struct MeetingStage: View {
    let coordinator: CaptureCoordinator
    @Binding var sidebarOpen: Bool
    @Binding var selectedRecord: MeetingRecord?
    @State private var showRefined = true
    @Environment(AISettings.self) private var aiSettings

    var body: some View {
        VStack(spacing: 0) {
            StageHeader(
                coordinator: coordinator,
                sidebarOpen: $sidebarOpen,
                selectedRecord: $selectedRecord,
                showRefined: $showRefined
            )
            .frame(height: 48)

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
                                editor: coordinator.vocabularyEditor(for: record, settings: aiSettings))
                                .id(record.id)
                        } else {
                            CaptionsView(
                                store: coordinator.store,
                                isListening: coordinator.isRunning,
                                statusMessage: coordinator.statusMessage,
                                hideSourceEcho: !coordinator.translateToChinese
                            )
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    MeetingControlDock(coordinator: coordinator)
                        .padding(.top, 12)
                        .padding(.bottom, 24)
                        .frame(maxWidth: .infinity)
                }
            }
        }
        .background(CaptionsView.bg)
    }
}

private struct StageHeader: View {
    let coordinator: CaptureCoordinator
    @Binding var sidebarOpen: Bool
    @Binding var selectedRecord: MeetingRecord?
    @Binding var showRefined: Bool
    @Environment(AISettings.self) private var aiSettings
    @Environment(SettingsNavigation.self) private var settingsNavigation
    @State private var showingPreparation = false

    var body: some View {
        HStack(spacing: 0) {
            if !sidebarOpen { Color.clear.frame(width: 64) }
            iconButton("sidebar.left", help: String(localized: "Toggle Sidebar")) { sidebarOpen.toggle() }
            if let record = coordinator.workspaceRecord, record.meetingStatus != .draft {
                iconButton("slider.horizontal.3", help: String(localized: "Meeting Preparation")) { showingPreparation = true }
            }

            if let record = selectedRecord {
                VStack(alignment: .leading, spacing: 2) {
                    Text(record.displayTitle)
                        .font(.system(size: 15, weight: .semibold))
                        .help(record.displayTitle)
                    Text(record.displayMetaText)
                        .font(.system(size: 11))
                        .foregroundStyle(CaptionsView.meta)
                        .help(record.displayMetaText)
                }
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, 10)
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
                    Image(systemName: "exclamationmark.triangle")
                        .foregroundStyle(CaptionsView.danger)
                        .help(message)
                        .accessibilityLabel(message)
                }
                refineButton(record)
                iconButton("square.and.arrow.up", help: String(localized: "Export Meeting")) {
                    TranscriptExporter.exportRecord(record)
                }
            } else if coordinator.workspaceRecord != nil {
                Spacer()
                if coordinator.isRunning || !coordinator.statusMessage.isEmpty {
                    liveStatus
                }
                Spacer()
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
        }
        .padding(.horizontal, 16)
        .sheet(isPresented: $showingPreparation) {
            if let record = coordinator.workspaceRecord, let history = coordinator.history {
                MeetingPreparationView(record: record, history: history,
                    editor: coordinator.vocabularyEditor(for: record, settings: aiSettings),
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

    private var recordingStatus: some View {
        HStack(spacing: 8) {
            if coordinator.isPaused {
                Image(systemName: "pause.fill")
                    .font(.system(size: 9))
                    .foregroundStyle(CaptionsView.muted)
            } else {
                RecordingDot()
            }
            MeetingTimer(coordinator: coordinator)
            if coordinator.isPaused {
                Text("Paused")
                    .font(.system(size: 11))
                    .foregroundStyle(CaptionsView.muted)
            }
        }
    }

    private var liveStatus: some View {
        HStack(spacing: 8) {
            if coordinator.isRunning {
                recordingStatus
            }
            if coordinator.isRunning && !coordinator.statusMessage.isEmpty {
                Circle()
                    .fill(CaptionsView.borderSoft)
                    .frame(width: 3, height: 3)
            }
            if !coordinator.statusMessage.isEmpty {
                Text(coordinator.statusMessage)
                    .font(.system(size: 11))
                    .foregroundStyle(CaptionsView.muted)
                    .lineLimit(1)
                    .help(coordinator.statusMessage)
            }
        }
    }

    private func refineButton(_ record: MeetingRecord) -> some View {
        let configured = aiSettings.isAvailable
        let refinement = coordinator.refinements[record.id]
        let state = refinement?.refiner.state ?? .idle
        let busy = refinement?.isRefining == true
        let failed = refinement?.errorMessage != nil
        let label: String = switch state {
        case .refining(let done, let total): String(localized: "Refining \(done)/\(total)")
        case .error: String(localized: "Refinement Failed — Retry")
        case .idle:
            if failed { String(localized: "Refinement Failed — Retry") }
            else if !configured { aiSettings.settingsActionTitle }
            else if record.hasRefinement { String(localized: "Refine Again") }
            else { record.translateToChinese ? String(localized: "Refine Translation") : String(localized: "Refine Transcript") }
        }

        return Button {
            if configured {
                coordinator.refinement(for: record, settings: aiSettings)?.start()
            } else {
                settingsNavigation.openAISettings()
            }
        } label: {
            Group {
                if busy {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: failed ? "exclamationmark.arrow.circlepath" : "wand.and.stars")
                }
            }
            .frame(width: 28, height: 28)
            .foregroundStyle(failed ? CaptionsView.danger : CaptionsView.accent)
        }
        .buttonStyle(.plain)
        .help(refinement?.errorMessage ?? refinement?.titleErrorMessage ?? label)
        .accessibilityLabel(label)
        .disabled(busy)
        .padding(.trailing, 6)
    }

    private func iconButton(_ systemName: String, help: String,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 15))
                .foregroundStyle(CaptionsView.muted)
                .frame(width: 28, height: 28)
        }
        .buttonStyle(.plain)
        .help(help)
    }
}

private struct MissingModelsBanner: View {
    let modelManager: ModelManager
    @Environment(SettingsNavigation.self) private var settingsNavigation

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "arrow.down.circle.fill")
                .foregroundStyle(.orange)
            Text("Local speech or translation models are missing. Download them in Settings to start captioning.")
                .font(.system(size: 12))
                .foregroundStyle(CaptionsView.fg)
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
        .background(Color.orange.opacity(0.10))
        .overlay(alignment: .bottom) {
            Rectangle().fill(Color.orange.opacity(0.25)).frame(height: 1)
        }
    }
}

private struct MeetingControlDock: View {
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
        .padding(6)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 26))
        .overlay(RoundedRectangle(cornerRadius: 26).stroke(.black.opacity(0.08), lineWidth: 1))
        .shadow(color: .black.opacity(0.12), radius: 16, y: 8)
        .padding(.horizontal, 12)
        .disabled(coordinator.isTransitioning)
    }

    private var translationControl: some View {
        HStack(spacing: 6) {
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
                .foregroundStyle(coordinator.translateToChinese ? CaptionsView.accent : CaptionsView.muted)
                .padding(.horizontal, 10)
                .frame(height: 28)
                .background(
                    Capsule().fill(
                        coordinator.translateToChinese
                            ? CaptionsView.accent.opacity(0.12)
                            : Color.black.opacity(0.05)
                    )
                )
            }
            .buttonStyle(.plain)
            .disabled(coordinator.isRunning)
            .help(String(localized: "Toggle English to Simplified Chinese translation"))
            .accessibilityLabel(String(localized: "Translate to Chinese"))
            .accessibilityValue(coordinator.translateToChinese ? String(localized: "On") : String(localized: "Off"))

            Menu {
                ForEach(AudioSourceMode.allCases) { mode in
                    Button {
                        coordinator.audioSource = mode
                    } label: {
                        HStack {
                            Text(mode.localizedLabel)
                            if coordinator.audioSource == mode {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                Image(systemName: audioSourceIcon)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(CaptionsView.fg)
                    .frame(width: 28, height: 28)
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .disabled(coordinator.isRunning)
            .help(String(localized: "Audio Source: \(coordinator.audioSource.localizedLabel)"))
            .accessibilityLabel(String(localized: "Audio Source"))
            .accessibilityValue(coordinator.audioSource.localizedLabel)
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
        HStack(spacing: 6) {
            if coordinator.audioSource != .system {
                Button {
                    Task { await coordinator.setCaptionMyMic(!coordinator.captionMyMic) }
                } label: {
                    Image(systemName: coordinator.captionMyMic ? "mic.fill" : "mic.slash.fill")
                        .font(.system(size: 15))
                        .foregroundStyle(coordinator.captionMyMic ? CaptionsView.accent : CaptionsView.muted)
                        .frame(width: 32, height: 32)
                }
                .buttonStyle(.plain)
                .help(coordinator.captionMyMic ? String(localized: "Mute Microphone") : String(localized: "Unmute Microphone"))
                .accessibilityLabel(coordinator.captionMyMic ? String(localized: "Mute Microphone") : String(localized: "Unmute Microphone"))
            }

            if let floatingSubtitles {
                Button {
                    floatingSubtitles.toggle()
                } label: {
                    Image(systemName: floatingSubtitles.isVisible ? "pip.fill" : "pip")
                        .font(.system(size: 14))
                        .foregroundStyle(floatingSubtitles.isVisible ? CaptionsView.accent : CaptionsView.muted)
                        .frame(width: 32, height: 32)
                }
                .buttonStyle(.plain)
                .help(floatingSubtitles.isVisible ? String(localized: "Hide Floating Subtitles") : String(localized: "Show Floating Subtitles"))
                .accessibilityLabel(floatingSubtitles.isVisible ? String(localized: "Hide Floating Subtitles") : String(localized: "Show Floating Subtitles"))
            }

            divider

            if coordinator.isRunning {
                Button {
                    Task {
                        if coordinator.isPaused { await coordinator.resume() }
                        else { await coordinator.pause() }
                    }
                } label: {
                    Image(systemName: coordinator.isPaused ? "play.fill" : "pause.fill")
                        .font(.system(size: 14))
                        .foregroundStyle(CaptionsView.accent)
                        .frame(width: 32, height: 32)
                }
                .buttonStyle(.plain)
                .disabled(!coordinator.sessionState.acceptsCaptureControls)
                .accessibilityLabel(coordinator.isPaused ? String(localized: "Resume") : String(localized: "Pause"))

                primaryButton(icon: "stop.fill", label: String(localized: "End"), color: CaptionsView.fg) {
                    Task { await coordinator.stop() }
                }
            } else {
                primaryButton(icon: "play.fill", label: String(localized: "Start"), color: CaptionsView.accent) {
                    Task { await coordinator.startGlobal() }
                }
            }
        }
    }

    private var divider: some View {
        Rectangle().fill(CaptionsView.borderSoft)
            .frame(width: 1, height: 16)
            .padding(.horizontal, 2)
    }

    private func primaryButton(icon: String, label: String, color: Color,
                               action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(label, systemImage: icon)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 16)
                .padding(.vertical, 7)
                .background(Capsule().fill(color))
        }
        .buttonStyle(.plain)
    }
}

private struct RecordingDot: View {
    @State private var isDimmed = false

    var body: some View {
        Circle()
            .fill(CaptionsView.danger)
            .frame(width: 6, height: 6)
            .opacity(isDimmed ? 0.4 : 1)
            .animation(.easeInOut(duration: 1).repeatForever(), value: isDimmed)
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
                .font(.system(size: 12, weight: .medium, design: .monospaced))
                .foregroundStyle(CaptionsView.muted)
        }
    }
}
