import Foundation
import Observation
import os

/// Snapshot-verified refinement payload so stale Pass-1 refinements can never overwrite Pass-2 upgrades.
struct SectionRefinementUpdate: Equatable, Sendable {
    let originalSource: String
    let refinedSource: String
    let refinedTarget: String?
}

/// Result returned by `LiveRollingRefiner`'s `onApply` handler so glossary updates and retry state
/// stay strictly synchronized with persistence and Pass-2 freshness checks.
enum RollingApplyOutcome: Equatable, Sendable {
    /// Accepted `Int` sections (0 when all sections were superseded by Pass-2).
    case applied(Int)
    /// Persistence failed; do not pollute `runningGlossary` and keep scheduled to prevent retry storms.
    case persistenceFailed
}

/// Completed rolling paragraph window ready for background refinement.
struct RollingRefinementWindow: Equatable, Sendable {
    let sections: [Section]
    let precedingContext: [TranslationContextPair]
}

/// Pure deterministic window grouper for Live Rolling AI Refinement.
/// Fires ONLY on completed paragraph windows (speaker change, acoustic silence gap `>= 1.2s`
/// once substantive / `>= 2.2s`, trailing idle silence `>= 2.5s`, or rolling cap of `5`
/// finalized sentences) and NEVER includes any currently open/active sentence or VAD segment.
enum RollingWindowGrouper {
    static let defaultPauseSeconds: Double = 1.2
    static let defaultLongPauseSeconds: Double = 2.2
    static let defaultTrailingIdleSeconds: Double = 2.5
    static let defaultMaxLines: Int = 5
    static let defaultMinWordsForPause: Int = 22

    static func completedWindows(
        sections: [Section],
        segmentTimes: [Int: SegmentTime] = [:],
        alreadyScheduledSources: [Int: String] = [:],
        translateToChinese: Bool,
        currentTimeSeconds: Double? = nil,
        pauseSeconds: Double = defaultPauseSeconds,
        longPauseSeconds: Double = defaultLongPauseSeconds,
        maxLines: Int = defaultMaxLines,
        minWordsForPause: Int = defaultMinWordsForPause
    ) -> [RollingRefinementWindow] {
        // Never touch an open sentence, any sentence belonging to a still-open VAD segment
        // (so Pass-1 sentences wait for Pass-2 upgrade), or a sealed sentence still waiting on live translation.
        let openSegmentIDs = Set(
            sections.compactMap { $0.contentState != .sealed ? $0.segmentID : nil }
        )
        var readyPrefix: [Section] = []
        var hasOpenTail = false
        var openTailSpeaker: Speaker?
        for section in sections {
            if let segID = section.segmentID, openSegmentIDs.contains(segID) {
                hasOpenTail = true
                openTailSpeaker = section.speaker
                break
            }
            let isSealed = section.contentState == .sealed
            let translationReady = !translateToChinese
                || section.translationState == .done
                || section.translationState == .failed
            if !isSealed || !translationReady {
                hasOpenTail = true
                openTailSpeaker = section.speaker
                break
            }
            if section.sourceText.trimmed.isEmpty { continue }
            readyPrefix.append(section)
        }
        guard !readyPrefix.isEmpty else { return [] }

        // Single chronological pass: split pending windows at already-refined/scheduled rows,
        // and draw precedingContext ONLY from the 2 sections strictly BEFORE the current window.
        var completed: [RollingRefinementWindow] = []
        var priorSections: [Section] = []
        var current: [Section] = []
        var currentWords = 0

        func makePreceding(from prior: [Section]) -> [TranslationContextPair] {
            prior.suffix(2).map { sec in
                let en = sec.refinedSource?.trimmed.isEmpty == false ? (sec.refinedSource ?? sec.sourceText) : sec.sourceText
                let zh = sec.refinedTarget?.trimmed.isEmpty == false ? (sec.refinedTarget ?? sec.targetText) : sec.targetText
                return TranslationContextPair(english: en, chinese: zh)
            }
        }

        func commitCurrent() {
            guard !current.isEmpty else { return }
            completed.append(RollingRefinementWindow(
                sections: current,
                precedingContext: makePreceding(from: priorSections)
            ))
            priorSections.append(contentsOf: current)
            current = []
            currentWords = 0
        }

        for section in readyPrefix {
            let alreadyHandled = section.hasRefinement
                || alreadyScheduledSources[section.id] == section.sourceText
            if alreadyHandled {
                commitCurrent()
                priorSections.append(section)
                continue
            }

            if let prev = current.last {
                let gap = acousticGap(from: prev, to: section, segmentTimes: segmentTimes)
                let speakerChanged = isSpeakerChange(from: prev.speaker, to: section.speaker)
                let hitCap = current.count >= maxLines
                let hitPause = (gap >= longPauseSeconds)
                    || (gap >= pauseSeconds && (currentWords >= minWordsForPause || current.count >= 3))

                if speakerChanged || hitCap || hitPause {
                    commitCurrent()
                }
            }
            current.append(section)
            currentWords += SpokenFragment.wordCount(section.sourceText)
        }

        if !current.isEmpty {
            let reachedCap = current.count >= maxLines
            let speakerTurnedToOpenTail = openTailSpeaker.map {
                isSpeakerChange(from: current.last!.speaker, to: $0)
            } ?? false
            var hitTrailingSilence = false
            if !hasOpenTail, let nowSec = currentTimeSeconds, let last = current.last {
                let lastEnd = last.segmentID.flatMap { segmentTimes[$0]?.endSeconds } ?? last.endOffsetSec
                let idleThreshold = max(longPauseSeconds, Self.defaultTrailingIdleSeconds)
                if let lastEnd, nowSec - lastEnd >= idleThreshold {
                    hitTrailingSilence = true
                }
            }
            if reachedCap || speakerTurnedToOpenTail || hitTrailingSilence {
                commitCurrent()
            }
        }

        return completed
    }

