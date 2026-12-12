import Foundation
import Observation

/// Orchestrates the meeting lifecycle and the local v2 capture -> Causal AGC / Silero VAD /
/// Smart Turn v3.2 -> MLX Apple Metal ASR -> TitaNet pre-AGC diarization -> Opus-MT / Hy-MT3
/// translation -> optional Live Rolling AI Refinement -> SwiftData persistence pipeline.
@MainActor
@Observable
final class CaptureCoordinator {
    let engineSettings: EngineSettings
    let modelManager: ModelManager
    let liveRollingRefiner = LiveRollingRefiner()
    private(set) var llamaServerStatus: LlamaServerStatus = .stopped
    private(set) var rollingLlamaServerStatus: LlamaServerStatus = .stopped
    var hasRunningLocalServers: Bool {
        llamaServerStatus != .stopped || rollingLlamaServerStatus != .stopped
    }
    var showLiveRefined: Bool = true

    var translateToChinese: Bool {
        get { engineSettings.translateToChinese }
        set {
            guard !isRunning, engineSettings.translateToChinese != newValue else { return }
            engineSettings.translateToChinese = newValue
            modelManager.refreshStatus()
            saveDraftSettings()
        }
    }

    var audioSource: AudioSourceMode { engineSettings.audioSource }
    private(set) var isSwitchingAudioSource = false
    var canSwitchAudioSource: Bool {
        !isTransitioning && !isSwitchingAudioSource && !isChangingMicrophone && audioTeardownWaiters == 0
    }

    private(set) var captionMyMic: Bool
    private(set) var sessionState: MeetingSessionState = .idle
    private(set) var statusMessage = ""
    private(set) var sessionStartedAt: Date?
    /// nil shows the mounted session, or the empty state when none is mounted.
    var selectedHistoryRecord: MeetingRecord? {
        didSet { persistSelection() }
    }

    private var pausedElapsed: TimeInterval = 0
    private var meetingStartedAt: Date?
    private var sessionID = UUID()

    var elapsedSeconds: TimeInterval {
        pausedElapsed + (sessionStartedAt.map { Date().timeIntervalSince($0) } ?? 0)
    }

    var isRunning: Bool { sessionState.hasActiveSession }
    var isPaused: Bool { sessionState == .paused }
    var isTransitioning: Bool {
        sessionState == .starting || sessionState == .pausing || sessionState == .stopping
    }

    let store = CaptionStore()
    let undoCenter = UndoToastCenter()
    let uiState = WorkspaceUIState()
    private(set) var pendingDeletedRecordIDs: Set<UUID> = []

    private let speechVocabularySettings: SpeechVocabularySettings
    let defaultInsights: DefaultInsightSettings
    private let defaults: UserDefaults
    private static let selectedMeetingKey = "selectedMeetingID"
    var history: MeetingHistoryStore?
    var insights: InsightEngine?
    var aiSettings: AISettings?
    private(set) var refinements: [UUID: MeetingRefinementController] = [:]
    @ObservationIgnored private var vocabularyEditors: [UUID: VocabularyEditorStore] = [:]

    private var activeRecord: MeetingRecord? {
        didSet { persistSelection() }
    }
    private var autosaveTask: Task<Void, Never>?
    var activeRecordID: UUID? { activeRecord?.id }
    var workspaceRecord: MeetingRecord? { selectedHistoryRecord ?? activeRecord }
    var globalVocabulary: [String] { speechVocabularySettings.phrases }
    var selectedRecordID: UUID? { selectedHistoryRecord?.id ?? activeRecordID }

    var canShowLiveRollingRefinementControls: Bool {
        if engineSettings.liveRollingRefinerBackend.isLocal { return true }
        return aiSettings?.isEnabled == true
    }

    var prefersRefinedInLiveDisplay: Bool {
        showLiveRefined && store.hasRefinedSections
    }

    private var llamaManager: LlamaServerManager?
    private var rollingLlamaManager: LlamaServerManager?
    private var rollingSetupTask: Task<Void, Never>?
    private var rollingSetupGeneration: UInt64 = 0
    private var rollingServerStarter: (@Sendable (LlamaServerManager.LaunchConfiguration) async throws -> Int)?
    private var activeCaptureClock: MeetingCaptureClock?
    private var pipeline: LocalSpeechPipeline?
    private(set) var meetingSpeakerTracker: SpeakerTracker?
    private var activeTeardownTask: Task<Bool, Never>?
    private var systemCapture: (any SystemAudioCapturing)?
    private var microphoneCapture: (any MicrophoneCapturing)?
    private var systemCaptureID: UUID?
    private var microphoneCaptureID: UUID?
    private let makeSystemCapture: (
        @escaping @Sendable ([Float], Double) -> Void,
        @escaping @Sendable (Error) -> Void
    ) -> any SystemAudioCapturing
    private let makeMicrophoneCapture: () -> any MicrophoneCapturing
    private var isChangingMicrophone = false
    @ObservationIgnored private var audioChangeTask: Task<Void, Never>?
    private var audioTeardownWaiters = 0

    init(
        speechVocabularySettings: SpeechVocabularySettings,
        engineSettings: EngineSettings? = nil,
        modelManager: ModelManager? = nil,
        defaults: UserDefaults = .standard,
        makeSystemCapture: @escaping (
            @escaping @Sendable ([Float], Double) -> Void,
            @escaping @Sendable (Error) -> Void
        ) -> any SystemAudioCapturing = { SystemAudioCaptureSCK(onAudio: $0, onError: $1) },
        makeMicrophoneCapture: @escaping () -> any MicrophoneCapturing = { MicrophoneCapture() }
    ) {
        self.speechVocabularySettings = speechVocabularySettings
        self.makeSystemCapture = makeSystemCapture
        self.makeMicrophoneCapture = makeMicrophoneCapture
        self.defaults = defaults
        let resolvedSettings = engineSettings ?? EngineSettings(defaults: defaults)
        self.engineSettings = resolvedSettings
        self.modelManager = modelManager ?? ModelManager(settings: resolvedSettings)
        self.captionMyMic = resolvedSettings.audioSource.includesMicrophone
        self.defaultInsights = DefaultInsightSettings(defaults: defaults)
        self.store.paragraphConfig = resolvedSettings.paragraphConfig
        self.llamaManager = LlamaServerManager { [weak self] status in
            Task { @MainActor [weak self] in
                self?.llamaServerStatus = status
            }
        }
        self.rollingLlamaManager = LlamaServerManager { [weak self] status in
            Task { @MainActor [weak self] in
                self?.rollingLlamaServerStatus = status
            }
        }
        self.speechVocabularySettings.onChange = { [weak self] _ in
            self?.pushLiveVocabularyUpdate()
        }
    }

