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
    /// Snapshot of `sourceText` when each section's live rolling refinement was applied,
    /// so a subsequent Pass-2 rewrite drops stale Pass-1 refinement instead of masking it.
    private var refinedSourceOriginals: [Int: String] = [:]
    var paragraphConfig = AcousticParagraphConfig() {
        didSet {
            if oldValue != paragraphConfig {
                paragraphLayout.update(sections: sections, segmentTimes: segmentTimes, config: paragraphConfig)
            }
        }
    }

    var hasContent: Bool { !sections.isEmpty }
    var hasRefinedSections: Bool { sections.contains(where: \.hasRefinement) }

    func section(id: Int) -> Section? {
        guard let index = sectionIndexByID[id], sections.indices.contains(index) else { return nil }
        return sections[index]
    }

    /// Apply a throttled snapshot published by `TranslationScheduler`, preserving additive
    /// live rolling refinement fields ONLY when the sealed section's `sourceText` is unchanged.
    func applyBoardSnapshot(_ snapshot: SubtitleBoardSnapshot) {
        let priorRefinements: [Int: (originalSource: String, source: String?, target: String?)] = Dictionary(
            uniqueKeysWithValues: sections.compactMap { section in
                guard section.hasRefinement else { return nil }
                let original = refinedSourceOriginals[section.id] ?? section.sourceText
                return (section.id, (original, section.refinedSource, section.refinedTarget))
            }
        )
        segmentTimes = snapshot.segmentTimes
        var lastSIDBySegment: [Int: Int] = [:]
        for sentence in snapshot.sentences {
            if let segID = sentence.segmentID {
                lastSIDBySegment[segID] = sentence.sid
            }
        }
        var nextOriginals: [Int: String] = [:]
        let converted = snapshot.sentences.map { sentence in
            let isLast = sentence.segmentID.map { lastSIDBySegment[$0] == sentence.sid } ?? true
            var section = sentence.toSection(segmentTimes: snapshot.segmentTimes, isLastInSegment: isLast)
            if let prior = priorRefinements[section.id],
               section.contentState == .sealed,
               section.sourceText == prior.originalSource {
                section.refinedSource = prior.source
                section.refinedTarget = prior.target
                nextOriginals[section.id] = prior.originalSource
            }
            return section
        }
        refinedSourceOriginals = nextOriginals
        sections = converted
        rebuildIndex()
        boardVersion = snapshot.version
        if let maxID = converted.map(\.id).max() {
            nextSectionID = max(nextSectionID, maxID + 1)
        }
        paragraphLayout.update(sections: sections, segmentTimes: segmentTimes, config: paragraphConfig)
    }

    /// Additively attach live rolling refinement outputs to sealed sections whose `sourceText`
    /// still matches the snapshot that was refined. Returns only the entries that were applied.
    @discardableResult
    func applyRefinements(
        _ refinements: [Int: SectionRefinementUpdate]
    ) -> [Int: (source: String, target: String?)] {
        guard !refinements.isEmpty else { return [:] }
        var applied: [Int: (source: String, target: String?)] = [:]
        for (sectionID, item) in refinements {
            guard let idx = sectionIndexByID[sectionID], sections.indices.contains(idx) else { continue }
            guard sections[idx].contentState == .sealed,
                  sections[idx].sourceText == item.originalSource else { continue }
            sections[idx].refinedSource = item.refinedSource
            sections[idx].refinedTarget = item.refinedTarget
            refinedSourceOriginals[sectionID] = item.originalSource
            applied[sectionID] = (source: item.refinedSource, target: item.refinedTarget)
        }
        if !applied.isEmpty {
            boardVersion &+= 1
        }
        return applied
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
        refinedSourceOriginals.removeAll()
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
            endOffsetSec: Double?,
            refinedSource: String?,
            refinedTarget: String?
        )],
        translateToChinese: Bool = true
    ) {
        sections.removeAll()
        segmentTimes.removeAll()
        sectionIndexByID.removeAll()
        refinedSourceOriginals.removeAll()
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
            s.refinedSource = r.refinedSource
            s.refinedTarget = r.refinedTarget
            s.startedAt = r.startedAt
            if s.hasRefinement {
                refinedSourceOriginals[r.id] = s.sourceText
            }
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
