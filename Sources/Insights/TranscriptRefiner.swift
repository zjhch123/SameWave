import Foundation
import Observation
import os

@MainActor
@Observable
final class TranscriptRefiner {
    enum State: Equatable {
        case idle
        case refining(done: Int, total: Int)
        case error(LLMError)
    }

    struct RefinedLine: Decodable, Sendable {
        let i: Int
        let source: String
        let target: String?

        init(i: Int, source: String, target: String?) {
            self.i = i
            self.source = source
            self.target = target
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            i = try container.decode(Int.self, forKey: .i)
            source = TranscriptRefiner.strippingSpeakerPrefix(
                from: try container.decode(String.self, forKey: .source)
            )
            guard container.contains(.target) else {
                throw DecodingError.keyNotFound(
                    CodingKeys.target,
                    .init(codingPath: container.codingPath, debugDescription: "target is required")
                )
            }
            target = try container.decodeIfPresent(String.self, forKey: .target)
                .map { TranscriptRefiner.strippingSpeakerPrefix(from: $0) }
        }

        private enum CodingKeys: String, CodingKey {
            case i, source, target
        }
    }

    struct GlossaryTerm: Codable, Equatable, Sendable {
        let term: String
        let target: String
    }

    struct Outcome {
        var byIndex: [Int: RefinedLine]
        var glossaryJSON: String?
    }

    private struct BatchResponse: Decodable {
        let glossary: [GlossaryTerm]
        let lines: [RefinedLine]
    }

    private struct GlossaryResponse: Decodable {
        let glossary: [GlossaryTerm]
    }

    private struct InputLine: Sendable {
        let orderIndex: Int
        let sourceText: String
        let speaker: String
    }

    private struct BatchResult: Sendable {
        var lines: [RefinedLine] = []
        var glossary: [GlossaryTerm] = []
        var error: LLMError?
    }

    struct BatchPlan: Equatable {
        let maxBatchCharacters: Int
        let targetBatchCharacters: Int
        let targetBatchLines: Int
    }

    nonisolated static let defaultContextTokenBudget = 200_000
    nonisolated private static let maxConcurrency = 4
    nonisolated private static let logger = Logger(subsystem: "com.plus.samewave", category: "TranscriptRefiner")
    private let providerFactory: () -> (any LLMProvider)?
    private let settings: AISettings
    private let vocabularySettings: SpeechVocabularySettings
    private(set) var state: State = .idle
    private var runID = UUID()

    init(settings: AISettings, vocabularySettings: SpeechVocabularySettings,
         providerFactory: (() -> (any LLMProvider)?)? = nil) {
        self.settings = settings
        self.providerFactory = providerFactory ?? { settings.makeProvider() }
        self.vocabularySettings = vocabularySettings
    }

    func cancel() {
        runID = UUID()
        state = .idle
    }

