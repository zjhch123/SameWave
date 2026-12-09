import Foundation
import os

struct TranslationContextPair: Equatable, Sendable {
    let english: String
    let chinese: String
}

protocol IncrementalTranslatorProtocol: Sendable {
    func translate(_ text: String, context: [TranslationContextPair]) async throws -> String
    func continueTranslation(
        source: String,
        targetPrefix: String,
        context: [TranslationContextPair],
        partial: Bool
    ) async throws -> String
}

protocol CompletionBackendProtocol: Sendable {
    func complete(prompt: String, maxTokens: Int, stop: [String]) async throws -> String
}

enum QwenTranslatorError: LocalizedError {
    case invalidEndpoint
    case httpStatus(Int, String)
    case invalidResponse

    var errorDescription: String? {
        switch self {
        case .invalidEndpoint:
            String(localized: "Invalid llama-server endpoint.")
        case .httpStatus(let code, let body):
            String(localized: "Local translation server returned HTTP \(code): \(body)")
        case .invalidResponse:
            String(localized: "Local translation server returned an unreadable response.")
        }
    }
}

/// Prompt template for raw completion prefilling (ChatML default for Qwen3.5 / Qwen3 / Qwen2.5).
struct ChatPromptTemplate: Equatable, Sendable {
    let systemFormat: String
    let userFormat: String
    let assistantPrefix: String
    let stopTokens: [String]

    static let chatML = ChatPromptTemplate(
        systemFormat: "<|im_start|>system\n{content}<|im_end|>\n",
        userFormat: "<|im_start|>user\n{content}<|im_end|>\n",
        assistantPrefix: "<|im_start|>assistant\n",
        stopTokens: ["<|im_end|>", "<|endoftext|>", "<|im_start|>"]
    )

    func render(system: String, user: String, assistantPreamble: String) -> String {
        systemFormat.replacingOccurrences(of: "{content}", with: system)
            + userFormat.replacingOccurrences(of: "{content}", with: user)
            + assistantPrefix
            + assistantPreamble
    }
}

/// HTTP client talking to `llama-server`'s `/completion` endpoint on loopback.
struct LlamaCompletionClient: CompletionBackendProtocol {
    let baseURL: URL
    let cachePrompt: Bool
    private let session: URLSession

    init(port: Int, cachePrompt: Bool = false) {
        self.baseURL = URL(string: "http://127.0.0.1:\(port)")!
        self.cachePrompt = cachePrompt
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 60
        self.session = URLSession(configuration: configuration)
    }

    init(baseURL: URL, cachePrompt: Bool = false, session: URLSession = .shared) {
        self.baseURL = baseURL
        self.cachePrompt = cachePrompt
        self.session = session
    }

    private struct RequestBody: Encodable {
        let prompt: String
        let n_predict: Int
        let temperature: Double
        let top_p: Double
        let repeat_penalty: Double
        let stop: [String]
        let cache_prompt: Bool
    }

    private struct ResponseBody: Decodable {
        let content: String?
    }

    func complete(prompt: String, maxTokens: Int, stop: [String]) async throws -> String {
        let endpoint = baseURL.appending(path: "completion")
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(RequestBody(
            prompt: prompt,
            n_predict: maxTokens,
            temperature: 0.0,
            top_p: 1.0,
            repeat_penalty: 1.0,
            stop: stop,
            cache_prompt: cachePrompt
        ))

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw QwenTranslatorError.invalidResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            let body = String(decoding: data.prefix(256), as: UTF8.self)
            throw QwenTranslatorError.httpStatus(http.statusCode, body)
        }
        let decoded = try JSONDecoder().decode(ResponseBody.self, from: data)
        return decoded.content ?? ""
    }
}

/// Incremental English-to-Simplified-Chinese simultaneous translator using ChatML +
/// `<think>\n\n</think>\n\n` non-thinking preamble + Assistant Prefill locking `zhCommitted`.
/// Holds thread-safe mutable vocabulary so personal and meeting dictionary edits take effect live.
final class QwenIncrementalTranslator: IncrementalTranslatorProtocol, Sendable {
    static let defaultSystemPrompt = """
    You are a professional simultaneous interpreter translating spoken English into natural, accurate Simplified Chinese.
    Rules:
    1. Translate monotonically in the spoken English order; split into natural short clauses instead of waiting to reorder the whole sentence.
    2. Output ONLY the Simplified Chinese translation. Never add explanations, quotation marks, prefixes, or notes.
    3. Keep proper nouns, personal names, product names, and acronyms in English when appropriate. When a Glossary is provided, keep those exact English terms untranslated.
    4. If the English text is an unfinished fragment, translate only the words spoken so far without guessing or completing future words.
    """

    static let compactSystemPrompt =
        "Simultaneous English-to-Simplified-Chinese interpreter. Translate in spoken order into natural Simplified Chinese. Output ONLY the translation; for unfinished fragments translate only what was spoken without guessing. When a Glossary is provided, keep those exact English terms untranslated."

    static let qwenAssistantPreamble = "<think>\n\n</think>\n\n"
    static let maxMatchedGlossaryTerms = 24

