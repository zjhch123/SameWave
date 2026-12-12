import Darwin
import Foundation
import XCTest
@testable import SameWave

// MARK: - Timing Wrappers (Production Protocol Boundaries)

private actor TimedASRBackend: StreamingASRBackend {
    nonisolated let upgradesSegmentOnFinal: Bool
    private let base: MLXStreamingASRBackend
    private var totalSeconds: Double = 0
    private var previewMs: [Double] = []
    private var finalMs: [Double] = []

    init(_ base: MLXStreamingASRBackend) {
        self.base = base
        self.upgradesSegmentOnFinal = base.upgradesSegmentOnFinal
    }

    func resetMetrics() {
        totalSeconds = 0
        previewMs.removeAll(keepingCapacity: true)
        finalMs.removeAll(keepingCapacity: true)
    }

    func metrics() -> (totalSeconds: Double, callCount: Int, previewMs: [Double], finalMs: [Double]) {
        (totalSeconds, previewMs.count + finalMs.count, previewMs, finalMs)
    }

    func transcribePreview(samples: [Float]) async -> String {
        let start = ContinuousClock.now
        let text = await base.transcribePreview(samples: samples)
        let dur = start.duration(to: .now)
        totalSeconds += dur.secondsDouble
        previewMs.append(dur.millisecondsDouble)
        return text
    }

    func transcribeFinal(samples: [Float], durationSeconds: Double) async -> String {
        let start = ContinuousClock.now
        let text = await base.transcribeFinal(samples: samples, durationSeconds: durationSeconds)
        let dur = start.duration(to: .now)
        totalSeconds += dur.secondsDouble
        finalMs.append(dur.millisecondsDouble)
        return text
    }
}

private actor TimedTurnDetector: TurnEndDetector {
    private let base: MLXSmartTurnDetector
    private var latenciesMs: [Double] = []

    init(_ base: MLXSmartTurnDetector) {
        self.base = base
    }

    func resetMetrics() {
        latenciesMs.removeAll(keepingCapacity: true)
    }

    func takeLatenciesMs() -> [Double] {
        latenciesMs
    }

    func predictTurnComplete(samples: [Float]) async -> Float {
        let start = ContinuousClock.now
        let prob = await base.predictTurnComplete(samples: samples)
        latenciesMs.append(start.duration(to: .now).millisecondsDouble)
        return prob
    }
}

private actor TimedSpeakerEmbedder: SpeakerEmbedderProtocol {
    private let base: TitaNetEmbedder
    private var latenciesMs: [Double] = []

    init(_ base: TitaNetEmbedder) {
        self.base = base
    }

    func resetMetrics() {
        latenciesMs.removeAll(keepingCapacity: true)
    }

    func takeLatenciesMs() -> [Double] {
        latenciesMs
    }

    func embed(samples: [Float]) async -> [Float] {
        let start = ContinuousClock.now
        let vector = await base.embed(samples: samples)
        latenciesMs.append(start.duration(to: .now).millisecondsDouble)
        return vector
    }
}

private actor TimedDraftTranslator: DraftTranslatorProtocol {
    private let base: OpusMTTranslator
    private var latenciesMs: [Double] = []

    init(_ base: OpusMTTranslator) {
        self.base = base
    }

    func resetMetrics() {
        latenciesMs.removeAll(keepingCapacity: true)
    }

    func takeLatenciesMs() -> [Double] {
        latenciesMs
    }

    func updateVocabulary(_ phrases: [String]) async {
        await base.updateVocabulary(phrases)
    }

    func translate(_ text: String) async throws -> String {
        let start = ContinuousClock.now
        let output = try await base.translate(text)
        latenciesMs.append(start.duration(to: .now).millisecondsDouble)
        return output
    }
}