    private static func isSpeakerChange(from prev: Speaker, to next: Speaker) -> Bool {
        if prev.isMine != next.isMine { return true }
        if !prev.isMine, let a = prev.remoteLabel, let b = next.remoteLabel, a != b {
            return true
        }
        return false
    }

    private static func acousticGap(
        from prev: Section,
        to next: Section,
        segmentTimes: [Int: SegmentTime]
    ) -> Double {
        let prevEnd: Double?
        if let prevSeg = prev.segmentID, let seg = segmentTimes[prevSeg], prevSeg != next.segmentID {
            prevEnd = seg.endSeconds
        } else {
            prevEnd = prev.endOffsetSec
        }
        let nextStart: Double?
        if let nextSeg = next.segmentID, let seg = segmentTimes[nextSeg], prev.segmentID != nextSeg {
            nextStart = seg.startSeconds
        } else {
            nextStart = next.startOffsetSec
        }
        if let prevEnd, let nextStart {
            return max(0.0, nextStart - prevEnd)
        }
        return max(0.0, next.startedAt.timeIntervalSince(prev.startedAt))
    }
}

/// Transport protocol for rolling paragraph refinement (implemented by both online OpenAI-compatible
/// providers and local `llama-server` strict JSON Schema backends).
protocol RollingRefinementBackend: Sendable {
    var isLocal: Bool { get }
    func refineWindow(
        system: String,
        user: String,
        schema: LLMResponseSchema
    ) async throws -> String
}

/// Zero-extra-RAM backend delegating live rolling refinement to SameWave's configured AI provider.
struct OnlineRollingRefinementBackend: RollingRefinementBackend, Sendable {
    var isLocal: Bool { false }
    private let provider: any LLMProvider
    private let isAIEnabled: @Sendable () async -> Bool

