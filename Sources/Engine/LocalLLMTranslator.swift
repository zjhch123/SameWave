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

    static func alphabeticWordCount(_ source: String) -> Int {
        source.split { !$0.isLetter && !$0.isNumber }
            .filter { token in token.contains(where: \.isLetter) }
            .count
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

    /// True when a substantive English sentence (`>= 4` alphabetic words) produced a non-empty
    /// output containing zero CJK characters (verbatim untranslated English echo), unless the
    /// output matches a configured verbatim English glossary target (e.g. a 4+ word proper noun).
    static func isUntranslatedEcho(
        source: String,
        output: String,
        vocabulary: [VocabularyEntry] = []
    ) -> Bool {
        let cleanedOutput = output.trimmed
        guard alphabeticWordCount(source) >= 4,
              !cleanedOutput.isEmpty,
              !TranscriptText.containsChinese(cleanedOutput) else {
            return false
        }
        let trimSet = CharacterSet.punctuationCharacters.union(.whitespacesAndNewlines)
        let normalizedSource = source.trimmingCharacters(in: trimSet).lowercased()
        let normalizedOutput = cleanedOutput.trimmingCharacters(in: trimSet).lowercased()
        if !normalizedSource.isEmpty, !normalizedOutput.isEmpty,
           vocabulary.contains(where: { entry in
               let term = entry.term.trimmingCharacters(in: trimSet).lowercased()
               let target = entry.effectiveTarget.trimmingCharacters(in: trimSet).lowercased()
               return !term.isEmpty && !target.isEmpty
                   && term == normalizedSource
                   && target == normalizedOutput
           }) {
            return false
        }
        return true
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

struct LocalChatMessage: Equatable, Encodable, Sendable {
    let role: String
    let content: String
}

/// Low-level transport talking to a local `llama-server` instance.
protocol LocalTranslationBackend: Sendable {
    /// Standard chat completion (used for sentence-final `refine` and unprefixed translation).
    func chatComplete(messages: [LocalChatMessage], maxTokens: Int, stop: [String]) async throws -> String
    /// Raw completion with Assistant Prefill locking `targetPrefix` (used for incremental commits and `continue` mode).
    func completeWithPrefix(
        messages: [LocalChatMessage],
        targetPrefix: String,
        maxTokens: Int,
        stop: [String]
    ) async throws -> String
}

enum LocalTranslatorError: LocalizedError {
    case invalidEndpoint
    case httpStatus(Int, String)
    case invalidResponse
    case untranslatedEcho

    var errorDescription: String? {
        switch self {
        case .invalidEndpoint:
            String(localized: "Invalid llama-server endpoint.")
        case .httpStatus(let code, let body):
            String(localized: "Local translation server returned HTTP \(code): \(body)")
        case .invalidResponse:
            String(localized: "Local translation server returned an unreadable response.")
        case .untranslatedEcho:
            String(localized: "Local translation model echoed English instead of translating.")
        }
    }
}

enum LocalLLMFamily: String, Equatable, Sendable {
    case hyMT
    case qwen
    case gemma4

    static func detect(fromModelFilename filename: String) -> LocalLLMFamily {
        let lower = filename.lowercased()
        if lower.contains("hy-mt") || lower.contains("hymt") {
            return .hyMT
        }
        if lower.contains("gemma") {
            return .gemma4
        }
        return .qwen
    }

    var stopTokens: [String] {
        switch self {
        case .hyMT:
            [
                "<|eos|>",
                "<|extra_0|>",
                "<|startoftext|>",
                "<|endoftext|>",
                "<\u{FF5C}hy_place\u{2581}holder\u{2581}no\u{2581}2\u{FF5C}>",
            ]
        case .qwen:
            ["<|im_end|>", "<|endoftext|>", "<|im_start|>"]
        case .gemma4:
            ["<turn|>", "<end_of_turn>", "<eos>"]
        }
    }
}

/// Loopback HTTP client talking to bundled `llama-server` with KV prompt caching (`cache_prompt: true`).
/// Uses `/v1/chat/completions` for unprefixed calls and `/apply-template` + `/completion` for Assistant Prefill.
struct LlamaTranslationClient: LocalTranslationBackend {
    let baseURL: URL
    let cachePrompt: Bool
    private let session: URLSession

    init(port: Int, cachePrompt: Bool = true) {
        self.baseURL = URL(string: "http://127.0.0.1:\(port)")!
        self.cachePrompt = cachePrompt
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 60
        self.session = URLSession(configuration: configuration)
    }

    init(baseURL: URL, cachePrompt: Bool = true, session: URLSession = .shared) {
        self.baseURL = baseURL
        self.cachePrompt = cachePrompt
        self.session = session
    }

    private struct ChatRequestBody: Encodable {
        let messages: [LocalChatMessage]
        let max_tokens: Int
        let temperature: Double
        let top_p: Double
        let repeat_penalty: Double
        let stop: [String]
        let cache_prompt: Bool
    }

    private struct ChatResponseBody: Decodable {
        struct Choice: Decodable {
            struct Message: Decodable {
                let content: String?
            }
            let message: Message
        }
        let choices: [Choice]
    }

    private struct ApplyTemplateRequestBody: Encodable {
        let messages: [LocalChatMessage]
    }

    private struct ApplyTemplateResponseBody: Decodable {
        let prompt: String?
    }

    private struct CompletionRequestBody: Encodable {
        let prompt: String
        let n_predict: Int
        let temperature: Double
        let top_p: Double
        let repeat_penalty: Double
        let stop: [String]
        let cache_prompt: Bool
    }

    private struct CompletionResponseBody: Decodable {
        let content: String?
    }

    func chatComplete(messages: [LocalChatMessage], maxTokens: Int, stop: [String]) async throws -> String {
        let endpoint = baseURL.appending(path: "v1/chat/completions")
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(ChatRequestBody(
            messages: messages,
            max_tokens: maxTokens,
            temperature: 0.0,
            top_p: 1.0,
            repeat_penalty: 1.0,
            stop: stop,
            cache_prompt: cachePrompt
        ))

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw LocalTranslatorError.invalidResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            let body = String(decoding: data.prefix(256), as: UTF8.self)
            throw LocalTranslatorError.httpStatus(http.statusCode, body)
        }
        let decoded = try JSONDecoder().decode(ChatResponseBody.self, from: data)
        return decoded.choices.first?.message.content ?? ""
    }

    func completeWithPrefix(
        messages: [LocalChatMessage],
        targetPrefix: String,
        maxTokens: Int,
        stop: [String]
    ) async throws -> String {
        let renderedPrompt = try await renderPrompt(messages: messages) + targetPrefix
        let endpoint = baseURL.appending(path: "completion")
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(CompletionRequestBody(
            prompt: renderedPrompt,
            n_predict: maxTokens,
            temperature: 0.0,
            top_p: 1.0,
            repeat_penalty: 1.0,
            stop: stop,
            cache_prompt: cachePrompt
        ))

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw LocalTranslatorError.invalidResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            let body = String(decoding: data.prefix(256), as: UTF8.self)
            throw LocalTranslatorError.httpStatus(http.statusCode, body)
        }
        let decoded = try JSONDecoder().decode(CompletionResponseBody.self, from: data)
        return decoded.content ?? ""
    }

    private func renderPrompt(messages: [LocalChatMessage]) async throws -> String {
        let endpoint = baseURL.appending(path: "apply-template")
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(ApplyTemplateRequestBody(messages: messages))
        if let (data, response) = try? await session.data(for: request),
           let http = response as? HTTPURLResponse,
           (200..<300).contains(http.statusCode),
           let decoded = try? JSONDecoder().decode(ApplyTemplateResponseBody.self, from: data),
           let prompt = decoded.prompt, !prompt.isEmpty {
            return prompt
        }
        // Fallback ChatML rendering if a custom server omits `/apply-template`.
        var rendered = ""
        for message in messages {
            rendered += "<|im_start|>\(message.role)\n\(message.content)<|im_end|>\n"
        }
        rendered += "<|im_start|>assistant\n<think>\n\n</think>\n\n"
        return rendered
    }
}

