import AppKit
import AVFoundation
import SwiftUI

@main
struct SameWaveApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        // Single integrated main window. Hidden title bar → the traffic-light buttons
        // float over our own 48pt header (TrafficLightConfigurator centers them there).
        Window("SameWave", id: "control") {
            if let history = delegate.history {
                MainView(coordinator: delegate.coordinator)
                    .frame(minWidth: 940, minHeight: 480)
                    .ignoresSafeArea(.container, edges: .top)
                    .background(TrafficLightConfigurator(headerHeight: 48))
                    .modelContainer(history.container)
                    .environment(delegate.aiSettings)
                    .modifier(SettingsSheet())
                    .environment(delegate.floatingSubtitles)
                    .environment(delegate.settingsNavigation)
            } else {
                StorageFailureView(message: delegate.storageError ?? String(localized: "Unknown error"))
                    .frame(minWidth: 640, minHeight: 360)
            }
        }
        .windowStyle(.hiddenTitleBar)

        .commands {
            SettingsCommands(
                navigation: delegate.settingsNavigation,
                floatingSubtitles: delegate.floatingSubtitles,
                coordinator: delegate.coordinator,
                aiSettings: delegate.aiSettings
            )
        }

        // Lightweight menu-bar icon for quick access, floating subtitle toggle/unlock, and quit.
        MenuBarExtra("SameWave", systemImage: "captions.bubble") {
            Button("Show Main Window") {
                delegate.showMainWindow()
            }
            Divider()
            Button(
                delegate.floatingSubtitles.isVisible
                    ? String(localized: "Hide Floating Subtitles")
                    : String(localized: "Show Floating Subtitles")
            ) {
                delegate.floatingSubtitles.toggle()
            }
            if delegate.floatingSubtitles.isVisible {
                Button(
                    delegate.engineSettings.overlayClickThrough
                        ? String(localized: "Unlock Floating Subtitles")
                        : String(localized: "Lock Floating Subtitles (Click-Through)")
                ) {
                    delegate.floatingSubtitles.toggleClickThrough()
                }
            }
            Divider()
            Button("Settings…") {
                delegate.showMainWindow()
                delegate.settingsNavigation.openSettings()
            }
            Divider()
            Button("Quit") { NSApp.terminate(nil) }
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let coordinator: CaptureCoordinator
    let engineSettings: EngineSettings
    let modelManager: ModelManager
    let floatingSubtitles: FloatingSubtitlePanelController
    /// Shared persistent history store; also feeds the sidebar's @Query.
    let history: MeetingHistoryStore?
    let storageError: String?
    /// Shared AI configuration used by every AI feature.
    let aiSettings: AISettings
    let settingsNavigation: SettingsNavigation
    /// User-managed local vocabulary for English speech recognition and translation glossary.
    let speechVocabularySettings: SpeechVocabularySettings
    /// Owns personal vocabulary editing and extraction for this app session.
    let vocabularyEditor: VocabularyEditorStore
    private var isTerminating = false

    override convenience init() {
        self.init(defaults: .standard)
    }

    init(defaults: UserDefaults) {
        let aiSettings = AISettings(defaults: defaults)
        self.aiSettings = aiSettings
        let speechVocabularySettings = SpeechVocabularySettings(defaults: defaults)
        self.speechVocabularySettings = speechVocabularySettings
        let engineSettings = EngineSettings(defaults: defaults)
        self.engineSettings = engineSettings
        let modelManager = ModelManager(settings: engineSettings)
        self.modelManager = modelManager
        vocabularyEditor = VocabularyEditorStore(aiSettings: aiSettings, settings: speechVocabularySettings)
        let coordinator = CaptureCoordinator(
            speechVocabularySettings: speechVocabularySettings,
            engineSettings: engineSettings,
            modelManager: modelManager,
            defaults: defaults
        )
        self.coordinator = coordinator
        self.floatingSubtitles = FloatingSubtitlePanelController(
            coordinator: coordinator,
            settings: engineSettings,
            onShowMainWindow: {
                NSApp.activate(ignoringOtherApps: true)
                for window in NSApp.windows where !(window is NSPanel) {
                    window.makeKeyAndOrderFront(nil)
                }
            }
        )
        settingsNavigation = SettingsNavigation(
            aiSettings: aiSettings,
            defaultInsights: coordinator.defaultInsights,
            vocabularyEditor: vocabularyEditor,
            engineSettings: engineSettings,
            modelManager: modelManager,
            coordinator: coordinator
        )
        do {
            history = try MeetingHistoryStore(configuration:
                ProcessInfo.processInfo.environment["XCTestBundlePath"] != nil
                    ? .init(isStoredInMemoryOnly: true) : MeetingHistoryStore.persistentConfiguration()
            )
            storageError = nil
        } catch {
            history = nil
            storageError = error.localizedDescription
        }
        super.init()
        coordinator.history = history
        coordinator.aiSettings = aiSettings
        // Wire the insight engine with the user's settings so live captions can be
        // summarized (and history meetings generated on demand).
        if let history {
            coordinator.insights = InsightEngine(settings: aiSettings, history: history)
        }
        aiSettings.onDisable = { [weak self] in
            self?.coordinator.cancelAIWork()
            self?.vocabularyEditor.importer.stop()
            self?.settingsNavigation.aiController.cancelRequests()
        }
    }

    func showMainWindow() {
        NSApp.activate(ignoringOtherApps: true)
        for window in NSApp.windows where !(window is NSPanel) {
            window.makeKeyAndOrderFront(nil)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)   // show in Dock; app has a main window

        // Hosted domain tests own their fixtures and must not restore real meetings
        // or request capture permissions from the unsigned test application.
        guard ProcessInfo.processInfo.environment["XCTestBundlePath"] == nil else { return }

        // Restore the last selection; interrupted meetings remain paused until resumed.
        coordinator.restoreSelection()
        modelManager.refreshStatus()

        // Pre-request microphone access once the app is frontmost.
        NSApp.activate(ignoringOtherApps: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            AVCaptureDevice.requestAccess(for: .audio) { _ in }
        }
    }

    /// Gracefully flush tail ASR, publish final board state, persist SwiftData, and stop `llama-server`
    /// before macOS exits the app. Bounded by the scheduler deadline so quit never hangs.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard ProcessInfo.processInfo.environment["XCTestBundlePath"] == nil else {
            return .terminateNow
        }
        return handleTerminationRequest { shouldTerminate in
            sender.reply(toApplicationShouldTerminate: shouldTerminate)
        }
    }

    func handleTerminationRequest(
        reply: @escaping @MainActor (Bool) -> Void
    ) -> NSApplication.TerminateReply {
        if isTerminating {
            return .terminateLater
        }
        if !coordinator.isRunning && !coordinator.hasRunningLocalServers {
            return coordinator.persistNow() ? .terminateNow : .terminateCancel
        }
        isTerminating = true
        Task { @MainActor [weak self] in
            guard let self else {
                reply(true)
                return
            }
            let saved = await self.coordinator.prepareForTermination(timeout: .seconds(5))
            if saved {
                reply(true)
            } else {
                self.isTerminating = false
                reply(false)
            }
        }
        return .terminateLater
    }

    /// Synchronous final fallback in case termination bypasses the async reply path.
    func applicationWillTerminate(_ notification: Notification) {
        coordinator.persistNow()
        coordinator.terminateExternalProcesses()
    }
}

private struct StorageFailureView: View {
    let message: String

    var body: some View {
        ContentUnavailableView {
            Label("Could Not Open Meeting Data", systemImage: "externaldrive.badge.exclamationmark")
        } description: {
            Text(message)
        }
        .padding(40)
    }
}
