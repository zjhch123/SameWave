import Foundation
import os

/// Sentence-level events produced from stabilized ASR updates.
enum SentenceEvent: Equatable, Sendable {
    case progress(
        sid: Int,
        committed: String,
        tentative: String,
        segmentID: Int,
        startSeconds: Double,
        endSeconds: Double
    )
    case final(
        sid: Int,
        text: String,
        segmentID: Int,
        startSeconds: Double,
        endSeconds: Double
    )
    /// Emitted when an open tentative row finalizes with empty ASR text so the board removes it.
    case retract(sid: Int, segmentID: Int)

    var sid: Int {
        switch self {
        case .progress(let sid, _, _, _, _, _),
             .final(let sid, _, _, _, _),
             .retract(let sid, _):
            sid
        }
    }

    var segmentID: Int {
        switch self {
        case .progress(_, _, _, let seg, _, _),
             .final(_, _, let seg, _, _),
             .retract(_, let seg):
            seg
        }
    }
}

/// Thread-safe monotonic sentence ID allocator shared across dual channels (system audio + mic)
/// so their `sid`s never collide.
final class SentenceIDAllocator: Sendable {
    private let state: OSAllocatedUnfairLock<Int>

    init(startingAt initial: Int = 0) {
        self.state = OSAllocatedUnfairLock(initialState: initial)
    }

    func allocate() -> Int {
        state.withLock { nextID in
            let id = nextID
            nextID += 1
            return id
        }
    }
}

/// Cuts committed ASR words into sentences (the unit of translation and display).
///
/// A sentence closes when:
/// 1. A committed word ends with sentence punctuation (`. ? !`) AND either another committed
///    word follows it OR the ASR segment closes (`isFinal == true`),
/// 2. Committed words exceed `maxWords` (cut cleanly at a clause boundary), or
/// 3. The ASR segment closes.
struct SentenceTracker: Sendable {
    let maxWords: Int
    private let allocator: SentenceIDAllocator
    private var currentSID: Int?
    private var currentSentenceStartSeconds: Double?
    private var segmentID: Int?
    private var consumedWords = 0
    private var lastProgressKey: (sid: Int, committed: String, tentative: String)?

    init(maxWords: Int = 40, startingSID: Int = 0) {
        self.maxWords = max(1, maxWords)
        self.allocator = SentenceIDAllocator(startingAt: startingSID)
    }

    init(maxWords: Int = 40, allocator: SentenceIDAllocator) {
        self.maxWords = max(1, maxWords)
        self.allocator = allocator
    }

    mutating func update(_ update: ASRUpdate) -> [SentenceEvent] {
        var events: [SentenceEvent] = []
        if let prevSegment = segmentID, update.segmentID != prevSegment {
            consumedWords = 0
            lastProgressKey = nil
            currentSID = nil
            currentSentenceStartSeconds = nil
        }
        segmentID = update.segmentID

        let committedWords = TextSegmentation.splitWords(update.committed)
        var pending: ArraySlice<String> = consumedWords < committedWords.count
            ? committedWords[consumedWords...]
            : []

        while !pending.isEmpty {
            var cut = 0
            let limit = update.isFinal ? pending.count : pending.count - 1
            let scanLimit = min(limit, maxWords)
            if scanLimit > 0 {
                let base = pending.startIndex
                for i in 0..<scanLimit {
                    if TextSegmentation.isSentenceEndWord(pending[base + i]) {
                        cut = i + 1
                        break
                    }
                }
            }
            if cut == 0 && pending.count > maxWords {
                cut = TextSegmentation.bestSplitPoint(pending, maxWords: maxWords)
            }
            if cut == 0 { break }

            let sid = currentSID ?? allocator.allocate()
            let sentenceStart = currentSentenceStartSeconds
                ?? (consumedWords == 0 ? update.startSeconds : update.endSeconds)
            let endIdx = pending.startIndex + cut
            let text = TextSegmentation.joinWords(pending[..<endIdx])
            events.append(.final(
                sid: sid,
                text: text,
                segmentID: update.segmentID,
                startSeconds: sentenceStart,
                endSeconds: update.endSeconds
            ))
            currentSID = nil
            currentSentenceStartSeconds = nil
            lastProgressKey = nil
            consumedWords += cut
            pending = pending[endIdx...]
        }

        if update.isFinal {
            if !pending.isEmpty {
                let sid = currentSID ?? allocator.allocate()
                let sentenceStart = currentSentenceStartSeconds
                    ?? (consumedWords == 0 ? update.startSeconds : update.endSeconds)
                events.append(.final(
                    sid: sid,
                    text: TextSegmentation.joinWords(pending),
                    segmentID: update.segmentID,
                    startSeconds: sentenceStart,
                    endSeconds: update.endSeconds
                ))
            } else if let orphanSID = currentSID {
                events.append(.retract(sid: orphanSID, segmentID: update.segmentID))
            }
            currentSID = nil
            currentSentenceStartSeconds = nil
            consumedWords = 0
            segmentID = nil
            lastProgressKey = nil
            return events
        }

        let committedText = TextSegmentation.joinWords(pending)
        let tentativeText = update.tentative
        guard !committedText.isEmpty || !tentativeText.isEmpty else { return events }

        let sid: Int
        if let existing = currentSID {
            sid = existing
        } else {
            let fresh = allocator.allocate()
            currentSID = fresh
            currentSentenceStartSeconds = consumedWords == 0 ? update.startSeconds : update.endSeconds
            sid = fresh
        }
        let sentenceStart = currentSentenceStartSeconds ?? update.startSeconds

        if let prev = lastProgressKey,
           prev.sid == sid && prev.committed == committedText && prev.tentative == tentativeText {
            return events
        }
        lastProgressKey = (sid, committedText, tentativeText)
        events.append(.progress(
            sid: sid,
            committed: committedText,
            tentative: tentativeText,
            segmentID: update.segmentID,
            startSeconds: sentenceStart,
            endSeconds: update.endSeconds
        ))
        return events
    }
}
