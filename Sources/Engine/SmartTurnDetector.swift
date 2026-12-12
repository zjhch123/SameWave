import Foundation

/// Prosodic end-of-turn detector abstraction (Smart Turn v3.2) for deterministic testing.
/// Returns a turn-completion probability in `[0.0, 1.0]` given up to the trailing 8 seconds
/// of 16 kHz mono Float32 speech audio.
protocol TurnEndDetector: Sendable {
    func predictTurnComplete(samples: [Float]) async -> Float
}

/// Thin Sendable adapter forwarding Smart Turn v3.2 inference to the serialized `MLXAudioRuntime`
/// actor so Metal command buffers are never contended with ASR inference.
struct MLXSmartTurnDetector: TurnEndDetector, Sendable {
    private let runtime: MLXAudioRuntime

    init(runtime: MLXAudioRuntime) {
        self.runtime = runtime
    }

    func predictTurnComplete(samples: [Float]) async -> Float {
        await runtime.predictTurnComplete(samples: samples)
    }
}
