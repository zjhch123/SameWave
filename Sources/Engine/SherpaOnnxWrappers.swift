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

private final class OwnedVADHandle {
    let pointer: OpaquePointer
    init(pointer: OpaquePointer) { self.pointer = pointer }
    deinit { SherpaOnnxDestroyVoiceActivityDetector(pointer) }
}

private final class OwnedSpeakerExtractorHandle {
    let pointer: OpaquePointer
    init(pointer: OpaquePointer) { self.pointer = pointer }
    deinit { SherpaOnnxDestroySpeakerEmbeddingExtractor(pointer) }
}

/// Actor-isolated Silero VAD backed by `SherpaOnnx.xcframework`.
///
/// Runs frame-level hysteresis (`threshold = 0.50`, `neg_threshold = 0.35`) with continuous
/// Silero LSTM state and `min_speech_duration = 0` / `min_silence_duration = 0` so
/// `VadChunkedASR` owns pre-roll, Smart Turn v3.2 probing, and 20s soft-splits without ever
/// invoking `SherpaOnnxVoiceActivityDetectorReset` or dropping buffered audio.
actor SileroVADEngine: VADEngine {
    nonisolated let unownedExecutor: UnownedSerialExecutor
    nonisolated let windowSize: Int = 512

    private let queue: DispatchSerialQueue
    private let handle: OwnedVADHandle

    init(
        modelURL: URL,
        threshold: Float = 0.5,
        powerSaving: Bool = false
    ) throws {
        guard FileManager.default.fileExists(atPath: modelURL.path) else {
            throw SherpaEngineError.missingModelFile(modelURL.path)
        }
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
                // sherpa-onnx's C API uses `SHERPA_ONNX_OR(x, default)` so 0.0 silently falls back to
                // 0.5s silence / 0.25s speech. Use 1 ms (> 0, < 1 frame) for true frame-level hysteresis.
                config.silero_vad.min_silence_duration = 0.001
                config.silero_vad.min_speech_duration = 0.001
                config.silero_vad.window_size = 512
                config.silero_vad.max_speech_duration = 3600.0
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

    func processFrame(_ window: [Float]) async -> Bool {
        window.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            SherpaOnnxVoiceActivityDetectorAcceptWaveform(handle.pointer, base, Int32(buffer.count))
        }
        let speaking = SherpaOnnxVoiceActivityDetectorDetected(handle.pointer) != 0
        if SherpaOnnxVoiceActivityDetectorEmpty(handle.pointer) == 0 {
            SherpaOnnxVoiceActivityDetectorClear(handle.pointer)
        }
        return speaking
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