    init(
        provider: any LLMProvider,
        isAIEnabled: @escaping @Sendable () async -> Bool = { true }
    ) {
        self.provider = provider
        self.isAIEnabled = isAIEnabled
    }

    func refineWindow(system: String, user: String, schema: LLMResponseSchema) async throws -> String {
        guard await isAIEnabled() else {
            throw CancellationError()
        }
        return try await provider.complete(system: system, user: user, schema: schema)
    }
}

/// Offline Apple Silicon Metal backend talking to a local `llama-server` (`Qwen3.5-9B` or
/// `Gemma-4-26B-A4B`) using `/v1/chat/completions` + strict `response_format: json_schema`
/// + `cache_prompt: true`.
struct LocalLlamaRollingRefinementBackend: RollingRefinementBackend, Sendable {
    var isLocal: Bool { true }
    let baseURL: URL
    let maxTokens: Int
    let stopTokens: [String]
    private let session: URLSession

    init(port: Int, family: LocalLLMFamily, maxTokens: Int = 1536) {
        self.baseURL = URL(string: "http://127.0.0.1:\(port)")!
        self.maxTokens = maxTokens
        self.stopTokens = family.stopTokens
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 120
        config.timeoutIntervalForResource = 120
        self.session = URLSession(configuration: config)
    }

    private struct RequestBody: Encodable {
        struct ResponseFormat: Encodable {
            let type = "json_schema"
            let json_schema: LLMResponseSchema
        }
        let messages: [LocalChatMessage]
        let max_tokens: Int
        let temperature: Double
        let top_p: Double
        let repeat_penalty: Double
        let stop: [String]
        let cache_prompt: Bool
        let response_format: ResponseFormat
    }

    private struct ResponseBody: Decodable {
        struct Choice: Decodable {
            struct Message: Decodable {
                let content: String?
            }
            let message: Message
        }
        let choices: [Choice]
    }

    func refineWindow(system: String, user: String, schema: LLMResponseSchema) async throws -> String {
        let endpoint = baseURL.appending(path: "v1/chat/completions")
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(RequestBody(
            messages: [
                LocalChatMessage(role: "system", content: system),
                LocalChatMessage(role: "user", content: user),
            ],
            max_tokens: maxTokens,
            temperature: 0.0,
            top_p: 1.0,
            repeat_penalty: 1.0,
            stop: stopTokens,
            cache_prompt: true,
            response_format: .init(json_schema: schema)
        ))

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw LLMError.badResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            let body = String(decoding: data.prefix(256), as: UTF8.self)
            throw LLMError.invalidRequest("HTTP \(http.statusCode): \(body)")
        }
        let decoded = try JSONDecoder().decode(ResponseBody.self, from: data)
        guard let content = decoded.choices.first?.message.content?.trimmed, !content.isEmpty else {
            throw LLMError.emptyContent
        }
        return content
    }
}

/// Pure prompt, schema, response parser, and glossary merger for Live Rolling AI Refinement.
enum LiveRollingPromptBuilder {
    struct ParsedWindow: Sendable {
        let linesBySectionID: [Int: (source: String, target: String?)]
        let glossary: [TranscriptRefiner.GlossaryTerm]
    }

    private struct ResponsePayload: Decodable {
        let glossary: [TranscriptRefiner.GlossaryTerm]
        let lines: [TranscriptRefiner.RefinedLine]
    }

    static func responseSchema(translateToChinese: Bool) -> LLMResponseSchema {
        TranscriptRefiner.responseSchema(needsTranslation: translateToChinese)
    }

