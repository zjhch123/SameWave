import CTranslate2Bridge
import Dispatch
import Foundation

enum OpusMTError: LocalizedError {
    case initializationFailed(String)
    case translationFailed(String)

    var errorDescription: String? {
        switch self {
        case .initializationFailed(let detail):
            String(localized: "Could not initialize Opus-MT translator: \(detail)")
        case .translationFailed(let detail):
            String(localized: "Opus-MT draft translation failed: \(detail)")
        }
    }
}

protocol DraftTranslatorProtocol: Sendable {
    func translate(_ text: String) async throws -> String
}

private final class OwnedCT2Handle {
    let pointer: UnsafeMutableRawPointer
    init(pointer: UnsafeMutableRawPointer) { self.pointer = pointer }
    deinit { ct2_translator_free(pointer) }
}

/// Fast CPU INT8 Opus-MT en-zh draft translator backed by `CTranslate2Bridge.xcframework`.
/// Protects matched vocabulary terms with opaque `QX<n>` placeholders so instant drafts preserve
/// exact English terms before the local translation model commits (falling back to raw translation if any placeholder drops).
actor OpusMTTranslator: DraftTranslatorProtocol {
    nonisolated let unownedExecutor: UnownedSerialExecutor
    private let queue: DispatchSerialQueue
    private let handle: OwnedCT2Handle
    private var normalizedVocabulary: [String]

    init(
        modelDirectoryURL: URL,
        targetToken: String = ">>cmn_Hans<<",
        beamSize: Int = 1,
        numThreads: Int = 2,
        powerSaving: Bool = false,
        vocabulary: [String] = []
    ) throws {
        let queue = DispatchSerialQueue(
            label: "com.plus.samewave.opusmt",
            qos: powerSaving ? .background : .utility
        )
        self.queue = queue
        self.unownedExecutor = queue.asUnownedSerialExecutor()
        self.normalizedVocabulary = SpeechVocabularySettings.normalized(vocabulary)

        var errorPtr: UnsafeMutablePointer<CChar>?
        let rawHandle = modelDirectoryURL.path.withCString { dirCStr in
            targetToken.withCString { tokCStr in
                ct2_translator_create(
                    dirCStr,
                    tokCStr,
                    Int32(max(1, beamSize)),
                    Int32(max(1, numThreads)),
                    &errorPtr
                )
            }
        }
        defer {
            if let errorPtr { ct2_string_free(errorPtr) }
        }
        guard let rawHandle else {
            let detail = errorPtr.map { String(cString: $0) } ?? "Unknown CTranslate2 error"
            throw OpusMTError.initializationFailed(detail)
        }
        self.handle = OwnedCT2Handle(pointer: rawHandle)
    }

    func updateVocabulary(_ phrases: [String]) {
        normalizedVocabulary = SpeechVocabularySettings.normalized(phrases)
    }

    func translate(_ text: String) async throws -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }

        if let masked = Self.maskGlossaryTerms(in: trimmed, normalizedVocabulary: normalizedVocabulary) {
            let draft = TranscriptText.singleLine(try Self.translateSync(handle: handle.pointer, text: masked.maskedText))
            if let restored = Self.restoreGlossaryTerms(in: draft, placeholders: masked.placeholders) {
                return restored
            }
        }
        return TranscriptText.singleLine(try Self.translateSync(handle: handle.pointer, text: trimmed))
    }

    /// Replace matched glossary terms with short opaque `QX<n>` tokens that MarianMT copies verbatim.
    static func maskGlossaryTerms(
        in source: String,
        normalizedVocabulary: [String]
    ) -> (maskedText: String, placeholders: [(token: String, term: String)])? {
        let matches = GlossaryMatcher.matches(in: source, normalizedTerms: normalizedVocabulary)
        guard !matches.isEmpty else { return nil }

        // Choose a placeholder prefix guaranteed not to occur anywhere in `source`.
        let candidatePrefixes = ["QX", "QZ", "Q9X", "XKQ"]
        let prefix = candidatePrefixes.first { !source.localizedCaseInsensitiveContains($0) } ?? "QX9K"

        var tokenByReplacement: [String: String] = [:]
        var placeholders: [(token: String, term: String)] = []
        let masked = GlossaryMatcher.rewrite(source, matches: matches) { match in
            let replacement = match.replacementTarget
            if let existing = tokenByReplacement[replacement] {
                return existing
            }
            let token = "\(prefix)\(placeholders.count)"
            tokenByReplacement[replacement] = token
            placeholders.append((token: token, term: replacement))
            return token
        }
        return (masked, placeholders)
    }

    /// Restore every placeholder token back to its exact glossary term.
    /// Returns `nil` if any token was dropped or altered so callers fall back cleanly with zero leakage.
    static func restoreGlossaryTerms(
        in output: String,
        placeholders: [(token: String, term: String)]
    ) -> String? {
        guard !output.isEmpty else { return nil }
        for entry in placeholders {
            guard output.contains(entry.token) else { return nil }
        }
        var restored = output
        // Replace higher indices first so QX10 is never partially matched by QX1.
        for entry in placeholders.reversed() {
            let token = NSRegularExpression.escapedPattern(for: entry.token)
            restored = restored.replacingOccurrences(
                of: "(?<=[A-Za-z0-9])\(token)", with: " \(entry.token)", options: .regularExpression
            ).replacingOccurrences(
                of: "\(token)(?=[A-Za-z0-9])", with: "\(entry.token) ", options: .regularExpression
            )
            restored = restored.replacingOccurrences(of: entry.token, with: entry.term)
        }
        return restored
    }

    private static func translateSync(handle: UnsafeMutableRawPointer, text: String) throws -> String {
        var outputPtr: UnsafeMutablePointer<CChar>?
        var errorPtr: UnsafeMutablePointer<CChar>?
        let rc = text.withCString { textCStr in
            ct2_translator_translate(handle, textCStr, &outputPtr, &errorPtr)
        }
        defer {
            if let outputPtr { ct2_string_free(outputPtr) }
            if let errorPtr { ct2_string_free(errorPtr) }
        }
        guard rc == 0 else {
            let detail = errorPtr.map { String(cString: $0) } ?? "CTranslate2 status \(rc)"
            throw OpusMTError.translationFailed(detail)
        }
        return outputPtr.map { String(cString: $0) } ?? ""
    }
}
