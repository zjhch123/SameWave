import AppKit
import Observation
import SwiftUI

@MainActor
@Observable
final class SettingsNavigation {
    enum Tab: Hashable { case general, subtitles, models, ai, vocabulary, insights }
    var selectedTab: Tab = .general
    var presentedHost: UUID? {
        didSet {
            if oldValue != nil && presentedHost == nil { aiController.cancelRequests() }
        }
    }
    let aiSettings: AISettings
    let defaultInsights: DefaultInsightSettings
    let aiController: AISettingsController
    let vocabularyEditor: VocabularyEditorStore
    let languageSettings: AppLanguageSettings
    let engineSettings: EngineSettings
    let modelManager: ModelManager
    let coordinator: CaptureCoordinator?
    private struct Host {
        let id: UUID
        weak var window: NSWindow?
    }
    private var hosts: [Host] = []
    private var pendingPresentation = false

    init(
        aiSettings: AISettings,
        defaultInsights: DefaultInsightSettings,
        vocabularyEditor: VocabularyEditorStore,
        languageSettings: AppLanguageSettings = AppLanguageSettings(),
        engineSettings: EngineSettings = EngineSettings(),
        modelManager: ModelManager? = nil,
        coordinator: CaptureCoordinator? = nil
    ) {
        self.aiSettings = aiSettings
        self.defaultInsights = defaultInsights
        aiController = AISettingsController(settings: aiSettings)
        self.vocabularyEditor = vocabularyEditor
        self.languageSettings = languageSettings
        self.engineSettings = engineSettings
        self.modelManager = modelManager ?? ModelManager(settings: engineSettings)
        self.coordinator = coordinator
    }

    // SwiftUI can retain a dismissed sheet without firing onDisappear. Route by
    // actual window visibility so those retained views cannot receive new requests.
    func register(_ host: UUID, window: NSWindow) {
        hosts.removeAll { $0.id == host || $0.window == nil }
        hosts.append(Host(id: host, window: window))
        presentPendingSettings()
    }

    func unregister(_ host: UUID) {
        hosts.removeAll { $0.id == host }
        if presentedHost == host { presentedHost = nil }
    }

    func openSettings() {
        guard presentedHost == nil else { return }
        presentedHost = hosts.last { $0.window?.isVisible == true }?.id
        pendingPresentation = presentedHost == nil
    }

    func presentPendingSettings() {
        if pendingPresentation { openSettings() }
    }

    func openAISettings() {
        selectedTab = aiSettings.isEnabled ? .ai : .general
        openSettings()
    }

    func openModelsSettings() {
        selectedTab = .models
        openSettings()
    }
}

/// Each main/preparation surface hosts a native sheet using the same shared settings.
struct SettingsSheet: ViewModifier {
    @Environment(SettingsNavigation.self) private var navigation
    @State private var hostID = UUID()

    func body(content: Content) -> some View {
        content
            .background(SettingsHostWindow { window in
                navigation.register(hostID, window: window)
            })
            .onAppear { navigation.presentPendingSettings() }
            .onDisappear { navigation.unregister(hostID) }
            .sheet(isPresented: Binding(
                get: { navigation.presentedHost == hostID },
                set: { if !$0 && navigation.presentedHost == hostID { navigation.presentedHost = nil } }
            )) {
                SettingsView()
            }
    }
}

private struct SettingsHostWindow: NSViewRepresentable {
    let register: @MainActor (NSWindow) -> Void

    func makeNSView(context: Context) -> HostView { HostView(register: register) }
    func updateNSView(_ view: HostView, context: Context) { view.register = register }

    final class HostView: NSView {
        var register: @MainActor (NSWindow) -> Void
        init(register: @escaping @MainActor (NSWindow) -> Void) {
            self.register = register
            super.init(frame: .zero)
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self)
            if let window {
                register(window)
                NotificationCenter.default.addObserver(self, selector: #selector(becameKey),
                    name: NSWindow.didBecomeKeyNotification, object: window)
            }
        }
        @objc private func becameKey(_ notification: Notification) {
            if let window { register(window) }
        }
        deinit { NotificationCenter.default.removeObserver(self) }
    }
}