    /// Ultra-conservative live rolling refinement system prompt placed first for maximum KV cache reuse.
    static func systemPrompt(
        meetingTopic: String?,
        vocabulary: [String],
        translateToChinese: Bool
    ) -> String {
        let topic = (meetingTopic?.trimmed.isEmpty == false)
            ? meetingTopic!.trimmed
            : "Spoken English meeting conversation."
        let entries = SpeechVocabularySettings.entries(from: vocabulary)
        let vocabBlock: String
        if entries.isEmpty {
            vocabBlock = "(None specified)"
        } else {
            vocabBlock = entries.map { entry in
                if let preferred = entry.preferredTarget {
                    return "\(entry.term) -> \(preferred)"
                }
                return "\(entry.term) (keep verbatim in English)"
            }.joined(separator: "; ")
        }

        if !translateToChinese {
            return """
            You are an ultra-conservative English ASR transcript proofreader refining completed rolling paragraphs.
            Meeting topic: \(topic)
            Configured domain vocabulary (restore exact spelling when spoken phonetically): \(vocabBlock)

            Return strict JSON with keys `glossary` (array of {term, target}) and `lines` (array of {i, source, target: null}). Output PLAIN TEXT ONLY—never add Markdown or LaTeX formatting.

            Rules for `source` (ultra-conservative English ASR proofreading):
            1. Read the entire paragraph and preceding context before editing any line.
            2. Keep each line `[i]` strictly aligned to its own original input `[i]`—NEVER swap, move, merge, or reorder content between indices.
            3. Preserve the speaker's authentic spoken English words and grammar: do NOT rewrite non-native verb tenses or colloquial phrasing, NEVER paraphrase, and NEVER delete valid words.
            4. Edit a word ONLY when it is a clear phonetic ASR mishearing (wrong homophone, broken compound word, or listed vocabulary term contradicted by context).
            5. Return EVERY input index `i` exactly once in ascending order with `target: null`. Do NOT include speaker prefixes.
            6. For pure standalone hesitation noise lines (only 'Um.' or 'Uh.'), return `source: ""` and `target: null`.
            """
        }

        return """
        You are an expert live English-to-Simplified-Chinese simultaneous interpreter and ultra-conservative ASR transcript proofreader refining completed rolling paragraphs.
        Meeting topic: \(topic)
        Configured domain vocabulary (follow each mapping strictly; terms without a Chinese mapping must stay verbatim in English in BOTH source and target): \(vocabBlock)

        Return strict JSON with keys `glossary` (array of {term, target}) and `lines` (array of {i, source, target}). Output PLAIN TEXT ONLY—never add Markdown or LaTeX formatting (no `$x$`, `*`, `**`, or backticks).

        Rules for `source` (ultra-conservative English ASR proofreading):
        1. Read the entire paragraph and preceding context before editing any line.
        2. Keep each line `[i]` strictly aligned to its own original input `[i]`—NEVER swap, move, merge, or reorder content between indices, even if speakers interject across lines.
        3. Preserve the speaker's authentic spoken English words and grammar: do NOT fix non-native verb tenses, articles, or colloquial phrasing, NEVER paraphrase, NEVER summarize, and NEVER delete valid words.
        4. Edit a word in `source` ONLY when it is a clear phonetic ASR mishearing (wrong homophone, broken compound word, technical/vocabulary term, or math variable clearly contradicted by surrounding context). When a word is a phonetic homophone for a listed vocabulary term (e.g., 'pie torch' -> 'PyTorch'), restore the exact vocabulary spelling.

        Rules for `target` (broadcast-grade Simplified Chinese simultaneous interpretation):
        5. Produce crisp, natural, idiomatic Simplified Chinese with smooth Chinese syntax and zero stiff translationese.
        6. Use full paragraph context to resolve cross-sentence clauses and spoken self-repairs: when one line ends with an aborted false start or misspoken number that the next line immediately corrects, NEVER invent a contradictory meaning for the aborted stub—render the lines coherently so the combined Chinese expresses only the speaker's corrected intent.
        7. Treat `Live ZH` as an unpolished sentence-by-sentence draft: preserve accurate phrasing when already natural, but rewrite freely to fix ASR slips, semantic mistranslations, broken cross-line clauses, or literal translationese.
        8. Follow configured vocabulary mappings strictly (keep verbatim English terms in English, and use specified Chinese target mappings when provided). Translate ordinary technical concepts and well-known titles/names that have established Chinese equivalents into Simplified Chinese rather than leaving unnecessary English code-switching.

        Index & filler rules:
        9. Return EVERY input index `i` from `[Paragraph to refine]` exactly once in ascending order. NEVER drop or reorder indices. Do NOT include speaker prefixes.
        10. For pure standalone hesitation noise lines (only 'Um.' or 'Uh.'), return `source: ""` and `target: ""`. For short meaningful turns ('Yeah.', 'Okay.', 'Right.'), keep `source` and output concise natural Chinese.
        11. In `glossary`, list only genuine domain/technical terms or recurring names appearing in this paragraph (0-5 items max).
        """
    }

