import Foundation
import SwiftUI

/// Pure helper shared by `CaptionsView` and `FloatingSubtitleView` for continuous paragraph spans.
/// Concatenates character-level Chinese `stable + unstable` directly within a sentence (never
/// inserting a space inside a split English word/acronym/number), while inserting inter-sentence
/// separators only at sentence boundaries.
enum SubtitleParagraphText {
    static func hasVisibleEnglish(section: Section, preferRefined: Bool) -> Bool {
        if preferRefined, section.contentState == .sealed, let refined = section.refinedSource {
            return !TranscriptText.singleLine(refined).isEmpty
        }
        return !TranscriptText.singleLine(section.committedSourceText).isEmpty
            || !TranscriptText.singleLine(section.interimSource).isEmpty
    }

    static func hasVisibleChinese(section: Section, preferRefined: Bool) -> Bool {
        if preferRefined, section.contentState == .sealed, let refined = section.refinedTarget {
            return !TranscriptText.singleLine(refined).isEmpty
        }
        return !TranscriptText.singleLine(section.committedTarget).isEmpty
            || !TranscriptText.singleLine(section.pendingTarget).isEmpty
            || !TranscriptText.singleLine(section.targetText).isEmpty
    }

    static func hasVisibleContent(
        sections: [Section],
        showEnglish: Bool,
        showChinese: Bool,
        preferRefined: Bool
    ) -> Bool {
        let hasEnglish = showEnglish && sections.contains {
            hasVisibleEnglish(section: $0, preferRefined: preferRefined)
        }
        let hasChinese = showChinese && sections.contains {
            hasVisibleChinese(section: $0, preferRefined: preferRefined)
        }
        return hasEnglish || hasChinese
    }

    static func appendEnglish(
        section: Section,
        committedColor: Color,
        tentativeColor: Color,
        preferRefined: Bool = false,
        into result: inout AttributedString,
        previous: inout String
    ) {
        if preferRefined, section.contentState == .sealed, let refined = section.refinedSource {
            let clean = TranscriptText.singleLine(refined)
            guard !clean.isEmpty else { return }
            var span = AttributedString(TranscriptText.separator(between: previous, and: clean) + clean)
            span.foregroundColor = committedColor
            result.append(span)
            previous = clean
            return
        }
        let committed = TranscriptText.singleLine(section.committedSourceText)
        let tentative = TranscriptText.singleLine(section.interimSource)
        if !committed.isEmpty {
            var span = AttributedString(TranscriptText.separator(between: previous, and: committed) + committed)
            span.foregroundColor = committedColor
            result.append(span)
            previous = committed
        }
        if !tentative.isEmpty {
            var span = AttributedString(TranscriptText.separator(between: previous, and: tentative) + tentative)
            span.foregroundColor = tentativeColor
            result.append(span)
            previous = tentative
        }
    }

    static func appendChinese(
        section: Section,
        stableColor: Color,
        unstableColor: Color,
        preferRefined: Bool = false,
        into result: inout AttributedString,
        previous: inout String
    ) {
        if preferRefined, section.contentState == .sealed, let refined = section.refinedTarget {
            let clean = TranscriptText.singleLine(refined)
            guard !clean.isEmpty else { return }
            var span = AttributedString(TranscriptText.separator(between: previous, and: clean) + clean)
            span.foregroundColor = stableColor
            result.append(span)
            previous = clean
            return
        }
        let rawStable = section.committedTarget.isEmpty && section.pendingTarget.isEmpty
            ? TranscriptText.singleLine(section.targetText)
            : TranscriptText.stripNewlines(section.committedTarget)
        let rawUnstable = TranscriptText.stripNewlines(section.pendingTarget)
        let stable = rawStable.trimmed.isEmpty ? "" : rawStable
        let unstable = rawUnstable.trimmed.isEmpty ? "" : rawUnstable
        guard !stable.isEmpty || !unstable.isEmpty else { return }

        let firstPart = !stable.isEmpty ? stable : unstable
        let interSentenceSeparator = TranscriptText.separator(between: previous, and: firstPart)
        if !stable.isEmpty {
            var span = AttributedString(interSentenceSeparator + stable)
            span.foregroundColor = stableColor
            result.append(span)
        }
        if !unstable.isEmpty {
            let prefix = stable.isEmpty ? interSentenceSeparator : ""
            var span = AttributedString(prefix + unstable)
            span.foregroundColor = unstableColor
            result.append(span)
        }
        previous = stable + unstable
    }
}

enum TranscriptText {
    static func containsChinese(_ text: String) -> Bool {
        text.unicodeScalars.contains { (0x3400...0x9FFF).contains($0.value) }
    }

