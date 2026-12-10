import Foundation
import os

struct TranslationContextPair: Equatable, Sendable {
    let english: String
    let chinese: String
}

enum SpokenFragment {
    static func wordCount(_ source: String) -> Int {
        source.split(whereSeparator: \.isWhitespace).count
    }

    static func fillerTranslation(_ source: String) -> String? {
        switch source.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).joined(separator: " ") {
        case "um", "uh", "er", "erm", "so uh", "um so": "\u{5443}"
        case "uh huh", "hmm", "hm", "mhm", "mm", "mm hmm", "uh yeah": "\u{55EF}"
        case "ah", "oh": "\u{554A}"
        default: nil
        }
    }

    static func suppressesContext(_ source: String) -> Bool {
        wordCount(source) <= 2 || source.trimmed.count <= 12
    }

    static func repeatsContext(_ output: String, context: [TranslationContextPair]) -> Bool {
        let chars = Array(output)
        guard chars.count >= 10 else { return false }
        for start in 0...(chars.count - 10) {
            let chunk = String(chars[start..<(start + 10)])
            if TranscriptText.containsChinese(chunk), context.contains(where: { $0.chinese.contains(chunk) }) {
                return true
            }
        }
        return false
    }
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
    3. CRITICAL: Keep every listed/bracketed English glossary term verbatim in English\u{2014}never translate them into Chinese, and omit the brackets.
    4. If the English text is an unfinished fragment, translate only the words spoken so far without guessing or completing future words.
    """

    static let compactSystemPrompt =
        "Simultaneous English-to-Simplified-Chinese interpreter. Translate in spoken order into natural Simplified Chinese. Output ONLY the translation; for unfinished fragments translate only what was spoken without guessing. CRITICAL: Keep every listed/bracketed English glossary term verbatim in English\u{2014}never translate them into Chinese, and omit the brackets."

    static let qwenAssistantPreamble = "<think>\n\n</think>\n\n"
    static let maxMatchedGlossaryTerms = GlossaryMatcher.defaultMaxTerms
    private static let glossaryOpenBracket = "\u{300C}"
    private static let glossaryCloseBracket = "\u{300D}"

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

    /// Match vocabulary terms present in `source` using `GlossaryMatcher`.
    /// Returns unique `"matchedSpan -> canonicalTerm"` entries in source order.
    static func relevantGlossaryMappings(for source: String, vocabulary: [String]) -> [String] {
        let matches = GlossaryMatcher.matches(in: source, vocabulary: vocabulary, maxTerms: maxMatchedGlossaryTerms)
        var seen: Set<String> = []
        var result: [String] = []
        for match in matches {
            let entry = "\(match.matchedText) -> \(match.canonicalTerm)"
            if seen.insert(entry).inserted {
                result.append(entry)
            }
        }
        return result
    }

    private static func buildUserMessage(
        source: String,
        context: [TranslationContextPair],
        partial: Bool,
        normalizedVocabulary: [String]
    ) -> (message: String, hasGlossaryBrackets: Bool) {
        let trimmedSource = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = GlossaryMatcher.matches(
            in: trimmedSource,
            normalizedTerms: normalizedVocabulary,
            maxTerms: maxMatchedGlossaryTerms
        )
        let formattedSource: String
        let uniqueTerms: [String]
        if matches.isEmpty {
            formattedSource = trimmedSource
            uniqueTerms = []
        } else {
            formattedSource = GlossaryMatcher.rewrite(trimmedSource, matches: matches) { match in
                "\(glossaryOpenBracket)\(match.canonicalTerm)\(glossaryCloseBracket)"
            }
            var seen: Set<String> = []
            var ordered: [String] = []
            for match in matches where seen.insert(match.canonicalTerm).inserted {
                ordered.append(match.canonicalTerm)
            }
            uniqueTerms = ordered
        }

        var lines: [String] = []
        if !context.isEmpty {
            lines.append("Previous context (reference only, do not re-translate):")
            for pair in context {
                lines.append("EN: \(pair.english)")
                lines.append("ZH: \(pair.chinese)")
            }
            lines.append("")
        }
        lines.append(
            partial
                ? "Translate this unfinished English fragment into Simplified Chinese (only what is spoken so far):"
                : "Translate this English sentence into Simplified Chinese:"
        )
        lines.append(formattedSource)
        if !uniqueTerms.isEmpty {
            lines.append("")
            lines.append(
                "IMPORTANT: Keep these exact English terms untranslated verbatim (do NOT translate into Chinese, remove \(glossaryOpenBracket)\(glossaryCloseBracket)): \(uniqueTerms.joined(separator: ", "))"
            )
        }
        return (lines.joined(separator: "\n"), !uniqueTerms.isEmpty)
    }

    func buildPrompt(source: String, context: [TranslationContextPair], partial: Bool) -> String {
        buildPromptInfo(source: source, context: context, partial: partial).prompt
    }

    private func buildPromptInfo(
        source: String,
        context: [TranslationContextPair],
        partial: Bool
    ) -> (prompt: String, hasGlossaryBrackets: Bool) {
        let vocab = currentVocabulary
        let built = Self.buildUserMessage(
            source: source,
            context: context,
            partial: partial,
            normalizedVocabulary: vocab
        )
        let prompt = template.render(
            system: systemPrompt,
            user: built.message,
            assistantPreamble: assistantPreamble
        )
        return (prompt, built.hasGlossaryBrackets)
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

        try Task.checkCancellation()
        if let filler = SpokenFragment.fillerTranslation(trimmed) {
            return targetPrefix.isEmpty ? filler : targetPrefix
        }
        let short = SpokenFragment.suppressesContext(trimmed)
        let wordCount = SpokenFragment.wordCount(trimmed)
        let tokenLimit = short ? min(maxTokens, max(16, wordCount * 10)) : maxTokens
        let promptInfo = buildPromptInfo(source: trimmed, context: short ? [] : context, partial: partial)
        let prompt = promptInfo.prompt + targetPrefix
        var stop = template.stopTokens
        if !targetPrefix.isEmpty {
            stop.append("\n")
        }
        let generated = try await backend.complete(prompt: prompt, maxTokens: tokenLimit, stop: stop)
        let result = Self.cleanContinuation(
            targetPrefix: targetPrefix,
            generated: generated,
            stripGlossaryBrackets: promptInfo.hasGlossaryBrackets
        )
        if wordCount <= 3, targetPrefix.isEmpty, SpokenFragment.repeatsContext(result, context: context) {
            let retry = buildPromptInfo(source: trimmed, context: [], partial: partial)
            let generated = try await backend.complete(
                prompt: retry.prompt, maxTokens: min(maxTokens, max(16, wordCount * 10)), stop: stop
            )
            let cleaned = Self.cleanContinuation(
                targetPrefix: "", generated: generated, stripGlossaryBrackets: retry.hasGlossaryBrackets
            )
            guard !SpokenFragment.repeatsContext(cleaned, context: context) else {
                throw QwenTranslatorError.invalidResponse
            }
            return cleaned
        }
        return result
    }

    // Leading output labels some LLMs prepend before a translation (English + CJK Unicode escapes).
    private static let leadingLabels = [
        "ZH", "Chinese", "Translation",
        "\u{4E2D}\u{6587}", "\u{8BD1}\u{6587}", "\u{7FFB}\u{8BD1}",
    ]
    private static let wrappingQuotes = CharacterSet(charactersIn: "\"'\u{201C}\u{201D}\u{300C}\u{300D}")

    static func cleanContinuation(
        targetPrefix: String,
        generated: String,
        stripGlossaryBrackets: Bool = false
    ) -> String {
        let sanitizedPrefix = TranscriptText.stripNewlines(targetPrefix)
        let rawFirstLine: String
        if sanitizedPrefix.isEmpty {
            let trimmedStart = generated.drop(while: \.isWhitespace)
            rawFirstLine = String(trimmedStart.prefix(while: { !$0.isNewline }))
        } else {
            rawFirstLine = String(generated.prefix(while: { !$0.isNewline }))
        }
        let firstLine = stripGlossaryBrackets
            ? rawFirstLine
                .replacingOccurrences(
                    of: "(?<=[A-Za-z0-9])[\u{300C}\u{300D}\\[\\]]+(?=[A-Za-z0-9])",
                    with: " ", options: .regularExpression
                )
                .replacingOccurrences(of: glossaryOpenBracket, with: "")
                .replacingOccurrences(of: glossaryCloseBracket, with: "")
                .replacingOccurrences(of: "[", with: "")
                .replacingOccurrences(of: "]", with: "")
            : rawFirstLine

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
