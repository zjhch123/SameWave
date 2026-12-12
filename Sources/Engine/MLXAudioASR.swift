import Dispatch
import Foundation
import MLX
import MLXAudioCore
import MLXAudioSTT
import MLXAudioVAD
import os

enum MLXASRError: LocalizedError {
    case missingModelDirectory(String)
    case modelNotLoaded(String)

    var errorDescription: String? {
        switch self {
        case .missingModelDirectory(let path):
            String(localized: "Local speech model directory is missing: \(path)")
        case .modelNotLoaded(let name):
            String(localized: "Local speech model is not loaded: \(name)")
        }
    }
}

/// Two-pass (or lightweight single-pass) ASR backend abstraction for `VadChunkedASR`.
protocol StreamingASRBackend: Sendable {
    /// True when `transcribeFinal` upgrades the full segment with contextual ASR (rewriting Pass 1).
    var upgradesSegmentOnFinal: Bool { get }
    /// Fast periodic preview decode during active speech.
    func transcribePreview(samples: [Float]) async -> String
    /// Authoritative segment-final decode with topic, vocabulary, and rolling context.
    func transcribeFinal(samples: [Float], durationSeconds: Double) async -> String
}

/// Pure context builder for `Qwen3ASRModel` system prompts.
/// Enforces the mandatory `< 0.8s` short-segment echo guard so trailing audio stubs after soft-splits
/// never receive rolling prior sentences and cannot echo prior transcript lines.
enum Qwen3ASRContextBuilder {
    static let defaultTopic = "English meeting conversation."
    static let shortSegmentEchoGuardSeconds: Double = 0.8
    static let maxRollingSentences = 2
    static let maxRollingWords = 45

    static func buildContext(
        topic: String?,
        vocabulary: [String],
        rollingSentences: [String],
        segmentDurationSeconds: Double,
        includeRolling: Bool = true
    ) -> String {
        let trimmedTopic = topic?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let topicLine: String
        if trimmedTopic.isEmpty {
            topicLine = defaultTopic
        } else if trimmedTopic.hasSuffix(".") || trimmedTopic.hasSuffix("?") || trimmedTopic.hasSuffix("!") {
            topicLine = "Meeting topic: \(trimmedTopic)"
        } else {
            topicLine = "Meeting topic: \(trimmedTopic)."
        }

        let canonicalTerms = SpeechVocabularySettings.canonicalTerms(from: vocabulary)
        var parts: [String] = []
        if canonicalTerms.isEmpty {
            parts.append(topicLine)
        } else {
            parts.append("\(topicLine) Key terms: \(canonicalTerms.joined(separator: ", ")).")
        }

        // Mandatory < 0.8s echo guard: omit rolling prior sentences on short trailing stubs.
        if includeRolling, segmentDurationSeconds >= shortSegmentEchoGuardSeconds, !rollingSentences.isEmpty {
            let joined = rollingSentences
                .suffix(maxRollingSentences)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: " ")
            let words = joined.split(whereSeparator: \.isWhitespace)
            let clipped = words.count > maxRollingWords
                ? words.suffix(maxRollingWords).joined(separator: " ")
                : joined
            if !clipped.isEmpty {
                parts.append("Previous context: \(clipped)")
            }
        }
        return parts.joined(separator: " ")
    }
}

