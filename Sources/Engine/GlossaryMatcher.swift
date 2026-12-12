import Foundation

/// A matched glossary term span inside an English source sentence.
struct GlossaryMatch: Equatable, Sendable {
    let range: Range<String.Index>
    let matchedText: String
    let canonicalTerm: String
    let preferredTarget: String?

    init(
        range: Range<String.Index>,
        matchedText: String,
        canonicalTerm: String,
        preferredTarget: String? = nil
    ) {
        self.range = range
        self.matchedText = matchedText
        self.canonicalTerm = canonicalTerm
        self.preferredTarget = preferredTarget
    }

    /// Translation replacement: explicit user target mapping if configured, otherwise verbatim `canonicalTerm`.
    var replacementTarget: String {
        preferredTarget ?? canonicalTerm
    }
}

/// Shared deterministic glossary matcher used by both `OpusMTTranslator` (draft placeholder
/// protection) and `LocalLLMTranslator` (terminology matching).
///
/// Design invariants:
/// - Longest non-overlapping span wins (e.g., `"M365 Copilot"` subsumes `"Copilot"`).
/// - Everyday English words never trigger false matches on short all-caps acronyms (`SAW`, `ADO`, `PR`, ...).
/// - Safely matches plurals (`-s`/`-es`), possessives (`'s`/`’s` via non-word boundary), verb
///   inflections on long single-word terms (`bootstrap` -> `bootstrapping`/`bootstrapped`),
///   Title-case/dotted ASR drift on 3–4 letter acronyms (`Ias` / `I.A.S.` -> `IAS`), and
///   2–4 adjacent word joins separated by whitespace or hyphens (`X Pay` / `X-Pay` -> `XPay`,
///   `File Items` -> `FileItem`).
enum GlossaryMatcher {
    static let defaultMaxTerms = 24

    struct WordToken {
        let original: String
        let lower: String
        let start: String.Index
        let end: String.Index
    }

    static func matches(
        in source: String,
        vocabulary: [String],
        maxTerms: Int = defaultMaxTerms
    ) -> [GlossaryMatch] {
        let entries = SpeechVocabularySettings.entries(from: vocabulary)
        return matches(in: source, entries: entries, maxTerms: maxTerms)
    }

    static func matches(
        in source: String,
        normalizedTerms terms: [String],
        maxTerms: Int = defaultMaxTerms
    ) -> [GlossaryMatch] {
        let entries = SpeechVocabularySettings.entries(from: terms)
        return matches(in: source, entries: entries, maxTerms: maxTerms)
    }