private actor TimedIncrementalTranslator: IncrementalTranslatorProtocol {
    private let base: LocalLLMTranslator
    private var allMs: [Double] = []
    private var commitMs: [Double] = []
    private var finalMs: [Double] = []

    init(_ base: LocalLLMTranslator) {
        self.base = base
    }

    func resetMetrics() {
        allMs.removeAll(keepingCapacity: true)
        commitMs.removeAll(keepingCapacity: true)
        finalMs.removeAll(keepingCapacity: true)
    }

    func takeLatencies() -> (allMs: [Double], commitMs: [Double], finalMs: [Double]) {
        (allMs, commitMs, finalMs)
    }

    func updateVocabulary(_ phrases: [String]) {
        base.updateVocabulary(phrases)
    }

    func updateTopic(_ topic: String?) {
        base.updateTopic(topic)
    }

    func translate(_ text: String, context: [TranslationContextPair]) async throws -> String {
        let start = ContinuousClock.now
        let output = try await base.translate(text, context: context)
        let ms = start.duration(to: .now).millisecondsDouble
        allMs.append(ms)
        finalMs.append(ms)
        return output
    }

    func continueTranslation(
        source: String,
        targetPrefix: String,
        context: [TranslationContextPair],
        partial: Bool
    ) async throws -> String {
        let start = ContinuousClock.now
        let output = try await base.continueTranslation(
            source: source,
            targetPrefix: targetPrefix,
            context: context,
            partial: partial
        )
        let ms = start.duration(to: .now).millisecondsDouble
        allMs.append(ms)
        if partial {
            commitMs.append(ms)
        } else {
            finalMs.append(ms)
        }
        return output
    }
}

// MARK: - Manifest & Result Schemas

private struct EvalManifest: Decodable {
    let version: Int
    let clips: [EvalClip]
}

private struct EvalClip: Decodable {
    let id: String
    let bucket: String
    let audio_path: String
    let duration_sec: Double
    let vocabulary: [String]
    let has_speaker_ground_truth: Bool
    let has_zh_reference: Bool
}

private struct BenchmarkReport: Encodable {
    let run_label: String
    let timestamp: String
    let config: BenchmarkConfigSnapshot
    let clips: [BenchmarkClipResult]
}

private struct BenchmarkConfigSnapshot: Encodable {
    let eval_dir: String
    let models_dir: String
    let asr_tier: String
    let parakeet_dir: String?
    let qwen_asr_dir: String
    let smart_turn_enabled: Bool
    let agc_enabled: Bool
    let silero_vad: String
    let titanet: String
    let opus_mt_dir: String
    let qwen_model: String
    let min_silence_seconds: Double
    let vad_threshold: Float
    let decode_interval_seconds: Double
    let adaptive_interval: Bool
    let adaptive_interval_divisor: Int
    let max_segment_seconds: Double
    let power_saving: Bool
    let disable_vocab: Bool
    let diarization_enabled: Bool
    let translation_enabled: Bool
    let draft_translation_enabled: Bool
    let final_mode: String
    let new_speaker_threshold: Float
    let update_speaker_threshold: Float
    let max_speakers: Int
    let paragraph_pause_seconds: Double
    let split_paragraph_on_speaker: Bool
}

private struct BenchmarkLatencies: Encodable {
    let asr_preview_ms: [Double]
    let asr_final_ms: [Double]
    let smart_turn_ms: [Double]
    let opus_ms: [Double]
    let qwen_ms: [Double]
    let qwen_commit_ms: [Double]
    let qwen_final_ms: [Double]
    let titanet_ms: [Double]
}

private struct BenchmarkParagraphItem: Encodable {
    let id: Int
    let speaker: String
    let section_ids: [Int]
    let source_text: String
    let target_text: String
}

private struct BenchmarkParagraphSummary: Encodable {
    let count: Int
    let items: [BenchmarkParagraphItem]
}

private struct BenchmarkSectionOutput: Encodable {
    let id: Int
    let speaker: String
    let segment_id: Int?
    let start_sec: Double?
    let end_sec: Double?
    let source_text: String
    let target_text: String
    let translation_state: String
}

private struct BenchmarkClipResult: Encodable {
    let id: String
    let bucket: String
    let audio_path: String
    let audio_duration_sec: Double
    let asr_compute_sec: Double
    let asr_decode_calls: Int
    let asr_rtf: Double
    let total_wall_sec: Double
    let peak_rss_mb: Double
    let host_rss_mb: Double
    let llama_rss_mb: Double
    let translations_drained: Bool
    let vocabulary_applied: [String]
    let latencies: BenchmarkLatencies
    let paragraphs: BenchmarkParagraphSummary
    let sections: [BenchmarkSectionOutput]
}

// MARK: - Silent Pure-Memory WAV Reader & Resource Probes

private enum SilentWAVReader {
    enum WAVError: LocalizedError {
        case invalidHeader(String)
        case unsupportedFormat(String)

        var errorDescription: String? {
            switch self {
            case .invalidHeader(let msg): "Invalid WAV header: \(msg)"
            case .unsupportedFormat(let msg): "Unsupported WAV format: \(msg)"
            }
        }
    }