    static func userPrompt(
        window: RollingRefinementWindow,
        runningGlossary: [TranscriptRefiner.GlossaryTerm],
        translateToChinese: Bool
    ) -> String {
        var lines: [String] = []
        if !runningGlossary.isEmpty {
            lines.append("[Running glossary (prefer these mappings for consistency)]")
            for item in runningGlossary.suffix(20) {
                lines.append("- \(item.term) -> \(item.target)")
            }
            lines.append("")
        }
        if !window.precedingContext.isEmpty {
            lines.append("[Preceding context (reference only; do NOT output these lines)]")
            for pair in window.precedingContext.suffix(2) {
                lines.append("EN: \(pair.english)")
                if translateToChinese && !pair.chinese.trimmed.isEmpty {
                    lines.append("ZH: \(pair.chinese)")
                }
            }
            lines.append("")
        }
        lines.append("[Paragraph to refine]")
        for section in window.sections {
            let en = section.sourceText.trimmed
            if translateToChinese {
                let zh = section.targetText.trimmed
                lines.append("[\(section.id)] EN: \(en) | Live ZH: \(zh)")
            } else {
                lines.append("[\(section.id)] EN: \(en)")
            }
        }
        return lines.joined(separator: "\n")
    }

    static func parseResponse(
        raw: String,
        expectedSectionIDs: Set<Int>,
        translateToChinese: Bool
    ) -> ParsedWindow? {
        var cleaned = raw
            .replacingOccurrences(of: "(?is)<think>.*?</think>", with: "", options: .regularExpression)
            .replacingOccurrences(of: "(?is)<\\|channel>thought.*?<channel\\|>", with: "", options: .regularExpression)
            .trimmed
        if let range = cleaned.range(of: "</think>", options: .caseInsensitive) {
            cleaned = String(cleaned[range.upperBound...]).trimmed
        }
        guard let payload = JSONResponseParser.decode(ResponsePayload.self, from: cleaned) else {
            return nil
        }
        var byID: [Int: (source: String, target: String?)] = [:]
        for line in payload.lines where expectedSectionIDs.contains(line.i) {
            let cleanSrc = TranscriptRefiner.strippingSpeakerPrefix(from: line.source)
            let cleanTgt = translateToChinese
                ? line.target.map { TranscriptRefiner.strippingSpeakerPrefix(from: $0) }
                : nil
            byID[line.i] = (source: cleanSrc, target: cleanTgt)
        }
        guard !byID.isEmpty else { return nil }
        return ParsedWindow(linesBySectionID: byID, glossary: payload.glossary)
    }

