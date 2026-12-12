import Foundation

enum LocalPipelineError: LocalizedError {
    case missingRequiredModels([String])

    var errorDescription: String? {
        switch self {
        case .missingRequiredModels(let items):
            String(localized: "Missing required local models: \(items.joined(separator: ", ")). Open Settings › Models to download them.")
        }
    }
}

/// Captures a snapshot of active settings and vocabulary to spin up one live local v2 session.
struct LocalPipelineConfiguration: Sendable {
    let modelsDirectoryURL: URL
    let resolvedASRTier: ASRTier
    let resolvedTranslationTier: LocalTranslationTier
    let translateToChinese: Bool
    let draftTranslationEnabled: Bool
    let commitModelFilename: String
    let smartTurnEnabled: Bool
    let needsDiarization: Bool
    let speakerTrackerConfig: SpeakerTrackerConfig
    let initialSpeakerTracker: SpeakerTracker?
    let vadChunkedConfig: VadChunkedConfig
    let translationSchedulerConfig: TranslationSchedulerConfig
    let powerSavingMode: Bool
    let latencyEventLogEnabled: Bool
    let vocabulary: [String]
    let meetingTopic: String?
    let captureClock: MeetingCaptureClock
    let initialNextSentenceID: Int
    let restoredSections: [Section]
}

