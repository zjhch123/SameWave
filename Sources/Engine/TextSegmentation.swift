import Foundation

/// Text segmentation, word normalization, and character-level tail alignment helpers
/// shared by the ASR stabilizer, sentence tracker, and translation scheduler.
enum TextSegmentation {
    /// Abbreviations that end with a period but normally do not terminate a sentence.
    static let abbreviations: Set<String> = [
        "mr.", "mrs.", "ms.", "dr.", "prof.", "sr.", "jr.", "st.", "vs.", "etc.", "e.g.", "i.e.",
        "u.s.", "u.k.", "no.", "fig.", "approx.", "dept.", "inc.", "ltd.", "co.", "jan.", "feb.",
        "mar.", "apr.", "jun.", "jul.", "aug.", "sep.", "sept.", "oct.", "nov.", "dec.", "mt.",
        "a.m.", "p.m.",
    ]

    /// Words that typically open a new clause; preferred split points for long unpunctuated turns.
    static let clauseOpeners: Set<String> = [
        "and", "but", "so", "because", "which", "that", "when", "while", "although", "though", "if",
        "or", "where", "who", "whereas", "since", "unless", "then",
    ]

    private static let trailingClosers: Set<Character> = [
        "\"", "'", "\u{201D}", "\u{2019}", ")", "]", "}",
    ]

    /// Whitespace tokenization that keeps punctuation attached to each word.
    static func splitWords(_ text: String) -> [String] {
        text.split(whereSeparator: \.isWhitespace).map(String.init)
    }

    static func joinWords(_ words: [String]) -> String {
        words.joined(separator: " ")
    }

    static func joinWords(_ words: ArraySlice<String>) -> String {
        words.joined(separator: " ")
    }

