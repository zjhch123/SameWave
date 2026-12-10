import Dispatch
import Foundation
import SherpaOnnx

enum SherpaEngineError: LocalizedError {
    case missingModelFile(String)
    case initializationFailed(String)

    var errorDescription: String? {
        switch self {
        case .missingModelFile(let path):
            String(localized: "Model file is missing: \(path)")
        case .initializationFailed(let detail):
            String(localized: "Could not initialize local speech model: \(detail)")
        }
    }
}

/// Generates a SentencePiece-compatible `bpe.vocab` file from Parakeet-TDT's `tokens.txt`
/// so `sherpa-onnx` can encode raw English hotwords with `modified_beam_search` + `ContextGraph`.
enum ParakeetBPEVocabGenerator {
    /// Ensure `bpe.vocab` exists alongside `tokens.txt`. Returns the `bpe.vocab` URL.
    static func ensureBPEVocab(fromTokensURL tokensURL: URL) throws -> URL {
        let vocabURL = tokensURL.deletingLastPathComponent().appending(path: "bpe.vocab")
        let tokensContent = try String(contentsOf: tokensURL, encoding: .utf8)
        let generated = buildVocabContent(fromTokensContent: tokensContent)
        if let existing = try? String(contentsOf: vocabURL, encoding: .utf8), existing == generated {
            return vocabURL
        }
        try generated.write(to: vocabURL, atomically: true, encoding: .utf8)
        return vocabURL
    }