    static func matches(
        in source: String,
        entries: [VocabularyEntry],
        maxTerms: Int = defaultMaxTerms
    ) -> [GlossaryMatch] {
        guard !entries.isEmpty, !source.isEmpty else { return [] }
        let tokens = wordTokens(in: source)
        guard !tokens.isEmpty else { return [] }
        let sourceLower = source.lowercased()

        struct Candidate {
            let range: Range<String.Index>
            let charLength: Int
            let termIndex: Int
            let canonicalTerm: String
            let preferredTarget: String?
        }

        // Precompute adjacent 2...4 word n-gram joins (whitespace or single hyphen gap).
        struct NGramJoin {
            let range: Range<String.Index>
            let joinedLower: String
            let isAcronymLike: Bool
        }
        var ngrams: [NGramJoin] = []
        if tokens.count >= 2 {
            for start in 0..<(tokens.count - 1) {
                var joinedLower = tokens[start].lower
                var allShortUpper = isShortUppercaseToken(tokens[start].original)
                let maxEnd = min(tokens.count - 1, start + 3)
                for end in (start + 1)...maxEnd {
                    let gap = source[tokens[end - 1].end..<tokens[end].start]
                    guard isJoinableGap(gap) else { break }
                    joinedLower += tokens[end].lower
                    allShortUpper = allShortUpper && isShortUppercaseToken(tokens[end].original)
                    ngrams.append(NGramJoin(
                        range: tokens[start].start..<tokens[end].end,
                        joinedLower: joinedLower,
                        isAcronymLike: allShortUpper
                    ))
                }
            }
        }

        // Precompute dotted acronym spans like "I.A.S." or "P.R.".
        struct DottedSpan {
            let range: Range<String.Index>
            let lettersLower: String
        }
        var dottedSpans: [DottedSpan] = []
        if tokens.count >= 2 {
            for start in 0..<(tokens.count - 1) {
                guard tokens[start].original.count == 1,
                      tokens[start].original.first?.isLetter == true else { continue }
                var letters = tokens[start].lower
                let maxEnd = min(tokens.count - 1, start + 3)
                for end in (start + 1)...maxEnd {
                    let gap = source[tokens[end - 1].end..<tokens[end].start]
                    guard gap == ".",
                          tokens[end].original.count == 1,
                          tokens[end].original.first?.isLetter == true else { break }
                    letters += tokens[end].lower
                    var spanEnd = tokens[end].end
                    if spanEnd < source.endIndex, source[spanEnd] == "." {
                        spanEnd = source.index(after: spanEnd)
                    }
                    dottedSpans.append(DottedSpan(
                        range: tokens[start].start..<spanEnd,
                        lettersLower: letters
                    ))
                }
            }
        }

        var candidates: [Candidate] = []

        for (termIndex, entry) in entries.enumerated() {
            let term = entry.term
            let preferredTarget = entry.preferredTarget
            let shortAllCaps = isShortAllCapsAcronym(term)
            let termLower = term.lowercased()

            if shortAllCaps {
                // 1a. Exact ALL-CAPS match.
                for range in wholeTermRanges(of: term, in: source) {
                    candidates.append(Candidate(
                        range: range,
                        charLength: source.distance(from: range.lowerBound, to: range.upperBound),
                        termIndex: termIndex,
                        canonicalTerm: term,
                        preferredTarget: preferredTarget
                    ))
                }
                // 1b. Acronym containing digits (e.g., "1JS") matches case-insensitively.
                if term.contains(where: \.isNumber) {
                    for range in wholeTermRanges(of: termLower, in: sourceLower) {
                        if let mapped = mapRange(range, from: sourceLower, to: source) {
                            candidates.append(Candidate(
                                range: mapped,
                                charLength: source.distance(from: mapped.lowerBound, to: mapped.upperBound),
                                termIndex: termIndex,
                                canonicalTerm: term,
                                preferredTarget: preferredTarget
                            ))
                        }
                    }
                } else if term.count >= 3, !commonShortEnglishWords.contains(termLower) {
                    // 1c. Title-case ASR drift (e.g., "Ias" -> "IAS", "Ecs" -> "ECS", "Msal" -> "MSAL")
                    // strictly excluding common short English words.
                    for token in tokens where token.lower == termLower && isTitleCaseToken(token.original) {
                        candidates.append(Candidate(
                            range: token.start..<token.end,
                            charLength: token.original.count,
                            termIndex: termIndex,
                            canonicalTerm: term,
                            preferredTarget: preferredTarget
                        ))
                    }
                }
                // 1d. Dotted form ("I.A.S." -> "IAS", "P.R." -> "PR").
                for span in dottedSpans where span.lettersLower == termLower {
                    candidates.append(Candidate(
                        range: span.range,
                        charLength: source.distance(from: span.range.lowerBound, to: span.range.upperBound),
                        termIndex: termIndex,
                        canonicalTerm: term,
                        preferredTarget: preferredTarget
                    ))
                }
            } else {
                // 2. Non-short-acronym exact + safe inflectional forms (case-insensitive).
                for variant in caseInsensitiveVariants(for: term) {
                    for range in wholeTermRanges(of: variant, in: sourceLower) {
                        if let mapped = mapRange(range, from: sourceLower, to: source) {
                            candidates.append(Candidate(
                                range: mapped,
                                charLength: source.distance(from: mapped.lowerBound, to: mapped.upperBound),
                                termIndex: termIndex,
                                canonicalTerm: term,
                                preferredTarget: preferredTarget
                            ))
                        }
                    }
                }
            }

            // 3. Adjacent 2...4 word n-gram joins ("X Pay" / "X-Pay" -> "XPay", "File Items" -> "FileItem").
            let collapsedTerm = wordTokens(in: term).map(\.lower).joined()
            if collapsedTerm.count >= 3 {
                let allowPluralJoin = !shortAllCaps && collapsedTerm.count >= 4
                for join in ngrams {
                    let matched: Bool
                    if join.joinedLower == collapsedTerm {
                        matched = !shortAllCaps || join.isAcronymLike
                    } else if allowPluralJoin && join.joinedLower == collapsedTerm + "s" {
                        matched = true
                    } else {
                        matched = false
                    }
                    if matched {
                        candidates.append(Candidate(
                            range: join.range,
                            charLength: source.distance(from: join.range.lowerBound, to: join.range.upperBound),
                            termIndex: termIndex,
                            canonicalTerm: term,
                            preferredTarget: preferredTarget
                        ))
                    }
                }
            }
        }

        guard !candidates.isEmpty else { return [] }

        // Longest span wins; ties prefer earlier position, then higher glossary priority.
        candidates.sort { lhs, rhs in
            if lhs.charLength != rhs.charLength { return lhs.charLength > rhs.charLength }
            if lhs.range.lowerBound != rhs.range.lowerBound { return lhs.range.lowerBound < rhs.range.lowerBound }
            return lhs.termIndex < rhs.termIndex
        }

        var selected: [GlossaryMatch] = []
        var distinctTerms: Set<String> = []
        for candidate in candidates {
            if selected.contains(where: { rangesOverlap($0.range, candidate.range) }) {
                continue
            }
            if !distinctTerms.contains(candidate.canonicalTerm) && distinctTerms.count >= maxTerms {
                continue
            }
            distinctTerms.insert(candidate.canonicalTerm)
            selected.append(GlossaryMatch(
                range: candidate.range,
                matchedText: String(source[candidate.range]),
                canonicalTerm: candidate.canonicalTerm,
                preferredTarget: candidate.preferredTarget
            ))
        }

        selected.sort { $0.range.lowerBound < $1.range.lowerBound }
        return selected
    }