    func refine(lines rawLines: [TranscriptLine], translateToChinese: Bool,
                priorGlossaryJSON: String?, vocabulary: [String]? = nil) async throws -> Outcome {
        let expectedRunID = UUID()
        runID = expectedRunID
        guard settings.isEnabled else {
            state = .error(.disabled)
            throw LLMError.disabled
        }
        guard let provider = providerFactory() else {
            state = .error(.notConfigured)
            throw LLMError.notConfigured
        }
        let lines = rawLines
            .sorted { $0.orderIndex < $1.orderIndex }
            .filter { !$0.sourceText.trimmed.isEmpty }
            .map { InputLine(orderIndex: $0.orderIndex, sourceText: $0.sourceText, speaker: $0.speakerExportLabel) }
        guard !lines.isEmpty else {
            state = .idle
            return Outcome(byIndex: [:], glossaryJSON: priorGlossaryJSON)
        }

        let effectiveContextTokens = settings.insightContextTokenBudget ?? Self.defaultContextTokenBudget
        let totalCharacters = lines.reduce(0) { $0 + $1.sourceText.count }
        let plan = Self.batchPlan(
            totalLines: lines.count, totalCharacters: totalCharacters,
            contextTokenBudget: effectiveContextTokens, translateToChinese: translateToChinese
        )
        let batches = Self.balancedBatches(lines, totalCharacters: totalCharacters, plan: plan, text: \.sourceText)
        let configuredVocabulary = SpeechVocabularySettings.normalized(vocabulary ?? vocabularySettings.phrases)
        var glossary = Self.decodeGlossary(priorGlossaryJSON)
        state = .refining(done: 0, total: batches.count)
        var results = [Int: BatchResult]()
        do {
            var startIndex = 0
            if batches.count > 1 {
                let scanLimit = Int(Double(max(4_000, effectiveContextTokens - 2_500)) * 2.0)
                var needsSeed = totalCharacters > scanLimit
                if !needsSeed {
                    do {
                        let raw = try await provider.complete(
                            system: Self.glossaryPrompt(vocabulary: configuredVocabulary, glossary: glossary),
                            user: Self.input(batch: lines, context: []),
                            schema: Self.glossarySchema
                        )
                        guard let response = JSONResponseParser.decode(GlossaryResponse.self, from: raw) else {
                            throw LLMError.schemaViolation
                        }
                        glossary = Self.mergeGlossary(glossary, response.glossary)
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        Self.logger.warning("Glossary scan failed; seeding from first batch: \(error.localizedDescription, privacy: .public)")
                        needsSeed = true
                    }
                }
                try checkRun(expectedRunID)
                if needsSeed {
                    let result = try await Self.refineBatch(
                        batches[0], context: [], provider: provider,
                        system: Self.prompt(translateToChinese: translateToChinese,
                                            configuredVocabulary: configuredVocabulary, glossary: glossary),
                        translateToChinese: translateToChinese
                    )
                    try checkRun(expectedRunID)
                    results[0] = result
                    glossary = Self.mergeGlossary(glossary, result.glossary)
                    startIndex = 1
                    state = .refining(done: 1, total: batches.count)
                }
            }
            let system = Self.prompt(translateToChinese: translateToChinese,
                                     configuredVocabulary: configuredVocabulary, glossary: glossary)
            try await withThrowingTaskGroup(of: (Int, BatchResult).self) { group in
                var next = startIndex
                func enqueue(_ index: Int) {
                    let batch = batches[index]
                    let context = Array(lines.prefix { $0.orderIndex < batch[0].orderIndex }.suffix(2))
                    group.addTask {
                        (index, try await Self.refineBatch(
                            batch, context: context, provider: provider, system: system,
                            translateToChinese: translateToChinese
                        ))
                    }
                }
                while next < min(batches.count, startIndex + Self.maxConcurrency) {
                    try checkRun(expectedRunID)
                    enqueue(next)
                    next += 1
                }
                while let (index, result) = try await group.next() {
                    try checkRun(expectedRunID)
                    results[index] = result
                    state = .refining(done: results.count, total: batches.count)
                    if next < batches.count {
                        enqueue(next)
                        next += 1
                    }
                }
            }
        } catch is CancellationError {
            if runID == expectedRunID { state = .idle }
            throw CancellationError()
        }
        try checkRun(expectedRunID)
        var refinedByIndex: [Int: RefinedLine] = [:]
        var discoveredGlossary: [GlossaryTerm] = []
        var lastError: LLMError = .schemaViolation
        for index in batches.indices {
            guard let result = results[index] else { continue }
            for line in result.lines { refinedByIndex[line.i] = line }
            discoveredGlossary = Self.mergeGlossary(discoveredGlossary, result.glossary)
            if let error = result.error { lastError = error }
        }
        guard !refinedByIndex.isEmpty else {
            state = .error(lastError)
            throw lastError
        }
        state = .idle
        return Outcome(
            byIndex: refinedByIndex,
            glossaryJSON: Self.encodeGlossary(Self.mergeGlossary(discoveredGlossary, glossary))
        )
    }

    private func checkRun(_ expected: UUID) throws {
        try Task.checkCancellation()
        guard runID == expected else { throw CancellationError() }
    }