    static func buildVocabContent(fromTokensContent content: String) -> String {
        var lines: [String] = []
        for rawLine in content.split(whereSeparator: \.isNewline) {
            let parts = rawLine.split(whereSeparator: \.isWhitespace)
            guard parts.count >= 2, let tokenID = Int(parts[1]) else { continue }
            let token = String(parts[0])
            if token == "<blk>" { continue }
            let score = token == "<unk>" ? 0 : -tokenID
            lines.append("\(token) \(score)")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// Sanitize user vocabulary phrases into the newline-delimited hotwords buffer expected by
    /// `sherpa-onnx` `EncodeHotwords` (strips `/` separators and leading `:` score prefixes).
    static func formatHotwords(_ phrases: [String]) -> String {
        var cleaned: [String] = []
        var seen: Set<String> = []
        for raw in phrases {
            let normalized = raw
                .replacingOccurrences(of: "/", with: " ")
                .split(whereSeparator: \.isWhitespace)
                .map { token -> String in
                    var s = String(token)
                    while s.hasPrefix(":") { s.removeFirst() }
                    return s
                }
                .filter { !$0.isEmpty }
                .joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !normalized.isEmpty else { continue }
            let key = normalized.lowercased()
            if seen.insert(key).inserted {
                cleaned.append(normalized)
            }
        }
        return cleaned.joined(separator: "\n")
    }
}

private final class OwnedVADHandle {
    let pointer: OpaquePointer
    init(pointer: OpaquePointer) { self.pointer = pointer }
    deinit { SherpaOnnxDestroyVoiceActivityDetector(pointer) }
}

private final class OwnedOfflineRecognizerHandle {
    let pointer: OpaquePointer
    init(pointer: OpaquePointer) { self.pointer = pointer }
    deinit { SherpaOnnxDestroyOfflineRecognizer(pointer) }
}

private final class OwnedSpeakerExtractorHandle {
    let pointer: OpaquePointer
    init(pointer: OpaquePointer) { self.pointer = pointer }
    deinit { SherpaOnnxDestroySpeakerEmbeddingExtractor(pointer) }
}

/// Actor-isolated Silero VAD backed by `SherpaOnnx.xcframework`.
actor SileroVADEngine: VADEngine {
    nonisolated let unownedExecutor: UnownedSerialExecutor
    nonisolated let windowSize: Int = 512
    nonisolated let minSilenceSeconds: Double

    private let queue: DispatchSerialQueue
    private let handle: OwnedVADHandle

    init(
        modelURL: URL,
        threshold: Float = 0.5,
        minSilenceSeconds: Double = VadChunkedConfig.defaultMinSilenceSeconds,
        powerSaving: Bool = false
    ) throws {
        guard FileManager.default.fileExists(atPath: modelURL.path) else {
            throw SherpaEngineError.missingModelFile(modelURL.path)
        }
        self.minSilenceSeconds = minSilenceSeconds
        let queue = DispatchSerialQueue(
            label: "com.plus.samewave.vad",
            qos: powerSaving ? .utility : .userInitiated
        )
        self.queue = queue
        self.unownedExecutor = queue.asUnownedSerialExecutor()

        let pointer: OpaquePointer? = modelURL.path.withCString { modelCStr in
            "cpu".withCString { providerCStr in
                var config = SherpaOnnxVadModelConfig()
                config.silero_vad.model = modelCStr
                config.silero_vad.threshold = threshold
                config.silero_vad.min_silence_duration = Float(minSilenceSeconds)
                config.silero_vad.min_speech_duration = 0.25
                config.silero_vad.window_size = 512
                config.silero_vad.max_speech_duration = 30.0
                config.sample_rate = 16_000
                config.num_threads = 1
                config.provider = providerCStr
                config.debug = 0
                return SherpaOnnxCreateVoiceActivityDetector(&config, 120.0)
            }
        }
        guard let pointer else {
            throw SherpaEngineError.initializationFailed("Silero VAD")
        }
        self.handle = OwnedVADHandle(pointer: pointer)
    }

    func acceptWaveform(_ window: [Float]) async {
        window.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            SherpaOnnxVoiceActivityDetectorAcceptWaveform(handle.pointer, base, Int32(buffer.count))
        }
    }

    func isSpeech() async -> Bool {
        SherpaOnnxVoiceActivityDetectorDetected(handle.pointer) != 0
    }

    func popSegments() async -> [[Float]] {
        var result: [[Float]] = []
        while SherpaOnnxVoiceActivityDetectorEmpty(handle.pointer) == 0 {
            if let segmentPtr = SherpaOnnxVoiceActivityDetectorFront(handle.pointer) {
                defer { SherpaOnnxDestroySpeechSegment(segmentPtr) }
                let segment = segmentPtr.pointee
                if segment.n > 0, let samplesPtr = segment.samples {
                    result.append(Array(UnsafeBufferPointer(start: samplesPtr, count: Int(segment.n))))
                }
            }
            SherpaOnnxVoiceActivityDetectorPop(handle.pointer)
        }
        return result
    }

    func flush() async {
        SherpaOnnxVoiceActivityDetectorFlush(handle.pointer)
    }

    func reset() async {
        SherpaOnnxVoiceActivityDetectorReset(handle.pointer)
    }
}

/// Shared single-instance Parakeet-TDT 0.6B v2 int8 offline recognizer with optional
/// `modified_beam_search` + `ContextGraph` hotword boosting from SameWave vocabulary.
actor ParakeetRecognizer: OfflineASRRecognizer {
    struct ModelFiles: Sendable {
        let encoder: URL
        let decoder: URL
        let joiner: URL
        let tokens: URL
    }

    nonisolated let unownedExecutor: UnownedSerialExecutor
    private let queue: DispatchSerialQueue
    private let handle: OwnedOfflineRecognizerHandle
    private var hotwordsText: String

    /// Initialize Parakeet-TDT with `modified_beam_search` + generated `bpe.vocab` so adding or
    /// updating vocabulary mid-meeting takes effect immediately without reloading the model.
    init(
        files: ModelFiles,
        hotwords: [String] = [],
        hotwordsScore: Float = 2.5,
        numThreads: Int = 2,
        powerSaving: Bool = false
    ) throws {
        for url in [files.encoder, files.decoder, files.joiner, files.tokens] {
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw SherpaEngineError.missingModelFile(url.path)
            }
        }
        let formattedHotwords = ParakeetBPEVocabGenerator.formatHotwords(hotwords)
        let bpeVocabPath = try ParakeetBPEVocabGenerator.ensureBPEVocab(fromTokensURL: files.tokens).path

        let queue = DispatchSerialQueue(
            label: "com.plus.samewave.parakeet",
            qos: powerSaving ? .utility : .userInitiated
        )
        self.queue = queue
        self.unownedExecutor = queue.asUnownedSerialExecutor()
        self.hotwordsText = formattedHotwords

        let pointer: OpaquePointer? = files.encoder.path.withCString { encCStr in
            files.decoder.path.withCString { decCStr in
                files.joiner.path.withCString { joinCStr in
                    files.tokens.path.withCString { tokCStr in
                        "cpu".withCString { providerCStr in
                            "nemo_transducer".withCString { modelTypeCStr in
                                "modified_beam_search".withCString { methodCStr in
                                    "bpe".withCString { unitCStr in
                                        bpeVocabPath.withCString { bpeCStr in
                                            var config = SherpaOnnxOfflineRecognizerConfig()
                                            config.feat_config.sample_rate = 16_000
                                            config.feat_config.feature_dim = 80
                                            config.model_config.transducer.encoder = encCStr
                                            config.model_config.transducer.decoder = decCStr
                                            config.model_config.transducer.joiner = joinCStr
                                            config.model_config.tokens = tokCStr
                                            config.model_config.num_threads = Int32(max(1, numThreads))
                                            config.model_config.debug = 0
                                            config.model_config.provider = providerCStr
                                            config.model_config.model_type = modelTypeCStr
                                            config.model_config.modeling_unit = unitCStr
                                            config.model_config.bpe_vocab = bpeCStr
                                            config.max_active_paths = 4
                                            config.hotwords_score = hotwordsScore
                                            config.decoding_method = methodCStr
                                            return SherpaOnnxCreateOfflineRecognizer(&config)
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        guard let pointer else {
            throw SherpaEngineError.initializationFailed("Parakeet-TDT recognizer")
        }
        self.handle = OwnedOfflineRecognizerHandle(pointer: pointer)
    }

    func updateHotwords(_ phrases: [String]) {
        hotwordsText = ParakeetBPEVocabGenerator.formatHotwords(phrases)
    }

    func transcribe(samples: [Float]) async -> String {
        guard !samples.isEmpty else { return "" }
        let stream: OpaquePointer?
        if !hotwordsText.isEmpty {
            stream = hotwordsText.withCString { cStr in
                SherpaOnnxCreateOfflineStreamWithHotwords(handle.pointer, cStr)
            }
        } else {
            stream = SherpaOnnxCreateOfflineStream(handle.pointer)
        }
        guard let stream else { return "" }
        defer { SherpaOnnxDestroyOfflineStream(stream) }

        samples.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            SherpaOnnxAcceptWaveformOffline(stream, 16_000, base, Int32(buffer.count))
        }
        SherpaOnnxDecodeOfflineStream(handle.pointer, stream)

        guard let resultPtr = SherpaOnnxGetOfflineStreamResult(stream) else { return "" }
        defer { SherpaOnnxDestroyOfflineRecognizerResult(resultPtr) }
        guard let textPtr = resultPtr.pointee.text else { return "" }
        return TranscriptText.singleLine(String(cString: textPtr))
    }
}

/// NeMo TitaNet-small speaker embedding extractor backed by `SherpaOnnx.xcframework`.
actor TitaNetEmbedder: SpeakerEmbedderProtocol {
    nonisolated let unownedExecutor: UnownedSerialExecutor
    private let queue: DispatchSerialQueue
    private let handle: OwnedSpeakerExtractorHandle
    private let dimension: Int

    init(modelURL: URL, numThreads: Int = 2, powerSaving: Bool = false) throws {
        guard FileManager.default.fileExists(atPath: modelURL.path) else {
            throw SherpaEngineError.missingModelFile(modelURL.path)
        }
        let queue = DispatchSerialQueue(
            label: "com.plus.samewave.titanet",
            qos: powerSaving ? .background : .utility
        )
        self.queue = queue
        self.unownedExecutor = queue.asUnownedSerialExecutor()

        let pointer: OpaquePointer? = modelURL.path.withCString { modelCStr in
            "cpu".withCString { providerCStr in
                var config = SherpaOnnxSpeakerEmbeddingExtractorConfig()
                config.model = modelCStr
                config.num_threads = Int32(max(1, numThreads))
                config.debug = 0
                config.provider = providerCStr
                return SherpaOnnxCreateSpeakerEmbeddingExtractor(&config)
            }
        }
        guard let pointer else {
            throw SherpaEngineError.initializationFailed("TitaNet speaker extractor")
        }
        self.handle = OwnedSpeakerExtractorHandle(pointer: pointer)
        self.dimension = Int(SherpaOnnxSpeakerEmbeddingExtractorDim(pointer))
    }

    func embed(samples: [Float]) async -> [Float] {
        guard !samples.isEmpty, dimension > 0 else { return [] }
        guard let stream = SherpaOnnxSpeakerEmbeddingExtractorCreateStream(handle.pointer) else {
            return []
        }
        defer { SherpaOnnxDestroyOnlineStream(stream) }

        samples.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            SherpaOnnxOnlineStreamAcceptWaveform(stream, 16_000, base, Int32(buffer.count))
        }
        SherpaOnnxOnlineStreamInputFinished(stream)
        guard SherpaOnnxSpeakerEmbeddingExtractorIsReady(handle.pointer, stream) != 0 else {
            return []
        }
        guard let embPtr = SherpaOnnxSpeakerEmbeddingExtractorComputeEmbedding(handle.pointer, stream) else {
            return []
        }
        defer { SherpaOnnxSpeakerEmbeddingExtractorDestroyEmbedding(embPtr) }
        return Array(UnsafeBufferPointer(start: embPtr, count: dimension))
    }
}