    static func mergeGlossary(
        existing: [TranscriptRefiner.GlossaryTerm],
        discovered: [TranscriptRefiner.GlossaryTerm],
        configuredVocabulary: [String]
    ) -> [TranscriptRefiner.GlossaryTerm] {
        let configuredByLower = Dictionary(
            uniqueKeysWithValues: SpeechVocabularySettings.entries(from: configuredVocabulary)
                .map { ($0.term.lowercased(), $0) }
        )
        var byKey: [String: TranscriptRefiner.GlossaryTerm] = [:]
        var order: [String] = []
        for item in existing {
            let key = item.term.lowercased().trimmed
            guard !key.isEmpty else { continue }
            if byKey[key] == nil { order.append(key) }
            byKey[key] = item
        }
        for item in discovered {
            let term = TranscriptText.singleLine(item.term)
            let target = TranscriptText.singleLine(item.target)
            guard !term.isEmpty, !target.isEmpty else { continue }
            let key = term.lowercased()
            let resolved: TranscriptRefiner.GlossaryTerm
            if let configured = configuredByLower[key] {
                resolved = TranscriptRefiner.GlossaryTerm(term: configured.term, target: configured.effectiveTarget)
            } else {
                resolved = TranscriptRefiner.GlossaryTerm(term: term, target: target)
            }
            if byKey[key] == nil { order.append(key) }
            byKey[key] = resolved
        }
        return order.compactMap { byKey[$0] }
    }
}

/// Background live rolling paragraph refiner with bounded concurrency (`max 2` in flight),
/// silent graceful error fallback, additive UI/persistence callbacks, and clean cancellation.
@MainActor
@Observable
final class LiveRollingRefiner {
    static let maxInFlight = 2
    private static let logger = Logger(subsystem: "com.plus.samewave", category: "LiveRollingRefiner")

    private(set) var inFlightCount = 0
    var isRefining: Bool { inFlightCount > 0 }
    /// Whether the currently configured active backend runs locally (`true`), online (`false`),
    /// or is inactive (`nil`).
    var activeBackendIsLocal: Bool? { backend?.isLocal }

    private var runToken = UUID()
    private var scheduledSourceByID: [Int: String] = [:]
    private var pendingWindows: [RollingRefinementWindow] = []
    private var activeTasks: [UUID: Task<Void, Never>] = [:]
    private var runningGlossary: [TranscriptRefiner.GlossaryTerm] = []

    private var backend: (any RollingRefinementBackend)?
    private var translateToChinese = true
    private var meetingTopic: String?
    private var vocabulary: [String] = []
    private var onApply: (@MainActor ([Int: SectionRefinementUpdate], String?) -> RollingApplyOutcome)?

    var currentRunningGlossary: [TranscriptRefiner.GlossaryTerm] { runningGlossary }

    func configure(
        backend: (any RollingRefinementBackend)?,
        translateToChinese: Bool,
        meetingTopic: String?,
        vocabulary: [String],
        priorGlossaryJSON: String?,
        alreadyRefinedSources: [Int: String] = [:],
        onApply: @escaping @MainActor ([Int: SectionRefinementUpdate], String?) -> RollingApplyOutcome
    ) {
        cancelAll()
        self.backend = backend
        self.translateToChinese = translateToChinese
        self.meetingTopic = meetingTopic
        self.vocabulary = vocabulary
        self.scheduledSourceByID = alreadyRefinedSources
        if let json = priorGlossaryJSON,
           let data = json.data(using: .utf8),
           let decoded = try? JSONDecoder().decode([TranscriptRefiner.GlossaryTerm].self, from: data) {
            self.runningGlossary = decoded
        } else {
            self.runningGlossary = []
        }
        self.onApply = onApply
    }

    func updateVocabulary(_ phrases: [String]) {
        vocabulary = phrases
    }

    func updateTopic(_ topic: String?) {
        meetingTopic = topic
    }

    /// Evaluate live board sections and dispatch any newly completed paragraph windows up to `maxInFlight`.
    func tick(
        sections: [Section],
        segmentTimes: [Int: SegmentTime],
        currentTimeSeconds: Double? = nil
    ) {
        guard backend != nil else { return }
        let windows = RollingWindowGrouper.completedWindows(
            sections: sections,
            segmentTimes: segmentTimes,
            alreadyScheduledSources: scheduledSourceByID,
            translateToChinese: translateToChinese,
            currentTimeSeconds: currentTimeSeconds
        )
        guard !windows.isEmpty else { return }
        for window in windows {
            for section in window.sections {
                scheduledSourceByID[section.id] = section.sourceText
            }
            pendingWindows.append(window)
        }
        pumpQueue()
    }