struct SettingsView: View {
    @Environment(SettingsNavigation.self) private var navigation
    @Environment(FloatingSubtitlePanelController.self) private var floatingSubtitles: FloatingSubtitlePanelController?
    @Environment(\.dismiss) private var dismiss
    @State private var sheetUndoCenter = UndoToastCenter()

    var body: some View {
        @Bindable var navigation = navigation
        VStack(spacing: 0) {
            HStack {
                Text("Settings").font(.headline)
                Spacer()
            }.padding(16)
            Picker("Settings", selection: $navigation.selectedTab) {
                Text("General").tag(SettingsNavigation.Tab.general)
                Text("Subtitles").tag(SettingsNavigation.Tab.subtitles)
                Text("Models").tag(SettingsNavigation.Tab.models)
                Text("AI Services").tag(SettingsNavigation.Tab.ai)
                Text("Vocabulary").tag(SettingsNavigation.Tab.vocabulary)
                Text("Insights").tag(SettingsNavigation.Tab.insights)
            }
            .pickerStyle(.segmented).labelsHidden()
            .padding(.horizontal, 16).padding(.bottom, 12)
            Divider()
            // Keep service checks, vocabulary edits, and scroll positions mounted across tabs.
            ZStack {
                if navigation.selectedTab == .general {
                    GeneralSettingsView(
                        settings: navigation.languageSettings,
                        aiController: navigation.aiController,
                        engineSettings: navigation.engineSettings,
                        isSessionLocked: navigation.coordinator?.canSwitchAudioSource != true,
                        onSelectAudioSource: { mode in
                            if let coordinator = navigation.coordinator {
                                Task { await coordinator.setAudioSource(mode) }
                            }
                        },
                        onSelectMicrophoneDevice: { uid in
                            if let coordinator = navigation.coordinator {
                                coordinator.selectMicrophoneDevice(uid: uid)
                            } else {
                                navigation.engineSettings.microphoneDeviceUID = uid
                            }
                        }
                    )
                }
                if navigation.selectedTab == .subtitles {
                    SubtitleSettingsView(
                        settings: navigation.engineSettings,
                        isSessionLocked: navigation.coordinator?.isRunning == true,
                        canShowLiveAutoRefine: navigation.engineSettings.liveRollingRefinerBackend.isLocal
                            || navigation.aiSettings.isEnabled,
                        onToggleTranslateToChinese: { enabled in
                            if let coordinator = navigation.coordinator {
                                coordinator.translateToChinese = enabled
                            } else {
                                navigation.engineSettings.translateToChinese = enabled
                                navigation.modelManager.refreshStatus()
                            }
                        },
                        onParagraphSettingsChanged: { navigation.coordinator?.syncParagraphConfig() },
                        onModelRequirementChanged: { navigation.modelManager.refreshStatus() },
                        onOverlaySettingsChanged: { floatingSubtitles?.applyWindowBehavior() },
                        onToggleLiveAutoRefine: { enabled in
                            if let coordinator = navigation.coordinator {
                                Task { await coordinator.setLiveRollingRefinementEnabled(enabled) }
                            } else {
                                navigation.engineSettings.liveRollingRefinementEnabled = enabled
                                navigation.modelManager.refreshStatus()
                            }
                        }
                    )
                }
                if navigation.selectedTab == .models {
                    ModelsSettingsView(
                        settings: navigation.engineSettings,
                        modelManager: navigation.modelManager,
                        llamaServerStatus: navigation.coordinator?.llamaServerStatus ?? .stopped,
                        isOnlineAIEnabled: navigation.aiSettings.isEnabled,
                        onSelectLiveRollingRefinerBackend: { backend in
                            if let coordinator = navigation.coordinator {
                                Task { await coordinator.setLiveRollingRefinerBackend(backend) }
                            } else {
                                navigation.engineSettings.liveRollingRefinerBackend = backend
                                navigation.modelManager.refreshStatus()
                            }
                        }
                    )
                }
                if navigation.selectedTab == .insights {
                    DefaultInsightsSettingsView(settings: navigation.defaultInsights, undoCenter: sheetUndoCenter)
                }
                AISettingsView(controller: navigation.aiController)
                    .opacity(navigation.selectedTab == .ai ? 1 : 0)
                    .disabled(navigation.selectedTab != .ai)
                    .allowsHitTesting(navigation.selectedTab == .ai)
                    .accessibilityHidden(navigation.selectedTab != .ai)
                VocabularyEditorView(
                    editor: navigation.vocabularyEditor,
                    isEmbeddedInSettings: true,
                    undoCenter: sheetUndoCenter
                )
                    .opacity(navigation.selectedTab == .vocabulary ? 1 : 0)
                    // Its focus and keyboard handlers already check the active tab.
                    // Disabling the whole subtree makes every row update on each switch.
                    .allowsHitTesting(navigation.selectedTab == .vocabulary)
                    .accessibilityHidden(navigation.selectedTab != .vocabulary)

                VStack {
                    Spacer(minLength: 0)
                    UndoToastView(center: sheetUndoCenter, bindsUndoShortcut: true)
                        .padding(.bottom, 12)
                }
                .allowsHitTesting(sheetUndoCenter.currentToast != nil)
            }
            Divider()
            HStack(spacing: 12) {
                Spacer(minLength: 0)
                Button("Close") {
                    if navigation.selectedTab == .vocabulary,
                       navigation.vocabularyEditor.editingPhrase != nil {
                        navigation.vocabularyEditor.cancelEditing()
                        navigation.vocabularyEditor.focusedField = nil
                    } else {
                        dismiss()
                    }
                }
                .keyboardShortcut(.cancelAction)
                .frame(width: 0, height: 0)
                .opacity(0)
                .accessibilityHidden(true)
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("settings.done")
            }
            .padding(12)
        }
        .frame(width: 600, height: 540)
        .background(Color(nsColor: .windowBackgroundColor))
        .onDisappear { sheetUndoCenter.commitPending() }
        .onExitCommand { dismiss() }
    }
}

