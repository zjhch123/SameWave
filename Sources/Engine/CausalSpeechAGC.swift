import Accelerate
import Foundation

/// Frame-causal speech loudness normalizer targeting `-20 dBFS` on active speech frames
/// with a noise-floor gate (leaving silence untouched) and a soft `-1 dBFS` peak limiter.
///
/// Designed for 16 kHz mono Float32 frames (e.g. 512 samples / 32 ms). Always keep a parallel
/// copy of pre-AGC raw audio for speaker diarization (`TitaNetEmbedder`) so voiceprints are
/// unaffected by dynamic gain modulation.
struct CausalSpeechAGC: Equatable, Sendable {
    let targetRMS: Float
    let minGain: Float
    let maxGain: Float
    let alphaUp: Float
    let alphaDown: Float
    let ceiling: Float
    let knee: Float

    private(set) var speechRMS: Float = 0.08   // ~ -22 dBFS initial prior
    private(set) var noiseRMS: Float = 0.0025  // ~ -52 dBFS initial prior
    private(set) var gain: Float = 1.0

    init(
        targetDBFS: Float = -20.0,
        minGain: Float = 0.5,
        maxGain: Float = 3.5,
        alphaUp: Float = 0.04,
        alphaDown: Float = 0.18,
        ceiling: Float = 0.891, // -1 dBFS
        knee: Float = 0.72
    ) {
        self.targetRMS = powf(10.0, targetDBFS / 20.0)
        self.minGain = minGain
        self.maxGain = maxGain
        self.alphaUp = alphaUp
        self.alphaDown = alphaDown
        self.ceiling = ceiling
        self.knee = knee
    }

    mutating func processFrame(_ frame: [Float]) -> [Float] {
        guard !frame.isEmpty else { return [] }

        var meanSq: Float = 0
        vDSP_measqv(frame, 1, &meanSq, vDSP_Length(frame.count))
        let rms = sqrtf(meanSq + 1e-12)
        let noiseGate = max(0.008, noiseRMS * 2.5) // >= -42 dBFS

        if rms < noiseGate {
            // Update slow noise-floor estimate; freeze gain during silence.
            noiseRMS = 0.98 * noiseRMS + 0.02 * rms
        } else {
            // Update causal active-speech RMS envelope.
            speechRMS = 0.90 * speechRMS + 0.10 * rms
            // Never amplify the noise floor above -40 dBFS (0.010).
            let noiseSafeCap = min(maxGain, 0.010 / max(noiseRMS, 1e-6))
            let desired = min(
                max(targetRMS / max(speechRMS, 1e-5), minGain),
                max(1.0, noiseSafeCap)
            )
            let alpha = desired > gain ? alphaUp : alphaDown
            gain = (1.0 - alpha) * gain + alpha * desired
        }

        // Taper excess gain during quiet silence frames so background floor never triggers VAD.
        var appliedGain = gain
        if rms < noiseGate && appliedGain > 1.0 {
            let ratio = rms / max(noiseGate, 1e-6)
            appliedGain = 1.0 + (appliedGain - 1.0) * (ratio * ratio)
        }

        var output = [Float](repeating: 0, count: frame.count)
        var scale = appliedGain
        vDSP_vsmul(frame, 1, &scale, &output, 1, vDSP_Length(frame.count))

        // Fast check: only run soft limiter if peak exceeds knee.
        var peak: Float = 0
        vDSP_maxmgv(output, 1, &peak, vDSP_Length(output.count))
        if peak > knee {
            let headroom = max(1e-5, ceiling - knee)
            for idx in output.indices {
                let sample = output[idx]
                let absVal = abs(sample)
                if absVal > knee {
                    let sign: Float = sample >= 0 ? 1.0 : -1.0
                    let excess = absVal - knee
                    output[idx] = sign * (knee + headroom * tanhf(excess / headroom))
                }
            }
        }
        return output
    }
}