    func syncParagraphConfig() {
        store.paragraphConfig = engineSettings.paragraphConfig
    }

    /// Push merged meeting + personal vocabulary to Qwen3-ASR context, Opus-MT drafts,
    /// Hy-MT3 glossary, and Live Rolling Refinement.
    func pushLiveVocabularyUpdate() {
        let effective = activeRecord?.effectiveVocabulary(global: globalVocabulary) ?? globalVocabulary
        liveRollingRefiner.updateVocabulary(effective)
        guard let pipeline else { return }
        Task { await pipeline.updateVocabulary(effective) }
    }

    /// Push updated meeting topic into active ASR, local translation, and live rolling refinement.
    func pushLiveTopicUpdate() {
        let topic = activeRecord.flatMap { $0.hasTitle ? $0.displayTitle : nil }
        liveRollingRefiner.updateTopic(topic)
        guard let pipeline else { return }
        Task { await pipeline.updateTopic(topic) }
    }

    /// Toggle Live Auto-Refine on/off (even during an active recording).
    func setLiveRollingRefinementEnabled(_ enabled: Bool) async {
        engineSettings.liveRollingRefinementEnabled = enabled
        modelManager.refreshStatus()
        guard sessionState == .recording else { return }
        if enabled {
            launchLiveRollingRefinerSetup(expectedSessionID: sessionID)
        } else {
            invalidateRollingSetup()
            liveRollingRefiner.cancelAll()
            await rollingLlamaManager?.stop()
        }
    }

    /// Switch Live Auto-Refine backend cleanly (cancels stale work, stops any unused local server,
    /// and reconfigures immediately if recording).
    func setLiveRollingRefinerBackend(_ backend: LiveRollingRefinerBackend) async {
        guard engineSettings.liveRollingRefinerBackend != backend else { return }
        engineSettings.liveRollingRefinerBackend = backend
        modelManager.refreshStatus()
        let myGen = invalidateRollingSetup()
        liveRollingRefiner.cancelAll()
        await rollingLlamaManager?.stop()
        guard rollingSetupGeneration == myGen,
              engineSettings.liveRollingRefinerBackend == backend,
              sessionState == .recording,
              engineSettings.liveRollingRefinementEnabled else { return }
        launchLiveRollingRefinerSetup(expectedSessionID: sessionID)
    }

    @discardableResult
    private func invalidateRollingSetup() -> UInt64 {
        rollingSetupGeneration &+= 1
        rollingSetupTask?.cancel()
        rollingSetupTask = nil
        return rollingSetupGeneration
    }

    /// One editing session per meeting, independent of the sheet lifecycle.
    func vocabularyEditor(for record: MeetingRecord, settings: AISettings) -> VocabularyEditorStore {
        if let editor = vocabularyEditors[record.id] { return editor }
        let meetingID = record.id
        let editor = VocabularyEditorStore(scope: .meeting, aiSettings: settings,
            readPhrases: { record.confirmedVocabulary },
            replacePhrases: { [weak self] phrases in
                guard let self, let history = self.history, let owner = try history.record(id: meetingID) else {
                    throw LLMError.invalidRequest(String(localized: "This meeting is no longer available."))
                }
                try history.replaceVocabulary(phrases, in: owner)
                if owner.id == self.activeRecordID {
                    self.pushLiveVocabularyUpdate()
                }
            })
        vocabularyEditors[meetingID] = editor
        return editor
    }

    func refinement(for record: MeetingRecord, settings: AISettings,
                    providerFactory: (() -> (any LLMProvider)?)? = nil) -> MeetingRefinementController? {
        if let controller = refinements[record.id] { return controller }
        guard let history else { return nil }
        let controller = MeetingRefinementController(meetingID: record.id, settings: settings,
            vocabulary: speechVocabularySettings, history: history, providerFactory: providerFactory)
        refinements[record.id] = controller
        return controller
    }

    func cancelAIWork() {
        insights?.cancelAll()
        if !engineSettings.liveRollingRefinerBackend.isLocal {
            invalidateRollingSetup()
        }
        if liveRollingRefiner.activeBackendIsLocal == false {
            liveRollingRefiner.cancelAll()
        }
        for refinement in refinements.values { refinement.invalidate() }
        for editor in vocabularyEditors.values { editor.importer.stop() }
    }

    func backgroundActivity(for meetingID: UUID) -> String? {
        var activities: [String] = []
        if meetingID == activeRecordID && liveRollingRefiner.isRefining {
            activities.append(String(localized: "Live auto-refining"))
        }
        if refinements[meetingID]?.isRefining == true { activities.append(String(localized: "Refining transcript")) }
        if refinements[meetingID]?.isGeneratingTitle == true { activities.append(String(localized: "Generating title")) }
        if insights?.isWorking(on: meetingID) == true { activities.append(String(localized: "Generating insights")) }
        return activities.isEmpty ? nil : activities.joined(separator: "; ")
    }

    // MARK: - Lifecycle

    func startGlobal() async {
        guard sessionState == .idle else { return }
        guard let history else {
            statusMessage = String(localized: "Cannot start a meeting because the history database is unavailable")
            return
        }

        modelManager.refreshStatus()
        if !modelManager.allRequiredModelsReady {
            let names = modelManager.missingRequiredGroups.map(\.group.localizedTitle).joined(separator: ", ")
            statusMessage = String(localized: "Required local models are missing: \(names). Open Settings › Models to download them.")
            return
        }

        do {
            if activeRecord == nil {
                activeRecord = try history.createDraft(
                    translateToChinese: translateToChinese,
                    insightTemplates: defaultInsights.templatesForNewMeeting()
                )
            }
            guard let record = activeRecord else { return }
            try history.beginCapture(record, translateToChinese: translateToChinese)
        } catch {
            statusMessage = String(localized: "Could not save the meeting: \(error.localizedDescription)")
            return
        }

        beginFreshSession()
        selectedHistoryRecord = nil
        let expectedSessionID = sessionID

        do {
            try await startCapturePipelines(
                sessionID: expectedSessionID,
                clockOffsetSeconds: 0,
                restoredSections: []
            )
        } catch {
            guard sessionID == expectedSessionID, sessionState == .starting else { return }
            var message = error.localizedDescription
            await abortPipelines()
            let preparedRecord = activeRecord
            resetSession(keepingTranscript: false)
            activeRecord = preparedRecord
            do {
                if let preparedRecord { try history.setStatus(preparedRecord, .draft) }
            } catch {
                message += String(localized: "; could not save the draft: \(error.localizedDescription)")
            }
            statusMessage = message
            return
        }

        guard sessionID == expectedSessionID, sessionState == .starting else { return }
        sessionState = .recording
        statusMessage = listeningStatusText()
        startAutosave()
        launchLiveRollingRefinerSetup(expectedSessionID: expectedSessionID)
    }

