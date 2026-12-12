import Foundation

/// Stream-clock speech onset and offset (seconds) for one VAD segment.
struct SegmentTime: Equatable, Sendable {
    var startSeconds: Double
    var endSeconds: Double

    /// Rebuild per-segment acoustic bounds from ordered sections, keeping the earliest
    /// speech onset and the last sentence's authoritative silence-adjusted end time.
    static func index(from sections: [Section]) -> [Int: SegmentTime] {
        var result: [Int: SegmentTime] = [:]
        for section in sections {
            guard let segID = section.segmentID,
                  let start = section.startOffsetSec,
                  let end = section.endOffsetSec else { continue }
            if let existing = result[segID] {
                result[segID] = SegmentTime(
                    startSeconds: min(existing.startSeconds, start),
                    endSeconds: end
                )
            } else {
                result[segID] = SegmentTime(startSeconds: start, endSeconds: end)
            }
        }
        return result
    }
}

struct TranslationSchedulerConfig: Equatable, Sendable {
    /// New committed English words before an LLM commit call (3 default, 5 Power Saving).
    var commitMinNewWords: Int = 3
    /// Also trigger LLM commit at `, ; : —` clause boundaries.
    var commitOnClause: Bool = true
    /// Character-level LocalAgreement-n over LLM outputs.
    var commitAgreementN: Int = 2
    var finalMode: FinalTranslationMode = .refine
    /// Previous `(en, zh)` pairs passed as context (3 default, 1 Power Saving).
    var contextSentences: Int = 3
    /// Skip Opus-MT drafts once the LLM has confirmed Chinese for that sentence.
    var skipHiddenDrafts: Bool = true
}

/// Live sentence state owned by the 3-stage translation board.
struct SubtitleSentence: Identifiable, Equatable, Sendable {
    var id: Int { sid }
    let sid: Int
    var speaker: Speaker
    var segmentID: Int?
    var startSeconds: Double
    var endSeconds: Double
    var startedAt: Date
    var srcCommitted: String = ""
    var srcTentative: String = ""
    /// Confirmed Chinese (monotonic until final translation).
    var zhCommitted: String = ""
    /// Unconfirmed LLM tail beyond `zhCommitted`.
    var zhPending: String = ""
    /// Fast Opus-MT draft of full current sentence.
    var zhDraft: String = ""
    var draftVersion: Int = -1
    var isFinal: Bool = false
    var translated: Bool = false
    var translationFailed: Bool = false
    /// Marks sealed sentences restored from an earlier pause/launch so new diarization never mutates them.
    var fromPriorSession: Bool = false

    var sourceText: String {
        switch (srcCommitted.isEmpty, srcTentative.isEmpty) {
        case (false, false): "\(srcCommitted) \(srcTentative)"
        case (false, true): srcCommitted
        default: srcTentative
        }
    }

    /// Non-shrinking display rule:
    /// Keep `zhDraft` visible until `zhCommitted` is non-empty; once non-empty, display
    /// `zhCommitted` (solid primary) + `zhPending` (faded secondary) and hide `zhDraft`.
    func chineseParts() -> (stable: String, unstable: String) {
        if translated {
            return (zhCommitted, "")
        }
        if !zhCommitted.trimmed.isEmpty {
            return (zhCommitted, zhPending)
        }
        if !zhDraft.trimmed.isEmpty {
            return ("", zhDraft)
        }
        return ("", zhPending.trimmed.isEmpty ? "" : zhPending)
    }

