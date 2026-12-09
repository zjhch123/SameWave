import Foundation

/// LocalAgreement-n policy: commits the longest prefix agreed upon by the last `n` hypotheses.
/// Committed tokens are append-only and never revoked.
struct LocalAgreement<Element: Equatable & Sendable, Key: Equatable>: Sendable {
    let agreementN: Int
    private let keyTransform: @Sendable (Element) -> Key
    private var history: [[Element]] = []
    private(set) var committed: [Element] = []

    init(agreementN: Int = 2, key: @escaping @Sendable (Element) -> Key) {
        precondition(agreementN >= 1, "agreementN must be >= 1")
        self.agreementN = agreementN
        self.keyTransform = key
    }

    /// Tokens in `hypothesis` beyond the committed prefix.
    func tentative(from hypothesis: [Element]) -> [Element] {
        guard hypothesis.count > committed.count else { return [] }
        return Array(hypothesis[committed.count...])
    }

    /// Feed a full hypothesis and return only the tokens newly committed by this call.
    @discardableResult
    mutating func update(_ hypothesis: [Element]) -> [Element] {
        history.append(hypothesis)
        if history.count > agreementN {
            history.removeFirst()
        }
        guard history.count == agreementN else { return [] }

        let first = history[0]
        var agreed = first.count
        for other in history.dropFirst() {
            agreed = min(agreed, TextSegmentation.commonPrefixLength(first, other, key: keyTransform))
        }
        // The latest hypothesis must still agree with what is already committed.
        if TextSegmentation.commonPrefixLength(committed, hypothesis, key: keyTransform) < committed.count {
            return []
        }
        guard agreed > committed.count else { return [] }
        let newlyCommitted = Array(hypothesis[committed.count..<agreed])
        committed.append(contentsOf: newlyCommitted)
        return newlyCommitted
    }

    mutating func reset() {
        history.removeAll()
        committed.removeAll()
    }
}

extension LocalAgreement where Key == Element {
    init(agreementN: Int = 2) {
        self.init(agreementN: agreementN, key: { $0 })
    }
}

/// Turns raw, revisable offline ASR hypotheses into monotonically growing committed words
/// plus a tentative tail using LocalAgreement-n over character-aligned tails.
struct HypothesisStabilizer: Sendable {
    let agreementN: Int
    private(set) var committed: [String] = []
    private var tails: [[String]] = []
    private var lastEmitted: (committed: String, tentative: String)?

    init(agreementN: Int = 2) {
        precondition(agreementN >= 1, "agreementN must be >= 1")
        self.agreementN = agreementN
    }

    /// Feed a hypothesis and return `(committed, tentative)` when visible text changed, or `nil`.
    /// When `allowCommit == false`, only tentative text refreshes while the committed prefix stays fixed.
    mutating func update(_ hypothesis: String, allowCommit: Bool) -> (committed: String, tentative: String)? {
        var tail = TextSegmentation.alignTail(
            committed: committed,
            hypothesis: TextSegmentation.splitWords(hypothesis)
        )
        tails.append(tail)
        if tails.count > agreementN {
            tails.removeFirst()
        }
        if allowCommit && tails.count == agreementN, let newest = tails.last {
            var agreed = newest.count
            for other in tails.dropLast() {
                agreed = min(
                    agreed,
                    TextSegmentation.commonPrefixLength(other, newest, key: TextSegmentation.normalizeWord)
                )
            }
            // Hold back the trailing final word until a subsequent word arrives so unfinished
            // hypotheses do not commit guessed terminal punctuation (e.g., "Phoebe.").
            let commitCount = agreed == tail.count ? agreed - 1 : agreed
            if commitCount > 0 {
                committed.append(contentsOf: tail[..<commitCount])
                for index in tails.indices {
                    tails[index].removeFirst(min(commitCount, tails[index].count))
                }
                tail.removeFirst(commitCount)
            }
        }
        let result = (
            committed: TextSegmentation.joinWords(committed),
            tentative: TextSegmentation.joinWords(tail)
        )
        if let last = lastEmitted, last.committed == result.committed && last.tentative == result.tentative {
            return nil
        }
        lastEmitted = result
        return result
    }

    /// Produce final segment text starting with already-committed words, then reset for the next segment.
    mutating func finalize(_ hypothesis: String) -> String {
        var words = committed
        words.append(contentsOf: TextSegmentation.alignTail(
            committed: committed,
            hypothesis: TextSegmentation.splitWords(hypothesis)
        ))
        reset()
        return TextSegmentation.joinWords(words)
    }

    mutating func reset() {
        committed.removeAll()
        tails.removeAll()
        lastEmitted = nil
    }
}