/// Dedicated local English-to-Simplified-Chinese simultaneous translator optimized for Tencent `Hy-MT3`
/// (`Hy-MT3-7B` & `Hy-MT3-1.8B`) with KV prefix caching, optional vocabulary target
/// mappings (`term -> target`), Assistant Prefill incremental commits, and untranslated-English echo guard.
final class LocalLLMTranslator: IncrementalTranslatorProtocol, Sendable {
    static let maxInlineVocabularyChars = 2_400

    private struct DynamicContext: Sendable {
        var vocabularyEntries: [VocabularyEntry]
        var meetingTopic: String?
    }

    let backend: any LocalTranslationBackend
    let family: LocalLLMFamily
    let maxTokens: Int
    private let stateLock: OSAllocatedUnfairLock<DynamicContext>

    init(
        backend: any LocalTranslationBackend,
        family: LocalLLMFamily = .hyMT,
        vocabulary: [String] = [],
        meetingTopic: String? = nil,
        maxTokens: Int = 192
    ) {
        self.backend = backend
        self.family = family
        self.maxTokens = maxTokens
        let trimmedTopic = meetingTopic?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.stateLock = OSAllocatedUnfairLock(
            initialState: DynamicContext(
                vocabularyEntries: SpeechVocabularySettings.entries(from: vocabulary),
                meetingTopic: (trimmedTopic?.isEmpty == false) ? trimmedTopic : nil
            )
        )
    }

