import Foundation

/// Shared monotonic capture clock anchoring both system audio and microphone streams
/// to a single meeting timeline across delayed starts, dropped buffers, and pause/resume gaps.
struct MeetingCaptureClock: Sendable {
    let baseOffsetSeconds: Double
    let monotonicAnchor: ContinuousClock.Instant
    let wallAnchor: Date

    init(
        baseOffsetSeconds: Double = 0,
        monotonicAnchor: ContinuousClock.Instant = .now,
        wallAnchor: Date = Date()
    ) {
        self.baseOffsetSeconds = baseOffsetSeconds
        self.monotonicAnchor = monotonicAnchor
        self.wallAnchor = wallAnchor
    }

    func nowSeconds(at instant: ContinuousClock.Instant = .now) -> Double {
        let elapsed = monotonicAnchor.duration(to: instant)
        let seconds = Double(elapsed.components.seconds)
            + Double(elapsed.components.attoseconds) / 1e18
        return max(baseOffsetSeconds, baseOffsetSeconds + seconds)
    }

    func wallDate(forMeetingSeconds seconds: Double) -> Date {
        wallAnchor.addingTimeInterval(seconds - baseOffsetSeconds)
    }
}

/// Frame-level Voice Activity Detector abstraction for deterministic testing and Silero VAD integration.
/// Deliberately omits `reset()` so soft-splitting never destroys Silero VAD's continuous LSTM state.
protocol VADEngine: Sendable {
    var windowSize: Int { get }
    func processFrame(_ window: [Float]) async -> Bool
}

/// Configuration for AGC + Silero VAD + Smart Turn v3.2 + 20s soft-split + two-pass ASR.
struct VadChunkedConfig: Equatable, Sendable {
    static let defaultDecodeIntervalSeconds: Double = 0.75
    static let powerSavingDecodeIntervalSeconds: Double = 1.5
    static let defaultAdaptiveDivisor: Int = 6
    static let powerSavingAdaptiveDivisor: Int = 5
    static let defaultMinSilenceSeconds: Double = 0.65
    var decodeIntervalSeconds: Double = defaultDecodeIntervalSeconds
    var maxSegmentSeconds: Double = 20.0
    var minSpeechSeconds: Double = 0.25
    var minSilenceSeconds: Double = defaultMinSilenceSeconds
    var agreementN: Int = 2
    /// Pre-speech audio retained before VAD fires (VAD reacts ~0.2s late).
    var prerollSeconds: Double = 0.40
    /// Trailing decay retained after last detected speech frame when closing on silence.
    var tailKeepSeconds: Double = 0.15
    /// First words stay tentative until the segment reaches this audio length.
    var minCommitSeconds: Double = 1.0
    /// Scale preview decode interval with buffered segment length (`max(decodeInterval, length / adaptiveIntervalDivisor)`)
    /// so short speech stays snappy while long utterances avoid O(n²) Metal GPU work.
    var adaptiveInterval: Bool = true
    /// Divisor applied to buffered segment length when `adaptiveInterval` is true (6 normal, 5 Power Saving).
    var adaptiveIntervalDivisor: Int = defaultAdaptiveDivisor
    /// Enable frame-causal speech AGC for VAD, Smart Turn, and ASR (diarization always receives pre-AGC raw audio).
    var agcEnabled: Bool = true
    /// Enable prosodic end-of-turn detection (Smart Turn v3.2). Falls back to `minSilenceSeconds` when false or detector is nil.
    var smartTurnEnabled: Bool = true
    /// Silence duration before invoking Smart Turn v3.2.
    var smartTurnPauseProbeSeconds: Double = 0.40
    /// Turn-completion probability threshold for immediate closure.
    var smartTurnThreshold: Float = 0.50
    /// Maximum hesitation hold duration when Smart Turn predicts an incomplete turn.
    var smartTurnPatienceSeconds: Double = 1.40
}

/// Incremental or final recognition result emitted by `VadChunkedASR`.
struct ASRUpdate: Equatable, Sendable {
    let segmentID: Int
    let committed: String
    let tentative: String
    let isFinal: Bool
    /// True when the final text was produced by a contextual Pass-2 recognizer and may replace Pass-1 words.
    let isUpgradedFinal: Bool
    /// Pre-AGC raw 16 kHz mono segment samples (provided on final updates for TitaNet speaker diarization).
    let samples: [Float]?
    let startSeconds: Double
    let endSeconds: Double