    @discardableResult
    func pause(translationTimeout: Duration = .seconds(5)) async -> Bool {
        audioTeardownWaiters += 1
        defer { audioTeardownWaiters -= 1 }
        await audioChangeTask?.value
        guard sessionState == .recording else { return false }
        freezeElapsedTime()
        if let id = activeRecordID { insights?.stopRecording(id) }
        sessionState = .pausing
        statusMessage = String(localized: "Pausing…")

        let task = Task<Bool, Never> { @MainActor in
            let translationsFinished = await finishCapturePipelines(
                preserveSpeakerTracker: true,
                translationTimeout: translationTimeout
            )
            sessionState = .paused
            do {
                try persistActiveRecord(status: .paused)
                statusMessage = translationsFinished
                    ? String(localized: "Paused")
                    : String(localized: "Paused; some translations are incomplete")
                return true
            } catch {
                statusMessage = String(localized: "Paused, but saving failed: \(error.localizedDescription)")
                return false
            }
        }
        activeTeardownTask = task
        let saved = await task.value
        if activeTeardownTask == task {
            activeTeardownTask = nil
        }
        return saved
    }

    func resume() async {
        guard sessionState == .paused, let activeRecord else { return }
        modelManager.refreshStatus()
        if !modelManager.allRequiredModelsReady {
            let names = modelManager.missingRequiredGroups.map(\.group.localizedTitle).joined(separator: ", ")
            statusMessage = String(localized: "Required local models are missing: \(names). Open Settings › Models to download them.")
            return
        }

        sessionState = .starting
        sessionStartedAt = Date()
        statusMessage = String(localized: "Starting…")
        let expectedSessionID = sessionID
        let clockOffset = max(
            pausedElapsed,
            (store.sections.compactMap(\.endOffsetSec).max() ?? 0) + 2.0
        )

        do {
            try history?.setStatus(activeRecord, .recording)
            try await startCapturePipelines(
                sessionID: expectedSessionID,
                clockOffsetSeconds: clockOffset,
                restoredSections: store.sections
            )
        } catch {
            guard sessionID == expectedSessionID, sessionState == .starting else { return }
            await abortPipelines()
            sessionStartedAt = nil
            sessionState = .paused
            do {
                try history?.setStatus(activeRecord, .paused)
            } catch {
                statusMessage = String(localized: "Could not resume or save the paused state: \(error.localizedDescription)")
                return
            }
            statusMessage = String(localized: "Could not resume: \(error.localizedDescription)")
            return
        }

        guard sessionID == expectedSessionID, sessionState == .starting else { return }
        sessionState = .recording
        statusMessage = listeningStatusText()
        startAutosave()
        launchLiveRollingRefinerSetup(expectedSessionID: expectedSessionID)
    }

    func stop() async {
        audioTeardownWaiters += 1
        defer { audioTeardownWaiters -= 1 }
        await audioChangeTask?.value
        guard sessionState.hasActiveSession, sessionState != .pausing, sessionState != .stopping else { return }
        if sessionStartedAt != nil { freezeElapsedTime() }
        if let id = activeRecordID { insights?.stopRecording(id) }
        sessionState = .stopping
        statusMessage = String(localized: "Finishing…")

        let task = Task<Bool, Never> { @MainActor in
            let translationsFinished = await finishCapturePipelines(preserveSpeakerTracker: false)
            let endedAt = currentEndedAt()

            guard let record = activeRecord, let history else {
                resetSession(keepingTranscript: true)
                return true
            }
            do {
                try history.finish(record, sections: store.sections, endedAt: endedAt)
            } catch {
                sessionState = .paused
                statusMessage = String(localized: "Could not save the meeting. Try ending it again: \(error.localizedDescription)")
                return false
            }

            selectedHistoryRecord = record
            resetSession(keepingTranscript: true)
            statusMessage = translationsFinished ? "" : String(localized: "Source text saved; some translations are incomplete")
            return true
        }
        activeTeardownTask = task
        _ = await task.value
        if activeTeardownTask == task {
            activeTeardownTask = nil
        }
    }

    @discardableResult
    func startNewMeeting(inheritingFrom source: MeetingRecord? = nil) async -> Bool {
        guard await suspendCurrent() else { return false }
        guard let history else {
            statusMessage = String(localized: "Cannot start a meeting because the history database is unavailable")
            return false
        }
        do {
            let draft: MeetingRecord
            if let source {
                draft = try history.createMeeting(inheritingFrom: source, translateToChinese: translateToChinese)
            } else {
                draft = try history.createDraft(translateToChinese: translateToChinese,
                    insightTemplates: defaultInsights.templatesForNewMeeting())
            }
            mountDraft(draft)
            selectedHistoryRecord = nil
            return true
        } catch {
            statusMessage = String(localized: "Could not create the meeting: \(error.localizedDescription)")
            return false
        }
    }

    func loadSession(_ record: MeetingRecord) async {
        guard record.meetingStatus != .ended, record.id != activeRecord?.id else { return }
        guard await suspendCurrent() else { return }
        do {
            if record.meetingStatus == .draft { mountDraft(record) }
            else { try mountPaused(record) }
            selectedHistoryRecord = nil
        } catch {
            statusMessage = String(localized: "Could not restore the meeting: \(error.localizedDescription)")
        }
    }

    func openHistory(_ record: MeetingRecord) async {
        guard record.meetingStatus == .ended, await suspendCurrent() else { return }
        resetSession(keepingTranscript: false)
        selectedHistoryRecord = record
    }

    func restoreSelection() {
        guard sessionState == .idle, let history else { return }
        do {
            let records = try history.unfinishedRecords()
            for record in records where record.meetingStatus == .recording {
                record.status = MeetingStatus.paused.rawValue
            }
            try history.save()

            let savedID = defaults.string(forKey: Self.selectedMeetingKey).flatMap(UUID.init(uuidString:))
            let savedRecord = try savedID.flatMap { try history.record(id: $0) }
            guard let record = try savedRecord ?? history.mostRecentRecord() else {
                defaults.removeObject(forKey: Self.selectedMeetingKey)
                return
            }
            try selectStoredRecord(record)
        } catch {
            statusMessage = String(localized: "Could not restore the previous meeting: \(error.localizedDescription)")
        }
    }

