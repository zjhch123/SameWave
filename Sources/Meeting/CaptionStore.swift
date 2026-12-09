import Foundation
import Observation

/// Holds the active meeting's live transcript sections and acoustic paragraph layout
/// for both the main stage (`CaptionsView`) and the floating subtitle window.
@MainActor
@Observable
final class CaptionStore {
    private(set) var sections: [Section] = []
    private(set) var segmentTimes: [Int: SegmentTime] = [:]
    private(set) var paragraphLayout = CaptionParagraphLayout()
    private(set) var boardVersion: UInt64 = 0
    private(set) var nextSectionID: Int = 0
    private var sectionIndexByID: [Int: Int] = [:]
    var paragraphConfig = AcousticParagraphConfig() {
        didSet {
            if oldValue != paragraphConfig {
                paragraphLayout.update(sections: sections, segmentTimes: segmentTimes, config: paragraphConfig)
            }
        }
    }

    var hasContent: Bool { !sections.isEmpty }

    func section(id: Int) -> Section? {
        guard let index = sectionIndexByID[id], sections.indices.contains(index) else { return nil }
        return sections[index]
    }

    /// Apply a throttled snapshot published by `TranslationScheduler`.
    func applyBoardSnapshot(_ snapshot: SubtitleBoardSnapshot) {
        segmentTimes = snapshot.segmentTimes
        var lastSIDBySegment: [Int: Int] = [:]
        for sentence in snapshot.sentences {
            if let segID = sentence.segmentID {
                lastSIDBySegment[segID] = sentence.sid
            }
        }
        let converted = snapshot.sentences.map { sentence in
            let isLast = sentence.segmentID.map { lastSIDBySegment[$0] == sentence.sid } ?? true
            return sentence.toSection(segmentTimes: snapshot.segmentTimes, isLastInSegment: isLast)
        }
        sections = converted
        rebuildIndex()
        boardVersion = snapshot.version
        if let maxID = converted.map(\.id).max() {
            nextSectionID = max(nextSectionID, maxID + 1)
        }
        paragraphLayout.update(sections: sections, segmentTimes: segmentTimes, config: paragraphConfig)
    }

    /// Direct upsert helper for tests and deterministic UI previews.
    func upsert(_ section: Section) {
        if let idx = sectionIndexByID[section.id] {
            sections[idx] = section
        } else {
            sections.append(section)
            sections.sort { lhs, rhs in
                if let a = lhs.startOffsetSec, let b = rhs.startOffsetSec, a != b {
                    return a < b
                }
                return lhs.id < rhs.id
            }
            rebuildIndex()
        }
        segmentTimes = SegmentTime.index(from: sections)
        nextSectionID = max(nextSectionID, section.id + 1)
        boardVersion &+= 1
        paragraphLayout.update(sections: sections, segmentTimes: segmentTimes, config: paragraphConfig)
    }

    func clear() {
        sections.removeAll()
        segmentTimes.removeAll()
        sectionIndexByID.removeAll()
        paragraphLayout = CaptionParagraphLayout()
        boardVersion &+= 1
        nextSectionID = 0
    }

    /// Rebuild the transcript from a persisted meeting so a resumed / recovered
    /// session keeps its original `sectionId`s, speaker labels, segment IDs, and acoustic offsets.
    func restore(
        sections restored: [(
            id: Int,
            speaker: Speaker,
            source: String,
            target: String,
            startedAt: Date,
            segmentID: Int?,
            startOffsetSec: Double?,
            endOffsetSec: Double?
        )],
        translateToChinese: Bool = true
    ) {
        sections.removeAll()
        segmentTimes.removeAll()
        sectionIndexByID.removeAll()
        paragraphLayout = CaptionParagraphLayout()
        var maxId = -1
        for r in restored {
            var s = Section(id: r.id, speaker: r.speaker)
            s.segmentID = r.segmentID
            s.startOffsetSec = r.startOffsetSec
            s.endOffsetSec = r.endOffsetSec
            s.contentState = .sealed
            s.translationState = (!translateToChinese || !r.target.trimmed.isEmpty) ? .done : .failed
            let src = r.source.trimmed
            if !src.isEmpty { s.committedSource = [src] }
            s.committedTarget = r.target
            s.targetText = r.target
            s.startedAt = r.startedAt
            sections.append(s)
            maxId = max(maxId, r.id)
        }
        segmentTimes = SegmentTime.index(from: sections)
        rebuildIndex()
        nextSectionID = maxId + 1
        boardVersion &+= 1
        paragraphLayout.update(sections: sections, segmentTimes: segmentTimes, config: paragraphConfig)
    }

    private func rebuildIndex() {
        sectionIndexByID.removeAll(keepingCapacity: true)
        for (idx, sec) in sections.enumerated() {
            sectionIndexByID[sec.id] = idx
        }
    }
}