/// Manages one audio channel (`system` or `microphone`) with its own `AudioResampler`,
/// `SileroVADEngine`, `VadChunkedASR` (with CausalSpeechAGC, Smart Turn v3.2, and 20s soft-split),
/// `SentenceTracker`, and (for system audio) provisional + final `SpeakerDiarizer` scheduling —
/// all sharing one serialized `MLXAudioRuntime` instance.
actor AudioChannelProcessor {
    private static let sampleRate: Double = 16_000.0
    private static let recentCapacity = 5 * 16_000   // 5 s ring buffer of pre-AGC raw audio for 1.5 s peek windows
    private static let peekWindowSamples = 24_000    // 1.5 s
    private static let peekEverySeconds = 1.5

    private enum DiarizeKey: Hashable, Sendable { case peek }
    private enum DiarizeTag: Equatable, Sendable { case work }

    private let defaultSpeaker: Speaker
    private let captureClock: MeetingCaptureClock
    private var resampler = AudioResampler()
    private let asr: VadChunkedASR
    private var sentenceTracker: SentenceTracker
    private let idAllocator: SentenceIDAllocator
    private let scheduler: TranslationScheduler
    private let diarizer: SpeakerDiarizer?
    private let diarizeQueue: CoalescingJobQueue<DiarizeKey, DiarizeTag>?
    private let eventLog: LatencyEventLog?

    /// Pre-AGC raw 16 kHz ring buffer kept strictly separate from AGC-conditioned ASR audio.
    private var recentRawSamples: [Float] = []
    private var lastFedEndSeconds: Double
    private var lastPeek: (segmentID: Int, elapsedSeconds: Double)?

    init(
        defaultSpeaker: Speaker,
        captureClock: MeetingCaptureClock,
        vad: any VADEngine,
        recognizer: any StreamingASRBackend,
        turnDetector: (any TurnEndDetector)?,
        vadConfig: VadChunkedConfig,
        segmentIDAllocator: SentenceIDAllocator,
        idAllocator: SentenceIDAllocator,
        scheduler: TranslationScheduler,
        diarizer: SpeakerDiarizer?,
        eventLog: LatencyEventLog?
    ) {
        self.defaultSpeaker = defaultSpeaker
        self.captureClock = captureClock
        self.lastFedEndSeconds = captureClock.baseOffsetSeconds
        self.asr = VadChunkedASR(
            vad: vad,
            recognizer: recognizer,
            turnDetector: turnDetector,
            config: vadConfig,
            segmentIDAllocator: segmentIDAllocator,
            clockOriginOffsetSeconds: captureClock.baseOffsetSeconds
        )
        self.sentenceTracker = SentenceTracker(maxWords: 40, allocator: idAllocator)
        self.idAllocator = idAllocator
        self.scheduler = scheduler
        self.diarizer = diarizer
        self.diarizeQueue = diarizer != nil ? CoalescingJobQueue<DiarizeKey, DiarizeTag>() : nil
        self.eventLog = eventLog
    }

    func process(rawSamples: [Float], inputSampleRate: Double, chunkEndSeconds: Double) async {
        let pcm16k = resampler.resample(rawSamples, from: inputSampleRate)
        guard !pcm16k.isEmpty else { return }

        lastFedEndSeconds = chunkEndSeconds
        if diarizer != nil {
            recentRawSamples.append(contentsOf: pcm16k)
            if recentRawSamples.count > Self.recentCapacity + 16_000 {
                recentRawSamples.removeFirst(recentRawSamples.count - Self.recentCapacity)
            }
        }

        let updates = await asr.accept(samples: pcm16k, chunkEndSeconds: chunkEndSeconds)
        await dispatch(updates)
        if let diarizer, let diarizeQueue, let span = await asr.activeSpeechSpan {
            await schedulePeekIfDue(
                segmentID: span.segmentID,
                startSeconds: span.startSeconds,
                endSeconds: span.endSeconds,
                diarizer: diarizer,
                queue: diarizeQueue
            )
        }
    }

    func flush() async {
        let updates = await asr.flush()
        await dispatch(updates)
        _ = await diarizeQueue?.waitIdle()
    }

    func stop() async {
        await diarizeQueue?.stop()
    }

    private func dispatch(_ updates: [ASRUpdate]) async {
        for update in updates {
            if let eventLog {
                await eventLog.record(update.isFinal ? "asr_final" : "asr_partial", payload: [
                    "seg": "\(update.segmentID)",
                    "start": String(format: "%.2f", update.startSeconds),
                    "end": String(format: "%.2f", update.endSeconds),
                    "committed": "\(update.committed.count)",
                    "tentative": "\(update.tentative.count)",
                    "upgraded": update.isUpgradedFinal ? "1" : "0",
                ])
            }
            // Record authoritative segment times before dispatching sentence events.
            await scheduler.setSegmentTime(
                segmentID: update.segmentID,
                startSeconds: update.startSeconds,
                endSeconds: update.endSeconds
            )
            let events = sentenceTracker.update(update)
            for event in events {
                await scheduler.handle(
                    event,
                    defaultSpeaker: defaultSpeaker,
                    captureClock: captureClock
                )
            }

            guard let diarizer, let diarizeQueue else { continue }
            if update.isFinal, let rawSamples = update.samples {
                let segID = update.segmentID
                let scheduler = self.scheduler
                let eventLog = self.eventLog
                await diarizeQueue.submit(.init(key: nil, tag: .work) {
                    let speakerUpdates = await diarizer.labelSegment(segmentID: segID, samples: rawSamples)
                    for item in speakerUpdates {
                        await scheduler.setSegmentSpeakers(segmentID: item.segmentID, spans: item.spans)
                    }
                    if let eventLog, let primary = speakerUpdates.first {
                        await eventLog.record("diarize", payload: [
                            "seg": "\(segID)",
                            "speaker": primary.spans.first?.label ?? "none",
                            "spans": "\(primary.spans.count)",
                        ])
                    }
                })
            }
        }
    }

    private func schedulePeekIfDue(
        segmentID: Int,
        startSeconds: Double,
        endSeconds: Double,
        diarizer: SpeakerDiarizer,
        queue: CoalescingJobQueue<DiarizeKey, DiarizeTag>
    ) async {
        let elapsed = endSeconds - startSeconds
        guard elapsed >= Self.peekEverySeconds else { return }
        if let prev = lastPeek,
           prev.segmentID == segmentID,
           elapsed - prev.elapsedSeconds < Self.peekEverySeconds {
            return
        }
        // Align the 1.5s pre-AGC raw peek window to `endSeconds` in shared stream time.
        let lagSamples = max(0, Int(((lastFedEndSeconds - endSeconds) * Self.sampleRate).rounded()))
        let endIndex = recentRawSamples.count - lagSamples
        guard endIndex >= Self.peekWindowSamples else { return }
        let startIndex = endIndex - Self.peekWindowSamples
        let window = Array(recentRawSamples[startIndex..<endIndex])
        lastPeek = (segmentID, elapsed)

        let segID = segmentID
        let scheduler = self.scheduler
        let eventLog = self.eventLog
        await queue.submit(.init(key: .peek, tag: .work) {
            if let spans = await diarizer.peek(segmentID: segID, elapsedSeconds: elapsed, window: window) {
                await scheduler.setSegmentSpeakers(segmentID: segID, spans: spans)
                if let eventLog {
                    await eventLog.record("speaker_peek", payload: [
                        "seg": "\(segID)",
                        "at": String(format: "%.2f", elapsed),
                        "speaker": spans.last?.label ?? "none",
                    ])
                }
            }
        })
    }
}