    func updateVocabulary(_ vocabulary: [String]) {
        let entries = SpeechVocabularySettings.entries(from: vocabulary)
        stateLock.withLock { $0.vocabularyEntries = entries }
    }

    func updateTopic(_ topic: String?) {
        let trimmed = topic?.trimmingCharacters(in: .whitespacesAndNewlines)
        stateLock.withLock { $0.meetingTopic = (trimmed?.isEmpty == false) ? trimmed : nil }
    }

    /// Build messages placing the immutable static prefix FIRST so `llama-server` KV prefix caching
    /// achieves ~74% prompt cache hit rate across all turns in the meeting.
    func buildMessages(
        source: String,
        context: [TranslationContextPair],
        partial: Bool,
        forceChineseRetry: Bool = false
    ) -> [LocalChatMessage] {
        let state = stateLock.withLock { $0 }
        return Self.buildMessages(
            family: family,
            source: source,
            context: context,
            vocabulary: state.vocabularyEntries,
            meetingTopic: state.meetingTopic,
            partial: partial,
            forceChineseRetry: forceChineseRetry
        )
    }

    static func buildMessages(
        family: LocalLLMFamily,
        source: String,
        context: [TranslationContextPair],
        vocabulary: [VocabularyEntry],
        meetingTopic: String?,
        partial: Bool,
        forceChineseRetry: Bool = false
    ) -> [LocalChatMessage] {
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        switch family {
        case .hyMT:
            return buildHyMTNativeMessages(
                source: trimmed,
                vocabulary: vocabulary,
                forceChineseRetry: forceChineseRetry
            )
        case .qwen, .gemma4:
            return buildInterpreterMessages(
                source: trimmed,
                context: context,
                vocabulary: vocabulary,
                meetingTopic: meetingTopic,
                partial: partial,
                forceChineseRetry: forceChineseRetry
            )
        }
    }

    /// Keep full vocabulary inline for byte-identical KV prefix caching unless it exceeds the
    /// character budget, in which case fall back to terms matched in the current sentence so
    /// large imported vocabularies cannot overflow `llama-server`'s context window.
    private static func budgetedVocabulary(
        for source: String,
        vocabulary: [VocabularyEntry]
    ) -> [VocabularyEntry] {
        guard !vocabulary.isEmpty else { return [] }
        let estimatedChars = vocabulary.reduce(0) { $0 + $1.term.count + $1.effectiveTarget.count + 16 }
        guard estimatedChars > maxInlineVocabularyChars else { return vocabulary }
        var seen = Set<String>()
        var result: [VocabularyEntry] = []
        var usedChars = 0
        for match in GlossaryMatcher.matches(in: source, entries: vocabulary) {
            let key = match.canonicalTerm.lowercased()
            guard seen.insert(key).inserted else { continue }
            let target = match.preferredTarget ?? match.canonicalTerm
            let cost = match.canonicalTerm.count + target.count + 16
            guard usedChars + cost <= maxInlineVocabularyChars else { break }
            let rawLine = match.preferredTarget.map { "\(match.canonicalTerm) -> \($0)" } ?? match.canonicalTerm
            result.append(VocabularyEntry(
                rawLine: rawLine,
                term: match.canonicalTerm,
                preferredTarget: match.preferredTarget
            ))
            usedChars += cost
        }
        return result
    }