    func delete(_ record: MeetingRecord) {
        guard !(record.id == activeRecordID && isRunning), let history else { return }
        pendingDeletedRecordIDs.remove(record.id)
        let wasCurrent = selectedRecordID == record.id
        do {
            let wasActive = record.id == activeRecordID
            let wasSelected = selectedHistoryRecord?.id == record.id
            try history.delete(record)
            refinements.removeValue(forKey: record.id)?.invalidate()
            vocabularyEditors.removeValue(forKey: record.id)?.invalidate()
            insights?.cancelMeeting(record.id, deleting: true)
            if wasActive { resetSession(keepingTranscript: false) }
            if wasSelected {
                selectedHistoryRecord = nil
                if activeRecord == nil { resetSession(keepingTranscript: false) }
            }
        } catch {
            statusMessage = String(localized: "Could not delete: \(error.localizedDescription)")
            return
        }
        if wasCurrent && selectedRecordID == nil {
            do {
                if let next = try history.mostRecentRecord(excluding: pendingDeletedRecordIDs) {
                    try selectStoredRecord(next)
                }
            } catch {
                statusMessage = String(localized: "Meeting deleted, but another meeting could not be opened: \(error.localizedDescription)")
            }
        }
    }

    /// Optimistically hides a meeting and queues a reversible Undo toast before permanent deletion.
    func requestDelete(_ record: MeetingRecord) {
        guard !(record.id == activeRecordID && isRunning),
              !pendingDeletedRecordIDs.contains(record.id),
              let history else { return }
        let recordID = record.id
        let title = record.displayTitle
        let wasCurrent = selectedRecordID == recordID
        let wasActive = recordID == activeRecordID
        let wasSelected = selectedHistoryRecord?.id == recordID

        // Commit any earlier pending toast first so only one deferred delete is outstanding.
        undoCenter.commitPending()

        refinements[recordID]?.invalidate()
        insights?.cancelMeeting(recordID, deleting: false)
        pendingDeletedRecordIDs.insert(recordID)

        if wasActive {
            resetSession(keepingTranscript: false)
        }
        if wasSelected {
            selectedHistoryRecord = nil
            if activeRecord == nil { resetSession(keepingTranscript: false) }
        }
        if wasCurrent && selectedRecordID == nil {
            if let next = try? history.mostRecentRecord(excluding: pendingDeletedRecordIDs) {
                try? selectStoredRecord(next)
            }
        }

        undoCenter.enqueue(
            message: String(localized: "Deleted \u{201c}\(title)\u{201d}"),
            onUndo: { [weak self] in
                guard let self else { return }
                self.pendingDeletedRecordIDs.remove(recordID)
                guard let history = self.history, let restored = try history.record(id: recordID) else { return }
                if self.sessionState == .idle {
                    try self.selectStoredRecord(restored)
                }
            },
            onCommit: { [weak self] in
                guard let self else { return }
                self.pendingDeletedRecordIDs.remove(recordID)
                guard let history = self.history,
                      let existing = try? history.record(id: recordID),
                      !existing.isDeleted else { return }
                self.delete(existing)
            }
        )
    }

    @discardableResult
    func renameMeeting(_ record: MeetingRecord, title: String) -> Bool {
        guard let history else { return false }
        do {
            try history.renameMeeting(record, title: title)
            if record.id == activeRecordID {
                pushLiveTopicUpdate()
            }
            return true
        } catch {
            undoCenter.showNotice(String(localized: "Could not rename meeting: \(error.localizedDescription)"))
            return false
        }
    }

    @discardableResult
    func removeDefinition(
        _ definition: InsightDefinition,
        from record: MeetingRecord,
        undoCenter targetUndoCenter: UndoToastCenter? = nil
    ) -> Bool {
        guard let history else { return false }
        let recordID = record.id
        let activeUndoCenter = targetUndoCenter ?? undoCenter
        do {
            let snapshot = try history.removeDefinition(definition, from: record)
            insights?.cancel(InsightKey(meetingID: recordID, definitionID: snapshot.id))
            activeUndoCenter.enqueue(
                message: String(localized: "Removed \u{201c}\(snapshot.title)\u{201d}"),
                onUndo: { [weak self] in
                    guard let self, let history = self.history,
                          let owner = try history.record(id: recordID) else { return }
                    try history.restoreDefinition(snapshot, into: owner)
                }
            )
            return true
        } catch {
            activeUndoCenter.showNotice(error.localizedDescription)
            return false
        }
    }

    private func selectStoredRecord(_ record: MeetingRecord) throws {
        switch record.meetingStatus {
        case .ended:
            resetSession(keepingTranscript: false)
            selectedHistoryRecord = record
        case .draft:
            mountDraft(record)
            selectedHistoryRecord = nil
        case .paused, .recording:
            try mountPaused(record)
            selectedHistoryRecord = nil
        }
    }

    @discardableResult
    func persistNow() -> Bool {
        do {
            try persistActiveRecord(status: sessionState == .recording ? .recording : .paused)
            return true
        } catch {
            statusMessage = String(localized: "Could not save: \(error.localizedDescription)")
            return false
        }
    }

    /// Graceful termination path invoked by `applicationShouldTerminate(.terminateLater)`:
    /// flushes tail ASR, waits for pending translations up to `timeout`, saves SwiftData, and stops `llama-server`.
    /// Returns `true` if state was persisted cleanly, `false` if saving failed.
    @discardableResult
    func prepareForTermination(timeout: Duration = .seconds(5)) async -> Bool {
        undoCenter.commitPending()
        audioTeardownWaiters += 1
        defer { audioTeardownWaiters -= 1 }
        await audioChangeTask?.value
        switch sessionState {
        case .recording:
            return await pause(translationTimeout: timeout)
        case .starting:
            sessionID = UUID()
            freezeElapsedTime()
            sessionState = .paused
            await abortPipelines()
            return persistNow()
        case .pausing, .stopping:
            invalidateRollingSetup()
            liveRollingRefiner.cancelAll()
            if let teardown = activeTeardownTask {
                let saved = await teardown.value
                await llamaManager?.stop()
                await rollingLlamaManager?.stop()
                return saved
            }
            let saved = persistNow()
            await llamaManager?.stop()
            await rollingLlamaManager?.stop()
            return saved
        case .paused, .idle:
            invalidateRollingSetup()
            liveRollingRefiner.cancelAll()
            let saved = persistNow()
            await llamaManager?.stop()
            await rollingLlamaManager?.stop()
            return saved
        }
    }

