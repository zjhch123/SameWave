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

/// Voice Activity Detector abstraction for deterministic testing and Silero VAD integration.
protocol VADEngine: Sendable {
    var windowSize: Int { get }
    var minSilenceSeconds: Double { get }
    func acceptWaveform(_ window: [Float]) async
    func isSpeech() async -> Bool
    func popSegments() async -> [[Float]]
    func flush() async
    func reset() async
}

/// Offline ASR recognizer abstraction shared across channels (single loaded Parakeet model).
protocol OfflineASRRecognizer: Sendable {
    func transcribe(samples: [Float]) async -> String
}

/// Configuration for pseudo-streaming VAD + periodic re-decoding.
struct VadChunkedConfig: Equatable, Sendable {
    static let defaultMinSilenceSeconds: Double = 0.65
    var decodeIntervalSeconds: Double = 0.5
    var maxSegmentSeconds: Double = 20.0
    var agreementN: Int = 2
    /// Pre-speech audio retained before VAD fires (VAD reacts ~0.2s late).
    var prerollSeconds: Double = 0.4
    /// First words stay tentative until the segment reaches this audio length.
    var minCommitSeconds: Double = 1.0
    /// In Power Saving mode, re-decode long segments less frequently (`max(decodeInterval, length / 8)`).
    var adaptiveInterval: Bool = false
}

/// Incremental or final recognition result emitted by `VadChunkedASR`.
struct ASRUpdate: Equatable, Sendable {
    let segmentID: Int
    let committed: String
    let tentative: String
    let isFinal: Bool
    /// Raw 16 kHz mono segment samples (provided on final updates for diarization).
    let samples: [Float]?
    let startSeconds: Double
    let endSeconds: Double
}