    nonisolated private static func refineBatch(
        _ batch: [InputLine], context: [InputLine], provider: any LLMProvider,
        system: String, translateToChinese: Bool
    ) async throws -> BatchResult {
        try Task.checkCancellation()
        do {
            let raw = try await provider.complete(
                system: system, user: input(batch: batch, context: context),
                schema: responseSchema(needsTranslation: translateToChinese)
            )
            try Task.checkCancellation()
            guard let response = JSONResponseParser.decode(BatchResponse.self, from: raw) else {
                throw LLMError.schemaViolation
            }
            let indices = Set(batch.map(\.orderIndex))
            var valid = response.lines.filter { indices.contains($0.i) }
            let returned = Set(valid.map(\.i))
            for line in batch where !returned.contains(line.orderIndex)
                && SpokenFragment.fillerTranslation(line.sourceText) != nil {
                valid.append(RefinedLine(i: line.orderIndex, source: "", target: translateToChinese ? "" : nil))
            }
            guard !valid.isEmpty else { throw LLMError.schemaViolation }
            return BatchResult(lines: valid, glossary: response.glossary)
        } catch is CancellationError {
            throw CancellationError()
        } catch LLMError.truncated where batch.count > 1 {
            let middle = batch.count / 2
            let first = try await refineBatch(Array(batch[..<middle]), context: context,
                                              provider: provider, system: system,
                                              translateToChinese: translateToChinese)
            let second = try await refineBatch(Array(batch[middle...]),
                                               context: Array((context + batch[..<middle]).suffix(2)),
                                               provider: provider, system: system,
                                               translateToChinese: translateToChinese)
            return BatchResult(lines: first.lines + second.lines,
                               glossary: mergeGlossary(first.glossary, second.glossary),
                               error: second.error ?? first.error)
        } catch {
            let failure = (error as? LLMError) ?? .network(error.localizedDescription)
            logger.warning("Refinement batch failed: \(failure.localizedDescription, privacy: .public)")
            return BatchResult(error: failure)
        }
    }

    nonisolated static func batchPlan(totalLines: Int, totalCharacters: Int,
                                     contextTokenBudget: Int = defaultContextTokenBudget,
                                     translateToChinese: Bool) -> BatchPlan {
        let contextCap = max(1_500, Int(Double(max(4_000, contextTokenBudget - 2_500)) * 0.45))
        let maxChars = min(contextCap, translateToChinese ? 12_000 : 18_000)
        if totalCharacters <= 4_000 && totalLines <= 40 {
            return BatchPlan(maxBatchCharacters: maxChars, targetBatchCharacters: maxChars, targetBatchLines: 40)
        }
        return BatchPlan(
            maxBatchCharacters: maxChars,
            targetBatchCharacters: min(maxChars, max(3_500, (totalCharacters + maxConcurrency - 1) / maxConcurrency)),
            targetBatchLines: min(120, max(40, (totalLines + maxConcurrency - 1) / maxConcurrency))
        )
    }

    static func makeBatches(_ lines: [TranscriptLine], contextTokenBudget: Int,
                            translateToChinese: Bool) -> [[TranscriptLine]] {
        let totalCharacters = lines.reduce(0) { $0 + $1.sourceText.count }
        let plan = batchPlan(totalLines: lines.count, totalCharacters: totalCharacters,
                             contextTokenBudget: contextTokenBudget, translateToChinese: translateToChinese)
        return balancedBatches(lines, totalCharacters: totalCharacters, plan: plan, text: \.sourceText)
    }

    private static func balancedBatches<Line>(_ lines: [Line], totalCharacters: Int,
                                              plan: BatchPlan, text: (Line) -> String) -> [[Line]] {
        let count = max(1, (lines.count + plan.targetBatchLines - 1) / plan.targetBatchLines,
                        (totalCharacters + plan.targetBatchCharacters - 1) / plan.targetBatchCharacters)
        // Character targets choose parallelism; hard caps still bound each uneven spoken batch.
        return partition(lines, maxLines: max(1, (lines.count + count - 1) / count),
                         maxCharacters: plan.maxBatchCharacters, text: text)
    }