    /// Replace matched glossary spans in `source` using `transform(match)` in a single pass.
    static func rewrite(
        _ source: String,
        matches: [GlossaryMatch],
        transform: (GlossaryMatch) -> String
    ) -> String {
        guard !matches.isEmpty else { return source }
        var result = ""
        result.reserveCapacity(source.count + matches.count * 4)
        var cursor = source.startIndex
        for match in matches {
            if cursor < match.range.lowerBound {
                result += source[cursor..<match.range.lowerBound]
            }
            result += transform(match)
            cursor = match.range.upperBound
        }
        if cursor < source.endIndex {
            result += source[cursor..<source.endIndex]
        }
        return result
    }

    static func isShortAllCapsAcronym(_ term: String) -> Bool {
        term.count <= 4
            && term.contains(where: \.isLetter)
            && term == term.uppercased()
            && !term.contains(where: \.isWhitespace)
    }

    static func wordTokens(in text: String) -> [WordToken] {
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

    private static func caseInsensitiveVariants(for term: String) -> [String] {
        let lower = term.lowercased()
        var variants = [lower]
        guard term.count >= 4, let last = lower.last, last.isASCII, last.isLetter else {
            return variants
        }
        // Simple plurals (-s, -es for sibilant endings).
        variants.append(lower + "s")
        if lower.hasSuffix("s") || lower.hasSuffix("x") || lower.hasSuffix("z")
            || lower.hasSuffix("ch") || lower.hasSuffix("sh") {
            variants.append(lower + "es")
        }
        // Verb/gerund inflections for longer single-word terms (e.g., bootstrap -> bootstrapping/bootstrapped).
        if term.count >= 6, !term.contains(where: \.isWhitespace) {
            if last == "e" {
                variants.append(lower + "d")
                variants.append(String(lower.dropLast()) + "ing")
            } else {
                variants.append(lower + "ed")
                variants.append(lower + "ing")
                if shouldDoubleFinalConsonant(lower) {
                    let doubled = lower + String(last)
                    variants.append(doubled + "ed")
                    variants.append(doubled + "ing")
                }
            }
        }
        return variants
    }

    private static func shouldDoubleFinalConsonant(_ lower: String) -> Bool {
        guard lower.count >= 3 else { return false }
        let chars = Array(lower)
        let last = chars[chars.count - 1]
        let prev = chars[chars.count - 2]
        let prev2 = chars[chars.count - 3]
        let vowels: Set<Character> = ["a", "e", "i", "o", "u"]
        guard !vowels.contains(last), last != "w", last != "x", last != "y" else { return false }
        return vowels.contains(prev) && !vowels.contains(prev2)
    }

    private static func isTitleCaseToken(_ token: String) -> Bool {
        guard token.count >= 2, let first = token.first, first.isUppercase else { return false }
        return token.dropFirst().allSatisfy { $0.isLowercase }
    }

    private static func isShortUppercaseToken(_ token: String) -> Bool {
        token.count <= 2 && token == token.uppercased() && token.contains(where: { $0.isLetter || $0.isNumber })
    }

    private static func isJoinableGap(_ gap: Substring) -> Bool {
        guard !gap.isEmpty else { return false }
        return gap == "-" || gap.allSatisfy(\.isWhitespace)
    }

    private static func wholeTermRanges(of needle: String, in haystack: String) -> [Range<String.Index>] {
        guard !needle.isEmpty else { return [] }
        var ranges: [Range<String.Index>] = []
        var searchStart = haystack.startIndex
        while let range = haystack.range(of: needle, range: searchStart..<haystack.endIndex) {
            let leftOK = range.lowerBound == haystack.startIndex
                || !isWordChar(haystack[haystack.index(before: range.lowerBound)])
            let rightOK = range.upperBound == haystack.endIndex
                || !isWordChar(haystack[range.upperBound])
            if leftOK && rightOK {
                ranges.append(range)
            }
            searchStart = range.upperBound
        }
        return ranges
    }

    private static func mapRange(
        _ lowerRange: Range<String.Index>,
        from lower: String,
        to original: String
    ) -> Range<String.Index>? {
        let startOffset = lower.distance(from: lower.startIndex, to: lowerRange.lowerBound)
        let endOffset = lower.distance(from: lower.startIndex, to: lowerRange.upperBound)
        guard startOffset >= 0, endOffset <= original.count, startOffset < endOffset else { return nil }
        let start = original.index(original.startIndex, offsetBy: startOffset)
        let end = original.index(original.startIndex, offsetBy: endOffset)
        return start..<end
    }

    private static func rangesOverlap(_ a: Range<String.Index>, _ b: Range<String.Index>) -> Bool {
        a.lowerBound < b.upperBound && b.lowerBound < a.upperBound
    }

    private static func isWordChar(_ ch: Character) -> Bool {
        ch.isLetter || ch.isNumber
    }

    /// Common 3–4 letter everyday English words that must never trigger Title-case acronym drift.
    private static let commonShortEnglishWords: Set<String> = [
        "add", "ado", "age", "ago", "aid", "aim", "air", "all", "and", "any", "app", "are", "arm", "art", "ask",
        "bad", "bag", "bar", "bat", "bay", "bed", "bet", "big", "bit", "box", "boy", "bug", "bus", "but", "buy",
        "can", "cap", "car", "cat", "cpu", "cup", "cut", "day", "dev", "did", "die", "dig", "doc", "dog", "dot",
        "dry", "due", "ear", "eat", "egg", "end", "era", "eye", "fan", "far", "fat", "fax", "fed", "fee", "few",
        "fig", "fit", "fix", "fly", "fog", "for", "fox", "fun", "gap", "gas", "get", "gig", "god", "got", "gum",
        "gun", "gut", "guy", "gym", "had", "has", "hat", "hay", "her", "hey", "hid", "him", "hip", "his", "hit",
        "hop", "hot", "how", "hub", "hug", "ice", "ill", "ink", "inn", "its", "jam", "jar", "jaw", "jet", "job",
        "jog", "joy", "key", "kid", "kit", "lab", "lap", "law", "lay", "led", "leg", "let", "lid", "lie", "lip",
        "lit", "log", "lot", "low", "mad", "man", "map", "mat", "max", "may", "men", "met", "mid", "min", "mix",
        "mob", "mod", "mom", "mop", "mud", "mug", "nap", "net", "new", "nil", "nod", "non", "nor", "not", "now",
        "nut", "oak", "oar", "odd", "off", "oil", "old", "one", "ops", "opt", "ore", "our", "out", "ova", "owe",
        "owl", "own", "pad", "pal", "pan", "par", "pat", "paw", "pay", "pea", "peg", "pen", "pep", "per", "pet",
        "pie", "pig", "pin", "pit", "pod", "pop", "pot", "pro", "pub", "pun", "pup", "put", "rad", "rag", "ram",
        "ran", "rap", "rat", "raw", "ray", "red", "ref", "rep", "rib", "rid", "rig", "rim", "rip", "rob", "rod",
        "rot", "row", "rub", "rug", "run", "rut", "rye", "sad", "sag", "sap", "sat", "saw", "say", "sea", "see",
        "set", "sew", "she", "shy", "sin", "sip", "sir", "sit", "six", "ski", "sky", "sly", "sob", "sod", "son",
        "sop", "sot", "sow", "soy", "spa", "spy", "sub", "sue", "sum", "sun", "sup", "tab", "tad", "tag", "tan",
        "tap", "tar", "tat", "tax", "tea", "ted", "tee", "ten", "the", "thy", "tic", "tie", "tin", "tip", "toe",
        "tog", "tom", "ton", "too", "top", "tot", "tow", "toy", "try", "tub", "tug", "two", "urn", "use", "van",
        "vat", "vet", "vex", "via", "vie", "vow", "wad", "wag", "wan", "war", "was", "wax", "way", "web", "wed",
        "wee", "wet", "who", "why", "wig", "win", "wit", "woe", "wok", "won", "woo", "wow", "wry", "yak", "yam",
        "yap", "yaw", "yea", "yen", "yep", "yes", "yet", "yew", "yin", "yip", "you", "yow", "zap", "zed", "zee",
        "zen", "zig", "zip", "zit", "zoo",
        "able", "also", "area", "back", "base", "been", "best", "beta", "bill", "both", "call", "came", "card",
        "care", "case", "cell", "chat", "chip", "city", "code", "cold", "come", "copy", "core", "cost", "data",
        "date", "days", "deal", "deep", "demo", "desk", "disk", "docs", "does", "done", "door", "down", "drop",
        "each", "edge", "edit", "else", "even", "ever", "exit", "face", "fact", "fail", "fair", "fall", "fast",
        "feed", "feel", "file", "fill", "find", "fine", "fire", "five", "flag", "flat", "flow", "form", "four",
        "free", "from", "full", "fund", "gain", "game", "gate", "gave", "give", "goal", "goes", "gold", "gone",
        "good", "grid", "grow", "half", "hand", "hard", "hash", "have", "head", "hear", "help", "here", "high",
        "hint", "hold", "home", "hook", "hope", "host", "hour", "huge", "icon", "idea", "info", "init", "into",
        "item", "join", "jump", "just", "keep", "kind", "knew", "know", "land", "lane", "last", "late", "lead",
        "left", "less", "life", "like", "line", "link", "list", "live", "load", "lock", "logs", "long", "look",
        "loop", "loss", "lost", "lots", "love", "made", "mail", "main", "make", "many", "mark", "mask", "mass",
        "math", "mean", "meet", "menu", "mesh", "meta", "mild", "mind", "mine", "miss", "mock", "mode", "more",
        "most", "move", "much", "must", "name", "near", "need", "next", "nice", "node", "none", "norm", "note",
        "null", "once", "only", "onto", "open", "over", "pack", "page", "paid", "pair", "pane", "part", "pass",
        "past", "path", "peak", "peer", "pick", "ping", "pipe", "plan", "play", "plot", "plug", "plus", "poll",
        "pool", "port", "post", "pull", "pure", "push", "quit", "race", "rank", "rate", "read", "real", "repo",
        "rest", "rich", "ring", "risk", "road", "role", "roll", "room", "root", "rule", "runs", "safe", "said",
        "sale", "same", "save", "scan", "seed", "seek", "seem", "seen", "self", "send", "sent", "sets", "ship",
        "shop", "show", "shut", "side", "sign", "site", "size", "skip", "slot", "slow", "snap", "soft", "solo",
        "some", "soon", "sort", "span", "spec", "spin", "spot", "star", "stat", "stay", "step", "stop", "such",
        "suit", "sure", "swap", "sync", "tabs", "tags", "tail", "take", "talk", "task", "team", "tell", "temp",
        "term", "test", "text", "than", "that", "them", "then", "they", "thin", "this", "tier", "tile", "time",
        "told", "tone", "took", "tool", "tops", "tour", "tree", "trim", "trip", "true", "tune", "turn", "type",
        "unit", "upon", "used", "user", "uses", "vast", "verb", "very", "view", "void", "vote", "wait", "walk",
        "wall", "want", "warm", "warn", "wash", "wave", "ways", "weak", "wear", "week", "well", "went", "were",
        "west", "what", "when", "whom", "wide", "wife", "wild", "will", "wind", "wire", "wise", "wish", "with",
        "word", "work", "wrap", "yard", "yeah", "year", "your", "zero", "zone",
    ]
}