    /// Parse a 16 kHz mono 16-bit PCM RIFF/WAVE file strictly in memory (zero audio output).
    static func readMono16kFloatSamples(from url: URL) throws -> [Float] {
        let data = try Data(contentsOf: url)
        guard data.count >= 44 else {
            throw WAVError.invalidHeader("File too small (\(data.count) bytes)")
        }
        guard ascii(data, 0, 4) == "RIFF", ascii(data, 8, 4) == "WAVE" else {
            throw WAVError.invalidHeader("Missing RIFF/WAVE signature")
        }

        var cursor = 12
        var audioFormat: UInt16 = 0
        var channels: UInt16 = 0
        var sampleRate: UInt32 = 0
        var bitsPerSample: UInt16 = 0
        var foundFmt = false
        var pcmRange: Range<Int>?

        while cursor + 8 <= data.count {
            let chunkID = ascii(data, cursor, 4)
            let chunkSize = Int(readUInt32LE(data, cursor + 4))
            let bodyStart = cursor + 8
            let bodyEnd = min(data.count, bodyStart + chunkSize)

            if chunkID == "fmt " && bodyEnd - bodyStart >= 16 {
                audioFormat = readUInt16LE(data, bodyStart)
                channels = readUInt16LE(data, bodyStart + 2)
                sampleRate = readUInt32LE(data, bodyStart + 4)
                bitsPerSample = readUInt16LE(data, bodyStart + 14)
                foundFmt = true
            } else if chunkID == "data" {
                pcmRange = bodyStart..<bodyEnd
            }

            let paddedSize = chunkSize + (chunkSize % 2)
            cursor = bodyStart + paddedSize
        }

        guard foundFmt, let range = pcmRange else {
            throw WAVError.invalidHeader("Missing fmt or data chunk in \(url.lastPathComponent)")
        }
        guard audioFormat == 1, channels == 1, sampleRate == 16_000, bitsPerSample == 16 else {
            throw WAVError.unsupportedFormat(
                "\(url.lastPathComponent): format=\(audioFormat) ch=\(channels) sr=\(sampleRate) bits=\(bitsPerSample)"
            )
        }

        let sampleCount = (range.upperBound - range.lowerBound) / 2
        var floats = [Float](repeating: 0, count: sampleCount)
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            let startPtr = base.advanced(by: range.lowerBound)
            for i in 0..<sampleCount {
                let lo = UInt16(startPtr.load(fromByteOffset: i * 2, as: UInt8.self))
                let hi = UInt16(startPtr.load(fromByteOffset: i * 2 + 1, as: UInt8.self))
                let sample = Int16(bitPattern: lo | (hi << 8))
                floats[i] = Float(sample) / 32768.0
            }
        }
        return floats
    }

    private static func ascii(_ data: Data, _ offset: Int, _ length: Int) -> String {
        String(decoding: data[offset..<(offset + length)], as: UTF8.self)
    }

    private static func readUInt16LE(_ data: Data, _ offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private static func readUInt32LE(_ data: Data, _ offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }
}

private enum MemoryProbe {
    static func currentHostMemoryMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return 0 }
        return Double(info.phys_footprint) / (1024.0 * 1024.0)
    }

    static func findLlamaServerPID(port: Int) -> pid_t? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        proc.arguments = ["-f", "127.0.0.1.*\(port)"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            let text = String(decoding: data, as: UTF8.self)
            for line in text.split(whereSeparator: \.isNewline) {
                if let pid = pid_t(line.trimmingCharacters(in: .whitespaces)) {
                    return pid
                }
            }
        } catch {
            return nil
        }
        return nil
    }

    static func processRSSMB(pid: pid_t?) -> Double {
        guard let pid, pid > 0 else { return 0 }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/ps")
        proc.arguments = ["-o", "rss=", "-p", "\(pid)"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            let trimmed = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if let kb = Double(trimmed) {
                return kb / 1024.0
            }
        } catch {
            return 0
        }
        return 0
    }
}

// MARK: - Offline Accuracy Benchmark Test

@MainActor
final class AccuracyBenchmarkTests: XCTestCase {
    func testOfflineMultiAccentBenchmark() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["SAMEWAVE_RUN_BENCHMARK"] == "1" else {
            throw XCTSkip("Set SAMEWAVE_RUN_BENCHMARK=1 to run the silent offline accuracy benchmark.")
        }