    func terminateExternalProcesses() {
        undoCenter.commitPending()
        llamaManager?.terminateImmediately()
        rollingLlamaManager?.terminateImmediately()
    }

    /// Pure policy helper verifying whether microphone capture should open given source mode & mute state.
    static func shouldOpenMicrophone(sourceMode: AudioSourceMode, captionMyMic: Bool) -> Bool {
        sourceMode.includesMicrophone && captionMyMic
    }

    func applyFinishedSpeakerTracker(_ tracker: SpeakerTracker?, preserve: Bool) {
        if !preserve {
            meetingSpeakerTracker = nil
        } else if let tracker {
            meetingSpeakerTracker = tracker
        }
    }

    // MARK: - Capture & Local 5-Model Pipelines

    private func startCapturePipelines(
        sessionID expectedSessionID: UUID,
        clockOffsetSeconds: Double,
        restoredSections: [Section]
    ) async throws {
        guard let llamaManager else { return }
        store.paragraphConfig = engineSettings.paragraphConfig
        let effectiveVocabulary = activeRecord?.effectiveVocabulary(global: globalVocabulary) ?? globalVocabulary
        let meetingTopic = activeRecord.flatMap { $0.hasTitle ? $0.displayTitle : nil }
        let captureClock = MeetingCaptureClock(baseOffsetSeconds: clockOffsetSeconds)
        activeCaptureClock = captureClock
        let pipelineConfig = LocalPipelineConfiguration(
            modelsDirectoryURL: engineSettings.modelsDirectoryURL,
            resolvedASRTier: engineSettings.resolvedASRTier,
            resolvedTranslationTier: engineSettings.resolvedTranslationTier,
            translateToChinese: translateToChinese,
            draftTranslationEnabled: engineSettings.draftTranslationEnabled,
            commitModelFilename: engineSettings.commitModelFilename,
            smartTurnEnabled: engineSettings.smartTurnEnabled,
            needsDiarization: engineSettings.needsDiarization,
            speakerTrackerConfig: engineSettings.speakerTrackerConfig,
            initialSpeakerTracker: meetingSpeakerTracker,
            vadChunkedConfig: engineSettings.vadChunkedConfig,
            translationSchedulerConfig: engineSettings.translationSchedulerConfig,
            powerSavingMode: engineSettings.powerSavingMode,
            latencyEventLogEnabled: engineSettings.latencyEventLogEnabled,
            vocabulary: effectiveVocabulary,
            meetingTopic: meetingTopic,
            captureClock: captureClock,
            initialNextSentenceID: store.nextSectionID,
            restoredSections: restoredSections
        )

        let localPipeline = LocalSpeechPipeline(
            config: pipelineConfig,
            llamaManager: llamaManager,
            onStatus: { [weak self] message in
                await MainActor.run { [weak self] in
                    guard let self, self.sessionID == expectedSessionID else { return }
                    self.statusMessage = message
                }
            },
            onBoardPublish: { [weak self] snapshot in
                await MainActor.run { [weak self] in
                    guard let self, self.sessionID == expectedSessionID else { return }
                    self.store.applyBoardSnapshot(snapshot)
                    self.tickInsights()
                    self.liveRollingRefiner.tick(
                        sections: self.store.sections,
                        segmentTimes: self.store.segmentTimes
                    )
                }
            }
        )
        self.pipeline = localPipeline

        try await localPipeline.start()
        guard expectedSessionID == sessionID, sessionState == .starting else {
            await localPipeline.abort()
            throw CancellationError()
        }

        let sourceMode = engineSettings.audioSource
        if sourceMode.includesSystemAudio {
            try await startSystemCapture(pipeline: localPipeline, sessionID: expectedSessionID)
        }

        if Self.shouldOpenMicrophone(sourceMode: sourceMode, captionMyMic: captionMyMic) {
            do {
                try await startMicrophoneCapture(
                    pipeline: localPipeline,
                    sessionID: expectedSessionID
                )
            } catch {
                if sourceMode == .microphone {
                    throw error
                }
                guard sessionID == expectedSessionID, sessionState == .starting else { throw error }
                captionMyMic = false
                if !(error is CancellationError) {
                    statusMessage = String(localized: "Microphone unavailable; recording system audio only: \(error.localizedDescription)")
                }
            }
        }
    }

    private func startSystemCapture(
        pipeline: LocalSpeechPipeline,
        sessionID expectedSessionID: UUID
    ) async throws {
        guard systemCapture == nil else { return }
        let feed = try await pipeline.openSystemChannel()
        let captureID = UUID()
        systemCaptureID = captureID
        let capture = makeSystemCapture(
            { samples, rate in feed.send(samples, sampleRate: rate) },
            { [weak self] error in
                Task { @MainActor in
                    await self?.handleCaptureError(
                        error, isSystem: true, sessionID: expectedSessionID, captureID: captureID
                    )
                }
            }
        )
        systemCapture = capture
        do {
            try await capture.start()
            guard expectedSessionID == sessionID,
                  sessionState == .starting || sessionState == .recording else {
                throw CancellationError()
            }
        } catch {
            systemCaptureID = nil
            await capture.stop()
            if systemCapture === capture { systemCapture = nil }
            await pipeline.closeSystemChannel()
            throw error
        }
    }

    private func startMicrophoneCapture(
        pipeline: LocalSpeechPipeline,
        sessionID expectedSessionID: UUID
    ) async throws {
        guard microphoneCapture == nil else { return }
        let feed = try await pipeline.openMicrophoneChannel()
        let captureID = UUID()
        microphoneCaptureID = captureID
        let capture = makeMicrophoneCapture()
        capture.onAudio = { samples, rate in
            feed.send(samples, sampleRate: rate)
        }
        capture.onError = { [weak self] error in
            Task { @MainActor in
                await self?.handleCaptureError(
                    error, isSystem: false, sessionID: expectedSessionID, captureID: captureID
                )
            }
        }
        microphoneCapture = capture

        do {
            try await capture.start(deviceUID: engineSettings.microphoneDeviceUID)
            guard expectedSessionID == sessionID,
                  sessionState == .starting || sessionState == .recording else {
                throw CancellationError()
            }
        } catch {
            microphoneCaptureID = nil
            capture.stop()
            if microphoneCapture === capture { microphoneCapture = nil }
            await pipeline.closeMicrophoneChannel()
            throw error
        }
    }