    static func separator(between left: String, and right: String) -> String {
        guard let last = left.last, let first = right.first else { return "" }
        if last.isWhitespace || first.isWhitespace { return "" }
        if ".,!?;:，。！？；：、)]}）】》”’".contains(first)
            || "([{（【《“‘".contains(last) { return "" }
        if containsChinese(String(last)) || containsChinese(String(first))
            || "，。！？；：、".contains(last) { return "" }
        return " "
    }

    static func join(_ fragments: [String]) -> String {
        fragments.map(\.trimmed).filter { !$0.isEmpty }.reduce("") { result, fragment in
            result + separator(between: result, and: fragment) + fragment
        }
    }

    /// Collapse any embedded line breaks into a single trimmed caption line.
    static func singleLine(_ text: String) -> String {
        if !text.contains(where: \.isNewline) {
            return text.trimmed
        }
        return join(text.split(whereSeparator: \.isNewline).map(String.init))
    }

    /// Remove embedded line breaks while preserving non-newline boundary spaces
    /// needed between adjacent `stable` and `unstable` incremental spans.
    static func stripNewlines(_ text: String) -> String {
        if !text.contains(where: \.isNewline) {
            return text
        }
        return text.split(omittingEmptySubsequences: true, whereSeparator: \.isNewline)
            .map(String.init)
            .reduce("") { result, fragment in
                result + separator(between: result, and: fragment) + fragment
            }
    }
}

struct CaptionParagraph: Identifiable, Equatable, Sendable {
    let id: Int
    var speaker: Speaker
    var sectionIDs: [Int]
}

/// Groups consecutive sentences into acoustic paragraphs:
/// - Across physical channels (`.mine` <-> `.remote`), always start a new paragraph.
/// - Within remote audio (`.remote` -> `.remote`), start a new paragraph ONLY when:
///   1. `config.splitOnSpeaker` is true AND both previous and current have non-nil confirmed speaker
///      labels that differ (`Some(a) != Some(b)` — unassigned `nil` remote speech never causes a split), OR
///   2. `prev.segmentID != curr.segmentID` and the segment acoustic silence gap `currStart - prevEnd >= config.pauseSeconds`.
/// - When a remote paragraph starts unassigned (`nil`) and a subsequent sentence has a confirmed label,
///   the paragraph adopts that label.
/// Recomputed directly from ordered sentences on every update (no frozen stale membership, no char-count splits).
struct CaptionParagraphLayout: Equatable, Sendable {
    private(set) var paragraphs: [CaptionParagraph] = []

    mutating func update(
        sections: [Section],
        segmentTimes: [Int: SegmentTime] = [:],
        config: AcousticParagraphConfig = AcousticParagraphConfig()
    ) {
        var out: [CaptionParagraph] = []
        var previous: Section?

        for section in sections {
            guard !section.sourceText.trimmed.isEmpty || !section.targetText.trimmed.isEmpty else { continue }
            let startsNewParagraph: Bool
            if let prev = previous {
                let channelChanged = prev.speaker.isMine != section.speaker.isMine
                let remoteSpeakerChanged: Bool
                if !channelChanged && config.splitOnSpeaker && !section.speaker.isMine {
                    let prevLabel = prev.speaker.remoteLabel ?? out.last?.speaker.remoteLabel
                    let currLabel = section.speaker.remoteLabel
                    if let prevLabel, let currLabel, prevLabel != currLabel {
                        remoteSpeakerChanged = true
                    } else {
                        remoteSpeakerChanged = false
                    }
                } else {
                    remoteSpeakerChanged = false
                }

                let longPause: Bool
                if let prevSeg = prev.segmentID, let currSeg = section.segmentID {
                    if prevSeg != currSeg {
                        let prevEnd = segmentTimes[prevSeg]?.endSeconds ?? prev.endOffsetSec
                        let currStart = segmentTimes[currSeg]?.startSeconds ?? section.startOffsetSec
                        if let prevEnd, let currStart {
                            longPause = (currStart - prevEnd) >= config.pauseSeconds
                        } else {
                            longPause = false
                        }
                    } else {
                        longPause = false
                    }
                } else if let prevEnd = prev.endOffsetSec, let currStart = section.startOffsetSec {
                    longPause = (currStart - prevEnd) >= config.pauseSeconds
                } else {
                    // Legacy saved lines written before acoustic offsets were persisted.
                    longPause = section.startedAt.timeIntervalSince(prev.startedAt) >= max(20.0, config.pauseSeconds * 10)
                }

                startsNewParagraph = channelChanged || remoteSpeakerChanged || longPause
            } else {
                startsNewParagraph = true
            }

            if startsNewParagraph {
                out.append(CaptionParagraph(id: section.id, speaker: section.speaker, sectionIDs: [section.id]))
            } else {
                out[out.count - 1].sectionIDs.append(section.id)
                if out[out.count - 1].speaker == .remote, section.speaker.remoteLabel != nil {
                    out[out.count - 1].speaker = section.speaker
                }
            }
            previous = section
        }

        paragraphs = out
    }
}