        let evalDirPath = (env["SAMEWAVE_EVAL_DIR"] ?? "~/.samewave-eval") as NSString
        let evalDirURL = URL(fileURLWithPath: evalDirPath.expandingTildeInPath, isDirectory: true)
        let manifestURL = evalDirURL.appending(path: "manifest.json")
        guard FileManager.default.fileExists(atPath: manifestURL.path) else {
            XCTFail("Missing benchmark manifest at \(manifestURL.path). Run `python3 scripts/prepare_eval_benchmark.py` first.")
            return
        }

        let manifest = try JSONDecoder().decode(EvalManifest.self, from: Data(contentsOf: manifestURL))
        XCTAssertFalse(manifest.clips.isEmpty, "Benchmark manifest has no clips.")

        let clipFilter: Set<String>? = env["SAMEWAVE_EVAL_CLIP_FILTER"]
            .map { raw in
                Set(raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
            }
            .flatMap { $0.isEmpty ? nil : $0 }
        let selectedClips = clipFilter == nil
            ? manifest.clips
            : manifest.clips.filter { clipFilter!.contains($0.id) }
        XCTAssertFalse(selectedClips.isEmpty, "No benchmark clips matched SAMEWAVE_EVAL_CLIP_FILTER.")

        // Canonical v2 production defaults (Two-Pass High Accuracy + Hy-MT3-7B), overridable via env vars.
        let runLabel = env["SAMEWAVE_EVAL_RUN_LABEL"] ?? "prod-v2"
        let outputURL: URL = {
            if let explicit = env["SAMEWAVE_EVAL_OUTPUT"], !explicit.isEmpty {
                return URL(fileURLWithPath: (explicit as NSString).expandingTildeInPath)
            }
            return evalDirURL.appending(path: "results/\(runLabel).json")
        }()

        let modelsDirURL: URL = {
            if let explicit = env["SAMEWAVE_MODELS_DIR"], !explicit.isEmpty {
                return URL(fileURLWithPath: (explicit as NSString).expandingTildeInPath, isDirectory: true)
            }
            return EngineSettings.defaultModelsDirectoryURL
        }()

        let asrTier: ASRTier = env["SAMEWAVE_EVAL_ASR_TIER"]?.lowercased() == "lightweight"
            ? .lightweightSinglePass
            : .twoPassHighAccuracy
        let minSilenceSeconds = env["SAMEWAVE_EVAL_MIN_SILENCE"].flatMap(Double.init)
            ?? VadChunkedConfig.defaultMinSilenceSeconds
        let vadThreshold = env["SAMEWAVE_EVAL_VAD_THRESHOLD"].flatMap(Float.init) ?? 0.5
        let powerSaving = Self.parseBool(env["SAMEWAVE_EVAL_POWER_SAVING"], default: false)
        let decodeIntervalSeconds = env["SAMEWAVE_EVAL_DECODE_INTERVAL"].flatMap(Double.init)
            ?? (powerSaving
                ? VadChunkedConfig.powerSavingDecodeIntervalSeconds
                : VadChunkedConfig.defaultDecodeIntervalSeconds)
        let adaptiveInterval = !Self.parseBool(env["SAMEWAVE_EVAL_DISABLE_ADAPTIVE_INTERVAL"], default: false)
        let adaptiveIntervalDivisor = powerSaving
            ? VadChunkedConfig.powerSavingAdaptiveDivisor
            : VadChunkedConfig.defaultAdaptiveDivisor
        let maxSegmentSeconds = env["SAMEWAVE_EVAL_MAX_SEGMENT"].flatMap(Double.init)
            ?? VadChunkedConfig().maxSegmentSeconds
        let smartTurnEnabled = !Self.parseBool(env["SAMEWAVE_EVAL_DISABLE_SMART_TURN"], default: false)
        let agcEnabled = !Self.parseBool(env["SAMEWAVE_EVAL_DISABLE_AGC"], default: false)
        let disableVocab = Self.parseBool(env["SAMEWAVE_EVAL_DISABLE_VOCAB"], default: false)
        let diarizationEnabled = !Self.parseBool(env["SAMEWAVE_EVAL_DISABLE_DIARIZATION"], default: false)
        let translationEnabled = !Self.parseBool(env["SAMEWAVE_EVAL_DISABLE_TRANSLATION"], default: false)
        let draftTranslationEnabled = translationEnabled && !Self.parseBool(env["SAMEWAVE_EVAL_DISABLE_DRAFT"], default: false)
        let finalMode: FinalTranslationMode = env["SAMEWAVE_EVAL_FINAL_MODE"] == "continue" ? .continue : .refine

        let vadURL = modelsDirURL.appending(path: ModelManifest.sileroVADFilename)
        let smartTurnDir = modelsDirURL.appending(path: ModelManifest.smartTurnDir)
        let parakeetDir = modelsDirURL.appending(path: ModelManifest.parakeetV3Dir)
        let qwenASRDirName = asrTier == .twoPassHighAccuracy
            ? ModelManifest.qwen3ASR1_7BDir
            : ModelManifest.qwen3ASR0_6BDir
        let qwenASRDir = modelsDirURL.appending(path: qwenASRDirName)
        let titanetURL = modelsDirURL.appending(path: ModelManifest.titanetFilename)
        let opusDir = modelsDirURL.appending(path: ModelManifest.opusMTDir)
        let mtFilename = env["SAMEWAVE_EVAL_MT_MODEL"]
            ?? env["SAMEWAVE_EVAL_QWEN_MODEL"]
            ?? (asrTier == .lightweightSinglePass ? ModelManifest.hyMT3_1_8BFilename : ModelManifest.hyMT3_7BFilename)
        let mtModelURL = modelsDirURL.appending(path: mtFilename)

        var requiredPaths: [URL] = [vadURL, qwenASRDir.appending(path: "model.safetensors")]
        if asrTier == .twoPassHighAccuracy { requiredPaths.append(parakeetDir.appending(path: "model.safetensors")) }
        if smartTurnEnabled { requiredPaths.append(smartTurnDir.appending(path: "model.safetensors")) }
        if diarizationEnabled { requiredPaths.append(titanetURL) }
        if translationEnabled { requiredPaths.append(mtModelURL) }
        if draftTranslationEnabled { requiredPaths.append(opusDir.appending(path: "model.bin")) }
        for url in requiredPaths {
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "Missing model artifact: \(url.path)")
        }

