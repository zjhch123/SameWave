import Foundation

/// Stateful streaming linear resampler converting arbitrary mono Float32 input sample rates
/// (e.g., 44.1 kHz or 48 kHz microphone streams) to 16 kHz for VAD, Parakeet, and TitaNet.
struct AudioResampler: Sendable {
    static let targetSampleRate: Double = 16_000.0

    private var lastSample: Float = 0
    private var hasLastSample = false
    private var fractionalIndex: Double = 0

    mutating func reset() {
        lastSample = 0
        hasLastSample = false
        fractionalIndex = 0
    }

    mutating func resample(_ samples: [Float], from inputSampleRate: Double) -> [Float] {
        guard !samples.isEmpty, inputSampleRate > 0 else { return [] }
        if abs(inputSampleRate - Self.targetSampleRate) < 1.0 {
            lastSample = samples[samples.count - 1]
            hasLastSample = true
            fractionalIndex = 0
            return samples
        }

        let step = inputSampleRate / Self.targetSampleRate
        let estimatedCount = max(1, Int(ceil(Double(samples.count) / step)) + 1)
        var output: [Float] = []
        output.reserveCapacity(estimatedCount)

        var pos = fractionalIndex
        let count = Double(samples.count)
        while pos < count {
            let idx = Int(floor(pos))
            let frac = Float(pos - Double(idx))
            let s0: Float
            if idx < 0 {
                s0 = hasLastSample ? lastSample : samples[0]
            } else {
                s0 = samples[idx]
            }
            let nextIdx = idx + 1
            if nextIdx >= samples.count {
                // Keep remainder so the next chunk interpolates seamlessly across the boundary.
                break
            }
            let s1 = samples[nextIdx]
            output.append(s0 + (s1 - s0) * frac)
            pos += step
        }

        lastSample = samples[samples.count - 1]
        hasLastSample = true
        fractionalIndex = pos - count
        return output
    }
}