/// Non-blocking audio sink stamping every chunk on the shared `MeetingCaptureClock` and feeding an `AsyncStream`.
final class AudioChannelFeed: Sendable {
    private let continuation: AsyncStream<([Float], Double, Double)>.Continuation
    private let clock: MeetingCaptureClock

    init(
        continuation: AsyncStream<([Float], Double, Double)>.Continuation,
        clock: MeetingCaptureClock
    ) {
        self.continuation = continuation
        self.clock = clock
    }

    func send(_ samples: [Float], sampleRate: Double) {
        guard !samples.isEmpty else { return }
        continuation.yield((samples, sampleRate, clock.nowSeconds()))
    }

    func finish() {
        continuation.finish()
    }
}

/// Owns the live v2 local inference stack for an active meeting session:
/// Causal Speech AGC + Silero VAD + Smart Turn v3.2 -> MLX Apple Metal ASR (Two-Pass Parakeet v3 +
/// Qwen3-ASR 1.7B, or Lightweight Qwen3-ASR 0.6B) -> TitaNet pre-AGC diarization (system only) ->
/// Opus-MT draft + Hy-MT3 (`llama-server`, KV cached) translation -> SubtitleBoard.
actor LocalSpeechPipeline {
    private let config: LocalPipelineConfiguration
    private let llamaManager: LlamaServerManager
    private let onStatus: @Sendable (String) async -> Void
    private let onBoardPublish: @Sendable (SubtitleBoardSnapshot) async -> Void

    private var mlxRuntime: MLXAudioRuntime?
    private var asrBackend: (any StreamingASRBackend)?
    private var turnDetector: (any TurnEndDetector)?
    private var draftTranslator: OpusMTTranslator?
    private var llmTranslator: LocalLLMTranslator?
    private var diarizer: SpeakerDiarizer?
    private var scheduler: TranslationScheduler?
    private var idAllocator: SentenceIDAllocator?
    private var eventLog: LatencyEventLog?

    private var systemFeed: AudioChannelFeed?
    private var systemTask: Task<Void, Never>?
    private var systemProcessor: AudioChannelProcessor?

    private var microphoneFeed: AudioChannelFeed?
    private var microphoneTask: Task<Void, Never>?
    private var microphoneProcessor: AudioChannelProcessor?
    private let segmentIDAllocator: SentenceIDAllocator
    private var latestVocabulary: [String]
    private var latestTopic: String?

    private var isStarted = false

    init(
        config: LocalPipelineConfiguration,
        llamaManager: LlamaServerManager,
        onStatus: @escaping @Sendable (String) async -> Void,
        onBoardPublish: @escaping @Sendable (SubtitleBoardSnapshot) async -> Void
    ) {
        self.config = config
        self.llamaManager = llamaManager
        self.onStatus = onStatus
        self.onBoardPublish = onBoardPublish
        self.latestVocabulary = config.vocabulary
        self.latestTopic = config.meetingTopic
        let maxRestored = config.restoredSections.compactMap(\.segmentID).max() ?? -2
        self.segmentIDAllocator = SentenceIDAllocator(startingAt: max(0, maxRestored + 1))
    }

    var activeVocabulary: [String] { latestVocabulary }

    /// Load required models, start `llama-server` when translating, and prepare the scheduler.
    func start() async throws {
        guard !isStarted else { return }

        let dir = config.modelsDirectoryURL
        let fm = FileManager.default
        let resolvedASR = config.resolvedASRTier.resolved(powerSaving: config.powerSavingMode)
        let parakeetDir = dir.appending(path: ModelManifest.parakeetV3Dir)
        let qwenASRDir = dir.appending(
            path: resolvedASR == .twoPassHighAccuracy
                ? ModelManifest.qwen3ASR1_7BDir
                : ModelManifest.qwen3ASR0_6BDir
        )
        let smartTurnDir = dir.appending(path: ModelManifest.smartTurnDir)
        let titanetURL = dir.appending(path: ModelManifest.titanetFilename)
        let opusDir = dir.appending(path: ModelManifest.opusMTDir)
        let mtModelURL = dir.appending(path: config.commitModelFilename)

        var missing: [String] = []
        let requiredGroups = ModelManifest.requiredGroups(
            resolvedASRTier: resolvedASR,
            resolvedTranslationTier: config.resolvedTranslationTier,
            translateToChinese: config.translateToChinese,
            draftTranslationEnabled: false,
            speakerLabelsEnabled: config.needsDiarization
        )
        for group in requiredGroups {
            if group == .hyMT3_7B || group == .hyMT3_1_8B {
                if !fm.fileExists(atPath: mtModelURL.path) {
                    missing.append(config.commitModelFilename)
                }
                continue
            }
            for entry in ModelManifest.files(in: group) {
                let path = dir.appending(path: entry.relativePath).path
                if !fm.fileExists(atPath: path) {
                    missing.append(entry.relativePath)
                }
            }
        }
        if !missing.isEmpty {
            throw LocalPipelineError.missingRequiredModels(missing)
        }

        if config.latencyEventLogEnabled {
            let logFile = EngineSettings.defaultLogsDirectoryURL
                .appending(path: "session-\(DateFormat.fileStamp.string(from: Date())).jsonl")
            eventLog = try? LatencyEventLog(fileURL: logFile)
        }

        // 1. Start bundled llama-server with KV prompt caching if translating to Chinese.
        var llmTranslator: LocalLLMTranslator?
        var draftTranslator: OpusMTTranslator?
        if config.translateToChinese {
            await onStatus(String(localized: "Loading local translation model…"))
            let port = try await llamaManager.start(config: .init(
                modelURL: mtModelURL,
                nGPULayers: 99,
                contextSize: 4096,
                threads: config.powerSavingMode ? 2 : 4,
                promptCache: true,
                cacheRAMMiB: 2048,
                startupTimeoutSeconds: 120
            ))
            let client = LlamaTranslationClient(port: port, cachePrompt: true)
            llmTranslator = LocalLLMTranslator(
                backend: client,
                family: LocalLLMFamily.detect(fromModelFilename: config.commitModelFilename),
                vocabulary: latestVocabulary,
                meetingTopic: latestTopic
            )

            if config.draftTranslationEnabled {
                let hasOpus = ModelManifest.files(in: .opusMT).allSatisfy {
                    fm.fileExists(atPath: dir.appending(path: $0.relativePath).path)
                }
                if hasOpus {
                    await onStatus(String(localized: "Loading instant draft translator…"))
                    draftTranslator = try OpusMTTranslator(
                        modelDirectoryURL: opusDir,
                        targetToken: ">>cmn_Hans<<",
                        beamSize: 1,
                        numThreads: 2,
                        powerSaving: config.powerSavingMode,
                        vocabulary: latestVocabulary
                    )
                }
            }
        }

        // 2. Load serialized Apple Silicon Metal MLX ASR + optional Smart Turn v3.2.
        await onStatus(String(localized: "Loading speech recognition models…"))
        let runtime = MLXAudioRuntime(powerSaving: config.powerSavingMode)
        let smartTurnAvailable = config.smartTurnEnabled
            && ModelManifest.files(in: .smartTurn).allSatisfy {
                ModelManager.isFileValid(
                    atPath: dir.appending(path: $0.relativePath).path,
                    expectedBytes: $0.expectedBytes
                )
            }
        try await runtime.load(.init(
            resolvedTier: resolvedASR,
            parakeetDirectoryURL: resolvedASR == .twoPassHighAccuracy ? parakeetDir : nil,
            qwenASRDirectoryURL: qwenASRDir,
            smartTurnDirectoryURL: smartTurnAvailable ? smartTurnDir : nil,
            vocabulary: latestVocabulary,
            meetingTopic: latestTopic,
            powerSaving: config.powerSavingMode
        ))
        if !config.restoredSections.isEmpty {
            await runtime.seedRollingContext(from: config.restoredSections.map(\.sourceText))
        }
        let asrBackend = MLXStreamingASRBackend(
            runtime: runtime,
            upgradesSegmentOnFinal: true
        )
        let turnDetector: (any TurnEndDetector)? = await runtime.hasSmartTurn
            ? MLXSmartTurnDetector(runtime: runtime)
            : nil

        // 3. Load TitaNet speaker embedder for system audio diarization only when needed.
        var diarizer: SpeakerDiarizer?
        if config.needsDiarization {
            let embedder = try TitaNetEmbedder(
                modelURL: titanetURL,
                numThreads: 2,
                powerSaving: config.powerSavingMode
            )
            let initialTracker: SpeakerTracker
            if let existing = config.initialSpeakerTracker {
                initialTracker = existing.updatingConfig(config.speakerTrackerConfig)
            } else {
                let priorMax = SpeakerTracker.highestRemoteSpeakerNumber(in: config.restoredSections)
                initialTracker = SpeakerTracker(
                    config: config.speakerTrackerConfig,
                    startingSpeakerNumber: priorMax
                )
            }
            diarizer = SpeakerDiarizer(
                embedder: embedder,
                config: config.speakerTrackerConfig,
                initialTracker: initialTracker
            )
        }

        let idAllocator = SentenceIDAllocator(startingAt: config.initialNextSentenceID)
        let scheduler = TranslationScheduler(
            draft: draftTranslator,
            llm: llmTranslator,
            config: config.translationSchedulerConfig,
            translateEnabled: config.translateToChinese,
            publishInterval: .milliseconds(100),
            eventLog: eventLog,
            onPublish: onBoardPublish
        )
        if !config.restoredSections.isEmpty {
            await scheduler.seedRestored(config.restoredSections)
        }

        self.mlxRuntime = runtime
        self.asrBackend = asrBackend
        self.turnDetector = turnDetector
        self.draftTranslator = draftTranslator
        self.llmTranslator = llmTranslator
        self.diarizer = diarizer
        self.idAllocator = idAllocator
        self.scheduler = scheduler
        self.isStarted = true

        // Re-apply latestVocabulary and latestTopic in case an edit arrived while models were loading.
        let snapshotVocab = latestVocabulary
        let snapshotTopic = latestTopic
        await draftTranslator?.updateVocabulary(snapshotVocab)
        llmTranslator?.updateVocabulary(snapshotVocab)
        llmTranslator?.updateTopic(snapshotTopic)
        await runtime.updateVocabulary(snapshotVocab)
        await runtime.updateTopic(snapshotTopic)
    }

    private var effectiveVadConfig: VadChunkedConfig {
        var cfg = config.vadChunkedConfig
        if config.powerSavingMode {
            cfg.decodeIntervalSeconds = max(
                cfg.decodeIntervalSeconds,
                VadChunkedConfig.powerSavingDecodeIntervalSeconds
            )
            cfg.adaptiveInterval = true
            cfg.adaptiveIntervalDivisor = min(
                max(1, cfg.adaptiveIntervalDivisor),
                VadChunkedConfig.powerSavingAdaptiveDivisor
            )
        }
        return cfg
    }

    func openSystemChannel() throws -> AudioChannelFeed {
        if let systemFeed { return systemFeed }
        guard let asrBackend, let idAllocator, let scheduler else {
            throw SherpaEngineError.initializationFailed("Pipeline not started")
        }
        let vadURL = config.modelsDirectoryURL.appending(path: ModelManifest.sileroVADFilename)
        let vad = try SileroVADEngine(
            modelURL: vadURL,
            threshold: 0.5,
            powerSaving: config.powerSavingMode
        )
        let processor = AudioChannelProcessor(
            defaultSpeaker: .remote,
            captureClock: config.captureClock,
            vad: vad,
            recognizer: asrBackend,
            turnDetector: turnDetector,
            vadConfig: effectiveVadConfig,
            segmentIDAllocator: segmentIDAllocator,
            idAllocator: idAllocator,
            scheduler: scheduler,
            diarizer: diarizer,
            eventLog: eventLog
        )
        let (stream, continuation) = AsyncStream<([Float], Double, Double)>.makeStream(
            bufferingPolicy: .bufferingNewest(200)
        )
        let feed = AudioChannelFeed(continuation: continuation, clock: config.captureClock)
        systemProcessor = processor
        systemFeed = feed
        systemTask = Task(priority: config.powerSavingMode ? .utility : .userInitiated) {
            for await (samples, rate, endSec) in stream {
                if Task.isCancelled { break }
                await processor.process(rawSamples: samples, inputSampleRate: rate, chunkEndSeconds: endSec)
            }
            await processor.flush()
        }
        return feed
    }

    func openMicrophoneChannel() throws -> AudioChannelFeed {
        if let microphoneFeed { return microphoneFeed }
        guard let asrBackend, let idAllocator, let scheduler else {
            throw SherpaEngineError.initializationFailed("Pipeline not started")
        }
        let vadURL = config.modelsDirectoryURL.appending(path: ModelManifest.sileroVADFilename)
        let vad = try SileroVADEngine(
            modelURL: vadURL,
            threshold: 0.5,
            powerSaving: config.powerSavingMode
        )
        let processor = AudioChannelProcessor(
            defaultSpeaker: .mine,
            captureClock: config.captureClock,
            vad: vad,
            recognizer: asrBackend,
            turnDetector: turnDetector,
            vadConfig: effectiveVadConfig,
            segmentIDAllocator: segmentIDAllocator,
            idAllocator: idAllocator,
            scheduler: scheduler,
            diarizer: nil,
            eventLog: eventLog
        )
        let (stream, continuation) = AsyncStream<([Float], Double, Double)>.makeStream(
            bufferingPolicy: .bufferingNewest(200)
        )
        let feed = AudioChannelFeed(continuation: continuation, clock: config.captureClock)
        microphoneProcessor = processor
        microphoneFeed = feed
        microphoneTask = Task(priority: config.powerSavingMode ? .utility : .userInitiated) {
            for await (samples, rate, endSec) in stream {
                if Task.isCancelled { break }
                await processor.process(rawSamples: samples, inputSampleRate: rate, chunkEndSeconds: endSec)
            }
            await processor.flush()
        }
        return feed
    }

    /// Loads only the optional speaker model; recognition and translation remain warm.
    func prepareSystemDiarization(enabled: Bool) throws -> Bool {
        guard enabled, diarizer == nil else { return true }
        let url = config.modelsDirectoryURL.appending(path: ModelManifest.titanetFilename)
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        let embedder = try TitaNetEmbedder(
            modelURL: url, numThreads: 2, powerSaving: config.powerSavingMode
        )
        let tracker = config.initialSpeakerTracker?.updatingConfig(config.speakerTrackerConfig)
            ?? SpeakerTracker(
                config: config.speakerTrackerConfig,
                startingSpeakerNumber: SpeakerTracker.highestRemoteSpeakerNumber(in: config.restoredSections)
            )
        diarizer = SpeakerDiarizer(
            embedder: embedder, config: config.speakerTrackerConfig, initialTracker: tracker
        )
        return true
    }

    func closeSystemChannel() async {
        systemFeed?.finish()
        systemFeed = nil
        await systemTask?.value
        systemTask = nil
        systemProcessor = nil
        await scheduler?.publishNow()
    }

    func closeMicrophoneChannel() async {
        microphoneFeed?.finish()
        microphoneFeed = nil
        await microphoneTask?.value
        microphoneTask = nil
        microphoneProcessor = nil
        await scheduler?.publishNow()
    }

    /// Update live vocabulary across Qwen3-ASR context, Opus-MT drafts, and Hy-MT3 glossary immediately.
    func updateVocabulary(_ phrases: [String]) async {
        latestVocabulary = phrases
        await mlxRuntime?.updateVocabulary(phrases)
        await draftTranslator?.updateVocabulary(phrases)
        llmTranslator?.updateVocabulary(phrases)
    }

    /// Update the 1-line meeting topic across Qwen3-ASR and local translation without reloading models.
    func updateTopic(_ topic: String?) async {
        latestTopic = topic
        await mlxRuntime?.updateTopic(topic)
        llmTranslator?.updateTopic(topic)
    }

    /// Drain audio channels, finalize open VAD segments, wait for pending translations,
    /// push the final board snapshot, unload MLX models, and stop `llama-server`.
    func finishAndStop(translationTimeout: Duration = .seconds(5)) async -> (translationsDone: Bool, speakerTracker: SpeakerTracker?) {
        systemFeed?.finish()
        microphoneFeed?.finish()
        systemFeed = nil
        microphoneFeed = nil

        await systemTask?.value
        await microphoneTask?.value
        systemTask = nil
        microphoneTask = nil
        systemProcessor = nil
        microphoneProcessor = nil

        let exportedTracker: SpeakerTracker?
        if let diarizer {
            exportedTracker = await diarizer.exportTrackerState()
        } else {
            exportedTracker = nil
        }

        let translationsDone: Bool
        if let scheduler {
            translationsDone = await scheduler.waitUntilIdle(timeout: translationTimeout)
            if !translationsDone {
                await scheduler.finalizeIncompleteAfterTimeout()
            } else {
                await scheduler.stop()
            }
            await scheduler.publishNow()
        } else {
            translationsDone = true
        }

        await eventLog?.close()
        eventLog = nil
        await mlxRuntime?.unload()
        await llamaManager.stop()

        mlxRuntime = nil
        asrBackend = nil
        turnDetector = nil
        draftTranslator = nil
        llmTranslator = nil
        diarizer = nil
        scheduler = nil
        idAllocator = nil
        isStarted = false
        return (translationsDone, exportedTracker)
    }

    /// Immediate cancellation path (e.g. startup failure).
    func abort() async {
        systemFeed?.finish()
        microphoneFeed?.finish()
        systemTask?.cancel()
        microphoneTask?.cancel()
        systemFeed = nil
        microphoneFeed = nil
        systemTask = nil
        microphoneTask = nil
        await systemProcessor?.stop()
        await microphoneProcessor?.stop()
        systemProcessor = nil
        microphoneProcessor = nil
        await scheduler?.stop()
        await eventLog?.close()
        eventLog = nil
        await mlxRuntime?.unload()
        await llamaManager.stop()
        mlxRuntime = nil
        asrBackend = nil
        turnDetector = nil
        draftTranslator = nil
        llmTranslator = nil
        diarizer = nil
        scheduler = nil
        idAllocator = nil
        isStarted = false
    }
}