        // Load shared v2 production models once across all clips.
        let mlxRuntime = MLXAudioRuntime(powerSaving: powerSaving)
        try await mlxRuntime.load(.init(
            resolvedTier: asrTier,
            parakeetDirectoryURL: asrTier == .twoPassHighAccuracy ? parakeetDir : nil,
            qwenASRDirectoryURL: qwenASRDir,
            smartTurnDirectoryURL: smartTurnEnabled ? smartTurnDir : nil,
            vocabulary: [],
            meetingTopic: nil,
            powerSaving: powerSaving
        ))
        let timedASR = TimedASRBackend(MLXStreamingASRBackend(runtime: mlxRuntime, upgradesSegmentOnFinal: true))
        let timedTurnDetector: TimedTurnDetector? = await mlxRuntime.hasSmartTurn
            ? TimedTurnDetector(MLXSmartTurnDetector(runtime: mlxRuntime))
            : nil

        let timedTitaNet: TimedSpeakerEmbedder? = diarizationEnabled
            ? TimedSpeakerEmbedder(try TitaNetEmbedder(modelURL: titanetURL, numThreads: 2, powerSaving: powerSaving))
            : nil

        let timedOpus: TimedDraftTranslator? = draftTranslationEnabled
            ? TimedDraftTranslator(try OpusMTTranslator(
                modelDirectoryURL: opusDir,
                targetToken: ">>cmn_Hans<<",
                beamSize: 1,
                numThreads: 2,
                powerSaving: powerSaving,
                vocabulary: []
            ))
            : nil

        let llamaManager = LlamaServerManager()
        var timedMT: TimedIncrementalTranslator?
        var llamaPID: pid_t?

        defer {
            llamaManager.terminateImmediately()
        }

        let clipTopics: [String: String] = [
            "acl6060_semantic_parsing": "Technical NLP talk on online semantic parsing.",
            "acl6060_sparsifying_transformers": "Technical NLP talk on sparsifying transformers.",
            "edacc_mandarin_zoom": "Conversational English dialogue between two speakers.",
            "edacc_indian_zoom": "Conversational English dialogue between two speakers.",
            "edacc_korean_zoom": "Conversational English dialogue between two speakers.",
            "ami_is1009a_meeting": "Multi-speaker English product design meeting.",
        ]

