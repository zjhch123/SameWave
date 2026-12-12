import Foundation

/// Voice fingerprint extractor abstraction (NeMo TitaNet-small via sherpa-onnx).
protocol SpeakerEmbedderProtocol: Sendable {
    func embed(samples: [Float]) async -> [Float]
}

/// Cosine-similarity thresholds tuned for NeMo TitaNet-small on Smart Turn + pre-AGC audio.
struct SpeakerTrackerConfig: Equatable, Sendable {
    var newSpeakerThreshold: Float = 0.38
    var updateThreshold: Float = 0.55
    var changeThreshold: Float = 0.5
    var minNewSpeakerSeconds: Double = 2.0
    var minUpdateSeconds: Double = 1.5
    var minReliableSeconds: Double = 0.8
    var continuityMargin: Float = 0.1
    /// 0 = unlimited.
    var maxSpeakers: Int = 0
    /// Speech required before a candidate voice receives a stable `S1`/`S2` label.
    var confirmSeconds: Double = 5.0
}

struct SpeakerAssignment: Equatable, Sendable {
    let id: Int?
    let label: String?
    let similarity: Float
    let isNew: Bool
}

struct SpeakerSpan: Equatable, Sendable {
    let start: Float
    let end: Float
    let id: Int?
    var label: String?
    let similarity: Float
    let isNew: Bool
}

struct SegmentSpeakerUpdate: Equatable, Sendable {
    let segmentID: Int
    let spans: [SpeakerSpan]
}

enum EmbeddingMath {
    static func unit(_ vector: [Float]) -> [Float] {
        var sumSq = 0.0
        for v in vector { sumSq += Double(v) * Double(v) }
        let norm = Float(sqrt(sumSq))
        guard norm > 0 else { return vector }
        return vector.map { $0 / norm }
    }

    static func dot(_ a: [Float], _ b: [Float]) -> Float {
        let count = min(a.count, b.count)
        var acc: Float = 0
        for i in 0..<count { acc += a[i] * b[i] }
        return acc
    }

    /// Group consecutive window embeddings into single-voice stretches: a new stretch starts
    /// when both window `i` and `i + 1` fall below `threshold` against the current stretch mean.
    static func splitByVoice(_ windows: [[Float]], threshold: Float) -> [Range<Int>] {
        guard windows.count >= 3 else {
            return windows.isEmpty ? [] : [0..<windows.count]
        }
        var ranges: [Range<Int>] = [0..<1]
        for i in 1..<windows.count {
            let current = ranges[ranges.count - 1]
            var mean = [Float](repeating: 0, count: windows[0].count)
            for idx in current {
                for d in 0..<mean.count { mean[d] += windows[idx][d] }
            }
            let unitMean = unit(mean)
            let isBelow: (Int) -> Bool = { j in dot(unitMean, windows[j]) < threshold }
            let nextBelow = (i + 1 >= windows.count) || isBelow(i + 1)
            if current.count >= 2 && isBelow(i) && nextBelow {
                ranges.append(i..<(i + 1))
            } else {
                ranges[ranges.count - 1] = current.lowerBound..<(i + 1)
            }
        }
        return ranges
    }
}

/// Online speaker assignment with hysteresis, confirmation delay, and continuity margin.
struct SpeakerTracker: Sendable {
    private struct Profile: Sendable {
        var label: String?
        var total: [Float]
        var seconds: Double
        var heard: Double

        func centroid() -> [Float] { EmbeddingMath.unit(total) }
    }

    private(set) var config: SpeakerTrackerConfig
    private var speakers: [Profile] = []
    private var current: Int?
    private(set) var confirmedCount = 0
    private var nextSpeakerNumber: Int
    private var newlyConfirmed: [Int] = []

    init(config: SpeakerTrackerConfig = SpeakerTrackerConfig(), startingSpeakerNumber: Int = 0) {
        self.config = config
        self.nextSpeakerNumber = max(1, startingSpeakerNumber + 1)
    }

    /// Preserve voiceprint profiles and speaker numbering across Pause → Resume while applying updated settings.
    func updatingConfig(_ newConfig: SpeakerTrackerConfig) -> SpeakerTracker {
        var copy = self
        copy.config = newConfig
        return copy
    }

    /// Highest numeric `S<n>` remote speaker label present in restored history (0 if none).
    static func highestRemoteSpeakerNumber(in sections: [Section]) -> Int {
        sections.compactMap { section -> Int? in
            guard let label = section.speaker.remoteLabel,
                  label.hasPrefix("S"),
                  let n = Int(label.dropFirst()), n > 0 else { return nil }
            return n
        }.max() ?? 0
    }

    func label(for id: Int) -> String? {
        guard speakers.indices.contains(id) else { return nil }
        return speakers[id].label
    }

