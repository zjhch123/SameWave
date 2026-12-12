import Foundation
import Observation

/// Parsed vocabulary item supporting both verbatim English terms (`IAS`) and optional
/// preferred target translations (`Store -> storage layer`).
struct VocabularyEntry: Equatable, Hashable, Sendable {
    let rawLine: String
    let term: String
    let preferredTarget: String?

    /// Target string to emit in translations: `preferredTarget` when specified, otherwise verbatim `term`.
    var effectiveTarget: String {
        preferredTarget ?? term
    }

    static func parse(_ rawLine: String) -> VocabularyEntry? {
        let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let separatorRange = trimmed.range(of: "->") ?? trimmed.range(of: "\u{2192}")
        guard let separatorRange else {
            return VocabularyEntry(rawLine: trimmed, term: trimmed, preferredTarget: nil)
        }

        let lhs = trimmed[..<separatorRange.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        let rhs = trimmed[separatorRange.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !lhs.isEmpty else { return nil }
        guard !rhs.isEmpty else {
            return VocabularyEntry(rawLine: lhs, term: lhs, preferredTarget: nil)
        }
        let normalizedLine = "\(lhs) -> \(rhs)"
        return VocabularyEntry(rawLine: normalizedLine, term: lhs, preferredTarget: rhs)
    }
}

@MainActor
@Observable
final class SpeechVocabularySettings {
    static let defaultPhrases = [
        "claude code",
        "Bestla",
        "ODB",
        "FileItem",
        "bootstrap",
        "Arbutus",
        "XPay",
        "Wallet",
        "Copilot",
        "M365 Copilot",
        "One Copilot",
        "OneCopilotMobile",
        "OCM",
        "Unified Copilot",
        "Unified App Experience",
        "ExP",
        "Scorecard",
        "ECS",
        "ADO",
        "Kusto",
        "Intune",
        "Entra",
        "GlobalProtect",
        "PR",
        "SKU",
        "AAD",
        "MSAL",
        "OBO",
        "UPN",
        "1JS",
        "SSR",
        "SSE",
        "SAW",
        "RAI",
        "CELA",
        "MSAI",
        "Yujie Liu",
        "Shixin Cai",
        "Jessica Zhang",
        "Baogui Yan",
        "Lei Bian",
    ]

    private(set) var phrases: [String]
    private let defaults: UserDefaults
    @ObservationIgnored var onChange: (([String]) -> Void)?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let saved = defaults.stringArray(forKey: Keys.phrases) {
            phrases = Self.normalized(saved)
        } else {
            phrases = Self.defaultPhrases
        }
    }

    func save(_ phrases: [String]) {
        let normalized = Self.normalized(phrases)
        self.phrases = normalized
        defaults.set(normalized, forKey: Keys.phrases)
        onChange?(normalized)
    }

    nonisolated static func phrases(from text: String) -> [String] {
        normalized(text.components(separatedBy: .newlines))
    }

    nonisolated static func normalized(_ phrases: [String]) -> [String] {
        var seen: Set<String> = []
        return phrases.compactMap { rawPhrase in
            guard let entry = VocabularyEntry.parse(rawPhrase) else { return nil }
            guard seen.insert(identity(entry.term)).inserted else { return nil }
            return entry.rawLine
        }
    }

    nonisolated static func entries(from phrases: [String]) -> [VocabularyEntry] {
        var seen: Set<String> = []
        return phrases.compactMap { rawPhrase in
            guard let entry = VocabularyEntry.parse(rawPhrase) else { return nil }
            guard seen.insert(identity(entry.term)).inserted else { return nil }
            return entry
        }
    }

    nonisolated static func canonicalTerms(from phrases: [String]) -> [String] {
        entries(from: phrases).map(\.term)
    }

    nonisolated static func identity(_ phrase: String) -> String {
        let term = VocabularyEntry.parse(phrase)?.term ?? phrase.trimmed
        return term.trimmed.lowercased(with: Locale(identifier: "en_US_POSIX"))
    }

    nonisolated static func newPhrases(from phrases: [String], excluding existing: [String]) -> [String] {
        let identities = Set(existing.map(identity))
        return normalized(phrases).filter { !identities.contains(identity($0)) }
    }

    private enum Keys {
        static let phrases = "speech.vocabulary.phrases"
    }
}