    /// Official Tencent `Hy-MT3` native terminology + translation layout.
    /// Keeps the entire terminology + instruction header byte-identical across turns for KV cache reuse.
    private static func buildHyMTNativeMessages(
        source: String,
        vocabulary: [VocabularyEntry],
        forceChineseRetry: Bool
    ) -> [LocalChatMessage] {
        let activeVocab = budgetedVocabulary(for: source, vocabulary: vocabulary)
        var lines: [String] = []
        if !activeVocab.isEmpty {
            lines.append("Reference the following translations:")
            for entry in activeVocab {
                lines.append("\(entry.term) translates to \(entry.effectiveTarget)")
            }
            lines.append("")
        }
        lines.append(
            "Translate the following text into Simplified Chinese. Note that you must ONLY output the translated result without any additional explanation:"
        )
        if forceChineseRetry {
            lines.append("(Must be in Simplified Chinese, do not repeat the English sentence.)")
        }
        lines.append("")
        lines.append(source)
        return [LocalChatMessage(role: "user", content: lines.joined(separator: "\n"))]
    }

    /// General-LLM simultaneous interpreter prompt for Qwen / Gemma-4 models,
    /// placing immutable system instructions + topic + glossary in the `system` turn for KV caching.
    private static func buildInterpreterMessages(
        source: String,
        context: [TranslationContextPair],
        vocabulary: [VocabularyEntry],
        meetingTopic: String?,
        partial: Bool,
        forceChineseRetry: Bool
    ) -> [LocalChatMessage] {
        let activeVocab = budgetedVocabulary(for: source, vocabulary: vocabulary)
        let topic = meetingTopic ?? "Spoken English meeting conversation."
        var sysLines = [
            "You are a professional simultaneous interpreter translating live spoken English ASR transcripts into crisp, natural, idiomatic Simplified Chinese.",
            "Topic: \(topic)",
            "Rules:",
            "1. Output ONLY one line of Simplified Chinese translation. Never add notes, labels, quotes, or explanations.",
            "2. De-disfluency & self-repair: strip spoken stutters and false starts while faithfully preserving the speaker's corrected meaning.",
            "3. Natural Chinese syntax: reorder English clauses into smooth, broadcast-grade Simplified Chinese without stiff translationese.",
            "4. ASR-slip awareness: input comes from speech recognition and may contain minor phonetic mishearings of technical terms; translate the intended meaning in context.",
        ]
        if !activeVocab.isEmpty {
            let mappings = activeVocab.map { "\($0.term) -> \($0.effectiveTarget)" }.joined(separator: "; ")
            sysLines.append(
                "5. Glossary mappings (follow strictly; if a word is clearly a phonetic ASR slip for a listed term in context, output the mapped target): \(mappings)."
            )
        }

        var userLines: [String] = []
        if !context.isEmpty {
            userLines.append("Recent context (for coherence only, do NOT re-translate):")
            for pair in context {
                userLines.append("EN: \(pair.english)")
                userLines.append("ZH: \(pair.chinese)")
            }
            userLines.append("")
        }
        userLines.append(
            partial
                ? "Translate this unfinished spoken English fragment into Simplified Chinese (only what was spoken so far):"
                : "Translate the following spoken English line into Simplified Chinese:"
        )
        userLines.append(source)
        if forceChineseRetry {
            userLines.append("IMPORTANT: Output MUST be in Simplified Chinese (do NOT echo the English text).")
        }
        return [
            LocalChatMessage(role: "system", content: sysLines.joined(separator: "\n")),
            LocalChatMessage(role: "user", content: userLines.joined(separator: "\n")),
        ]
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
        let effectiveContext = short ? [] : context
        let tokenLimit = short ? min(maxTokens, max(24, wordCount * 10)) : maxTokens

        let messages = buildMessages(
            source: trimmed,
            context: effectiveContext,
            partial: partial,
            forceChineseRetry: false
        )
        let raw = try await execute(
            messages: messages,
            targetPrefix: targetPrefix,
            maxTokens: tokenLimit
        )
        var result = Self.cleanOutput(targetPrefix: targetPrefix, generated: raw)

        // Guard 1: Short-fragment context-repeat retry.
        if wordCount <= 3, targetPrefix.isEmpty, SpokenFragment.repeatsContext(result, context: context) {
            let retryMessages = buildMessages(
                source: trimmed,
                context: [],
                partial: partial,
                forceChineseRetry: false
            )
            let retryRaw = try await execute(
                messages: retryMessages,
                targetPrefix: "",
                maxTokens: min(maxTokens, max(24, wordCount * 10))
            )
            let retryCleaned = Self.cleanOutput(targetPrefix: "", generated: retryRaw)
            if !SpokenFragment.repeatsContext(retryCleaned, context: context) {
                result = retryCleaned
            } else {
                throw LocalTranslatorError.invalidResponse
            }
        }

        // Guard 2: Untranslated-English echo guard on ALL finalized lines (even when targetPrefix was non-empty).
        let vocabSnapshot = stateLock.withLock(\.vocabularyEntries)
        if !partial, SpokenFragment.isUntranslatedEcho(source: trimmed, output: result, vocabulary: vocabSnapshot) {
            let retryMessages = buildMessages(
                source: trimmed,
                context: effectiveContext,
                partial: false,
                forceChineseRetry: true
            )
            let retryRaw = try await execute(
                messages: retryMessages,
                targetPrefix: "",
                maxTokens: tokenLimit
            )
            let retryCleaned = Self.cleanOutput(targetPrefix: "", generated: retryRaw)
            if !retryCleaned.trimmed.isEmpty,
               !SpokenFragment.isUntranslatedEcho(source: trimmed, output: retryCleaned, vocabulary: vocabSnapshot) {
                result = retryCleaned
            } else {
                throw LocalTranslatorError.untranslatedEcho
            }
        }

        return result
    }