    private func finishCapturePipelines(
        preserveSpeakerTracker: Bool,
        translationTimeout: Duration = .seconds(5)
    ) async -> Bool {
        autosaveTask?.cancel()
        autosaveTask = nil
        invalidateRollingSetup()
        liveRollingRefiner.cancelAll()
        activeCaptureClock = nil

        systemCaptureID = nil
        microphoneCaptureID = nil
        if let systemCapture { await systemCapture.stop() }
        microphoneCapture?.stop()
        self.systemCapture = nil
        microphoneCapture = nil

        let currentPipeline = pipeline
        pipeline = nil
        var translationsDone = true
        if let currentPipeline {
            let result = await currentPipeline.finishAndStop(translationTimeout: translationTimeout)
            applyFinishedSpeakerTracker(result.speakerTracker, preserve: preserveSpeakerTracker)
            translationsDone = result.translationsDone
        } else {
            applyFinishedSpeakerTracker(nil, preserve: preserveSpeakerTracker)
        }
        await rollingLlamaManager?.stop()
        return translationsDone
    }

    private func abortPipelines() async {
        autosaveTask?.cancel()
        autosaveTask = nil
        invalidateRollingSetup()
        liveRollingRefiner.cancelAll()
        activeCaptureClock = nil

        systemCaptureID = nil
        microphoneCaptureID = nil
        if let systemCapture { await systemCapture.stop() }
        microphoneCapture?.stop()
        self.systemCapture = nil
        microphoneCapture = nil

        let currentPipeline = pipeline
        pipeline = nil
        await currentPipeline?.abort()
        await rollingLlamaManager?.stop()
    }