    init(
        segmentID: Int,
        committed: String,
        tentative: String,
        isFinal: Bool,
        isUpgradedFinal: Bool = false,
        samples: [Float]?,
        startSeconds: Double,
        endSeconds: Double
    ) {
        self.segmentID = segmentID
        self.committed = committed
        self.tentative = tentative
        self.isFinal = isFinal
        self.isUpgradedFinal = isUpgradedFinal
        self.samples = samples
        self.startSeconds = startSeconds
        self.endSeconds = endSeconds
    }
}

/// Pseudo-streaming ASR combining:
/// - Causal Speech AGC (conditioning VAD, Smart Turn, and ASR while preserving raw pre-AGC audio for TitaNet),
/// - Continuous frame-level Silero VAD (never calls `vad.reset()`),
/// - Prosodic Smart Turn v3.2 (`0.40s` pause probe -> immediate close or hold up to `1.40s` patience),
/// - Lossless 20s soft-split at the lowest-energy ~100ms dip carrying post-dip audio into the next segment,
/// - Two-pass ASR (fast Pass-1 streaming preview + Pass-2 contextual segment-final upgrade).
actor VadChunkedASR {
    private static let sampleRate: Double = 16_000.0
    private static let smartTurnMaxSamples = 128_000 // trailing 8.0 s

    private let vad: any VADEngine
    private let recognizer: any StreamingASRBackend
    private let turnDetector: (any TurnEndDetector)?
    private let config: VadChunkedConfig

    private let windowSize: Int
    private let decodeIntervalSamples: Int
    private let minCommitSamples: Int
    private let maxSegmentSamples: Int
    private let minSpeechFrames: Int
    private let prerollFramesCap: Int
    private let tailKeepFrames: Int
    private let minSilenceFrames: Int
    private let pauseProbeFrames: Int
    private let patienceFrames: Int
    private let segmentIDAllocator: SentenceIDAllocator
    private let clockOriginOffsetSeconds: Double

    private var agc: CausalSpeechAGC?
    /// Minimum samples before next re-decode (`1.5 * lastDecodeElapsed * 16000`), preventing backlog.
    private var minGapFromCostSamples = 0
    private var stabilizer: HypothesisStabilizer
    private var leftover: [Float] = []
    private var leftoverEndSeconds: Double?

    private var prerollRaw: [[Float]] = []
    private var prerollAGC: [[Float]] = []
    private var prerollSpeaking: [Bool] = []
    private var prerollTimes: [(start: Double, end: Double)] = []

    private var candRaw: [[Float]] = []
    private var candAGC: [[Float]] = []
    private var candSpeaking: [Bool] = []
    private var candTimes: [(start: Double, end: Double)] = []

    private var rawSpeechFrames: [[Float]] = []
    private var agcSpeechFrames: [[Float]] = []
    private var speechSpeaking: [Bool] = []
    private var speechTimes: [(start: Double, end: Double)] = []
    private var lastSpeechFrameInSegment = 0
    private var silenceFrames = 0
    private var pauseProbed = false

    private var sinceDecodeSamples = 0
    private var inSpeech = false
    private var currentSegmentID: Int?
    private var processedSamples = 0
    private var currentStreamSeconds: Double
    private var segmentStartSeconds: Double

    init(
        vad: any VADEngine,
        recognizer: any StreamingASRBackend,
        turnDetector: (any TurnEndDetector)? = nil,
        config: VadChunkedConfig = VadChunkedConfig(),
        segmentIDAllocator: SentenceIDAllocator = SentenceIDAllocator(),
        clockOriginOffsetSeconds: Double = 0.0
    ) {
        self.vad = vad
        self.recognizer = recognizer
        self.turnDetector = config.smartTurnEnabled ? turnDetector : nil
        self.config = config
        let win = max(1, vad.windowSize)
        self.windowSize = win
        self.decodeIntervalSamples = max(1, Int(config.decodeIntervalSeconds * Self.sampleRate))
        self.minCommitSamples = max(0, Int(config.minCommitSeconds * Self.sampleRate))
        self.maxSegmentSamples = max(win * 4, Int(config.maxSegmentSeconds * Self.sampleRate))
        self.minSpeechFrames = max(1, Int((config.minSpeechSeconds * Self.sampleRate / Double(win)).rounded()))
        self.prerollFramesCap = max(1, Int(ceil(config.prerollSeconds * Self.sampleRate / Double(win))))
        self.tailKeepFrames = max(1, Int(ceil(config.tailKeepSeconds * Self.sampleRate / Double(win))))
        self.minSilenceFrames = max(1, Int((config.minSilenceSeconds * Self.sampleRate / Double(win)).rounded()))
        self.pauseProbeFrames = max(1, Int((config.smartTurnPauseProbeSeconds * Self.sampleRate / Double(win)).rounded()))
        self.patienceFrames = max(pauseProbeFrames, Int((config.smartTurnPatienceSeconds * Self.sampleRate / Double(win)).rounded()))
        self.agc = config.agcEnabled ? CausalSpeechAGC() : nil
        self.stabilizer = HypothesisStabilizer(agreementN: config.agreementN)
        self.segmentIDAllocator = segmentIDAllocator
        self.clockOriginOffsetSeconds = clockOriginOffsetSeconds
        self.currentStreamSeconds = clockOriginOffsetSeconds
        self.segmentStartSeconds = clockOriginOffsetSeconds
    }

    /// Active open speech segment bounds, if currently inside speech (used for decoupled speaker peeks).
    var activeSpeechSpan: (segmentID: Int, startSeconds: Double, endSeconds: Double)? {
        guard inSpeech, let segID = currentSegmentID else { return nil }
        return (segID, segmentStartSeconds, currentStreamSeconds)
    }

    /// Accept mono 16 kHz Float32 raw audio samples and return any partial/final ASR updates.
    func accept(samples: [Float], chunkEndSeconds: Double? = nil) async -> [ASRUpdate] {
        let leftoverCount = leftover.count
        var data = leftover
        leftover.removeAll(keepingCapacity: true)
        data.append(contentsOf: samples)

        let fullWindows = data.count / windowSize
        let remainderStart = fullWindows * windowSize
        if remainderStart < data.count {
            leftover = Array(data[remainderStart...])
            leftoverEndSeconds = chunkEndSeconds
        } else {
            leftoverEndSeconds = nil
        }

        let dataStartSeconds: Double?
        if let chunkEndSeconds {
            let chunkDuration = Double(samples.count + leftoverCount) / Self.sampleRate
            dataStartSeconds = max(clockOriginOffsetSeconds, chunkEndSeconds - chunkDuration)
        } else {
            dataStartSeconds = nil
        }

        var updates: [ASRUpdate] = []
        for i in 0..<fullWindows {
            let start = i * windowSize
            let rawWindow = Array(data[start..<(start + windowSize)])
            let windowStartSec: Double
            let windowEndSec: Double
            if let dataStartSeconds {
                windowStartSec = dataStartSeconds + Double(start) / Self.sampleRate
                windowEndSec = windowStartSec + Double(rawWindow.count) / Self.sampleRate
            } else {
                windowStartSec = clockOriginOffsetSeconds + Double(processedSamples) / Self.sampleRate
                windowEndSec = windowStartSec + Double(rawWindow.count) / Self.sampleRate
            }
            let emitted = await processWindow(
                rawWindow,
                windowStartSeconds: windowStartSec,
                windowEndSeconds: windowEndSec
            )
            updates.append(contentsOf: emitted)
        }
        return updates
    }

    /// Flush leftover audio and finalize any active speech segment (used on pause/end).
    func flush() async -> [ASRUpdate] {
        var updates: [ASRUpdate] = []
        if !leftover.isEmpty {
            let realCount = leftover.count
            let realDuration = Double(realCount) / Self.sampleRate
            var padded = leftover
            leftover.removeAll()
            let capturedEnd = leftoverEndSeconds
            leftoverEndSeconds = nil
            if padded.count < windowSize {
                padded.append(contentsOf: repeatElement(0, count: windowSize - padded.count))
            }
            let endSec = capturedEnd ?? (currentStreamSeconds + realDuration)
            let startSec = capturedEnd.map { max(clockOriginOffsetSeconds, $0 - realDuration) } ?? currentStreamSeconds
            updates.append(contentsOf: await processWindow(
                padded,
                windowStartSeconds: startSec,
                windowEndSeconds: endSec
            ))
        } else {
            leftoverEndSeconds = nil
        }

        if inSpeech && !agcSpeechFrames.isEmpty {
            let trimEnd = min(agcSpeechFrames.count, lastSpeechFrameInSegment + tailKeepFrames)
            let lastSpeechIdx = max(0, min(speechTimes.count - 1, lastSpeechFrameInSegment - 1))
            let endSec = speechTimes.indices.contains(lastSpeechIdx) ? speechTimes[lastSpeechIdx].end : currentStreamSeconds
            if let update = await finalizeSlice(
                agcFrames: Array(agcSpeechFrames[0..<trimEnd]),
                rawFrames: Array(rawSpeechFrames[0..<trimEnd]),
                startSeconds: segmentStartSeconds,
                endSeconds: endSec
            ) {
                updates.append(update)
            }
            resetOpenSegmentState()
        } else if !candAGC.isEmpty && candAGC.count >= max(2, minSpeechFrames / 2) {
            let agcFrames = prerollAGC + candAGC
            let rawFrames = prerollRaw + candRaw
            let allTimes = prerollTimes + candTimes
            let startSec = allTimes.first?.start ?? clockOriginOffsetSeconds
            let endSec = allTimes.last?.end ?? currentStreamSeconds
            if let update = await finalizeSlice(
                agcFrames: agcFrames,
                rawFrames: rawFrames,
                startSeconds: startSec,
                endSeconds: endSec
            ) {
                updates.append(update)
            }
            candRaw.removeAll()
            candAGC.removeAll()
            candSpeaking.removeAll()
            candTimes.removeAll()
            prerollRaw.removeAll()
            prerollAGC.removeAll()
            prerollSpeaking.removeAll()
            prerollTimes.removeAll()
        }
        return updates
    }

    private func processWindow(
        _ rawWindow: [Float],
        windowStartSeconds: Double,
        windowEndSeconds: Double
    ) async -> [ASRUpdate] {
        var updates: [ASRUpdate] = []
        processedSamples += rawWindow.count
        currentStreamSeconds = max(currentStreamSeconds, windowEndSeconds)

        let agcWindow: [Float]
        if agc != nil {
            agcWindow = agc!.processFrame(rawWindow)
        } else {
            agcWindow = rawWindow
        }

        let isSpeakingNow = await vad.processFrame(agcWindow)
        let frameTime = (start: windowStartSeconds, end: windowEndSeconds)

        if !inSpeech {
            if isSpeakingNow {
                candRaw.append(rawWindow)
                candAGC.append(agcWindow)
                candSpeaking.append(true)
                candTimes.append(frameTime)
                if candAGC.count >= minSpeechFrames {
                    // Confirmed speech onset: prepend preroll without losing onset audio.
                    inSpeech = true
                    _ = activeSegmentID()
                    rawSpeechFrames = prerollRaw + candRaw
                    agcSpeechFrames = prerollAGC + candAGC
                    speechSpeaking = prerollSpeaking + candSpeaking
                    speechTimes = prerollTimes + candTimes
                    segmentStartSeconds = speechTimes.first?.start ?? windowStartSeconds
                    lastSpeechFrameInSegment = agcSpeechFrames.count
                    silenceFrames = 0
                    pauseProbed = false
                    sinceDecodeSamples = 0
                    prerollRaw.removeAll()
                    prerollAGC.removeAll()
                    prerollSpeaking.removeAll()
                    prerollTimes.removeAll()
                    candRaw.removeAll()
                    candAGC.removeAll()
                    candSpeaking.removeAll()
                    candTimes.removeAll()
                }
            } else {
                if !candAGC.isEmpty {
                    // Sub-threshold burst: fold back into preroll so no onset audio is lost.
                    for idx in candAGC.indices {
                        appendPreroll(
                            raw: candRaw[idx],
                            agc: candAGC[idx],
                            speaking: candSpeaking[idx],
                            time: candTimes[idx]
                        )
                    }
                    candRaw.removeAll()
                    candAGC.removeAll()
                    candSpeaking.removeAll()
                    candTimes.removeAll()
                }
                appendPreroll(raw: rawWindow, agc: agcWindow, speaking: false, time: frameTime)
            }
            return updates
        }

        // Active speech segment.
        rawSpeechFrames.append(rawWindow)
        agcSpeechFrames.append(agcWindow)
        speechSpeaking.append(isSpeakingNow)
        speechTimes.append(frameTime)
        sinceDecodeSamples += rawWindow.count

        if isSpeakingNow {
            lastSpeechFrameInSegment = agcSpeechFrames.count
            silenceFrames = 0
            pauseProbed = false
        } else {
            silenceFrames += 1
        }

        // 1. End-of-turn closure: Smart Turn v3.2 OR timer fallback.
        if let turnDetector {
            if silenceFrames >= pauseProbeFrames && !pauseProbed {
                pauseProbed = true
                let probeEnd = min(agcSpeechFrames.count, lastSpeechFrameInSegment + 5)
                let probeAudio = flattenTrailing(agcSpeechFrames[0..<probeEnd], maxSamples: Self.smartTurnMaxSamples)
                let prob = await turnDetector.predictTurnComplete(samples: probeAudio)
                if prob >= config.smartTurnThreshold {
                    let trimEnd = min(agcSpeechFrames.count, lastSpeechFrameInSegment + tailKeepFrames)
                    let lastSpeechIdx = max(0, min(speechTimes.count - 1, lastSpeechFrameInSegment - 1))
                    if let update = await finalizeSlice(
                        agcFrames: Array(agcSpeechFrames[0..<trimEnd]),
                        rawFrames: Array(rawSpeechFrames[0..<trimEnd]),
                        startSeconds: segmentStartSeconds,
                        endSeconds: speechTimes[lastSpeechIdx].end
                    ) {
                        updates.append(update)
                    }
                    resetOpenSegmentState()
                    return updates
                }
            }
            if silenceFrames >= patienceFrames {
                let trimEnd = min(agcSpeechFrames.count, lastSpeechFrameInSegment + tailKeepFrames)
                let lastSpeechIdx = max(0, min(speechTimes.count - 1, lastSpeechFrameInSegment - 1))
                if let update = await finalizeSlice(
                    agcFrames: Array(agcSpeechFrames[0..<trimEnd]),
                    rawFrames: Array(rawSpeechFrames[0..<trimEnd]),
                    startSeconds: segmentStartSeconds,
                    endSeconds: speechTimes[lastSpeechIdx].end
                ) {
                    updates.append(update)
                }
                resetOpenSegmentState()
                return updates
            }
        } else if silenceFrames >= minSilenceFrames {
            let trimEnd = min(agcSpeechFrames.count, lastSpeechFrameInSegment + tailKeepFrames)
            let lastSpeechIdx = max(0, min(speechTimes.count - 1, lastSpeechFrameInSegment - 1))
            if let update = await finalizeSlice(
                agcFrames: Array(agcSpeechFrames[0..<trimEnd]),
                rawFrames: Array(rawSpeechFrames[0..<trimEnd]),
                startSeconds: segmentStartSeconds,
                endSeconds: speechTimes[lastSpeechIdx].end
            ) {
                updates.append(update)
            }
            resetOpenSegmentState()
            return updates
        }

        // 2. Lossless 20s soft-split at the lowest-energy ~100ms dip (preserves continuous VAD state).
        let bufferedSamples = agcSpeechFrames.count * windowSize
        if bufferedSamples >= maxSegmentSamples {
            let cutFrame = Self.chooseSoftSplitFrame(
                frames: agcSpeechFrames,
                speaking: speechSpeaking,
                windowSize: windowSize
            )
            if cutFrame >= lastSpeechFrameInSegment {
                // Trailing slice is pure silence (e.g. hit 20s during a Smart Turn pause hold).
                // Finalize through last speech + tail keep, fold trailing frames into preroll, and close cleanly.
                let trimEnd = min(agcSpeechFrames.count, lastSpeechFrameInSegment + tailKeepFrames)
                let lastSpeechIdx = max(0, min(speechTimes.count - 1, lastSpeechFrameInSegment - 1))
                if let update = await finalizeSlice(
                    agcFrames: Array(agcSpeechFrames[0..<trimEnd]),
                    rawFrames: Array(rawSpeechFrames[0..<trimEnd]),
                    startSeconds: segmentStartSeconds,
                    endSeconds: speechTimes[lastSpeechIdx].end
                ) {
                    updates.append(update)
                }
                let trailingRaw = trimEnd < rawSpeechFrames.count ? Array(rawSpeechFrames[trimEnd...]) : []
                let trailingAGC = trimEnd < agcSpeechFrames.count ? Array(agcSpeechFrames[trimEnd...]) : []
                let trailingSpeaking = trimEnd < speechSpeaking.count ? Array(speechSpeaking[trimEnd...]) : []
                let trailingTimes = trimEnd < speechTimes.count ? Array(speechTimes[trimEnd...]) : []
                resetOpenSegmentState()
                for idx in trailingAGC.indices {
                    appendPreroll(
                        raw: trailingRaw[idx],
                        agc: trailingAGC[idx],
                        speaking: trailingSpeaking[idx],
                        time: trailingTimes[idx]
                    )
                }
                return updates
            }

            let prefixAGC = Array(agcSpeechFrames[0..<cutFrame])
            let prefixRaw = Array(rawSpeechFrames[0..<cutFrame])
            let prefixEndSec = speechTimes[max(0, cutFrame - 1)].end
            if let update = await finalizeSlice(
                agcFrames: prefixAGC,
                rawFrames: prefixRaw,
                startSeconds: segmentStartSeconds,
                endSeconds: prefixEndSec
            ) {
                updates.append(update)
            }
            // Carry all post-dip audio seamlessly into the next open segment using true capture timestamps.
            agcSpeechFrames = Array(agcSpeechFrames[cutFrame...])
            rawSpeechFrames = Array(rawSpeechFrames[cutFrame...])
            speechSpeaking = Array(speechSpeaking[cutFrame...])
            speechTimes = Array(speechTimes[cutFrame...])
            segmentStartSeconds = speechTimes.first?.start ?? currentStreamSeconds
            lastSpeechFrameInSegment = max(1, lastSpeechFrameInSegment - cutFrame)
            silenceFrames = max(0, agcSpeechFrames.count - lastSpeechFrameInSegment)
            pauseProbed = false
            sinceDecodeSamples = 0
            minGapFromCostSamples = 0
            stabilizer.reset()
            currentSegmentID = segmentIDAllocator.allocate()
            return updates
        }

        // 3. Periodic Pass-1 streaming preview decode with adaptive cadence and real-time backpressure guard.
        let divisor = max(1, config.adaptiveIntervalDivisor)
        var interval = config.adaptiveInterval
            ? max(decodeIntervalSamples, bufferedSamples / divisor)
            : decodeIntervalSamples
        interval = max(interval, minGapFromCostSamples)

        if sinceDecodeSamples >= interval {
            sinceDecodeSamples = 0
            let previewSamples = flatten(agcSpeechFrames)
            let started = ContinuousClock.now
            let text = await recognizer.transcribePreview(samples: previewSamples)
            let elapsed = started.duration(to: .now)
            let elapsedSeconds = Double(elapsed.components.seconds)
                + Double(elapsed.components.attoseconds) / 1e18
            minGapFromCostSamples = Int(elapsedSeconds * 1.5 * Self.sampleRate)

            let allowCommit = previewSamples.count >= minCommitSamples
            if let stabilized = stabilizer.update(text, allowCommit: allowCommit),
               !stabilized.committed.isEmpty || !stabilized.tentative.isEmpty {
                updates.append(ASRUpdate(
                    segmentID: activeSegmentID(),
                    committed: stabilized.committed,
                    tentative: stabilized.tentative,
                    isFinal: false,
                    isUpgradedFinal: false,
                    samples: nil,
                    startSeconds: segmentStartSeconds,
                    endSeconds: currentStreamSeconds
                ))
            }
        }
        return updates
    }

    private func finalizeSlice(
        agcFrames: [[Float]],
        rawFrames: [[Float]],
        startSeconds: Double,
        endSeconds: Double
    ) async -> ASRUpdate? {
        guard !agcFrames.isEmpty else { return nil }
        minGapFromCostSamples = 0
        let agcSamples = flatten(agcFrames)
        let rawSamples = flatten(rawFrames)
        let durationSeconds = Double(agcSamples.count) / Self.sampleRate
        let text = await recognizer.transcribeFinal(samples: agcSamples, durationSeconds: durationSeconds)
        let finalText: String
        if recognizer.upgradesSegmentOnFinal {
            // Pass-2 contextual ASR is authoritative for the entire segment; never let Pass-1's
            // committed prefix overwrite contextual corrections or splice mismatched words.
            stabilizer.reset()
            finalText = text
        } else {
            finalText = stabilizer.finalize(text)
        }
        let clampedEnd = max(startSeconds, endSeconds)
        let id = activeSegmentID()
        currentSegmentID = nil
        return ASRUpdate(
            segmentID: id,
            committed: finalText,
            tentative: "",
            isFinal: true,
            isUpgradedFinal: recognizer.upgradesSegmentOnFinal,
            samples: rawSamples,
            startSeconds: startSeconds,
            endSeconds: clampedEnd
        )
    }

    private func resetOpenSegmentState() {
        inSpeech = false
        currentSegmentID = nil
        rawSpeechFrames.removeAll()
        agcSpeechFrames.removeAll()
        speechSpeaking.removeAll()
        speechTimes.removeAll()
        lastSpeechFrameInSegment = 0
        silenceFrames = 0
        pauseProbed = false
        sinceDecodeSamples = 0
        prerollRaw.removeAll()
        prerollAGC.removeAll()
        prerollSpeaking.removeAll()
        prerollTimes.removeAll()
        stabilizer.reset()
    }

    private func appendPreroll(
        raw: [Float],
        agc: [Float],
        speaking: Bool,
        time: (start: Double, end: Double)
    ) {
        prerollRaw.append(raw)
        prerollAGC.append(agc)
        prerollSpeaking.append(speaking)
        prerollTimes.append(time)
        while prerollAGC.count > prerollFramesCap {
            prerollRaw.removeFirst()
            prerollAGC.removeFirst()
            prerollSpeaking.removeFirst()
            prerollTimes.removeFirst()
        }
    }

    private func activeSegmentID() -> Int {
        if let currentSegmentID { return currentSegmentID }
        let id = segmentIDAllocator.allocate()
        currentSegmentID = id
        return id
    }

    private func flatten(_ frames: [[Float]]) -> [Float] {
        let total = frames.reduce(0) { $0 + $1.count }
        var out: [Float] = []
        out.reserveCapacity(total)
        for frame in frames {
            out.append(contentsOf: frame)
        }
        return out
    }

    private func flattenTrailing(_ frames: ArraySlice<[Float]>, maxSamples: Int) -> [Float] {
        let framesNeeded = max(1, (maxSamples + windowSize - 1) / windowSize)
        let slice = frames.count > framesNeeded ? frames.suffix(framesNeeded) : frames
        let flat = flatten(Array(slice))
        if flat.count > maxSamples {
            return Array(flat.suffix(maxSamples))
        }
        return flat
    }

    /// Choose the lowest-energy ~96ms (3-frame) dip in `[18.0s..19.7s]`, widening to `[16.0s..19.7s]`
    /// if a substantially quieter dip (`< 55%` score) exists there.
    static func chooseSoftSplitFrame(
        frames: [[Float]],
        speaking: [Bool],
        windowSize: Int = 512
    ) -> Int {
        let totalFrames = frames.count
        guard totalFrames > 2 else { return max(1, totalFrames - 1) }

        let hiFrame = max(2, totalFrames - 6) // leave >= ~0.2s for the next segment
        var loPref = max(1, Int((18.0 * sampleRate / Double(windowSize)).rounded()))
        var loWide = max(1, Int((16.0 * sampleRate / Double(windowSize)).rounded()))
        if loPref >= hiFrame {
            loPref = max(1, totalFrames - min(40, totalFrames / 4))
            loWide = max(1, totalFrames - min(80, totalFrames / 2))
        }
        loPref = min(loPref, hiFrame - 1)
        loWide = min(loWide, hiFrame - 1)

        let frameRMS: [Double] = frames.map { frame in
            guard !frame.isEmpty else { return 0 }
            var sumSq = 0.0
            for sample in frame {
                let d = Double(sample)
                sumSq += d * d
            }
            return sqrt(sumSq / Double(frame.count) + 1e-12)
        }

        func bestInRange(lo: Int, hi: Int) -> (score: Double, index: Int) {
            var bestScore = Double.infinity
            var bestIdx = hi - 1
            for idx in lo..<hi {
                let w0 = max(0, idx - 1)
                let w1 = min(totalFrames, idx + 2)
                var eSum = 0.0
                var pSum = 0.0
                for j in w0..<w1 {
                    eSum += frameRMS[j]
                    pSum += (j < speaking.count && speaking[j]) ? 1.0 : 0.0
                }
                let denom = Double(max(1, w1 - w0))
                let score = (eSum / denom) * (0.25 + pSum / denom)
                if score < bestScore {
                    bestScore = score
                    bestIdx = idx
                }
            }
            return (bestScore, bestIdx)
        }

        let pref = bestInRange(lo: loPref, hi: hiFrame)
        let wide = bestInRange(lo: loWide, hi: hiFrame)
        if wide.score < pref.score * 0.55 {
            return wide.index
        }
        return pref.index
    }
}