/// Pseudo-streaming ASR: Silero VAD + periodic re-decoding with an offline transducer
/// and LocalAgreement-2 stabilization, with real-time backpressure guard.
actor VadChunkedASR {
    private static let sampleRate: Double = 16_000.0

    private let vad: any VADEngine
    private let recognizer: any OfflineASRRecognizer
    private let decodeIntervalSamples: Int
    private let minCommitSamples: Int
    private let maxSegmentSamples: Int
    private let adaptiveInterval: Bool
    private let prerollWindows: Int
    private let segmentIDAllocator: SentenceIDAllocator
    private let clockOriginOffsetSeconds: Double

    /// Minimum samples before next re-decode (`1.5 * lastDecodeElapsed * 16000`), preventing backlog.
    private var minGapFromCostSamples = 0
    private var stabilizer: HypothesisStabilizer
    private var leftover: [Float] = []
    private var preroll: [[Float]] = []
    private var speech: [Float] = []
    private var sinceDecodeSamples = 0
    private var inSpeech = false
    private var currentSegmentID: Int?
    private var processedSamples = 0
    private var currentStreamSeconds: Double
    private var segmentStartSeconds: Double

    /// - Parameters:
    ///   - segmentIDAllocator: Shared across all channels and reopenings in the meeting pipeline.
    ///   - clockOriginOffsetSeconds: Stream clock offset in seconds (e.g., elapsed meeting seconds at channel start).
    init(
        vad: any VADEngine,
        recognizer: any OfflineASRRecognizer,
        config: VadChunkedConfig = VadChunkedConfig(),
        segmentIDAllocator: SentenceIDAllocator = SentenceIDAllocator(),
        clockOriginOffsetSeconds: Double = 0.0
    ) {
        self.vad = vad
        self.recognizer = recognizer
        self.decodeIntervalSamples = max(1, Int(config.decodeIntervalSeconds * Self.sampleRate))
        self.minCommitSamples = max(0, Int(config.minCommitSeconds * Self.sampleRate))
        self.maxSegmentSamples = max(1, Int(config.maxSegmentSeconds * Self.sampleRate))
        self.adaptiveInterval = config.adaptiveInterval
        let prerollSamples = Int(config.prerollSeconds * Self.sampleRate)
        let window = max(1, vad.windowSize)
        self.prerollWindows = max(1, (prerollSamples + window - 1) / window)
        self.stabilizer = HypothesisStabilizer(agreementN: config.agreementN)
        self.segmentIDAllocator = segmentIDAllocator
        self.clockOriginOffsetSeconds = clockOriginOffsetSeconds
        self.currentStreamSeconds = clockOriginOffsetSeconds
        self.segmentStartSeconds = clockOriginOffsetSeconds
    }

    /// Accept mono 16 kHz Float32 audio samples and return any partial/final ASR updates.
    /// When `chunkEndSeconds` is provided (from `MeetingCaptureClock`), window timestamps are
    /// anchored to that shared monotonic clock so delayed starts and dropped buffers never drift.
    func accept(samples: [Float], chunkEndSeconds: Double? = nil) async -> [ASRUpdate] {
        let leftoverCount = leftover.count
        var data = leftover
        leftover.removeAll(keepingCapacity: true)
        data.append(contentsOf: samples)

        let windowSize = max(1, vad.windowSize)
        let fullWindows = data.count / windowSize
        let remainderStart = fullWindows * windowSize
        if remainderStart < data.count {
            leftover = Array(data[remainderStart...])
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
            let window = Array(data[start..<(start + windowSize)])
            let windowStartSec: Double
            let windowEndSec: Double
            if let dataStartSeconds {
                windowStartSec = dataStartSeconds + Double(start) / Self.sampleRate
                windowEndSec = windowStartSec + Double(window.count) / Self.sampleRate
            } else {
                windowStartSec = clockOriginOffsetSeconds + Double(processedSamples) / Self.sampleRate
                windowEndSec = windowStartSec + Double(window.count) / Self.sampleRate
            }
            let emitted = await processWindow(window, windowStartSeconds: windowStartSec, windowEndSeconds: windowEndSec)
            updates.append(contentsOf: emitted)
        }
        return updates
    }

    /// Flush leftover audio and finalize any active speech segment (used on pause/end).
    func flush() async -> [ASRUpdate] {
        var updates: [ASRUpdate] = []
        if !leftover.isEmpty {
            let realCount = leftover.count
            var padded = leftover
            leftover.removeAll()
            let windowSize = max(1, vad.windowSize)
            if padded.count < windowSize {
                padded.append(contentsOf: repeatElement(0, count: windowSize - padded.count))
            }
            let startSec = currentStreamSeconds
            let endSec = startSec + Double(realCount) / Self.sampleRate
            updates.append(contentsOf: await processWindow(
                padded,
                windowStartSeconds: startSec,
                windowEndSeconds: endSec
            ))
        }
        await vad.flush()
        let segments = await vad.popSegments()
        let hadSegments = !segments.isEmpty
        for segment in segments {
            updates.append(await finalizeSegment(segment, afterSilence: false))
        }
        if !hadSegments && inSpeech && !speech.isEmpty {
            let segment = speech
            speech.removeAll()
            updates.append(await finalizeSegment(segment, afterSilence: false))
        }
        return updates
    }

    private func processWindow(
        _ window: [Float],
        windowStartSeconds: Double,
        windowEndSeconds: Double
    ) async -> [ASRUpdate] {
        var updates: [ASRUpdate] = []
        processedSamples += window.count
        currentStreamSeconds = max(currentStreamSeconds, windowEndSeconds)
        await vad.acceptWaveform(window)
        let speaking = await vad.isSpeech()

        if speaking || inSpeech {
            if !inSpeech {
                _ = activeSegmentID()
                inSpeech = true
                segmentStartSeconds = windowStartSeconds
                speech = preroll.flatMap { $0 }
                sinceDecodeSamples = 0
            }
            speech.append(contentsOf: window)
            sinceDecodeSamples += window.count
        } else {
            preroll.append(window)
            if preroll.count > prerollWindows {
                preroll.removeFirst()
            }
        }

        let segments = await vad.popSegments()
        if !segments.isEmpty {
            for segment in segments {
                updates.append(await finalizeSegment(segment, afterSilence: true))
            }
            return updates
        }

        if inSpeech && speech.count >= maxSegmentSamples {
            let segment = speech
            speech.removeAll()
            updates.append(await finalizeSegment(segment, afterSilence: false))
            await vad.reset()
            return updates
        }

        var interval = adaptiveInterval
            ? max(decodeIntervalSamples, speech.count / 8)
            : decodeIntervalSamples
        interval = max(interval, minGapFromCostSamples)

        if inSpeech && sinceDecodeSamples >= interval {
            sinceDecodeSamples = 0
            let started = ContinuousClock.now
            let text = await recognizer.transcribe(samples: speech)
            let elapsed = started.duration(to: .now)
            let elapsedSeconds = Double(elapsed.components.seconds)
                + Double(elapsed.components.attoseconds) / 1e18
            minGapFromCostSamples = Int(elapsedSeconds * 1.5 * Self.sampleRate)

            let allowCommit = speech.count >= minCommitSamples
            if let stabilized = stabilizer.update(text, allowCommit: allowCommit),
               !stabilized.committed.isEmpty || !stabilized.tentative.isEmpty {
                updates.append(ASRUpdate(
                    segmentID: activeSegmentID(),
                    committed: stabilized.committed,
                    tentative: stabilized.tentative,
                    isFinal: false,
                    samples: nil,
                    startSeconds: segmentStartSeconds,
                    endSeconds: currentStreamSeconds
                ))
            }
        }
        return updates
    }

    private func finalizeSegment(_ segment: [Float], afterSilence: Bool) async -> ASRUpdate {
        minGapFromCostSamples = 0
        let text = await recognizer.transcribe(samples: segment)
        let finalText = stabilizer.finalize(text)
        let start = segmentStartSeconds
        let silence = afterSilence ? vad.minSilenceSeconds : 0.0
        let end = max(start, currentStreamSeconds - silence)
        let id = activeSegmentID()
        currentSegmentID = nil
        inSpeech = false
        speech.removeAll()
        sinceDecodeSamples = 0
        preroll.removeAll()
        return ASRUpdate(
            segmentID: id,
            committed: finalText,
            tentative: "",
            isFinal: true,
            samples: segment,
            startSeconds: start,
            endSeconds: end
        )
    }

    private func activeSegmentID() -> Int {
        if let currentSegmentID { return currentSegmentID }
        let id = segmentIDAllocator.allocate()
        currentSegmentID = id
        return id
    }
}