    private static func partition<Line>(_ lines: [Line], maxLines: Int,
                                        maxCharacters: Int, text: (Line) -> String) -> [[Line]] {
        var batches: [[Line]] = []
        var current: [Line] = []
        var characters = 0
        for line in lines {
            let count = text(line).count
            if !current.isEmpty && (current.count >= maxLines || characters + count > maxCharacters) {
                batches.append(current)
                current = []
                characters = 0
            }
            current.append(line)
            characters += count
        }
        if !current.isEmpty { batches.append(current) }
        return batches
    }

    nonisolated private static func input(batch: [InputLine], context: [InputLine]) -> String {
        var value = ""
        if !context.isEmpty {
            value += "[Previous context (reference only; do not include in output)]\n"
            for line in context {
                value += "\(line.speaker): \(line.sourceText.trimmed)\n"
            }
            value += "\n[Text to refine]\n"
        }
        for line in batch {
            value += "[\(line.orderIndex)] \(line.speaker): \(line.sourceText.trimmed)\n"
        }
        return value
    }

    /// The prompt labels input lines so the model can preserve speaker context. Some
    /// models echo that label into `source` or `target`; strip only an anchored label
    /// followed by a colon so ordinary first-person sentences remain untouched.
    nonisolated static func strippingSpeakerPrefix(from value: String) -> String {
        var result = value.trimmed
        let labels = ["Other party", "对方", "Me", "我"]
        let extraLabels = ["Speaker", "You"]

        while true {
            var removed = false
            for label in labels + extraLabels {
                guard let labelRange = result.range(
                    of: label,
                    options: [.anchored, .caseInsensitive]
                ) else { continue }
                var remainder = result[labelRange.upperBound...]
                while remainder.first?.isWhitespace == true { remainder.removeFirst() }
                guard remainder.first == ":" || remainder.first == "\u{FF1A}" else { continue }
                remainder.removeFirst()
                result = String(remainder).trimmed
                removed = true
                break
            }
            if !removed,
               let range = result.range(of: "^[Ss][0-9]+\\s*[:\u{FF1A}]", options: .regularExpression) {
                result = String(result[range.upperBound...]).trimmed
                removed = true
            }
            if !removed { return result }
        }
    }

    nonisolated static func prompt(translateToChinese: Bool,
                       configuredVocabulary: [String],
                       glossary: [GlossaryTerm]) -> String {
        let entries = SpeechVocabularySettings.entries(from: configuredVocabulary)
        let configuredVocabularyText = entries.isEmpty
            ? "(No user vocabulary)"
            : entries.map { entry in
                if let preferred = entry.preferredTarget {
                    return "- \(entry.term) -> \(preferred)"
                }
                return "- \(entry.term)"
            }.joined(separator: "\n")
        let glossaryText = glossary.isEmpty
            ? "(No previous refinement glossary)"
            : glossary.map { "- \($0.term) → \($0.target)" }.joined(separator: "\n")
        if translateToChinese {
            return """
            You are a meeting transcript proofreader and translator. The source language is English and the target language is Simplified Chinese. Conservatively clean up each source line and translate it again.
            Return a JSON object: glossary is an array of terms with term and target; lines is an array of results with the input index i, corrected source, and the Simplified Chinese translation in target.

            User vocabulary (use only when the conversation matches; preserve exact English spelling in source and do not insert terms absent from the conversation; when `term -> target` is specified, use that target translation in target, otherwise keep the term in English):
            \(configuredVocabularyText)

            Previous refinement glossary (prefer these translation mappings over your own choices):
            \(glossaryText)

            Return EVERY input index i exactly once, including pure filler/noise lines such as "Um" and "Uh": return minimal cleaned text or empty strings for these, NEVER omit their index. Do not merge or reorder lines. source and target must contain only the text, without speaker labels such as "Me", "Other party", "S1", or "S2". source must remain in English: only remove filler words, correct obvious recognition errors using context and user vocabulary, and add punctuation. Do not add or remove facts or change meaning. target must be in Simplified Chinese, faithful to the source and glossary. Keep brands, products, personal names, and acronyms in their original form when no established translation exists.
            """
        }
        return """
        You are an editor of English meeting transcripts. Do not translate. Add punctuation and remove filler words and obvious repetition line by line.
        Return a JSON object: glossary is an array of terms with term and target; lines is an array of results with the input index i, edited source, and target set to null.

        User vocabulary (use only when the conversation matches; preserve exact spelling in source and do not insert terms absent from the conversation):
        \(configuredVocabularyText)

        Previous refinement glossary:
        \(glossaryText)

        Return EVERY input index i exactly once, including pure filler/noise lines such as "Um" and "Uh": return minimal cleaned source or an empty string, NEVER omit their index. Do not merge or reorder lines. source must contain only the text, without speaker labels such as "Me", "Other party", "S1", or "S2". source must remain in English; use the exact spelling of user vocabulary only where the context matches. Return null for target. Leave uncertain content unchanged. Do not invent facts, opinions, numbers, or names.
        """
    }