    func toSection(segmentTimes: [Int: SegmentTime] = [:], isLastInSegment: Bool = true) -> Section {
        let parts = chineseParts()
        let fullTarget = parts.stable + parts.unstable
        let translationState: TranslationState
        if translated {
            translationState = .done
        } else if translationFailed {
            translationState = .failed
        } else if !fullTarget.isEmpty {
            translationState = .translating
        } else {
            translationState = .pending
        }
        let segTime = segmentID.flatMap { segmentTimes[$0] }
        var section = Section(id: sid, speaker: speaker)
        section.segmentID = segmentID
        let clampedEnd: Double
        if isLastInSegment {
            clampedEnd = segTime?.endSeconds ?? endSeconds
        } else if let segEnd = segTime?.endSeconds {
            clampedEnd = min(endSeconds, segEnd)
        } else {
            clampedEnd = endSeconds
        }
        section.startOffsetSec = min(startSeconds, clampedEnd)
        section.endOffsetSec = clampedEnd
        section.startedAt = startedAt
        section.contentState = isFinal ? .sealed : .open
        section.translationState = translationState
        section.committedSource = srcCommitted.isEmpty ? [] : [srcCommitted]
        section.interimSource = srcTentative
        section.committedTarget = parts.stable
        section.pendingTarget = parts.unstable
        section.targetText = fullTarget
        return section
    }
}

struct SubtitleBoardSnapshot: Equatable, Sendable {
    let version: UInt64
    let sentences: [SubtitleSentence]
    let segmentTimes: [Int: SegmentTime]

    init(version: UInt64, sentences: [SubtitleSentence], segmentTimes: [Int: SegmentTime] = [:]) {
        self.version = version
        self.sentences = sentences
        self.segmentTimes = segmentTimes
    }
}

/// Coalescing single-lane FIFO job runner using Swift structured concurrency.
/// Jobs sharing the same `key` overwrite any queued (not yet running) job with that key.
actor CoalescingJobQueue<Key: Hashable & Sendable, Tag: Equatable & Sendable> {
    struct Item: Sendable {
        let key: Key?
        let tag: Tag
        let work: @Sendable () async -> Void
    }

    private struct IdleWaiter {
        let id: UUID
        let continuation: CheckedContinuation<Bool, Never>
        let timerTask: Task<Void, Never>?
    }

    private var queue: [Item] = []
    private var runningTask: Task<Void, Never>?
    private var isProcessing = false
    private var idleWaiters: [IdleWaiter] = []
    private var stopped = false

    func submit(_ item: Item) {
        guard !stopped else { return }
        if let key = item.key, let existingIdx = queue.firstIndex(where: { $0.key == key }) {
            queue[existingIdx] = item
        } else {
            queue.append(item)
        }
        startIfNeeded()
    }

    func discard(where predicate: @Sendable (Tag) -> Bool) {
        queue.removeAll { predicate($0.tag) }
    }

    /// Wait until all queued and running jobs drain, or until `deadline` / task cancellation.
    /// Returns `true` if the queue genuinely drained, `false` if timed out, cancelled, or stopped.
    func waitIdle(until deadline: ContinuousClock.Instant? = nil) async -> Bool {
        if !isProcessing && queue.isEmpty { return !stopped }
        if stopped || Task.isCancelled { return false }
        if let deadline, ContinuousClock.now >= deadline { return false }

        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if !isProcessing && queue.isEmpty {
                    continuation.resume(returning: !stopped)
                    return
                }
                if stopped || Task.isCancelled {
                    continuation.resume(returning: false)
                    return
                }
                var timerTask: Task<Void, Never>?
                if let deadline {
                    timerTask = Task { [weak self] in
                        try? await Task.sleep(until: deadline, clock: .continuous)
                        await self?.expireWaiter(id: waiterID)
                    }
                }
                idleWaiters.append(IdleWaiter(id: waiterID, continuation: continuation, timerTask: timerTask))
            }
        } onCancel: {
            Task { await self.expireWaiter(id: waiterID) }
        }
    }

    private func expireWaiter(id: UUID) {
        guard let idx = idleWaiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = idleWaiters.remove(at: idx)
        waiter.timerTask?.cancel()
        waiter.continuation.resume(returning: false)
    }

    func stop() {
        stopped = true
        queue.removeAll()
        runningTask?.cancel()
        runningTask = nil
        isProcessing = false
        resumeIdleWaiters(drained: false)
    }

    private func startIfNeeded() {
        guard !isProcessing, runningTask == nil, !stopped else { return }
        isProcessing = true
        runningTask = Task { [weak self] in
            await self?.drainLoop()
        }
    }

    private func drainLoop() async {
        while !stopped && !Task.isCancelled {
            guard !queue.isEmpty else { break }
            let next = queue.removeFirst()
            await next.work()
        }
        isProcessing = false
        runningTask = nil
        if !stopped && !queue.isEmpty {
            startIfNeeded()
        } else {
            resumeIdleWaiters(drained: !stopped)
        }
    }

    private func resumeIdleWaiters(drained: Bool) {
        let waiters = idleWaiters
        idleWaiters.removeAll()
        for waiter in waiters {
            waiter.timerTask?.cancel()
            waiter.continuation.resume(returning: drained)
        }
    }
}