    mutating func takeConfirmed() -> [Int] {
        let out = newlyConfirmed
        newlyConfirmed.removeAll()
        return out
    }

    /// Closest confirmed speaker if similarity >= `minSimilarity` and at least `margin` above runner-up.
    func identify(embedding: [Float], minSimilarity: Float, margin: Float) -> String? {
        let emb = EmbeddingMath.unit(embedding)
        var sims: [(Float, String)] = speakers.compactMap { sp in
            guard let label = sp.label else { return nil }
            return (EmbeddingMath.dot(emb, sp.centroid()), label)
        }
        sims.sort { $0.0 > $1.0 }
        switch sims.count {
        case 0: return nil
        case 1: return sims[0].0 >= minSimilarity ? sims[0].1 : nil
        default: return (sims[0].0 >= minSimilarity && sims[0].0 - sims[1].0 >= margin) ? sims[0].1 : nil
        }
    }

    /// Create or promote a voice heard consistently during an open segment.
    mutating func createEarly(embedding: [Float], durationSeconds: Double) -> String? {
        let emb = EmbeddingMath.unit(embedding)
        let sims = speakers.map { EmbeddingMath.dot(emb, $0.centroid()) }
        if let best = sims.indices.max(by: { sims[$0] < sims[$1] }),
           sims[best] >= config.newSpeakerThreshold {
            if speakers[best].label == nil {
                speakers[best].heard = max(speakers[best].heard, config.confirmSeconds)
                current = best
                confirm(best)
                return speakers[best].label
            }
            return nil
        }
        if config.maxSpeakers > 0 && confirmedCount >= config.maxSpeakers {
            return nil
        }
        let weight = Float(durationSeconds)
        let total = emb.map { $0 * weight }
        speakers.append(Profile(
            label: nil,
            total: total,
            seconds: durationSeconds,
            heard: max(durationSeconds, config.confirmSeconds)
        ))
        let idx = speakers.count - 1
        current = idx
        confirm(idx)
        newlyConfirmed.removeAll { $0 == idx }
        return speakers[idx].label
    }

    func similarity(to label: String, embedding: [Float]) -> Float {
        let emb = EmbeddingMath.unit(embedding)
        guard let speaker = speakers.first(where: { $0.label == label }) else { return 0 }
        return EmbeddingMath.dot(emb, speaker.centroid())
    }

    mutating func assign(embedding: [Float], durationSeconds: Double) -> SpeakerAssignment {
        let emb = EmbeddingMath.unit(embedding)
        if speakers.isEmpty {
            if durationSeconds >= config.minNewSpeakerSeconds {
                return createSpeaker(embedding: emb, durationSeconds: durationSeconds)
            }
            return SpeakerAssignment(id: nil, label: nil, similarity: 0, isNew: false)
        }

        let sims = speakers.map { EmbeddingMath.dot(emb, $0.centroid()) }
        var best = sims.indices.max(by: { sims[$0] < sims[$1] }) ?? 0
        if let cur = current,
           sims[cur] >= sims[best] - config.continuityMargin,
           sims[cur] >= config.newSpeakerThreshold {
            best = cur
        }
        let sim = sims[best]

        if durationSeconds < config.minReliableSeconds {
            let top = sims.indices.max(by: { sims[$0] < sims[$1] }) ?? best
            let chosen: Int
            if let cur = current {
                if top != cur && sims[top] >= 0.5 && sims[top] - sims[cur] >= 0.3 {
                    current = top
                    chosen = top
                } else {
                    chosen = cur
                }
            } else {
                chosen = best
            }
            return SpeakerAssignment(id: chosen, label: speakers[chosen].label, similarity: sims[chosen], isNew: false)
        }

        if sim >= config.updateThreshold {
            return pickSpeaker(
                index: best,
                similarity: sim,
                embedding: emb,
                durationSeconds: durationSeconds,
                updateVoicePrint: durationSeconds >= config.minUpdateSeconds
            )
        }

        let atCap = config.maxSpeakers > 0 && confirmedCount >= config.maxSpeakers
        if sim < config.newSpeakerThreshold && durationSeconds >= config.minNewSpeakerSeconds && !atCap {
            return createSpeaker(embedding: emb, durationSeconds: durationSeconds)
        }

        return pickSpeaker(
            index: best,
            similarity: sim,
            embedding: emb,
            durationSeconds: durationSeconds,
            updateVoicePrint: false
        )
    }

    private mutating func confirm(_ index: Int) {
        guard speakers[index].label == nil, speakers[index].heard >= config.confirmSeconds else { return }
        if config.maxSpeakers > 0 && confirmedCount >= config.maxSpeakers {
            return
        }
        confirmedCount += 1
        speakers[index].label = "S\(nextSpeakerNumber)"
        nextSpeakerNumber += 1
        newlyConfirmed.append(index)
    }