    func cancelAll() {
        runToken = UUID()
        for task in activeTasks.values {
            task.cancel()
        }
        activeTasks.removeAll()
        pendingWindows.removeAll()
        inFlightCount = 0
        backend = nil
        onApply = nil
    }

    private func pumpQueue() {
        guard let backend else { return }
        while inFlightCount < Self.maxInFlight, !pendingWindows.isEmpty {
            let window = pendingWindows.removeFirst()
            let taskID = UUID()
            let expectedToken = runToken
            let topic = meetingTopic
            let vocab = vocabulary
            let translate = translateToChinese
            let glossarySnapshot = runningGlossary

            let system = LiveRollingPromptBuilder.systemPrompt(
                meetingTopic: topic,
                vocabulary: vocab,
                translateToChinese: translate
            )
            let user = LiveRollingPromptBuilder.userPrompt(
                window: window,
                runningGlossary: glossarySnapshot,
                translateToChinese: translate
            )
            let schema = LiveRollingPromptBuilder.responseSchema(translateToChinese: translate)
            let originalSourcesByID = Dictionary(
                uniqueKeysWithValues: window.sections.map { ($0.id, $0.sourceText) }
            )
            let expectedIDs = Set(originalSourcesByID.keys)

            inFlightCount += 1
            activeTasks[taskID] = Task { [weak self] in
                let result: LiveRollingPromptBuilder.ParsedWindow?
                do {
                    try Task.checkCancellation()
                    let raw = try await backend.refineWindow(system: system, user: user, schema: schema)
                    try Task.checkCancellation()
                    result = LiveRollingPromptBuilder.parseResponse(
                        raw: raw,
                        expectedSectionIDs: expectedIDs,
                        translateToChinese: translate
                    )
                } catch is CancellationError {
                    result = nil
                } catch {
                    Self.logger.warning("Live rolling refinement window skipped: \(error.localizedDescription, privacy: .public)")
                    result = nil
                }

                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.activeTasks.removeValue(forKey: taskID)
                    guard self.runToken == expectedToken else { return }
                    self.inFlightCount = max(0, self.inFlightCount - 1)
                    if let parsed = result {
                        let candidateGlossary = LiveRollingPromptBuilder.mergeGlossary(
                            existing: self.runningGlossary,
                            discovered: parsed.glossary,
                            configuredVocabulary: self.vocabulary
                        )
                        let candidateGlossaryJSON: String?
                        if !candidateGlossary.isEmpty,
                           let data = try? JSONEncoder().encode(candidateGlossary) {
                            candidateGlossaryJSON = String(data: data, encoding: .utf8)
                        } else {
                            candidateGlossaryJSON = nil
                        }
                        var updates: [Int: SectionRefinementUpdate] = [:]
                        for (sectionID, item) in parsed.linesBySectionID {
                            guard let originalSource = originalSourcesByID[sectionID] else { continue }
                            updates[sectionID] = SectionRefinementUpdate(
                                originalSource: originalSource,
                                refinedSource: item.source,
                                refinedTarget: item.target
                            )
                        }
                        let outcome = self.onApply?(updates, candidateGlossaryJSON) ?? .applied(0)
                        switch outcome {
                        case .applied(let count):
                            if count > 0 {
                                self.runningGlossary = candidateGlossary
                            }
                        case .persistenceFailed:
                            // Keep `scheduledSourceByID` marked so a persistent write error (e.g. disk full)
                            // never triggers an unbounded retry loop against a paid cloud LLM every 4s.
                            // `runningGlossary` stays untouched and post-meeting refinement remains available.
                            break
                        }
                    }
                    self.pumpQueue()
                }
            }
        }
    }
}