    private func execute(
        messages: [LocalChatMessage],
        targetPrefix: String,
        maxTokens: Int
    ) async throws -> String {
        var stops = family.stopTokens
        if targetPrefix.isEmpty {
            return try await backend.chatComplete(
                messages: messages,
                maxTokens: maxTokens,
                stop: stops
            )
        }
        stops.append("\n")
        return try await backend.completeWithPrefix(
            messages: messages,
            targetPrefix: targetPrefix,
            maxTokens: maxTokens,
            stop: stops
        )
    }

    private static let leadingLabels = [
        "ZH", "Chinese", "Translation",
        "\u{4E2D}\u{6587}", "\u{8BD1}\u{6587}", "\u{7FFB}\u{8BD1}",
    ]
    private static let wrappingQuotes = CharacterSet(charactersIn: "\"'\u{201C}\u{201D}\u{300C}\u{300D}")

    static func cleanOutput(targetPrefix: String, generated: String) -> String {
        let sanitizedPrefix = TranscriptText.stripNewlines(targetPrefix)
        let rawLine: String
        if sanitizedPrefix.isEmpty {
            var text = generated
                .replacingOccurrences(of: "(?is)<think>.*?</think>", with: "", options: .regularExpression)
                .replacingOccurrences(of: "(?is)<\\|channel>thought.*?<channel\\|>", with: "", options: .regularExpression)
            if let range = text.range(of: "</think>", options: .caseInsensitive) {
                text = String(text[range.upperBound...])
            }
            let firstNonEmpty = text
                .split(whereSeparator: \.isNewline)
                .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty } ?? ""
            rawLine = firstNonEmpty
        } else {
            rawLine = String(generated.prefix(while: { !$0.isNewline }))
        }

        let cleaned: String
        if sanitizedPrefix.isEmpty {
            cleaned = stripLeadingLabel(rawLine)
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: wrappingQuotes)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            cleaned = rawLine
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