        do {
            if translationEnabled {
                let port = try await llamaManager.start(config: .init(
                    modelURL: mtModelURL,
                    nGPULayers: 99,
                    contextSize: 4096,
                    threads: 4,
                    promptCache: true,
                    cacheRAMMiB: 2048,
                    startupTimeoutSeconds: 120
                ))
                llamaPID = MemoryProbe.findLlamaServerPID(port: port)
                let client = LlamaTranslationClient(port: port, cachePrompt: true)
                let translator = LocalLLMTranslator(
                    backend: client,
                    family: LocalLLMFamily.detect(fromModelFilename: mtFilename),
                    vocabulary: [],
                    meetingTopic: nil
                )
                timedMT = TimedIncrementalTranslator(translator)
            }

            var vadConfig = VadChunkedConfig()
            vadConfig.decodeIntervalSeconds = decodeIntervalSeconds
            vadConfig.maxSegmentSeconds = maxSegmentSeconds
            vadConfig.minSilenceSeconds = minSilenceSeconds
            vadConfig.smartTurnEnabled = smartTurnEnabled
            vadConfig.agcEnabled = agcEnabled
            vadConfig.adaptiveInterval = adaptiveInterval
            vadConfig.adaptiveIntervalDivisor = adaptiveIntervalDivisor

            let speakerConfig = SpeakerTrackerConfig()
            let paragraphConfig = AcousticParagraphConfig()
            var schedulerConfig = TranslationSchedulerConfig()
            schedulerConfig.commitMinNewWords = powerSaving ? 5 : schedulerConfig.commitMinNewWords
            schedulerConfig.contextSentences = powerSaving ? 1 : schedulerConfig.contextSentences
            schedulerConfig.finalMode = finalMode

            var clipResults: [BenchmarkClipResult] = []
            clipResults.reserveCapacity(selectedClips.count)

            for clip in selectedClips {
                let wavURL = evalDirURL.appending(path: clip.audio_path)
                let samples = try SilentWAVReader.readMono16kFloatSamples(from: wavURL)
                let audioDurationSec = Double(samples.count) / 16_000.0
                XCTAssertGreaterThan(audioDurationSec, 1.0, "Clip too short: \(clip.id)")

                let activeVocab = disableVocab ? [] : clip.vocabulary
                let topic = clipTopics[clip.id]
                await mlxRuntime.resetRollingContext()
                await mlxRuntime.updateVocabulary(activeVocab)
                await mlxRuntime.updateTopic(topic)
                await timedASR.resetMetrics()
                await timedTurnDetector?.resetMetrics()
                await timedTitaNet?.resetMetrics()
                await timedOpus?.resetMetrics()
                await timedOpus?.updateVocabulary(activeVocab)
                await timedMT?.resetMetrics()
                await timedMT?.updateVocabulary(activeVocab)
                await timedMT?.updateTopic(topic)

                let vad = try SileroVADEngine(
                    modelURL: vadURL,
                    threshold: vadThreshold,
                    powerSaving: powerSaving
                )
                let diarizer = timedTitaNet.map { SpeakerDiarizer(embedder: $0, config: speakerConfig) }
                let scheduler = TranslationScheduler(
                    draft: timedOpus,
                    llm: timedMT,
                    config: schedulerConfig,
                    translateEnabled: translationEnabled,
                    publishInterval: .zero,
                    eventLog: nil,
                    onPublish: nil
                )
                let captureClock = MeetingCaptureClock(baseOffsetSeconds: 0)
                let processor = AudioChannelProcessor(
                    defaultSpeaker: .remote,
                    captureClock: captureClock,
                    vad: vad,
                    recognizer: timedASR,
                    turnDetector: timedTurnDetector,
                    vadConfig: vadConfig,
                    segmentIDAllocator: SentenceIDAllocator(),
                    idAllocator: SentenceIDAllocator(),
                    scheduler: scheduler,
                    diarizer: diarizer,
                    eventLog: nil
                )

                let clipStart = ContinuousClock.now
                var peakHostMB = MemoryProbe.currentHostMemoryMB()
                var peakLlamaMB = MemoryProbe.processRSSMB(pid: llamaPID)
                var peakTotalMB = peakHostMB + peakLlamaMB

                // Feed 100 ms chunks (1,600 samples) with deterministic stream timestamps.
                let chunkSize = 1_600
                var offset = 0
                var chunkIndex = 0
                while offset < samples.count {
                    let end = min(samples.count, offset + chunkSize)
                    let chunk = Array(samples[offset..<end])
                    let chunkEndSec = Double(end) / 16_000.0
                    await processor.process(
                        rawSamples: chunk,
                        inputSampleRate: 16_000.0,
                        chunkEndSeconds: chunkEndSec
                    )
                    offset = end
                    chunkIndex += 1
                    if chunkIndex % 200 == 0 {
                        let hostNow = MemoryProbe.currentHostMemoryMB()
                        let llamaNow = MemoryProbe.processRSSMB(pid: llamaPID)
                        peakHostMB = max(peakHostMB, hostNow)
                        peakLlamaMB = max(peakLlamaMB, llamaNow)
                        peakTotalMB = max(peakTotalMB, hostNow + llamaNow)
                    }
                }

                await processor.flush()

                let drainTimeoutSec = max(120.0, audioDurationSec * 2.0)
                let drained = await scheduler.waitUntilIdle(timeout: .seconds(drainTimeoutSec))
                if !drained {
                    await scheduler.finalizeIncompleteAfterTimeout()
                } else {
                    await scheduler.stop()
                }
                await processor.stop()

                let totalWallSec = clipStart.duration(to: .now).secondsDouble
                let hostEnd = MemoryProbe.currentHostMemoryMB()
                let llamaEnd = MemoryProbe.processRSSMB(pid: llamaPID)
                peakHostMB = max(peakHostMB, hostEnd)
                peakLlamaMB = max(peakLlamaMB, llamaEnd)
                peakTotalMB = max(peakTotalMB, hostEnd + llamaEnd)

                let snapshot = await scheduler.snapshot()
                let store = CaptionStore()
                store.paragraphConfig = paragraphConfig
                store.applyBoardSnapshot(snapshot)

                let sectionByID = Dictionary(uniqueKeysWithValues: store.sections.map { ($0.id, $0) })
                let paragraphItems = store.paragraphLayout.paragraphs.map { para in
                    let paraSections = para.sectionIDs.compactMap { sectionByID[$0] }
                    return BenchmarkParagraphItem(
                        id: para.id,
                        speaker: para.speaker.persistedValue,
                        section_ids: para.sectionIDs,
                        source_text: TranscriptText.join(paraSections.map(\.sourceText)),
                        target_text: TranscriptText.join(paraSections.map(\.targetText))
                    )
                }

                let sectionOutputs = store.sections.map { sec in
                    BenchmarkSectionOutput(
                        id: sec.id,
                        speaker: sec.speaker.persistedValue,
                        segment_id: sec.segmentID,
                        start_sec: sec.startOffsetSec.map { Self.round3($0) },
                        end_sec: sec.endOffsetSec.map { Self.round3($0) },
                        source_text: sec.sourceText,
                        target_text: sec.targetText,
                        translation_state: Self.stateString(sec.translationState)
                    )
                }

                let asrStats = await timedASR.metrics()
                let smartTurnMs = await timedTurnDetector?.takeLatenciesMs() ?? []
                let opusMs = await timedOpus?.takeLatenciesMs() ?? []
                let mtStats: (allMs: [Double], commitMs: [Double], finalMs: [Double]) =
                    await timedMT?.takeLatencies() ?? (allMs: [], commitMs: [], finalMs: [])
                let titanetMs = await timedTitaNet?.takeLatenciesMs() ?? []
                let asrRTF = audioDurationSec > 0 ? asrStats.totalSeconds / audioDurationSec : 0

                print(
                    String(
                        format: "[benchmark] %@ (%.1fs): sections=%d paragraphs=%d asr_rtf=%.3f st_calls=%d wall=%.1fs peak_rss=%.0fMB drained=%@",
                        clip.id, audioDurationSec, sectionOutputs.count, paragraphItems.count,
                        asrRTF, smartTurnMs.count, totalWallSec, peakTotalMB, drained ? "true" : "false"
                    )
                )

                clipResults.append(BenchmarkClipResult(
                    id: clip.id,
                    bucket: clip.bucket,
                    audio_path: clip.audio_path,
                    audio_duration_sec: Self.round3(audioDurationSec),
                    asr_compute_sec: Self.round3(asrStats.totalSeconds),
                    asr_decode_calls: asrStats.callCount,
                    asr_rtf: Self.round4(asrRTF),
                    total_wall_sec: Self.round3(totalWallSec),
                    peak_rss_mb: Self.round1(peakTotalMB),
                    host_rss_mb: Self.round1(peakHostMB),
                    llama_rss_mb: Self.round1(peakLlamaMB),
                    translations_drained: drained,
                    vocabulary_applied: activeVocab,
                    latencies: BenchmarkLatencies(
                        asr_preview_ms: asrStats.previewMs.map { Self.round2($0) },
                        asr_final_ms: asrStats.finalMs.map { Self.round2($0) },
                        smart_turn_ms: smartTurnMs.map { Self.round2($0) },
                        opus_ms: opusMs.map { Self.round2($0) },
                        qwen_ms: mtStats.allMs.map { Self.round2($0) },
                        qwen_commit_ms: mtStats.commitMs.map { Self.round2($0) },
                        qwen_final_ms: mtStats.finalMs.map { Self.round2($0) },
                        titanet_ms: titanetMs.map { Self.round2($0) }
                    ),
                    paragraphs: BenchmarkParagraphSummary(count: paragraphItems.count, items: paragraphItems),
                    sections: sectionOutputs
                ))
            }

            let configSnapshot = BenchmarkConfigSnapshot(
                eval_dir: evalDirURL.path,
                models_dir: modelsDirURL.path,
                asr_tier: asrTier.rawValue,
                parakeet_dir: asrTier == .twoPassHighAccuracy ? ModelManifest.parakeetV3Dir : nil,
                qwen_asr_dir: qwenASRDirName,
                smart_turn_enabled: smartTurnEnabled,
                agc_enabled: agcEnabled,
                silero_vad: ModelManifest.sileroVADFilename,
                titanet: ModelManifest.titanetFilename,
                opus_mt_dir: ModelManifest.opusMTDir,
                qwen_model: mtFilename,
                min_silence_seconds: minSilenceSeconds,
                vad_threshold: vadThreshold,
                decode_interval_seconds: decodeIntervalSeconds,
                adaptive_interval: adaptiveInterval,
                adaptive_interval_divisor: adaptiveIntervalDivisor,
                max_segment_seconds: maxSegmentSeconds,
                power_saving: powerSaving,
                disable_vocab: disableVocab,
                diarization_enabled: diarizationEnabled,
                translation_enabled: translationEnabled,
                draft_translation_enabled: draftTranslationEnabled,
                final_mode: finalMode.rawValue,
                new_speaker_threshold: speakerConfig.newSpeakerThreshold,
                update_speaker_threshold: speakerConfig.updateThreshold,
                max_speakers: speakerConfig.maxSpeakers,
                paragraph_pause_seconds: paragraphConfig.pauseSeconds,
                split_paragraph_on_speaker: paragraphConfig.splitOnSpeaker
            )

            let report = BenchmarkReport(
                run_label: runLabel,
                timestamp: ISO8601DateFormatter().string(from: Date()),
                config: configSnapshot,
                clips: clipResults
            )

            try FileManager.default.createDirectory(
                at: outputURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(report)
            try data.write(to: outputURL, options: .atomic)
            print("[benchmark] Saved report to \(outputURL.path)")

            await mlxRuntime.unload()
            await llamaManager.stop()
        } catch {
            await mlxRuntime.unload()
            await llamaManager.stop()
            throw error
        }
    }

    private static func parseBool(_ value: String?, default defaultValue: Bool) -> Bool {
        guard let v = value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !v.isEmpty else {
            return defaultValue
        }
        return v == "1" || v == "true" || v == "yes"
    }

    private static func stateString(_ state: TranslationState) -> String {
        switch state {
        case .pending: "pending"
        case .translating: "translating"
        case .done: "done"
        case .failed: "failed"
        }
    }

    private static func round1(_ value: Double) -> Double { (value * 10.0).rounded() / 10.0 }
    private static func round2(_ value: Double) -> Double { (value * 100.0).rounded() / 100.0 }
    private static func round3(_ value: Double) -> Double { (value * 1_000.0).rounded() / 1_000.0 }
    private static func round4(_ value: Double) -> Double { (value * 10_000.0).rounded() / 10_000.0 }
}

private extension Duration {
    var secondsDouble: Double {
        Double(components.seconds) + Double(components.attoseconds) / 1e18
    }

    var millisecondsDouble: Double {
        Double(components.seconds) * 1_000.0 + Double(components.attoseconds) / 1e15
    }
}