    private func launchLiveRollingRefinerSetup(expectedSessionID: UUID) {
        let myGen = invalidateRollingSetup()
        rollingSetupTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.configureLiveRollingRefinerIfActive(
                expectedSessionID: expectedSessionID,
                generation: myGen
            )
            guard !Task.isCancelled,
                  self.rollingSetupGeneration == myGen,
                  self.sessionID == expectedSessionID,
                  self.sessionState == .recording else { return }
            self.liveRollingRefiner.tick(
                sections: self.store.sections,
                segmentTimes: self.store.segmentTimes,
                currentTimeSeconds: self.activeCaptureClock?.nowSeconds() ?? self.elapsedSeconds
            )
        }
    }

    /// Test helper enabling deterministic interleaving verification of rolling setup generation guards.
    func setRollingServerStarterForTesting(
        _ starter: (@Sendable (LlamaServerManager.LaunchConfiguration) async throws -> Int)?
    ) {
        rollingServerStarter = starter
    }

    func launchRollingSetupForTesting(recordingSession: Bool = true) {
        if recordingSession {
            sessionState = .recording
        }
        launchLiveRollingRefinerSetup(expectedSessionID: sessionID)
    }

    private func configureLiveRollingRefinerIfActive(
        expectedSessionID: UUID,
        generation: UInt64
    ) async {
        guard !Task.isCancelled, rollingSetupGeneration == generation else { return }
        guard engineSettings.liveRollingRefinementEnabled,
              canShowLiveRollingRefinementControls,
              sessionID == expectedSessionID,
              sessionState == .recording else {
            liveRollingRefiner.cancelAll()
            await rollingLlamaManager?.stop()
            return
        }

        let backendChoice = engineSettings.liveRollingRefinerBackend
        let backend: (any RollingRefinementBackend)?
        switch backendChoice {
        case .onlineAI:
            if let aiSettings, let provider = aiSettings.makeProvider() {
                backend = OnlineRollingRefinementBackend(
                    provider: provider,
                    isAIEnabled: { @MainActor [weak aiSettings] in
                        aiSettings?.isEnabled == true
                    }
                )
            } else {
                backend = nil
            }
        case .localQwen35_9B, .localGemma4_26B:
            if let filename = backendChoice.modelFilename {
                let modelURL = engineSettings.modelsDirectoryURL.appending(path: filename)
                let launchConfig = LlamaServerManager.LaunchConfiguration(
                    modelURL: modelURL,
                    nGPULayers: 99,
                    contextSize: 8192,
                    threads: engineSettings.powerSavingMode ? 2 : 4,
                    promptCache: true,
                    cacheRAMMiB: 2048,
                    startupTimeoutSeconds: 180
                )
                let port: Int?
                if let starter = rollingServerStarter {
                    port = try? await starter(launchConfig)
                } else if let rollingLlamaManager,
                          FileManager.default.fileExists(atPath: modelURL.path) {
                    port = try? await rollingLlamaManager.start(config: launchConfig)
                } else {
                    port = nil
                }
                if let port {
                    backend = LocalLlamaRollingRefinementBackend(
                        port: port,
                        family: LocalLLMFamily.detect(fromModelFilename: filename)
                    )
                } else {
                    backend = nil
                }
            } else {
                backend = nil
            }
        }

        // Superseded or cancelled tasks MUST exit immediately without touching the newer refiner or server.
        guard !Task.isCancelled, rollingSetupGeneration == generation else { return }

        guard sessionID == expectedSessionID,
              sessionState == .recording,
              engineSettings.liveRollingRefinementEnabled,
              engineSettings.liveRollingRefinerBackend == backendChoice,
              canShowLiveRollingRefinementControls,
              let backend else {
            liveRollingRefiner.cancelAll()
            if backendChoice.isLocal {
                await rollingLlamaManager?.stop()
            }
            return
        }

        let recordID = activeRecordID
        let effectiveVocabulary = activeRecord?.effectiveVocabulary(global: globalVocabulary) ?? globalVocabulary
        let meetingTopic = activeRecord.flatMap { $0.hasTitle ? $0.displayTitle : nil }
        let alreadyRefinedSources = Dictionary(
            uniqueKeysWithValues: store.sections.filter(\.hasRefinement).map { ($0.id, $0.sourceText) }
        )

        liveRollingRefiner.configure(
            backend: backend,
            translateToChinese: translateToChinese,
            meetingTopic: meetingTopic,
            vocabulary: effectiveVocabulary,
            priorGlossaryJSON: activeRecord?.glossaryJSON,
            alreadyRefinedSources: alreadyRefinedSources
        ) { [weak self] updates, glossaryJSON in
            guard let self, self.sessionID == expectedSessionID else { return .applied(0) }
            var acceptedUpdates: [Int: SectionRefinementUpdate] = [:]
            var persistPayload: [Int: (source: String, target: String?)] = [:]
            for (sectionID, update) in updates {
                guard let section = self.store.section(id: sectionID),
                      section.contentState == .sealed,
                      section.sourceText == update.originalSource else { continue }
                acceptedUpdates[sectionID] = update
                persistPayload[sectionID] = (source: update.refinedSource, target: update.refinedTarget)
            }
            guard !acceptedUpdates.isEmpty else { return .applied(0) }

            // Persist atomically BEFORE mutating `store.sections` so a failed save never leaves
            // live UI ahead of persisted history.
            if let recordID, let history = self.history {
                do {
                    guard let owner = try history.record(id: recordID) else { return .applied(0) }
                    try history.syncAndSaveLiveRollingRefinement(
                        sections: self.store.sections,
                        endedAt: self.currentEndedAt(),
                        bySectionID: persistPayload,
                        glossaryJSON: glossaryJSON,
                        to: owner
                    )
                } catch {
                    self.statusMessage = String(localized: "Live refinement save failed: \(error.localizedDescription)")
                    return .persistenceFailed
                }
            }

            let applied = self.store.applyRefinements(acceptedUpdates)
            return .applied(applied.count)
        }
    }

    private func stopMicrophoneCapture() async {
        microphoneCaptureID = nil
        let capture = microphoneCapture
        microphoneCapture = nil
        capture?.stop()
        await pipeline?.closeMicrophoneChannel()
    }

    /// Commits the preference only after the new input starts, so failure leaves the old input live.
    func setAudioSource(_ newSource: AudioSourceMode) async {
        guard canSwitchAudioSource, newSource != audioSource else { return }
        let previousSource = audioSource
        let nextMicEnabled = newSource.includesMicrophone
            && (previousSource == .system || captionMyMic)
        guard sessionState == .recording, let pipeline else {
            engineSettings.audioSource = newSource
            captionMyMic = nextMicEnabled
            modelManager.refreshStatus()
            return
        }
        isSwitchingAudioSource = true
        let expectedSessionID = sessionID
        let task = Task { @MainActor in
            defer { isSwitchingAudioSource = false }
            do {
                var speakerLabelsAvailable = true
                if newSource.includesSystemAudio && !previousSource.includesSystemAudio {
                    speakerLabelsAvailable = try await pipeline.prepareSystemDiarization(
                        enabled: engineSettings.speakerLabelsEnabled
                    )
                    try await startSystemCapture(pipeline: pipeline, sessionID: expectedSessionID)
                }
                if nextMicEnabled && !captionMyMic {
                    try await startMicrophoneCapture(pipeline: pipeline, sessionID: expectedSessionID)
                }
                if previousSource.includesSystemAudio && !newSource.includesSystemAudio {
                    systemCaptureID = nil
                    await systemCapture?.stop()
                    systemCapture = nil
                    await pipeline.closeSystemChannel()
                }
                if captionMyMic && !nextMicEnabled { await stopMicrophoneCapture() }
                engineSettings.audioSource = newSource
                captionMyMic = nextMicEnabled
                modelManager.refreshStatus()
                statusMessage = listeningStatusText()
                if !speakerLabelsAvailable {
                    statusMessage += " " + String(localized: "Speaker labels need the TitaNet model. Download it in Settings › Models.")
                }
            } catch {
                statusMessage = String(localized: "Could not switch audio source: \(error.localizedDescription)")
            }
        }
        audioChangeTask = task
        await task.value
        if audioChangeTask == task { audioChangeTask = nil }
    }

    func setCaptionMyMic(_ enabled: Bool) async {
        guard engineSettings.audioSource.includesMicrophone else {
            captionMyMic = false
            return
        }
        guard enabled != captionMyMic, canSwitchAudioSource else { return }
        isChangingMicrophone = true
        let task = Task { @MainActor in
            defer { isChangingMicrophone = false }
            await changeMicrophoneEnabled(enabled)
        }
        audioChangeTask = task
        await task.value
        if audioChangeTask == task { audioChangeTask = nil }
    }

    private func changeMicrophoneEnabled(_ enabled: Bool) async {
        captionMyMic = enabled
        guard sessionState == .recording, let pipeline else { return }
        if enabled {
            let expectedSessionID = sessionID
            do {
                try await startMicrophoneCapture(
                    pipeline: pipeline,
                    sessionID: expectedSessionID
                )
                guard sessionID == expectedSessionID, sessionState == .recording else { return }
                statusMessage = listeningStatusText()
            } catch {
                guard sessionID == expectedSessionID else { return }
                captionMyMic = false
                if !(error is CancellationError) {
                    statusMessage = String(localized: "Microphone unavailable: \(error.localizedDescription)")
                }
            }
        } else {
            await stopMicrophoneCapture()
            if sessionState == .recording {
                statusMessage = listeningStatusText()
            }
        }
    }

    /// Hot-switch microphone input device without interrupting the active meeting.
    func selectMicrophoneDevice(uid: String) {
        guard canSwitchAudioSource else { return }
        engineSettings.microphoneDeviceUID = uid
        guard sessionState == .recording, let microphoneCapture else { return }
        do {
            try microphoneCapture.switchDevice(uid: uid)
        } catch {
            statusMessage = String(localized: "Could not switch microphone: \(error.localizedDescription)")
        }
    }

    func listeningStatusText() -> String {
        switch engineSettings.audioSource {
        case .system: String(localized: "Listening to system audio…")
        case .microphone:
            captionMyMic
                ? String(localized: "Listening to microphone…")
                : String(localized: "Microphone muted")
        case .both:
            captionMyMic
                ? String(localized: "Listening to system audio and microphone…")
                : String(localized: "Listening to system audio…")
        }
    }

    private func handleCaptureError(
        _ error: Error,
        isSystem: Bool,
        sessionID expectedSessionID: UUID,
        captureID: UUID
    ) async {
        await audioChangeTask?.value
        guard sessionID == expectedSessionID else { return }
        guard captureID == (isSystem ? systemCaptureID : microphoneCaptureID) else { return }
        guard sessionState == .recording || sessionState == .starting else { return }
        if isSystem {
            statusMessage = String(localized: "System audio error: \(error.localizedDescription)")
        } else {
            await setCaptionMyMic(false)
            statusMessage = String(localized: "Microphone error; microphone captions stopped: \(error.localizedDescription)")
        }
    }

    // MARK: - Persistence and state helpers

    private func beginFreshSession() {
        sessionID = UUID()
        meetingSpeakerTracker = nil
        store.clear()
        store.paragraphConfig = engineSettings.paragraphConfig
        let now = Date()
        sessionStartedAt = now
        meetingStartedAt = now
        pausedElapsed = 0
        sessionState = .starting
        statusMessage = String(localized: "Starting…")
    }

    func generateInsight(_ configuration: InsightConfiguration, summary: Bool = false) {
        generateInsights(configuration: configuration, summary: summary, includeSummaryInBatch: false)
    }

    func generateAllInsights() {
        generateInsights(configuration: nil, summary: false, includeSummaryInBatch: false)
    }

    /// Primary inspector CTA: on Ended meetings runs both Meeting Insights summary and all custom insights
    /// in a single cancellable batch; on live/paused meetings runs all custom insights.
    func generatePrimaryInsights() {
        guard let record = workspaceRecord else { return }
        generateInsights(configuration: nil, summary: false, includeSummaryInBatch: record.meetingStatus == .ended)
    }

    private func generateInsights(
        configuration: InsightConfiguration?,
        summary: Bool,
        includeSummaryInBatch: Bool
    ) {
        guard let record = workspaceRecord, let insights else { return }
        let isLive = selectedHistoryRecord == nil && record.id == activeRecordID
        let sources = isLive
            ? InsightSource.capture(store.sections, includingProvisional: true)
            : InsightSource.capture(record.lines)
        let vocabulary = record.effectiveVocabulary(global: globalVocabulary)
        let duration = isLive ? elapsedSeconds : TimeInterval(record.durationSec)
        if let configuration {
            insights.generate(record: record, configuration: configuration, kind: summary ? .summary : .manual,
                              sources: sources, vocabulary: vocabulary, elapsedSeconds: duration)
        } else {
            insights.generateAll(
                record: record,
                sources: sources,
                vocabulary: vocabulary,
                elapsedSeconds: duration,
                includeSummary: includeSummaryInBatch
            )
        }
    }

    private func tickInsights() {
        guard sessionState == .recording, selectedHistoryRecord == nil, let record = activeRecord else { return }
        insights?.automaticTick(record: record, sections: store.sections,
                                 vocabulary: record.effectiveVocabulary(global: globalVocabulary),
                                 elapsedSeconds: elapsedSeconds)
    }

    private func freezeElapsedTime() {
        pausedElapsed = elapsedSeconds
        sessionStartedAt = nil
    }

    private func currentEndedAt() -> Date {
        (meetingStartedAt ?? Date()).addingTimeInterval(elapsedSeconds)
    }

    private func startAutosave() {
        if let activeRecord { insights?.startRecording(activeRecord, sections: store.sections) }
        autosaveTask?.cancel()
        autosaveTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(4))
                } catch {
                    return
                }
                guard let self, self.sessionState == .recording else { continue }
                self.tickInsights()
                self.liveRollingRefiner.tick(
                    sections: self.store.sections,
                    segmentTimes: self.store.segmentTimes,
                    currentTimeSeconds: self.activeCaptureClock?.nowSeconds() ?? self.elapsedSeconds
                )
                do {
                    try self.persistActiveRecord(status: .recording)
                } catch {
                    self.statusMessage = String(localized: "Autosave failed: \(error.localizedDescription)")
                }
            }
        }
    }

    private func persistActiveRecord(status: MeetingStatus) throws {
        guard let record = activeRecord, let history else { return }
        if record.meetingStatus == .draft {
            record.language = MeetingRecord.persistedLanguageValue(translateToChinese: translateToChinese)
            try history.save()
            return
        }
        try history.sync(
            record: record,
            sections: store.sections,
            endedAt: currentEndedAt(),
            status: status
        )
    }

    private func suspendCurrent() async -> Bool {
        switch sessionState {
        case .recording:
            guard await pause() else { return false }
        case .starting, .pausing, .stopping:
            return false
        case .paused:
            do {
                try persistActiveRecord(status: .paused)
            } catch {
                statusMessage = String(localized: "Could not save the meeting: \(error.localizedDescription)")
                return false
            }
        case .idle:
            return true
        }
        return true
    }

    private func mountPaused(_ record: MeetingRecord) throws {
        try history?.setStatus(record, .paused)
        resetSession(keepingTranscript: false)
        let lines = record.lines.sorted { $0.orderIndex < $1.orderIndex }
        store.paragraphConfig = engineSettings.paragraphConfig
        store.restore(sections: lines.map { line in
            (
                id: line.sectionId,
                speaker: line.speakerIdentity,
                source: line.sourceText,
                target: line.targetText,
                startedAt: line.spokenAt,
                segmentID: line.segmentId,
                startOffsetSec: line.startOffsetSec,
                endOffsetSec: line.endOffsetSec,
                refinedSource: line.refinedSource,
                refinedTarget: line.refinedTarget
            )
        }, translateToChinese: record.translateToChinese)
        sessionID = UUID()
        engineSettings.translateToChinese = record.translateToChinese
        modelManager.refreshStatus()
        meetingStartedAt = record.startedAt
        pausedElapsed = max(0, record.endedAt.timeIntervalSince(record.startedAt))
        sessionStartedAt = nil
        activeRecord = record
        sessionState = .paused
        statusMessage = String(localized: "Paused")
    }

    private func persistSelection() {
        if let id = selectedRecordID {
            defaults.set(id.uuidString, forKey: Self.selectedMeetingKey)
        } else {
            defaults.removeObject(forKey: Self.selectedMeetingKey)
        }
    }

    private func mountDraft(_ record: MeetingRecord) {
        resetSession(keepingTranscript: false)
        engineSettings.translateToChinese = record.translateToChinese
        modelManager.refreshStatus()
        activeRecord = record
    }

    func saveDraftSettings() {
        guard activeRecord?.meetingStatus == .draft else { return }
        persistNow()
    }

    private func resetSession(keepingTranscript: Bool) {
        if let id = activeRecordID { insights?.stopRecording(id) }
        invalidateRollingSetup()
        liveRollingRefiner.cancelAll()
        autosaveTask?.cancel()
        autosaveTask = nil
        activeCaptureClock = nil
        meetingSpeakerTracker = nil
        sessionID = UUID()
        activeRecord = nil
        sessionStartedAt = nil
        meetingStartedAt = nil
        pausedElapsed = 0
        sessionState = .idle
        if !keepingTranscript {
            store.clear()
            statusMessage = ""
        }
    }
}