    /// Case- and punctuation-insensitive form used to compare ASR hypotheses.
    static func normalizeWord(_ word: String) -> String {
        var result = ""
        result.reserveCapacity(word.count)
        for scalar in word.lowercased().unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) || scalar == "_" || scalar == "'" {
                result.unicodeScalars.append(scalar)
            }
        }
        return result
    }

    static func commonPrefixLength<T, K: Equatable>(
        _ a: [T],
        _ b: [T],
        key: (T) -> K
    ) -> Int {
        let count = min(a.count, b.count)
        var i = 0
        while i < count && key(a[i]) == key(b[i]) {
            i += 1
        }
        return i
    }

    private static func stripClosers(_ word: String) -> Substring {
        var slice = word[...]
        while let last = slice.last, trailingClosers.contains(last) {
            slice = slice.dropLast()
        }
        return slice
    }

    /// True if `word` (with attached punctuation) terminates an English sentence.
    static func isSentenceEndWord(_ word: String) -> Bool {
        let core = stripClosers(word)
        guard let last = core.last else { return false }
        if last == "?" || last == "!" { return true }
        if core.hasSuffix("...") { return true }
        if last != "." { return false }
        if abbreviations.contains(core.lowercased()) { return false }
        // Single-letter initials such as "J." in "J. Smith".
        if core.count == 2, let first = core.first, first.isLetter, first.isUppercase {
            return false
        }
        return true
    }

    /// True if a clause boundary follows `word` (comma, semicolon, colon, dash, or sentence end).
    static func isClauseEndWord(_ word: String) -> Bool {
        let core = stripClosers(word)
        guard let last = core.last else { return false }
        if last == "," || last == ";" || last == ":" || last == "\u{2014}" || core.hasSuffix("--") {
            return true
        }
        return isSentenceEndWord(word)
    }

    /// Choose a cut count `k` (`1 <= k <= maxWords`) so `words[..<k]` becomes its own sentence.
    static func bestSplitPoint(_ words: [String], maxWords: Int) -> Int {
        bestSplitPoint(words[...], maxWords: maxWords)
    }

    static func bestSplitPoint(_ words: ArraySlice<String>, maxWords: Int) -> Int {
        if words.count <= maxWords { return words.count }
        let base = words.startIndex
        let minK = max(1, maxWords / 3)
        for k in stride(from: maxWords, through: minK, by: -1) {
            if isClauseEndWord(words[base + k - 1]) {
                return k
            }
        }
        if maxWords > minK {
            for k in stride(from: maxWords - 1, through: minK, by: -1) {
                if clauseOpeners.contains(normalizeWord(words[base + k])) {
                    return k
                }
            }
        }
        return maxWords
    }

    static func isCJK(_ character: Character) -> Bool {
        character.unicodeScalars.contains { scalar in
            let c = scalar.value
            return (0x4E00...0x9FFF).contains(c)
                || (0x3400...0x4DBF).contains(c)
                || (0x20000...0x2A6DF).contains(c)
                || (0xF900...0xFAFF).contains(c)
        }
    }

    // MARK: - Character-level matching blocks & tail alignment (difflib autojunk=False)

    struct BlockMatch: Equatable, Comparable, Sendable {
        let a: Int
        let b: Int
        let size: Int

        static func < (lhs: BlockMatch, rhs: BlockMatch) -> Bool {
            if lhs.a != rhs.a { return lhs.a < rhs.a }
            if lhs.b != rhs.b { return lhs.b < rhs.b }
            return lhs.size < rhs.size
        }
    }

    private static func findLongestMatch(
        a: [Character],
        b: [Character],
        b2j: [Character: [Int]],
        alo: Int,
        ahi: Int,
        blo: Int,
        bhi: Int
    ) -> BlockMatch {
        var bestI = alo
        var bestJ = blo
        var bestSize = 0
        var j2len: [Int: Int] = [:]

        for i in alo..<ahi {
            var newJ2Len: [Int: Int] = [:]
            if let js = b2j[a[i]] {
                for j in js {
                    if j < blo { continue }
                    if j >= bhi { break }
                    let k = (j > 0 ? (j2len[j - 1] ?? 0) : 0) + 1
                    newJ2Len[j] = k
                    if k > bestSize {
                        bestI = i + 1 - k
                        bestJ = j + 1 - k
                        bestSize = k
                    }
                }
            }
            j2len = newJ2Len
        }

        while bestI > alo && bestJ > blo && a[bestI - 1] == b[bestJ - 1] {
            bestI -= 1
            bestJ -= 1
            bestSize += 1
        }
        while bestI + bestSize < ahi && bestJ + bestSize < bhi && a[bestI + bestSize] == b[bestJ + bestSize] {
            bestSize += 1
        }
        return BlockMatch(a: bestI, b: bestJ, size: bestSize)
    }

    /// Matching blocks sorted, adjacent blocks merged, ending with the `(a.count, b.count, 0)` sentinel.
    static func matchingBlocks(_ a: [Character], _ b: [Character]) -> [BlockMatch] {
        var b2j: [Character: [Int]] = [:]
        for (j, ch) in b.enumerated() {
            b2j[ch, default: []].append(j)
        }
        let la = a.count
        let lb = b.count
        var queue: [(Int, Int, Int, Int)] = [(0, la, 0, lb)]
        var blocks: [BlockMatch] = []
        while let (alo, ahi, blo, bhi) = queue.popLast() {
            let match = findLongestMatch(a: a, b: b, b2j: b2j, alo: alo, ahi: ahi, blo: blo, bhi: bhi)
            if match.size > 0 {
                blocks.append(match)
                if alo < match.a && blo < match.b {
                    queue.append((alo, match.a, blo, match.b))
                }
                if match.a + match.size < ahi && match.b + match.size < bhi {
                    queue.append((match.a + match.size, ahi, match.b + match.size, bhi))
                }
            }
        }
        blocks.sort()
        var output: [BlockMatch] = []
        var i1 = 0
        var j1 = 0
        var k1 = 0
        for m in blocks {
            if i1 + k1 == m.a && j1 + k1 == m.b {
                k1 += m.size
            } else {
                if k1 > 0 {
                    output.append(BlockMatch(a: i1, b: j1, size: k1))
                }
                i1 = m.a
                j1 = m.b
                k1 = m.size
            }
        }
        if k1 > 0 {
            output.append(BlockMatch(a: i1, b: j1, size: k1))
        }
        output.append(BlockMatch(a: la, b: lb, size: 0))
        return output
    }

    private static func charsOf(_ words: [String]) -> (chars: [Character], starts: [Int]) {
        var starts: [Int] = []
        starts.reserveCapacity(words.count)
        var chars: [Character] = []
        for word in words {
            starts.append(chars.count)
            chars.append(contentsOf: normalizeWord(word))
        }
        return (chars, starts)
    }

    /// Words of `hypothesis` that come after the text in `committed`.
    /// Offline models re-decoding a growing buffer revise earlier words too ("anymore" -> "any more"),
    /// so we locate the end of `committed` via character-level alignment.
    static func alignTail(committed: [String], hypothesis: [String]) -> [String] {
        if committed.isEmpty { return hypothesis }
        let (ca, _) = charsOf(committed)
        let (hb, starts) = charsOf(hypothesis)
        if ca.isEmpty { return hypothesis }
        if hb.isEmpty { return [] }
        let blocks = matchingBlocks(ca, hb).filter { $0.size >= 2 }
        guard var last = blocks.first else {
            return committed.count < hypothesis.count ? Array(hypothesis[committed.count...]) : []
        }
        for match in blocks.dropFirst() where match.a + match.size > last.a + last.size {
            last = match
        }
        let end = min(last.b + last.size + (ca.count - (last.a + last.size)), hb.count)
        for (index, start) in starts.enumerated() where start >= end {
            return Array(hypothesis[index...])
        }
        return []
    }
}