    nonisolated static func responseSchema(needsTranslation: Bool) -> LLMResponseSchema {
        return LLMResponseSchema(
            name: needsTranslation ? "translated_transcript_batch" : "transcript_batch",
            schema: .object([
                "type": .string("object"),
                "properties": .object([
                    "glossary": .object([
                        "type": .string("array"),
                        "items": .object([
                            "type": .string("object"),
                            "properties": .object([
                                "term": .object(["type": .string("string")]),
                                "target": .object(["type": .string("string")])
                            ]),
                            "required": .array([.string("term"), .string("target")]),
                            "additionalProperties": .bool(false)
                        ])
                    ]),
                    "lines": .object([
                        "type": .string("array"),
                        "items": .object([
                            "type": .string("object"),
                            "properties": .object([
                                "i": .object(["type": .string("integer")]),
                                "source": .object(["type": .string("string")]),
                                "target": .object([
                                    "type": .string(needsTranslation ? "string" : "null")
                                ])
                            ]),
                            "required": .array([
                                .string("i"), .string("source"), .string("target")
                            ]),
                            "additionalProperties": .bool(false)
                        ])
                    ])
                ]),
                "required": .array([.string("glossary"), .string("lines")]),
                "additionalProperties": .bool(false)
            ])
        )
    }

    private static func decodeGlossary(_ json: String?) -> [GlossaryTerm] {
        guard let json, let data = json.data(using: .utf8) else { return [] }
        return (try? JSONDecoder().decode([GlossaryTerm].self, from: data)) ?? []
    }

    private static func encodeGlossary(_ glossary: [GlossaryTerm]) -> String? {
        guard !glossary.isEmpty, let data = try? JSONEncoder().encode(glossary) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    nonisolated private static func mergeGlossary(_ existing: [GlossaryTerm],
                                      _ new: [GlossaryTerm]) -> [GlossaryTerm] {
        var terms: [String: GlossaryTerm] = [:]
        var order: [String] = []
        for term in existing + new {
            let key = term.term.lowercased().trimmed
            guard !key.isEmpty else { continue }
            if terms[key] == nil { order.append(key) }
            terms[key] = term
        }
        return order.compactMap { terms[$0] }
    }

    private static func glossaryPrompt(vocabulary: [String], glossary: [GlossaryTerm]) -> String {
        """
        Extract a concise shared English-to-Simplified-Chinese glossary for this meeting. Return only {"glossary":[{"term":"English term","target":"preferred translation"}]}. Do not return transcript lines. Include only terms actually spoken; preserve names and acronyms when no established translation exists.
        User vocabulary: \(vocabulary.joined(separator: ", "))
        Prior glossary (prefer existing mappings): \(glossary.map { "\($0.term) -> \($0.target)" }.joined(separator: "; "))
        """
    }

    private static var glossarySchema: LLMResponseSchema {
        LLMResponseSchema(name: "transcript_glossary", schema: .object([
            "type": .string("object"),
            "properties": .object(["glossary": .object([
                "type": .string("array"),
                "items": .object([
                    "type": .string("object"),
                    "properties": .object([
                        "term": .object(["type": .string("string")]),
                        "target": .object(["type": .string("string")])
                    ]),
                    "required": .array([.string("term"), .string("target")]),
                    "additionalProperties": .bool(false)
                ])
            ])]),
            "required": .array([.string("glossary")]),
            "additionalProperties": .bool(false)
        ]))
    }
}