struct SettingsCommands: Commands {
    let navigation: SettingsNavigation
    let floatingSubtitles: FloatingSubtitlePanelController
    let coordinator: CaptureCoordinator
    let aiSettings: AISettings
    @Environment(\.openWindow) private var openWindow

    private var hasActiveTranscript: Bool {
        if let ended = coordinator.selectedHistoryRecord { return !ended.lines.isEmpty }
        if coordinator.workspaceRecord?.meetingStatus == .draft { return false }
        return coordinator.store.hasContent
    }

    private var hasRefinedToggle: Bool {
        if let ended = coordinator.selectedHistoryRecord { return ended.hasRefinement }
        return coordinator.store.hasRefinedSections
    }

    var body: some Commands {
        CommandGroup(replacing: .appSettings) {
            Button("Settings…") {
                openWindow(id: "control")
                navigation.openSettings()
            }
            .keyboardShortcut(",", modifiers: .command)
        }

        CommandGroup(after: .newItem) {
            Button("Command Palette…") {
                openWindow(id: "control")
                coordinator.uiState.toggleCommandPalette()
            }
            .keyboardShortcut("k", modifiers: .command)

            Button("New Meeting") {
                openWindow(id: "control")
                Task { await coordinator.startNewMeeting() }
            }
            .keyboardShortcut("n", modifiers: .command)
            .disabled(coordinator.sessionState == .recording || coordinator.isTransitioning)

            Divider()

            Button("Export Markdown…") {
                if let record = coordinator.selectedHistoryRecord {
                    TranscriptExporter.exportRecord(record)
                } else if coordinator.store.hasContent {
                    TranscriptExporter.exportWithPanel(
                        store: coordinator.store,
                        showsSourceEcho: coordinator.translateToChinese
                    )
                }
            }
            .keyboardShortcut("e", modifiers: [.command, .shift])
            .disabled(coordinator.selectedHistoryRecord == nil && !coordinator.store.hasContent)
        }

        CommandGroup(after: .textEditing) {
            Divider()
            Button("Find in Transcript…") {
                openWindow(id: "control")
                coordinator.uiState.openTranscriptSearch()
            }
            .keyboardShortcut("f", modifiers: .command)
            .disabled(!hasActiveTranscript)
        }

        CommandMenu("Meeting") {
            Button(
                !coordinator.isRunning
                    ? String(localized: "Start Recording")
                    : (coordinator.isPaused ? String(localized: "Resume Recording") : String(localized: "Pause Recording"))
            ) {
                Task {
                    if !coordinator.isRunning {
                        await coordinator.startGlobal()
                    } else if coordinator.isPaused {
                        await coordinator.resume()
                    } else {
                        await coordinator.pause()
                    }
                }
            }
            .keyboardShortcut("r", modifiers: [.command, .shift])
            .disabled(
                coordinator.isTransitioning
                    || (!coordinator.isRunning && coordinator.workspaceRecord?.meetingStatus == .ended)
                    || (coordinator.isRunning && !coordinator.sessionState.acceptsCaptureControls)
            )

            Button("Finish Recording") {
                Task { await coordinator.stop() }
            }
            .keyboardShortcut(".", modifiers: [.command, .shift])
            .disabled(!coordinator.isRunning || coordinator.isTransitioning)

            Divider()

            Button("Meeting Setup…") {
                openWindow(id: "control")
                coordinator.uiState.isMeetingSetupPresented = true
            }
            .keyboardShortcut("p", modifiers: [.command, .shift])
            .disabled(coordinator.workspaceRecord == nil || coordinator.workspaceRecord?.meetingStatus == .draft)

            Button("Switch Refined / Original") {
                if coordinator.selectedHistoryRecord != nil {
                    coordinator.uiState.showEndedRefined.toggle()
                } else {
                    coordinator.showLiveRefined.toggle()
                }
            }
            .keyboardShortcut("o", modifiers: [.command, .shift])
            .disabled(!hasRefinedToggle)

            Divider()

            Button("Add Insight…") {
                openWindow(id: "control")
                coordinator.uiState.revealInspector()
                coordinator.uiState.isAddInsightPresented = true
            }
            .keyboardShortcut("a", modifiers: [.command, .shift])
            .disabled(coordinator.workspaceRecord == nil || coordinator.history == nil)

            if aiSettings.isEnabled {
                Button("Generate Insights") {
                    openWindow(id: "control")
                    coordinator.uiState.revealInspector()
                    coordinator.generatePrimaryInsights()
                }
                .keyboardShortcut("g", modifiers: [.command, .shift])
                .disabled(!aiSettings.isAvailable || !hasActiveTranscript || coordinator.workspaceRecord?.meetingStatus == .draft)

                Button("Refine Transcript") {
                    if let record = coordinator.selectedHistoryRecord, aiSettings.isAvailable {
                        let hasUnrefined = record.lines.contains { $0.refinedSource == nil && !$0.sourceText.trimmed.isEmpty }
                        coordinator.refinement(for: record, settings: aiSettings)?
                            .start(forceAll: record.hasRefinement && !hasUnrefined)
                    }
                }
                .keyboardShortcut("t", modifiers: [.command, .shift])
                .disabled(
                    !aiSettings.isAvailable
                        || coordinator.selectedHistoryRecord == nil
                        || coordinator.selectedHistoryRecord?.lines.isEmpty == true
                        || (coordinator.selectedHistoryRecord.map { coordinator.refinements[$0.id]?.isRefining == true } ?? false)
                )
            }
        }

        CommandGroup(after: .sidebar) {
            Button(coordinator.uiState.sidebarOpen ? "Hide Sidebar" : "Show Sidebar") {
                coordinator.uiState.sidebarOpen.toggle()
            }
            .keyboardShortcut("s", modifiers: [.command, .option])

            Button("Toggle AI Insights") {
                coordinator.uiState.toggleInspector()
            }
            .keyboardShortcut("i", modifiers: [.command, .shift])
        }

        CommandMenu("Subtitles") {
            Button(floatingSubtitles.isVisible ? "Hide Floating Subtitles" : "Show Floating Subtitles") {
                floatingSubtitles.toggle()
            }
            .keyboardShortcut("f", modifiers: [.command, .shift])

            Button(floatingSubtitles.settings.overlayClickThrough ? "Unlock Floating Subtitles" : "Lock Floating Subtitles (Click-Through)") {
                floatingSubtitles.toggleClickThrough()
            }
            .keyboardShortcut("l", modifiers: [.command, .shift])
            .disabled(!floatingSubtitles.isVisible)
        }
    }
}