    private mutating func createSpeaker(embedding: [Float], durationSeconds: Double) -> SpeakerAssignment {
        let weight = Float(durationSeconds)
        let total = embedding.map { $0 * weight }
        speakers.append(Profile(
            label: nil,
            total: total,
            seconds: durationSeconds,
            heard: durationSeconds
        ))
        let index = speakers.count - 1
        current = index
        confirm(index)
        return SpeakerAssignment(id: index, label: speakers[index].label, similarity: 1.0, isNew: true)
    }

    private mutating func pickSpeaker(
        index: Int,
        similarity: Float,
        embedding: [Float],
        durationSeconds: Double,
        updateVoicePrint: Bool
    ) -> SpeakerAssignment {
        let consistent = similarity >= config.newSpeakerThreshold
        let shouldUpdate = updateVoicePrint
            || (speakers[index].label == nil && consistent && durationSeconds >= config.minUpdateSeconds)
        if shouldUpdate {
            let weight = Float(durationSeconds)
            for d in 0..<min(speakers[index].total.count, embedding.count) {
                speakers[index].total[d] += embedding[d] * weight
            }
            speakers[index].seconds += durationSeconds
        }
        if consistent && durationSeconds >= config.minReliableSeconds {
            speakers[index].heard += durationSeconds
        }
        confirm(index)
        current = index
        return SpeakerAssignment(
            id: index,
            label: speakers[index].label,
            similarity: similarity,
            isNew: false
        )
    }
}