/// Single serialized Apple Silicon Metal runtime owning all loaded MLX audio models
/// (`ParakeetModel`, `Qwen3ASRModel`, and optional `SmartTurnModel`).
///
/// Running all MLX evaluation on one dedicated serial `DispatchSerialQueue` guarantees that
/// dual audio channels (`System Audio` + `Microphone`), Pass-1 live previews, Pass-2 contextual
/// finals, and Smart Turn v3.2 probes never race on Metal command buffers.
actor MLXAudioRuntime {
    struct LoadConfiguration: Equatable, Sendable {
        let resolvedTier: ASRTier
        let parakeetDirectoryURL: URL?
        let qwenASRDirectoryURL: URL
        let smartTurnDirectoryURL: URL?
        let vocabulary: [String]
        let meetingTopic: String?
        let powerSaving: Bool
    }

    private static let logger = Logger(subsystem: "com.plus.samewave", category: "MLXAudioRuntime")

    nonisolated let unownedExecutor: UnownedSerialExecutor
    private let queue: DispatchSerialQueue

    private var parakeet: ParakeetModel?
    private var qwenASR: Qwen3ASRModel?
    private var smartTurn: SmartTurnModel?

    private var vocabulary: [String] = []
    private var meetingTopic: String?
    private var rollingSentences: [String] = []
    private var previewDecodeCounter = 0

    init(powerSaving: Bool = false) {
        let queue = DispatchSerialQueue(
            label: "com.plus.samewave.mlx.audio",
            qos: powerSaving ? .utility : .userInitiated
        )
        self.queue = queue
        self.unownedExecutor = queue.asUnownedSerialExecutor()
    }

    var hasSmartTurn: Bool { smartTurn != nil }

    func load(_ config: LoadConfiguration) async throws {
        // Bound MLX's Metal recycle buffer pool so unified memory stays compact alongside llama-server.
        Memory.cacheLimit = 256 * 1024 * 1024
        let fm = FileManager.default
        let qwenDir = config.qwenASRDirectoryURL.resolvingSymlinksInPath()
        let parakeetDir = config.parakeetDirectoryURL?.resolvingSymlinksInPath()
        let smartTurnDir = config.smartTurnDirectoryURL?.resolvingSymlinksInPath()

        guard fm.fileExists(atPath: qwenDir.path) else {
            throw MLXASRError.missingModelDirectory(qwenDir.path)
        }
        if config.resolvedTier == .twoPassHighAccuracy {
            guard let parakeetDir, fm.fileExists(atPath: parakeetDir.path) else {
                throw MLXASRError.missingModelDirectory(parakeetDir?.path ?? "parakeet-tdt-0.6b-v3")
            }
        }

        // Release any previous models before allocating new Metal weights.
        unload()

        self.vocabulary = SpeechVocabularySettings.normalized(config.vocabulary)
        self.meetingTopic = config.meetingTopic
        self.rollingSentences = []

        if config.resolvedTier == .twoPassHighAccuracy, let parakeetDir {
            self.parakeet = try ParakeetModel.fromDirectory(parakeetDir, computeDType: .bfloat16)
        }

        self.qwenASR = try await Qwen3ASRModel.fromModelDirectory(qwenDir)

        if let smartTurnDir,
           fm.fileExists(atPath: smartTurnDir.appending(path: "model.safetensors").path) {
            do {
                self.smartTurn = try SmartTurnModel.fromModelDirectory(smartTurnDir)
            } catch {
                Self.logger.warning(
                    "Smart Turn v3.2 failed to load; falling back to silence timer: \(error.localizedDescription, privacy: .public)"
                )
                self.smartTurn = nil
            }
        }

        // Warm up Metal graphs on 0.5s of silence so live capture sees low first-utterance latency.
        let warmupAudio = MLXArray.zeros([8_000], type: Float.self)
        if let parakeet {
            _ = parakeet.generate(audio: warmupAudio, generationParameters: parakeet.defaultGenerationParameters)
        }
        if let qwenASR {
            _ = qwenASR.generate(
                audio: warmupAudio,
                maxTokens: 16,
                temperature: 0.0,
                context: Qwen3ASRContextBuilder.defaultTopic,
                language: "English"
            )
        }
        if let smartTurn {
            _ = try? smartTurn.predictEndpoint(warmupAudio, sampleRate: 16_000, threshold: 0.5)
        }
        Memory.clearCache()
    }

    func updateVocabulary(_ phrases: [String]) {
        vocabulary = SpeechVocabularySettings.normalized(phrases)
    }

    func updateTopic(_ topic: String?) {
        let trimmed = topic?.trimmingCharacters(in: .whitespacesAndNewlines)
        meetingTopic = (trimmed?.isEmpty == false) ? trimmed : nil
    }

    func resetRollingContext() {
        rollingSentences.removeAll()
    }

    func seedRollingContext(from sentences: [String]) {
        let cleaned = sentences
            .map { TranscriptText.singleLine($0) }
            .filter { !$0.isEmpty && SpokenFragment.fillerTranslation($0) == nil }
        rollingSentences = Array(cleaned.suffix(Qwen3ASRContextBuilder.maxRollingSentences))
    }

    func transcribePreview(samples: [Float]) -> String {
        guard !samples.isEmpty else { return "" }
        previewDecodeCounter += 1
        defer {
            if previewDecodeCounter % 8 == 0 {
                Memory.clearCache()
            }
        }
        let audio = MLXArray(samples)
        if let parakeet {
            let output = parakeet.generate(
                audio: audio,
                generationParameters: parakeet.defaultGenerationParameters
            )
            return TranscriptText.singleLine(output.text)
        }
        guard let qwenASR else { return "" }
        let context = Qwen3ASRContextBuilder.buildContext(
            topic: meetingTopic,
            vocabulary: vocabulary,
            rollingSentences: [],
            segmentDurationSeconds: Double(samples.count) / 16_000.0,
            includeRolling: false
        )
        let output = qwenASR.generate(
            audio: audio,
            maxTokens: 160,
            temperature: 0.0,
            context: context,
            language: "English"
        )
        return TranscriptText.singleLine(output.text)
    }

    func transcribeFinal(samples: [Float], durationSeconds: Double) -> String {
        guard !samples.isEmpty, let qwenASR else { return "" }
        defer { Memory.clearCache() }
        let context = Qwen3ASRContextBuilder.buildContext(
            topic: meetingTopic,
            vocabulary: vocabulary,
            rollingSentences: rollingSentences,
            segmentDurationSeconds: durationSeconds,
            includeRolling: true
        )
        let audio = MLXArray(samples)
        let output = qwenASR.generate(
            audio: audio,
            maxTokens: 256,
            temperature: 0.0,
            context: context,
            language: "English"
        )
        let text = TranscriptText.singleLine(output.text)
        if !text.isEmpty, SpokenFragment.fillerTranslation(text) == nil {
            rollingSentences.append(text)
            if rollingSentences.count > Qwen3ASRContextBuilder.maxRollingSentences {
                rollingSentences.removeFirst(rollingSentences.count - Qwen3ASRContextBuilder.maxRollingSentences)
            }
        }
        return text
    }

    func predictTurnComplete(samples: [Float]) -> Float {
        guard let smartTurn, !samples.isEmpty else { return 1.0 }
        let audio = MLXArray(samples)
        guard let result = try? smartTurn.predictEndpoint(audio, sampleRate: 16_000, threshold: 0.5) else {
            return 1.0
        }
        return result.probability
    }

    func unload() {
        parakeet = nil
        qwenASR = nil
        smartTurn = nil
        rollingSentences.removeAll()
        Memory.clearCache()
    }
}

/// Sendable bridge exposing `MLXAudioRuntime` to `VadChunkedASR`.
struct MLXStreamingASRBackend: StreamingASRBackend, Sendable {
    private let runtime: MLXAudioRuntime
    let upgradesSegmentOnFinal: Bool

    init(runtime: MLXAudioRuntime, upgradesSegmentOnFinal: Bool) {
        self.runtime = runtime
        self.upgradesSegmentOnFinal = upgradesSegmentOnFinal
    }

    func transcribePreview(samples: [Float]) async -> String {
        await runtime.transcribePreview(samples: samples)
    }

    func transcribeFinal(samples: [Float], durationSeconds: Double) async -> String {
        await runtime.transcribeFinal(samples: samples, durationSeconds: durationSeconds)
    }
}