    let backend: any CompletionBackendProtocol
    let template: ChatPromptTemplate
    let compact: Bool
    let assistantPreamble: String
    let maxTokens: Int
    private let vocabularyLock: OSAllocatedUnfairLock<[String]>

    var systemPrompt: String {
        compact ? Self.compactSystemPrompt : Self.defaultSystemPrompt
    }

    var currentVocabulary: [String] {
        vocabularyLock.withLock { $0 }
    }

    init(
        backend: any CompletionBackendProtocol,
        compact: Bool = false,
        vocabulary: [String] = [],
        template: ChatPromptTemplate = .chatML,
        assistantPreamble: String = QwenIncrementalTranslator.qwenAssistantPreamble,
        maxTokens: Int = 160
    ) {
        self.backend = backend
        self.compact = compact
        self.template = template
        self.assistantPreamble = assistantPreamble
        self.maxTokens = maxTokens
        self.vocabularyLock = OSAllocatedUnfairLock(
            initialState: SpeechVocabularySettings.normalized(vocabulary)
        )
    }

    func updateVocabulary(_ vocabulary: [String]) {
        let normalized = SpeechVocabularySettings.normalized(vocabulary)
        vocabularyLock.withLock { $0 = normalized }
    }

    /// Match vocabulary terms present in `source` via exact whole-word/phrase boundary matching
    /// (case-sensitive for short all-uppercase acronyms so everyday words like "saw" or "add" never
    /// match) plus exact adjacent 2...4 word n-gram joins (e.g. "X Pay" -> "XPay").
    static func relevantGlossaryMappings(for source: String, vocabulary: [String]) -> [String] {
        matchGlossaryMappings(for: source, normalizedTerms: SpeechVocabularySettings.normalized(vocabulary))
    }

    private static func matchGlossaryMappings(for source: String, normalizedTerms terms: [String]) -> [String] {
        guard !terms.isEmpty else { return [] }
        let sourceTokens = wordTokens(in: source)
        guard !sourceTokens.isEmpty else { return [] }
        let sourceLower = source.lowercased()

        // Precompute exact 2...4 consecutive whitespace-separated word joins (never crossing punctuation).
        struct NGramJoin {
            let originalSpan: String
            let joinedLower: String
            let isAcronymLike: Bool
        }
        var ngrams: [NGramJoin] = []
        if sourceTokens.count >= 2 {
            for start in 0..<(sourceTokens.count - 1) {
                var joinedLower = sourceTokens[start].lower
                var allShortUpper = isShortUppercaseToken(sourceTokens[start].original)
                let maxEnd = min(sourceTokens.count - 1, start + 3)
                for end in (start + 1)...maxEnd {
                    let gap = source[sourceTokens[end - 1].end..<sourceTokens[end].start]
                    guard !gap.isEmpty, gap.allSatisfy(\.isWhitespace) else { break }
                    joinedLower += sourceTokens[end].lower
                    allShortUpper = allShortUpper && isShortUppercaseToken(sourceTokens[end].original)
                    let span = String(source[sourceTokens[start].start..<sourceTokens[end].end])
                    ngrams.append(NGramJoin(
                        originalSpan: span,
                        joinedLower: joinedLower,
                        isAcronymLike: allShortUpper
                    ))
                }
            }
        }

        var mappings: [String] = []
        for term in terms {
            if mappings.count >= maxMatchedGlossaryTerms { break }
            let shortAllCaps = isShortAllCapsAcronym(term)

            // 1. Exact whole-word / phrase boundary match.
            if shortAllCaps {
                if containsWholeTerm(term, in: source) {
                    mappings.append("\(term) -> \(term)")
                    continue
                }
            } else if containsWholeTerm(term.lowercased(), in: sourceLower) {
                mappings.append("\(term) -> \(term)")
                continue
            }

            // 2. Exact adjacent 2...4 whole-word n-gram join (e.g., "X Pay" -> "X Pay -> XPay").
            let collapsedTerm = wordTokens(in: term).map(\.lower).joined()
            guard collapsedTerm.count >= 3 else { continue }
            if let hit = ngrams.first(where: { join in
                join.joinedLower == collapsedTerm && (!shortAllCaps || join.isAcronymLike)
            }) {
                mappings.append("\(hit.originalSpan) -> \(term)")
            }
        }
        return mappings
    }

    private static func buildUserMessage(
        source: String,
        context: [TranslationContextPair],
        partial: Bool,
        normalizedVocabulary: [String]
    ) -> String {
        var lines: [String] = []
        if !context.isEmpty {
            lines.append("Previous context (reference only, do not re-translate):")
            for pair in context {
                lines.append("EN: \(pair.english)")
                lines.append("ZH: \(pair.chinese)")
            }
            lines.append("")
        }
        let mappings = matchGlossaryMappings(for: source, normalizedTerms: normalizedVocabulary)
        if !mappings.isEmpty {
            lines.append("Glossary (keep these exact English terms untranslated):")
            lines.append(mappings.joined(separator: ", "))
            lines.append("")
        }
        lines.append(
            partial
                ? "Translate this unfinished English fragment into Simplified Chinese (only what is spoken so far):"
                : "Translate this English sentence into Simplified Chinese:"
        )
        lines.append(source.trimmingCharacters(in: .whitespacesAndNewlines))
        return lines.joined(separator: "\n")
    }