/// Online diarizer supporting both provisional mid-speech checks (`peek`) and
/// sliding-window finalization (`labelSegment`) to detect mid-segment turn changes.
actor SpeakerDiarizer {
    private static let sampleRate: Double = 16_000.0
    private static let windowSamples = 24_000   // 1.5 s
    private static let hopSamples = 12_000      // 0.75 s
    private static let peekMinSimilarity: Float = 0.5
    private static let peekMargin: Float = 0.1
    private static let earlyWindows = 3
    private static let earlyConsistency: Float = 0.45
    private static let historyCapacity = 60

    private struct OpenSegment {
        var segmentID: Int?
        var peeks: [(startSec: Double, label: String?)] = []
        var unknown: [(startSec: Double, embedding: [Float])] = []
    }

    private let embedder: any SpeakerEmbedderProtocol
    private var tracker: SpeakerTracker
    private var history: [(segmentID: Int, spans: [SpeakerSpan])] = []
    private var openSegment = OpenSegment()

    init(
        embedder: any SpeakerEmbedderProtocol,
        config: SpeakerTrackerConfig = SpeakerTrackerConfig(),
        initialTracker: SpeakerTracker? = nil
    ) {
        self.embedder = embedder
        self.tracker = initialTracker?.updatingConfig(config) ?? SpeakerTracker(config: config)
    }

    func exportTrackerState() -> SpeakerTracker {
        tracker
    }

    var confirmedSpeakerCount: Int { tracker.confirmedCount }

    /// Provisional speaker check for an open segment using its latest 1.5s window.
    func peek(segmentID: Int, elapsedSeconds: Double, window: [Float]) async -> [SpeakerSpan]? {
        if history.contains(where: { $0.segmentID == segmentID }) {
            return nil
        }
        let raw = await embedder.embed(samples: window)
        guard !raw.isEmpty else { return nil }
        let emb = EmbeddingMath.unit(raw)
        let start = max(0.0, elapsedSeconds - Double(window.count) / Self.sampleRate)

        if openSegment.segmentID != segmentID {
            openSegment = OpenSegment(segmentID: segmentID)
        }

        var at = start
        let label: String?
        if let identified = tracker.identify(
            embedding: emb,
            minSimilarity: Self.peekMinSimilarity,
            margin: Self.peekMargin
        ) {
            openSegment.unknown.removeAll()
            label = identified
        } else {
            openSegment.unknown.append((start, emb))
            let tailCount = min(openSegment.unknown.count, Self.earlyWindows)
            let run = Array(openSegment.unknown.suffix(tailCount))
            var isConsistent = run.count == Self.earlyWindows
            if isConsistent {
                for i in 0..<(run.count - 1) {
                    if EmbeddingMath.dot(run[i].embedding, run[i + 1].embedding) < Self.earlyConsistency {
                        isConsistent = false
                        break
                    }
                }
            }
            var created: (Double, String)?
            if isConsistent {
                var mean = [Float](repeating: 0, count: emb.count)
                for (_, vec) in run {
                    for d in 0..<mean.count { mean[d] += vec[d] }
                }
                if let newLabel = tracker.createEarly(
                    embedding: mean,
                    durationSeconds: 1.5 * Double(Self.earlyWindows)
                ) {
                    created = (run[0].startSec, newLabel)
                }
            }
            if let (firstStart, newLabel) = created {
                openSegment.unknown.removeAll()
                at = firstStart
                label = newLabel
            } else if let prevLabel = openSegment.peeks.last?.label,
                      tracker.similarity(to: prevLabel, embedding: emb) < tracker.config.newSpeakerThreshold {
                label = nil
            } else {
                return openSpans(elapsedSeconds: elapsedSeconds)
            }
        }

        if openSegment.peeks.last?.label != label && (label != nil || !openSegment.peeks.isEmpty) {
            while label != nil, let last = openSegment.peeks.last, last.startSec >= at && last.label == nil {
                openSegment.peeks.removeLast()
            }
            if openSegment.peeks.last?.label != label {
                openSegment.peeks.append((at, label))
            }
        }
        return openSpans(elapsedSeconds: elapsedSeconds)
    }

    private func openSpans(elapsedSeconds: Double) -> [SpeakerSpan]? {
        guard !openSegment.peeks.isEmpty, elapsedSeconds > 0 else { return nil }
        let n = openSegment.peeks.count
        return (0..<n).map { k in
            SpeakerSpan(
                start: k == 0 ? 0 : Float(openSegment.peeks[k].startSec / elapsedSeconds),
                end: k + 1 == n ? 1 : Float(openSegment.peeks[k + 1].startSec / elapsedSeconds),
                id: nil,
                label: openSegment.peeks[k].label,
                similarity: 0,
                isNew: false
            )
        }
    }

    /// Final speaker assignment for `segmentID`, plus any earlier segments whose candidate speaker
    /// just became confirmed.
    func labelSegment(segmentID: Int, samples: [Float]) async -> [SegmentSpeakerUpdate] {
        var spans = await computeSpans(samples: samples)
        let confirmed = Set(tracker.takeConfirmed())

        func relabel(_ list: inout [SpeakerSpan]) {
            for i in list.indices {
                if let id = list[i].id {
                    list[i].label = tracker.label(for: id)
                }
            }
        }
        relabel(&spans)

        var updates: [SegmentSpeakerUpdate] = [
            SegmentSpeakerUpdate(segmentID: segmentID, spans: spans)
        ]

        if !confirmed.isEmpty {
            for idx in history.indices {
                if history[idx].spans.contains(where: { $0.id.map(confirmed.contains) == true }) {
                    relabel(&history[idx].spans)
                    updates.append(SegmentSpeakerUpdate(
                        segmentID: history[idx].segmentID,
                        spans: history[idx].spans
                    ))
                }
            }
        }

        history.append((segmentID, spans))
        if history.count > Self.historyCapacity {
            history.removeFirst()
        }
        return updates
    }

    private func computeSpans(samples: [Float]) async -> [SpeakerSpan] {
        let duration = Double(samples.count) / Self.sampleRate
        if duration < 0.3 {
            return [SpeakerSpan(start: 0, end: 1, id: nil, label: nil, similarity: 0, isNew: false)]
        }

        var windows: [[Float]] = []
        var starts: [Int] = []
        if samples.count >= Self.windowSamples {
            var pos = 0
            while pos + Self.windowSamples <= samples.count {
                let slice = Array(samples[pos..<(pos + Self.windowSamples)])
                let emb = await embedder.embed(samples: slice)
                if !emb.isEmpty {
                    windows.append(EmbeddingMath.unit(emb))
                    starts.append(pos)
                }
                pos += Self.hopSamples
            }
        }

        let ranges = EmbeddingMath.splitByVoice(windows, threshold: tracker.config.changeThreshold)
        if ranges.count <= 1 {
            let emb = await embedder.embed(samples: samples)
            guard !emb.isEmpty else {
                return [SpeakerSpan(start: 0, end: 1, id: nil, label: nil, similarity: 0, isNew: false)]
            }
            let a = tracker.assign(embedding: emb, durationSeconds: duration)
            return [SpeakerSpan(
                start: 0,
                end: 1,
                id: a.id,
                label: a.label,
                similarity: a.similarity,
                isNew: a.isNew
            )]
        }

        let totalSamples = Float(samples.count)
        let lastIndex = ranges.count - 1
        return ranges.enumerated().map { k, range in
            var mean = [Float](repeating: 0, count: windows[0].count)
            for wIdx in range {
                for d in 0..<mean.count { mean[d] += windows[wIdx][d] }
            }
            let dur = 0.75 * Double(range.count + 1)
            let a = tracker.assign(embedding: mean, durationSeconds: dur)
            let startFrac: Float = k == 0 ? 0 : Float(starts[range.lowerBound]) / totalSamples
            let endFrac: Float = k == lastIndex ? 1 : Float(starts[ranges[k + 1].lowerBound]) / totalSamples
            return SpeakerSpan(
                start: startFrac,
                end: endFrac,
                id: a.id,
                label: a.label,
                similarity: a.similarity,
                isNew: a.isNew
            )
        }
    }
}
