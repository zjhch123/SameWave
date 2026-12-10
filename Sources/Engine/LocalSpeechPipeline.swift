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

/// Captures a snapshot of active settings and vocabulary to spin up one live local 5-model session.
struct LocalPipelineConfiguration: Sendable {
    let modelsDirectoryURL: URL
    let translateToChinese: Bool
    let draftTranslationEnabled: Bool
    let commitModelFilename: String
    let needsDiarization: Bool
    let speakerTrackerConfig: SpeakerTrackerConfig
    let initialSpeakerTracker: SpeakerTracker?
    let vadChunkedConfig: VadChunkedConfig
    let vadMinSilenceSeconds: Double
    let translationSchedulerConfig: TranslationSchedulerConfig
    let powerSavingMode: Bool
    let latencyEventLogEnabled: Bool
    let vocabulary: [String]
    let captureClock: MeetingCaptureClock
    let initialNextSentenceID: Int
    let restoredSections: [Section]
}

/// Manages one audio channel (`system` or `microphone`) with its own `AudioResampler`,
/// `SileroVADEngine`, `VadChunkedASR`, `SentenceTracker`, and (for system audio) provisional
/// + final `SpeakerDiarizer` scheduling — all sharing one `ParakeetRecognizer` instance.
actor AudioChannelProcessor {
    private static let sampleRate: Double = 16_000.0
    private static let recentCapacity = 5 * 16_000   // 5 s ring buffer for 1.5 s peek windows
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

    private var recentSamples: [Float] = []
    private var lastFedEndSeconds: Double
    private var lastPeek: (segmentID: Int, elapsedSeconds: Double)?

    init(
        defaultSpeaker: Speaker,
        captureClock: MeetingCaptureClock,
        vad: any VADEngine,
        recognizer: any OfflineASRRecognizer,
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
            recentSamples.append(contentsOf: pcm16k)
            if recentSamples.count > Self.recentCapacity {
                recentSamples.removeFirst(recentSamples.count - Self.recentCapacity)
            }
        }

        let updates = await asr.accept(samples: pcm16k, chunkEndSeconds: chunkEndSeconds)
        await dispatch(updates)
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
            if update.isFinal, let samples = update.samples {
                let segID = update.segmentID
                let scheduler = self.scheduler
                let eventLog = self.eventLog
                await diarizeQueue.submit(.init(key: nil, tag: .work) {
                    let speakerUpdates = await diarizer.labelSegment(segmentID: segID, samples: samples)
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
            } else if !update.isFinal {
                await schedulePeekIfDue(update, diarizer: diarizer, queue: diarizeQueue)
            }
        }
    }

    private func schedulePeekIfDue(
        _ update: ASRUpdate,
        diarizer: SpeakerDiarizer,
        queue: CoalescingJobQueue<DiarizeKey, DiarizeTag>
    ) async {
        let elapsed = update.endSeconds - update.startSeconds
        guard elapsed >= Self.peekEverySeconds else { return }
        if let prev = lastPeek,
           prev.segmentID == update.segmentID,
           elapsed - prev.elapsedSeconds < Self.peekEverySeconds {
            return
        }
        // Align the 1.5s peek window to `update.endSeconds` in shared stream time.
        let lagSamples = max(0, Int(((lastFedEndSeconds - update.endSeconds) * Self.sampleRate).rounded()))
        let endIndex = recentSamples.count - lagSamples
        guard endIndex >= Self.peekWindowSamples else { return }
        let startIndex = endIndex - Self.peekWindowSamples
        let window = Array(recentSamples[startIndex..<endIndex])
        lastPeek = (update.segmentID, elapsed)

        let segID = update.segmentID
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

/// Owns the live 5-model local inference stack for an active meeting session:
/// Silero VAD -> shared Parakeet-TDT (with hotwords) -> TitaNet diarization (system only) ->
/// Opus-MT draft + Qwen3.5-2B (`llama-server`) incremental/final translation -> SubtitleBoard.
actor LocalSpeechPipeline {
    private let config: LocalPipelineConfiguration
    private let llamaManager: LlamaServerManager
    private let onStatus: @Sendable (String) async -> Void
    private let onBoardPublish: @Sendable (SubtitleBoardSnapshot) async -> Void

    private var recognizer: ParakeetRecognizer?
    private var draftTranslator: OpusMTTranslator?
    private var llmTranslator: QwenIncrementalTranslator?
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
        let maxRestored = config.restoredSections.compactMap(\.segmentID).max() ?? -2
        self.segmentIDAllocator = SentenceIDAllocator(startingAt: max(0, maxRestored + 1))
    }

    var activeVocabulary: [String] { latestVocabulary }

    /// Load required models, start `llama-server` when translating, and prepare the scheduler.
    func start() async throws {
        guard !isStarted else { return }

        let dir = config.modelsDirectoryURL
        let fm = FileManager.default
        let parakeetFiles = ParakeetRecognizer.ModelFiles(
            encoder: dir.appending(path: ModelManifest.parakeetEncoderRelativePath),
            decoder: dir.appending(path: ModelManifest.parakeetDecoderRelativePath),
            joiner: dir.appending(path: ModelManifest.parakeetJoinerRelativePath),
            tokens: dir.appending(path: ModelManifest.parakeetTokensRelativePath)
        )
        let titanetURL = dir.appending(path: ModelManifest.titanetFilename)
        let opusDir = dir.appending(path: ModelManifest.opusMTDir)
        let qwenURL = dir.appending(path: config.commitModelFilename)

        var missing: [String] = []
        let requiredGroups = ModelManifest.requiredGroups(
            translateToChinese: config.translateToChinese,
            draftTranslationEnabled: false,
            speakerLabelsEnabled: config.needsDiarization
        )
        for group in requiredGroups {
            if group == .qwen {
                if !fm.fileExists(atPath: qwenURL.path) {
                    missing.append(config.commitModelFilename)
                }
                continue
            }
            for entry in ModelManifest.files(in: group) {
                let path = dir.appending(path: entry.relativePath).path
                if !fm.fileExists(atPath: path) {
                    missing.append(URL(fileURLWithPath: entry.relativePath).lastPathComponent)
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

        // 1. Start bundled llama-server if translating to Chinese.
        var llmTranslator: QwenIncrementalTranslator?
        var draftTranslator: OpusMTTranslator?
        if config.translateToChinese {
            await onStatus(String(localized: "Loading local translation model…"))
            let port = try await llamaManager.start(config: .init(
                modelURL: qwenURL,
                nGPULayers: 99,
                contextSize: 4096,
                threads: 2,
                promptCache: false,
                startupTimeoutSeconds: 120
            ))
            let client = LlamaCompletionClient(port: port, cachePrompt: false)
            llmTranslator = QwenIncrementalTranslator(
                backend: client,
                compact: config.powerSavingMode,
                vocabulary: latestVocabulary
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

        // 2. Load single shared Parakeet-TDT model (always ready for live hotword updates).
        await onStatus(String(localized: "Loading speech recognition model…"))
        let recognizer = try ParakeetRecognizer(
            files: parakeetFiles,
            hotwords: latestVocabulary,
            hotwordsScore: 2.5,
            numThreads: 2,
            powerSaving: config.powerSavingMode
        )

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
                // On cold disk reload without voiceprints, continue speaker numbering past prior S<n>
                // so newly heard speakers are never falsely aliased onto pre-restart speaker labels.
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

        self.recognizer = recognizer
        self.draftTranslator = draftTranslator
        self.llmTranslator = llmTranslator
        self.diarizer = diarizer
        self.idAllocator = idAllocator
        self.scheduler = scheduler
        self.isStarted = true

        // Re-apply latestVocabulary in case an edit arrived while models were loading.
        let snapshotVocab = latestVocabulary
        await draftTranslator?.updateVocabulary(snapshotVocab)
        llmTranslator?.updateVocabulary(snapshotVocab)
        await recognizer.updateHotwords(snapshotVocab)
    }

    func openSystemChannel() throws -> AudioChannelFeed {
        if let systemFeed { return systemFeed }
        guard let recognizer, let idAllocator, let scheduler else {
            throw SherpaEngineError.initializationFailed("Pipeline not started")
        }
        let vadURL = config.modelsDirectoryURL.appending(path: ModelManifest.sileroVADFilename)
        let vad = try SileroVADEngine(
            modelURL: vadURL,
            threshold: 0.5,
            minSilenceSeconds: config.vadMinSilenceSeconds,
            powerSaving: config.powerSavingMode
        )
        let processor = AudioChannelProcessor(
            defaultSpeaker: .remote,
            captureClock: config.captureClock,
            vad: vad,
            recognizer: recognizer,
            vadConfig: config.vadChunkedConfig,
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
        guard let recognizer, let idAllocator, let scheduler else {
            throw SherpaEngineError.initializationFailed("Pipeline not started")
        }
        let vadURL = config.modelsDirectoryURL.appending(path: ModelManifest.sileroVADFilename)
        let vad = try SileroVADEngine(
            modelURL: vadURL,
            threshold: 0.5,
            minSilenceSeconds: config.vadMinSilenceSeconds,
            powerSaving: config.powerSavingMode
        )
        let processor = AudioChannelProcessor(
            defaultSpeaker: .mine,
            captureClock: config.captureClock,
            vad: vad,
            recognizer: recognizer,
            vadConfig: config.vadChunkedConfig,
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

    /// Update live vocabulary across Parakeet ASR hotwords, Opus-MT drafts, and Qwen live glossary.
    func updateVocabulary(_ phrases: [String]) async {
        latestVocabulary = phrases
        await recognizer?.updateHotwords(phrases)
        await draftTranslator?.updateVocabulary(phrases)
        llmTranslator?.updateVocabulary(phrases)
    }

    /// Drain audio channels, finalize open VAD segments, wait for pending translations,
    /// push the final board snapshot, and stop `llama-server`.
    /// Returns completion flag plus exported `SpeakerTracker` state so Pause → Resume keeps voiceprints.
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
        await llamaManager.stop()

        recognizer = nil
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
        await llamaManager.stop()
        recognizer = nil
        draftTranslator = nil
        llmTranslator = nil
        diarizer = nil
        scheduler = nil
        idAllocator = nil
        isStarted = false
    }
}