/// 3-stage live translation scheduler + authoritative subtitle board:
/// - Stage 1 (Draft): Opus-MT translates full current sentence on CPU (latest-wins, skipped once the local translator commits).
/// - Stage 2 (Commit): Local translation model (`Hy-MT3` via `llama-server`) continues from `zhCommitted` via Assistant Prefill;
///   character-level `LocalAgreement-2` locks confirmed Chinese characters without rewriting screen text. Active in `.continue`
///   mode or when no draft translator is available; skipped in `.refine` mode when Opus-MT drafts already render live Chinese.
/// - Stage 3 (Final): Completes the sentence on closure (`refine` default or `continue` mode).
///
/// Pushes snapshots to the UI at most 10 FPS using a monotonic board version counter.
actor TranslationScheduler {
    private enum DraftKey: Hashable, Sendable { case latest }
    private enum DraftTag: Equatable, Sendable { case sentence(Int) }
    private enum LLMKey: Hashable, Sendable { case commit(Int) }
    private enum LLMTag: Equatable, Sendable { case commit(Int); case final(Int) }

    private struct SentenceWorkState {
        var agreement: LocalAgreement<Character, Character>
        var zhCommitted: String = ""
        var llmWords: Int = 0
        var draftVersion: Int = 0
        var lastDraftSource: String = ""
        var finalRequested: Bool = false
    }

    private let draftTranslator: (any DraftTranslatorProtocol)?
    private let llmTranslator: (any IncrementalTranslatorProtocol)?
    private let config: TranslationSchedulerConfig
    private let translateEnabled: Bool
    private let eventLog: LatencyEventLog?
    private let onPublish: (@Sendable (SubtitleBoardSnapshot) async -> Void)?

    private let draftQueue = CoalescingJobQueue<DraftKey, DraftTag>()
    private let llmQueue = CoalescingJobQueue<LLMKey, LLMTag>()

    private var sentences: [Int: SubtitleSentence] = [:]
    private var segmentSpeakers: [Int: [(start: Float, end: Float, label: String?)]] = [:]
    private var segmentTimes: [Int: SegmentTime] = [:]
    private var states: [Int: SentenceWorkState] = [:]
    private var contextHistory: [(sid: Int, pair: TranslationContextPair)] = []
    private var boardVersion: UInt64 = 0
    private var lastPublishedVersion: UInt64 = 0
    private var publishTask: Task<Void, Never>?
    private var inFlightPublishTask: Task<Void, Never>?
    private var isStopped = false
    private let publishInterval: Duration

    init(
        draft: (any DraftTranslatorProtocol)?,
        llm: (any IncrementalTranslatorProtocol)?,
        config: TranslationSchedulerConfig = TranslationSchedulerConfig(),
        translateEnabled: Bool = true,
        publishInterval: Duration = .milliseconds(100),
        eventLog: LatencyEventLog? = nil,
        onPublish: (@Sendable (SubtitleBoardSnapshot) async -> Void)? = nil
    ) {
        self.draftTranslator = translateEnabled ? draft : nil
        self.llmTranslator = translateEnabled ? llm : nil
        self.config = config
        self.translateEnabled = translateEnabled
        self.publishInterval = publishInterval
        self.eventLog = eventLog
        self.onPublish = onPublish
    }

    var version: UInt64 { boardVersion }

    /// Record where a VAD segment's speech starts and ends in stream seconds.
    func setSegmentTime(segmentID: Int, startSeconds: Double, endSeconds: Double) {
        segmentTimes[segmentID] = SegmentTime(startSeconds: startSeconds, endSeconds: endSeconds)
    }

    /// Seed the board with restored sections when resuming a paused meeting so new
    /// sentences keep chronological continuity and context history stays consistent.
    func seedRestored(_ restored: [Section]) {
        sentences.removeAll()
        segmentTimes = SegmentTime.index(from: restored)
        states.removeAll()
        contextHistory.removeAll()
        for sec in restored {
            var item = SubtitleSentence(
                sid: sec.id,
                speaker: sec.speaker,
                segmentID: sec.segmentID,
                startSeconds: sec.startOffsetSec ?? 0,
                endSeconds: sec.endOffsetSec ?? 0,
                startedAt: sec.startedAt
            )
            item.srcCommitted = sec.sourceText
            item.zhCommitted = sec.targetText
            item.isFinal = true
            item.translated = !translateEnabled || (!sec.targetText.isEmpty && sec.translationState != .failed)
            item.translationFailed = translateEnabled && sec.translationState == .failed
            item.fromPriorSession = true
            sentences[sec.id] = item
            if item.translated && !sec.sourceText.isEmpty && !sec.targetText.isEmpty
                && SpokenFragment.fillerTranslation(sec.sourceText) == nil {
                contextHistory.append((sid: sec.id, pair: TranslationContextPair(english: sec.sourceText, chinese: sec.targetText)))
            }
        }
        let maxCtx = max(1, config.contextSentences)
        if contextHistory.count > maxCtx {
            contextHistory.removeFirst(contextHistory.count - maxCtx)
        }
        bumpVersion()
    }

    func snapshot() -> SubtitleBoardSnapshot {
        let ordered = sentences.values.sorted { lhs, rhs in
            if lhs.startSeconds != rhs.startSeconds {
                return lhs.startSeconds < rhs.startSeconds
            }
            return lhs.sid < rhs.sid
        }
        return SubtitleBoardSnapshot(version: boardVersion, sentences: ordered, segmentTimes: segmentTimes)
    }

    /// Force an immediate UI push (used after final flush / pause / stop), awaiting any in-flight
    /// debounced publish so `@MainActor` `CaptionStore` has applied the latest snapshot on return.
    func publishNow() async {
        publishTask?.cancel()
        publishTask = nil
        await drainPublish()
    }

    func handle(
        _ event: SentenceEvent,
        defaultSpeaker: Speaker,
        captureClock: MeetingCaptureClock = MeetingCaptureClock()
    ) async {
        guard !isStopped else { return }
        switch event {
        case .progress(let sid, let committed, let tentative, let segmentID, let startSec, let endSec):
            await onProgress(
                sid: sid,
                committed: committed,
                tentative: tentative,
                segmentID: segmentID,
                startSeconds: startSec,
                endSeconds: endSec,
                defaultSpeaker: defaultSpeaker,
                startedAt: captureClock.wallDate(forMeetingSeconds: startSec)
            )
        case .final(let sid, let text, let segmentID, let startSec, let endSec, let isUpgradedFinal):
            await onFinal(
                sid: sid,
                text: text,
                segmentID: segmentID,
                startSeconds: startSec,
                endSeconds: endSec,
                isUpgradedFinal: isUpgradedFinal,
                defaultSpeaker: defaultSpeaker,
                startedAt: captureClock.wallDate(forMeetingSeconds: startSec)
            )
        case .retract(let sid, _):
            await onRetract(sid: sid)
        }
    }

    /// Apply diarization speaker spans to all live sentences belonging to `segmentID` (remote audio).
    /// Restored pre-pause rows are never mutated.
    func setSegmentSpeakers(segmentID: Int, spans: [SpeakerSpan]) {
        let mapped = spans.map { (start: $0.start, end: $0.end, label: $0.label) }
        segmentSpeakers[segmentID] = mapped
        if applySegmentSpeakers(segmentID: segmentID) {
            bumpVersion()
        }
    }

    @discardableResult
    private func applySegmentSpeakers(segmentID: Int) -> Bool {
        guard let mapped = segmentSpeakers[segmentID], !mapped.isEmpty else { return false }
        let mine = sentences.values
            .filter { $0.segmentID == segmentID && !$0.speaker.isMine && !$0.fromPriorSession }
            .sorted { $0.sid < $1.sid }
        guard !mine.isEmpty else { return false }

        let lengths = mine.map { Float(max(1, $0.sourceText.count)) }
        let total = max(Float(1), lengths.reduce(0, +))
        var before: Float = 0
        var changed = false
        for (idx, sentence) in mine.enumerated() {
            let mid = (before + lengths[idx] / 2.0) / total
            before += lengths[idx]
            let span = mapped.first(where: { $0.start <= mid && mid < $0.end }) ?? mapped.last
            let newSpeaker = Speaker.remote(label: span?.label)
            if sentences[sentence.sid]?.speaker != newSpeaker {
                sentences[sentence.sid]?.speaker = newSpeaker
                changed = true
            }
        }
        return changed
    }

    func waitUntilIdle(timeout: Duration = .seconds(5)) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        let llmDone = await llmQueue.waitIdle(until: deadline)
        guard llmDone else { return false }
        return await draftQueue.waitIdle(until: deadline)
    }

    func stop() async {
        isStopped = true
        publishTask?.cancel()
        publishTask = nil
        await draftQueue.stop()
        await llmQueue.stop()
    }

    /// Stop queues, block late writes, and mark any still-untranslated sealed sentences as `.failed`
    /// while preserving all already-visible Chinese so saved snapshots never stick in `.translating`/`.pending`.
    func finalizeIncompleteAfterTimeout() async {
        await stop()
        var changed = false
        for (sid, var view) in sentences where view.isFinal && !view.translated && !view.translationFailed {
            view.translationFailed = true
            sentences[sid] = view
            changed = true
        }
        states.removeAll()
        if changed {
            boardVersion &+= 1
        }
    }

    // MARK: - Private Event Handling

    private func ensureWorkState(sid: Int) {
        if states[sid] == nil {
            states[sid] = SentenceWorkState(
                agreement: LocalAgreement<Character, Character>(agreementN: config.commitAgreementN)
            )
        }
    }

    private func onRetract(sid: Int) async {
        let removedSentence = sentences.removeValue(forKey: sid) != nil
        states.removeValue(forKey: sid)
        await draftQueue.discard { $0 == .sentence(sid) }
        await llmQueue.discard { $0 == .commit(sid) || $0 == .final(sid) }
        if removedSentence {
            bumpVersion()
        }
    }

    private func onProgress(
        sid: Int,
        committed: String,
        tentative: String,
        segmentID: Int,
        startSeconds: Double,
        endSeconds: Double,
        defaultSpeaker: Speaker,
        startedAt: Date
    ) async {
        ensureWorkState(sid: sid)
        guard states[sid]?.finalRequested == false else { return }

        if sentences[sid] == nil {
            sentences[sid] = SubtitleSentence(
                sid: sid,
                speaker: defaultSpeaker,
                segmentID: segmentID,
                startSeconds: startSeconds,
                endSeconds: endSeconds,
                startedAt: startedAt
            )
        }
        if var view = sentences[sid], !view.isFinal {
            view.srcCommitted = committed
            view.srcTentative = tentative
            view.segmentID = segmentID
            view.startSeconds = min(view.startSeconds, startSeconds)
            view.endSeconds = endSeconds
            sentences[sid] = view
            if !view.speaker.isMine {
                _ = applySegmentSpeakers(segmentID: segmentID)
            }
            bumpVersion()
        }

        guard translateEnabled else { return }

        let fullSource = sentences[sid]?.sourceText ?? ""
        if let draftTranslator, !fullSource.isEmpty {
            let skip = config.skipHiddenDrafts && llmTranslator != nil
            var versionToSchedule: Int?
            if var st = states[sid],
               fullSource != st.lastDraftSource,
               !(skip && !st.zhCommitted.isEmpty) {
                st.lastDraftSource = fullSource
                st.draftVersion += 1
                versionToSchedule = st.draftVersion
                states[sid] = st
            }
            if let version = versionToSchedule {
                await draftQueue.submit(.init(key: .latest, tag: .sentence(sid)) { [weak self] in
                    await self?.runDraft(sid: sid, source: fullSource, version: version, translator: draftTranslator)
                })
            }
        }

        // In `.refine` mode, finalization always re-translates the full sentence cleanly; when the fast
        // CPU draft translator already renders live mid-sentence Chinese, skip redundant Stage-2 LLM
        // commits during speech. Preserve Stage-2 commits in `.continue` mode or without a draft translator.
        let runMidSentenceCommit = config.finalMode == .continue || draftTranslator == nil
        if runMidSentenceCommit, let llmTranslator, !committed.isEmpty {
            let words = TextSegmentation.splitWords(committed)
            var shouldCommit = false
            if var st = states[sid] {
                let newWords = words.count - st.llmWords
                let boundary = config.commitOnClause && newWords > 0
                    && words.last.map(TextSegmentation.isClauseEndWord) == true
                if newWords >= config.commitMinNewWords || boundary {
                    st.llmWords = words.count
                    states[sid] = st
                    shouldCommit = true
                }
            }
            if shouldCommit {
                await llmQueue.submit(.init(key: .commit(sid), tag: .commit(sid)) { [weak self] in
                    await self?.runCommit(sid: sid, source: committed, translator: llmTranslator)
                })
            }
        }
    }

    private static func isWordBoundaryPrefix(_ prefix: String, of text: String) -> Bool {
        let lowerPrefix = prefix.lowercased()
        let lowerText = text.lowercased()
        guard lowerText.hasPrefix(lowerPrefix) else { return false }
        guard lowerText.count > lowerPrefix.count else { return true }
        if let lastPrefixChar = lowerPrefix.last, !lastPrefixChar.isLetter && !lastPrefixChar.isNumber {
            return true
        }
        let nextIndex = lowerText.index(lowerText.startIndex, offsetBy: lowerPrefix.count)
        let nextChar = lowerText[nextIndex]
        return !nextChar.isLetter && !nextChar.isNumber && nextChar != "'" && nextChar != "\u{2019}"
    }

    private func onFinal(
        sid: Int,
        text: String,
        segmentID: Int,
        startSeconds: Double,
        endSeconds: Double,
        isUpgradedFinal: Bool,
        defaultSpeaker: Speaker,
        startedAt: Date
    ) async {
        let existing = sentences[sid]
        let isUpgradedRewrite: Bool
        if isUpgradedFinal, let existing {
            if existing.isFinal {
                isUpgradedRewrite = existing.srcCommitted != text
            } else {
                let prior = existing.srcCommitted.trimmed
                isUpgradedRewrite = !prior.isEmpty && !Self.isWordBoundaryPrefix(prior, of: text.trimmed)
            }
        } else {
            isUpgradedRewrite = false
        }

        ensureWorkState(sid: sid)
        states[sid]?.finalRequested = true

        if sentences[sid] == nil {
            sentences[sid] = SubtitleSentence(
                sid: sid,
                speaker: defaultSpeaker,
                segmentID: segmentID,
                startSeconds: startSeconds,
                endSeconds: endSeconds,
                startedAt: startedAt
            )
        }
        if var view = sentences[sid] {
            view.srcCommitted = text
            view.srcTentative = ""
            view.isFinal = true
            view.segmentID = segmentID
            if isUpgradedFinal {
                view.startSeconds = startSeconds
                view.startedAt = startedAt
            } else {
                view.startSeconds = min(view.startSeconds, startSeconds)
            }
            view.endSeconds = endSeconds
            if !translateEnabled || llmTranslator == nil {
                view.translated = true
            } else if isUpgradedRewrite {
                view.translated = false
                view.translationFailed = false
            }
            sentences[sid] = view
            if !view.speaker.isMine {
                _ = applySegmentSpeakers(segmentID: segmentID)
            }
            bumpVersion()
        }

        if existing?.isFinal == true && existing?.srcCommitted == text && existing?.translated == true {
            states.removeValue(forKey: sid)
            return
        }

        await draftQueue.discard { $0 == .sentence(sid) }
        await llmQueue.discard { $0 == .commit(sid) || $0 == .final(sid) }

        guard translateEnabled, let llmTranslator else {
            states.removeValue(forKey: sid)
            return
        }
        await llmQueue.submit(.init(key: nil, tag: .final(sid)) { [weak self] in
            await self?.runFinal(
                sid: sid,
                text: text,
                llm: llmTranslator,
                forceRefine: isUpgradedRewrite
            )
        })
    }

    private func runDraft(
        sid: Int,
        source: String,
        version: Int,
        translator: any DraftTranslatorProtocol
    ) async {
        guard !isStopped else { return }
        let start = ContinuousClock.now
        do {
            let translated = TranscriptText.singleLine(try await translator.translate(source))
            let elapsedMs = start.duration(to: .now).millisecondsDouble
            guard !translated.isEmpty, !isStopped, var view = sentences[sid],
                  !view.translated, !view.translationFailed,
                  version > view.draftVersion else { return }
            view.zhDraft = translated
            view.draftVersion = version
            sentences[sid] = view
            bumpVersion()
            await eventLog?.record("draft", payload: [
                "sid": "\(sid)",
                "ms": String(format: "%.1f", elapsedMs),
                "chars": "\(translated.count)",
            ])
        } catch {
            // Draft failures are non-fatal; the local translation model commit/final will supply the translation.
        }
    }

    private func runCommit(
        sid: Int,
        source: String,
        translator: any IncrementalTranslatorProtocol
    ) async {
        guard !isStopped, let st = states[sid], !st.finalRequested, sentences[sid] != nil else { return }
        let prefix = st.zhCommitted.isEmpty ? (sentences[sid]?.zhCommitted ?? "") : st.zhCommitted
        let context = SpokenFragment.suppressesContext(source) ? [] : recentContext()
        let start = ContinuousClock.now
        do {
            let rawOutput = try await translator.continueTranslation(
                source: source,
                targetPrefix: prefix,
                context: context,
                partial: true
            )
            let elapsedMs = start.duration(to: .now).millisecondsDouble
            var output = TranscriptText.stripNewlines(rawOutput)
            if prefix.isEmpty {
                output = output.trimmed
            } else {
                output = output.replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression)
                if !output.hasPrefix(prefix) {
                    output = prefix + output
                }
            }
            guard !output.isEmpty else { return }
            let chars = Array(output)
            guard !isStopped, var currentState = states[sid], !currentState.finalRequested,
                  sentences[sid] != nil else { return }
            currentState.agreement.update(chars)
            let committed = String(currentState.agreement.committed)
            currentState.zhCommitted = committed
            states[sid] = currentState

            let pending = String(chars.dropFirst(committed.count))
            if var view = sentences[sid], !view.translated {
                view.zhCommitted = committed
                view.zhPending = pending
                sentences[sid] = view
                bumpVersion()
            }
            await eventLog?.record("commit", payload: [
                "sid": "\(sid)",
                "ms": String(format: "%.1f", elapsedMs),
                "committed": "\(committed.count)",
                "pending": "\(pending.count)",
            ])
        } catch {
            // Commit failures leave draft/prior committed Chinese intact; final will retry.
        }
    }

    private func runFinal(
        sid: Int,
        text: String,
        llm: any IncrementalTranslatorProtocol,
        forceRefine: Bool = false
    ) async {
        defer { states.removeValue(forKey: sid) }
        guard !isStopped, sentences[sid] != nil else { return }
        // Ignore stale Pass-1 job if newer Pass-2 text already replaced `srcCommitted`, or if an
        // earlier identical final job already completed translation for this exact text.
        guard sentences[sid]?.srcCommitted == text else { return }
        if !forceRefine && sentences[sid]?.translated == true { return }
        let prefix = forceRefine ? "" : (states[sid]?.zhCommitted ?? sentences[sid]?.zhCommitted ?? "")
        let context = SpokenFragment.suppressesContext(text) ? [] : recentContext(excludingSID: sid)
        let start = ContinuousClock.now
        do {
            let result: String
            if let filler = SpokenFragment.fillerTranslation(text) {
                result = prefix.isEmpty ? filler : prefix
            } else if config.finalMode == .continue && !forceRefine {
                result = try await llm.continueTranslation(
                    source: text,
                    targetPrefix: prefix,
                    context: context,
                    partial: false
                )
            } else {
                result = try await llm.translate(text, context: context)
            }
            guard !isStopped, sentences[sid]?.srcCommitted == text else { return }
            let elapsedMs = start.duration(to: .now).millisecondsDouble
            let cleaned = TranscriptText.singleLine(result)
            guard !cleaned.isEmpty else {
                markFinalFailed(sid: sid)
                return
            }
            if var view = sentences[sid] {
                view.zhCommitted = cleaned
                view.zhPending = ""
                view.translated = true
                view.translationFailed = false
                sentences[sid] = view
                bumpVersion()
            }
            if SpokenFragment.fillerTranslation(text) == nil {
                let entry = (sid: sid, pair: TranslationContextPair(english: text, chinese: cleaned))
                if let idx = contextHistory.firstIndex(where: { $0.sid == sid }) {
                    contextHistory[idx] = entry
                } else {
                    contextHistory.append(entry)
                }
            }
            let maxHistory = max(1, config.contextSentences)
            if contextHistory.count > maxHistory {
                contextHistory.removeFirst(contextHistory.count - maxHistory)
            }
            await eventLog?.record("final", payload: [
                "sid": "\(sid)",
                "ms": String(format: "%.1f", elapsedMs),
                "chars": "\(cleaned.count)",
            ])
        } catch {
            guard !isStopped else { return }
            markFinalFailed(sid: sid)
        }
    }

    /// Preserve all already-displayed Chinese (`zhCommitted`, `zhPending`, `zhDraft`) without
    /// shrinking text or falsely marking `.translated = true`.
    private func markFinalFailed(sid: Int) {
        guard !isStopped else { return }
        if var view = sentences[sid] {
            view.translationFailed = true
            sentences[sid] = view
            bumpVersion()
        }
    }

    private func recentContext(excludingSID: Int? = nil) -> [TranslationContextPair] {
        guard config.contextSentences > 0 else { return [] }
        let filtered = excludingSID.map { excluded in
            contextHistory.filter { $0.sid != excluded }
        } ?? contextHistory
        return Array(filtered.suffix(config.contextSentences).map(\.pair))
    }

    private func bumpVersion() {
        boardVersion &+= 1
        guard onPublish != nil, publishTask == nil else { return }
        let interval = publishInterval
        publishTask = Task { [weak self] in
            if interval > .zero {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled else { return }
            }
            await self?.flushPublish()
        }
    }

    private func flushPublish() async {
        publishTask = nil
        await drainPublish()
    }

    private func drainPublish() async {
        while true {
            if let active = inFlightPublishTask {
                await active.value
                continue
            }
            guard boardVersion != lastPublishedVersion else { return }
            let task = Task<Void, Never> { [weak self] in
                await self?.runPublishLoop()
            }
            inFlightPublishTask = task
            await task.value
        }
    }

    private func runPublishLoop() async {
        defer { inFlightPublishTask = nil }
        while boardVersion != lastPublishedVersion {
            lastPublishedVersion = boardVersion
            guard let onPublish else { return }
            let snap = snapshot()
            await onPublish(snap)
        }
    }
}

private extension Duration {
    var millisecondsDouble: Double {
        Double(components.seconds) * 1_000.0 + Double(components.attoseconds) / 1e15
    }
}