    func buildPrompt(source: String, context: [TranslationContextPair], partial: Bool) -> String {
        let vocab = currentVocabulary
        return template.render(
            system: systemPrompt,
            user: Self.buildUserMessage(
                source: source,
                context: context,
                partial: partial,
                normalizedVocabulary: vocab
            ),
            assistantPreamble: assistantPreamble
        )
    }

    private struct WordToken {
        let original: String
        let lower: String
        let start: String.Index
        let end: String.Index
    }

    private static func isShortAllCapsAcronym(_ term: String) -> Bool {
        term.count <= 4
            && term.contains(where: \.isLetter)
            && term == term.uppercased()
            && !term.contains(where: \.isWhitespace)
    }

    private static func isShortUppercaseToken(_ token: String) -> Bool {
        token.count <= 2 && token == token.uppercased() && token.contains(where: { $0.isLetter || $0.isNumber })
    }

    private static func wordTokens(in text: String) -> [WordToken] {
        var tokens: [WordToken] = []
        var idx = text.startIndex
        while idx < text.endIndex {
            if isWordChar(text[idx]) {
                let start = idx
                while idx < text.endIndex && isWordChar(text[idx]) {
                    idx = text.index(after: idx)
                }
                let slice = String(text[start..<idx])
                tokens.append(WordToken(original: slice, lower: slice.lowercased(), start: start, end: idx))
            } else {
                idx = text.index(after: idx)
            }
        }
        return tokens
    }

    private static func containsWholeTerm(_ needle: String, in haystack: String) -> Bool {
        guard !needle.isEmpty else { return false }
        var searchStart = haystack.startIndex
        while let range = haystack.range(of: needle, range: searchStart..<haystack.endIndex) {
            let leftOK: Bool = if range.lowerBound == haystack.startIndex {
                true
            } else {
                !isWordChar(haystack[haystack.index(before: range.lowerBound)])
            }
            let rightOK: Bool = if range.upperBound == haystack.endIndex {
                true
            } else {
                !isWordChar(haystack[range.upperBound])
            }
            if leftOK && rightOK { return true }
            searchStart = range.upperBound
        }
        return false
    }

    private static func isWordChar(_ ch: Character) -> Bool {
        ch.isLetter || ch.isNumber
    }

    func translate(_ text: String, context: [TranslationContextPair]) async throws -> String {
        try await continueTranslation(source: text, targetPrefix: "", context: context, partial: false)
    }

    func continueTranslation(
        source: String,
        targetPrefix: String,
        context: [TranslationContextPair],
        partial: Bool
    ) async throws -> String {
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return targetPrefix }

        let prompt = buildPrompt(source: trimmed, context: context, partial: partial) + targetPrefix
        var stop = template.stopTokens
        if !targetPrefix.isEmpty {
            stop.append("\n")
        }
        let generated = try await backend.complete(prompt: prompt, maxTokens: maxTokens, stop: stop)
        return Self.cleanContinuation(targetPrefix: targetPrefix, generated: generated)
    }

    // Leading output labels some LLMs prepend before a translation (English + CJK Unicode escapes).
    private static let leadingLabels = [
        "ZH", "Chinese", "Translation",
        "\u{4E2D}\u{6587}", "\u{8BD1}\u{6587}", "\u{7FFB}\u{8BD1}",
    ]
    private static let wrappingQuotes = CharacterSet(charactersIn: "\"'\u{201C}\u{201D}\u{300C}\u{300D}")

    static func cleanContinuation(targetPrefix: String, generated: String) -> String {
        let sanitizedPrefix = TranscriptText.stripNewlines(targetPrefix)
        let firstLine: String
        if sanitizedPrefix.isEmpty {
            let trimmedStart = generated.drop(while: \.isWhitespace)
            firstLine = String(trimmedStart.prefix(while: { !$0.isNewline }))
        } else {
            firstLine = String(generated.prefix(while: { !$0.isNewline }))
        }

        let cleaned: String
        if sanitizedPrefix.isEmpty {
            cleaned = stripLeadingLabel(firstLine)
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: wrappingQuotes)
        } else {
            cleaned = firstLine
        }

        return (sanitizedPrefix + cleaned).replacingOccurrences(
            of: "\\s+$",
            with: "",
            options: .regularExpression
        )
    }

    private static func stripLeadingLabel(_ value: String) -> String {
        let trimmed = value.drop(while: \.isWhitespace)
        for label in leadingLabels {
            if trimmed.lowercased().hasPrefix(label.lowercased()) {
                let after = trimmed.dropFirst(label.count).drop(while: \.isWhitespace)
                if after.first == ":" || after.first == "\u{FF1A}" {
                    return String(after.dropFirst().drop(while: \.isWhitespace))
                }
            }
        }
        return value
    }
}
