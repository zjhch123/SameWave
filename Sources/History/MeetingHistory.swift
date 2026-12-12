import Foundation
import CoreData
import SwiftData
import OSLog

/// A persisted meeting session. Stored via SwiftData (native, on-device, backed by
/// SQLite in Application Support — no third-party dependency, ASCII path). Its lines
/// carry per-utterance spoken-time stamps.
///
/// A record is written INCREMENTALLY, not once at stop: `status` tracks its
/// lifecycle ("draft" → "recording" → "paused" → "ended"). Preparation saves before
/// capture, and the coordinator autosaves the live transcript every few seconds.
/// Interrupted recordings recover paused; prepared drafts remain drafts.
@Model
final class MeetingRecord {
    /// Stable id (also used to select in the UI).
    @Attribute(.unique) var id: UUID
    var createdAt: Date = Date()
    var userTitle: String = ""
    var startedAt: Date
    var endedAt: Date
    /// Persisted translation mode ("english" = English to Simplified Chinese, "englishToEnglish" = English only).
    var language: String
    /// Cached count so the list doesn't have to fault every line just to show it.
    var lineCount: Int
    /// Persisted raw value of `MeetingStatus`.
    var status: String

    /// Concise title generated from the transcript by the configured AI provider.
    /// Used when no user title is saved; a missing title displays the start date.
    var aiTitle: String?

    /// When the transcript was last LLM-refined (source cleaned + translation redone),
    /// or nil if never. Drives the "Refine Translation/Refine Again" button label and whether the
    /// Original/Refined toggle appears. The refined text itself lives per-line (additive, never
    /// overwriting the originals) — see `TranscriptLine.refinedSource/refinedTarget`.
    var refinedAt: Date?
    /// Cached glossary (term → suggested Chinese / keep-original) from the last refine,
    /// as JSON. Fed back into the next refine so terminology stays consistent.
    var glossaryJSON: String?
    /// Recognize untouched meeting-owned defaults without comparing against later Settings edits.
    var defaultInsightTemplatesData: Data?

    /// The transcript lines, ordered by `orderIndex`. Deleting the record deletes them.
    @Relationship(deleteRule: .cascade, inverse: \TranscriptLine.record)
    var lines: [TranscriptLine]
    @Relationship(deleteRule: .cascade, inverse: \MeetingDocument.record)
    var documents: [MeetingDocument] = []
    @Relationship(deleteRule: .cascade, inverse: \MeetingVocabularyTerm.record)
    var vocabulary: [MeetingVocabularyTerm] = []
    @Relationship(deleteRule: .cascade, inverse: \InsightDefinition.record)
    var definitions: [InsightDefinition] = []
    @Relationship(deleteRule: .cascade, inverse: \InsightSnapshot.record)
    var insightSnapshots: [InsightSnapshot] = []

    static func persistedLanguageValue(translateToChinese: Bool) -> String {
        translateToChinese ? "english" : "englishToEnglish"
    }

    init(id: UUID = UUID(), startedAt: Date, endedAt: Date,
         translateToChinese: Bool,
         lineCount: Int, status: MeetingStatus,
         aiTitle: String? = nil,
         refinedAt: Date? = nil, glossaryJSON: String? = nil,
         lines: [TranscriptLine] = []) {
        self.id = id
        self.createdAt = startedAt
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.language = Self.persistedLanguageValue(translateToChinese: translateToChinese)
        self.lineCount = lineCount
        self.status = status.rawValue
        self.aiTitle = aiTitle
        self.refinedAt = refinedAt
        self.glossaryJSON = glossaryJSON
        self.lines = lines
    }

    var durationSec: Int { max(0, Int(endedAt.timeIntervalSince(startedAt))) }

    var displayDate: String { startedAt.formatted(date: .abbreviated, time: .shortened) }

    var hasAITitle: Bool { aiTitle?.trimmed.isEmpty == false }
    var hasTitle: Bool { !userTitle.trimmed.isEmpty || hasAITitle }
    var needsAITitle: Bool { !hasTitle }

    var displayTitle: String {
        if !userTitle.trimmed.isEmpty { return userTitle.trimmed }
        guard let title = aiTitle?.trimmed, !title.isEmpty else { return displayDate }
        return title
    }

    var durationText: String {
        let s = durationSec, m = s / 60, r = s % 60
        return m > 0 ? "\(m)m \(r)s" : "\(r)s"
    }

    /// "N sections · duration" — the one-line summary shown in the sidebar row and stage header.
    var metaText: String {
        let minutes = durationSec / 60, seconds = durationSec % 60
        let duration = minutes > 0
            ? String(localized: "\(minutes)m \(seconds)s")
            : String(localized: "\(seconds)s")
        return String(localized: "\(lineCount) sections · \(duration)")
    }

    /// Keep the original date visible as secondary metadata after a title replaces it.
    var displayMetaText: String {
        guard hasTitle else { return metaText }
        return "\(displayDate) · \(metaText)"
    }

    /// Whether this meeting translates English speech into Simplified Chinese.
    var translateToChinese: Bool {
        language == "english" || language == "en-zh"
    }

    /// Whether this meeting's lines should render/export the source text as a secondary
    /// echo under the primary line.
    var showsSourceEcho: Bool { translateToChinese }

    /// Whether this meeting has an LLM-refined version (source cleaned + translation
    /// redone). Gates the Original/Refined toggle and picks refined text for export.
    var hasRefinement: Bool { refinedAt != nil }

    var meetingStatus: MeetingStatus {
        guard let value = MeetingStatus(rawValue: status) else {
            preconditionFailure("Invalid persisted meeting status: \(status)")
        }
        return value
    }
}

/// One transcript line (== one Section at save time): who spoke, the source text,
/// its target-language translation, and WHEN it was spoken. `sectionId` ties the line back
/// to its live Section so incremental autosaves can UPSERT (update-in-place) rather
/// than wipe-and-rewrite every few seconds.
@Model
final class TranscriptLine {
    /// "me", "remote", or a diarized remote speaker label ("S1", "S2", ...).
    var speaker: String
    var sourceText: String
    var targetText: String
    /// Wall-clock time this line was spoken (the section's start).
    var spokenAt: Date
    /// Ordering within the meeting (== chronological order).
    var orderIndex: Int
    /// The live Section id this line came from — the upsert key for incremental
    /// autosave.
    var sectionId: Int
    /// VAD segment identifier so saved history groups paragraphs identically to live captions.
    var segmentId: Int?
    /// Stream-clock VAD speech onset/offset seconds from meeting start for acoustic paragraphing.
    var startOffsetSec: Double?
    var endOffsetSec: Double?

    /// LLM-refined variants, ADDITIVE — the originals (`sourceText`/`targetText`) are
    /// never overwritten, so the user can always switch back and verify what was actually
    /// said. nil until this line has been refined. `refinedSource` = conservatively
    /// cleaned original (filler words removed, no rewriting); `refinedTarget` = translation
    /// redone with full context + glossary. Empty strings intentionally clear filler/noise;
    /// only nil means unrefined and falls back to the original.
    var refinedSource: String?
    var refinedTarget: String?

    var record: MeetingRecord?

    init(speaker: Speaker, sourceText: String, targetText: String, spokenAt: Date,
         orderIndex: Int, sectionId: Int,
         segmentId: Int? = nil,
         startOffsetSec: Double? = nil, endOffsetSec: Double? = nil,
         refinedSource: String? = nil, refinedTarget: String? = nil) {
        self.speaker = speaker.persistedValue
        self.sourceText = sourceText
        self.targetText = targetText
        self.spokenAt = spokenAt
        self.orderIndex = orderIndex
        self.sectionId = sectionId
        self.segmentId = segmentId
        self.startOffsetSec = startOffsetSec
        self.endOffsetSec = endOffsetSec
        self.refinedSource = refinedSource
        self.refinedTarget = refinedTarget
    }

    var speakerIdentity: Speaker { Speaker(persistedValue: speaker) }
    var isMine: Bool { speakerIdentity.isMine }
    var speakerDisplayLabel: String { speakerIdentity.displayLabel }
    var speakerExportLabel: String { speakerIdentity.exportLabel }
    /// "18:27" — the per-line spoken time.
    var timeText: String { DateFormat.clock.string(from: spokenAt) }

    /// Source to display given the Original/Refined toggle: the refined original when asked and
    /// available, else the raw original. Explicitly empty refinements never revive raw noise.
    func displaySource(refined: Bool) -> String {
        if refined, let r = refinedSource?.trimmed { return r }
        return sourceText
    }
    /// Translation to display given the toggle, same fallback rule as `displaySource`.
    func displayTarget(refined: Bool) -> String {
        if refined, let r = refinedTarget?.trimmed { return r }
        return targetText
    }
}

/// Owns the shared SwiftData container and provides incremental save/recover/delete.
/// A single container is created at launch and shared by the coordinator (writes) and
/// the sidebar (`@Query` reads).
@MainActor
final class MeetingHistoryStore {
    enum StorageError: LocalizedError {
        case unexpectedDataModel

        var errorDescription: String? {
            String(localized: "The meeting data file does not match SameWave's data model. The file has been left unchanged.")
        }
    }

    let container: ModelContainer
    let documentsDirectory: URL?

    static func persistentConfiguration(
        applicationSupportDirectory: URL = .applicationSupportDirectory
    ) throws -> ModelConfiguration {
        let directory = applicationSupportDirectory.appending(path: "SameWave", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return ModelConfiguration(url: directory.appending(path: "MeetingHistory.store"))
    }

    init(configuration: ModelConfiguration) throws {
        documentsDirectory = configuration.isStoredInMemoryOnly ? nil
            : configuration.url.deletingLastPathComponent().appending(path: "MeetingDocuments", directoryHint: .isDirectory)
        let schema = Schema([MeetingRecord.self, TranscriptLine.self, MeetingDocument.self,
                             MeetingVocabularyTerm.self, InsightDefinition.self, InsightSnapshot.self])
        if !configuration.isStoredInMemoryOnly,
           FileManager.default.fileExists(atPath: configuration.url.path) {
            // Inspect before ModelContainer can automatically migrate another model
            // into this file, removing the existing entities in the process.
            let metadata = try NSPersistentStoreCoordinator.metadataForPersistentStore(
                ofType: NSSQLiteStoreType, at: configuration.url,
                options: [NSReadOnlyPersistentStoreOption: true])
            guard let hashes = metadata[NSStoreModelVersionHashesKey] as? [String: Data],
                  Set(hashes.keys) == Set(schema.entities.map(\.name)) else {
                throw StorageError.unexpectedDataModel
            }
        }
        container = try ModelContainer(for: schema, configurations: [configuration])
    }

    var context: ModelContext { container.mainContext }

    func beginCapture(_ record: MeetingRecord, translateToChinese: Bool,
                      now: Date = .now) throws {
        record.language = MeetingRecord.persistedLanguageValue(translateToChinese: translateToChinese)
        record.startedAt = now
        record.endedAt = now
        record.status = MeetingStatus.recording.rawValue
        try save()
    }

    /// Incrementally sync the live transcript into `record`: UPSERT each meaningful
    /// section by its `sectionId` (update in place, or insert), drop lines whose
    /// section was pruned, and refresh count + endedAt. Cheap enough to call every few
    /// seconds and on every state change.
    func sync(record: MeetingRecord, sections: [Section], endedAt: Date,
              status: MeetingStatus? = nil) throws {
        update(record: record, sections: sections, endedAt: endedAt, status: status)
        try save()
    }

    private func update(record: MeetingRecord, sections: [Section], endedAt: Date,
                        status: MeetingStatus?) {
        let meaningful = sections.filter { $0.sourceText.hasSpokenContent || $0.targetText.hasSpokenContent }
        var existing: [Int: TranscriptLine] = [:]
        for l in record.lines { existing[l.sectionId] = l }

        var keptIds = Set<Int>()
        for (i, s) in meaningful.enumerated() {
            keptIds.insert(s.id)
            let who = s.speaker
            if let line = existing[s.id] {
                let sourceChanged = line.sourceText != s.sourceText
                line.speaker = who.persistedValue
                line.sourceText = s.sourceText
                line.targetText = s.targetText
                line.spokenAt = s.startedAt
                line.orderIndex = i
                line.segmentId = s.segmentID
                line.startOffsetSec = s.startOffsetSec
                line.endOffsetSec = s.endOffsetSec
                if let rSrc = s.refinedSource {
                    line.refinedSource = rSrc
                } else if sourceChanged {
                    line.refinedSource = nil
                }
                if let rTgt = s.refinedTarget {
                    line.refinedTarget = rTgt
                } else if sourceChanged {
                    line.refinedTarget = nil
                }
            } else {
                let line = TranscriptLine(speaker: who, sourceText: s.sourceText,
                                          targetText: s.targetText, spokenAt: s.startedAt,
                                          orderIndex: i, sectionId: s.id,
                                          segmentId: s.segmentID,
                                          startOffsetSec: s.startOffsetSec,
                                          endOffsetSec: s.endOffsetSec,
                                          refinedSource: s.refinedSource,
                                          refinedTarget: s.refinedTarget)
                line.record = record
                context.insert(line)
            }
        }
        // A section can be pruned (empty onset from echo) after a line existed for it.
        let stale = record.lines.filter { !keptIds.contains($0.sectionId) }
        for l in stale { context.delete(l) }

        record.lineCount = meaningful.count
        record.endedAt = endedAt
        if let status { record.status = status.rawValue }
    }

    /// Mark a record's lifecycle status (e.g. "paused" on pause, "recording" on resume).
    func setStatus(_ record: MeetingRecord, _ status: MeetingStatus) throws {
        record.status = status.rawValue
        try save()
    }

    /// Finalize without deleting preparation or an empty workspace.
    func finish(_ record: MeetingRecord, sections: [Section], endedAt: Date) throws {
        update(record: record, sections: sections, endedAt: endedAt, status: .ended)
        try save()
    }

    /// All records that never reached "ended" (interrupted by quit/crash/pause),
    /// newest first — candidates for recovery on launch.
    func unfinishedRecords() throws -> [MeetingRecord] {
        let ended = MeetingStatus.ended.rawValue
        let d = FetchDescriptor<MeetingRecord>(
            predicate: #Predicate { $0.status != ended },
            sortBy: [SortDescriptor(\.startedAt, order: .reverse)])
        return try context.fetch(d)
    }

    func record(id: UUID) throws -> MeetingRecord? {
        var descriptor = FetchDescriptor<MeetingRecord>(
            predicate: #Predicate { $0.id == id }
        )
        descriptor.fetchLimit = 1
        return try context.fetch(descriptor).first
    }

    func mostRecentRecord() throws -> MeetingRecord? {
        var descriptor = FetchDescriptor<MeetingRecord>(
            sortBy: [SortDescriptor(\.createdAt, order: .reverse)]
        )
        descriptor.fetchLimit = 1
        return try context.fetch(descriptor).first
    }

    func delete(_ record: MeetingRecord) throws {
        let directory = documentsDirectory?.appending(path: record.id.uuidString, directoryHint: .isDirectory)
        context.delete(record)
        try save()
        if let directory { removeManagedDocumentItem(at: directory) }
    }

    func removeManagedDocumentItem(at url: URL) {
        if FileManager.default.fileExists(atPath: url.path) {
            do { try FileManager.default.removeItem(at: url) }
            catch {
                Logger(subsystem: "com.plus.samewave", category: "MeetingDocuments")
                    .error("Saved document removal committed, but file cleanup failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Atomically sync live transcript sections and persist additive live rolling refinement fields,
    /// `glossaryJSON`, and `refinedAt` in one single SwiftData transaction (rolling back on error).
    func syncAndSaveLiveRollingRefinement(
        sections: [Section],
        endedAt: Date,
        bySectionID: [Int: (source: String, target: String?)],
        glossaryJSON: String?,
        to record: MeetingRecord,
        persist: (ModelContext) throws -> Void = { try $0.save() }
    ) throws {
        guard !bySectionID.isEmpty else { return }
        let existingLineIDs = Set(record.lines.map(\.sectionId))
        let originalLines = record.lines.map { line in
            (
                line: line,
                speaker: line.speaker,
                sourceText: line.sourceText,
                targetText: line.targetText,
                spokenAt: line.spokenAt,
                orderIndex: line.orderIndex,
                segmentId: line.segmentId,
                startOffsetSec: line.startOffsetSec,
                endOffsetSec: line.endOffsetSec,
                refinedSource: line.refinedSource,
                refinedTarget: line.refinedTarget
            )
        }
        let originalGlossary = record.glossaryJSON
        let originalRefinedAt = record.refinedAt
        let originalEndedAt = record.endedAt
        let originalLineCount = record.lineCount

        update(record: record, sections: sections, endedAt: endedAt, status: nil)
        var matchedAny = false
        for line in record.lines {
            guard let refined = bySectionID[line.sectionId] else { continue }
            matchedAny = true
            let source = refined.source.trimmed
            line.refinedSource = source
            if !record.translateToChinese {
                line.refinedTarget = source
            } else if let target = refined.target?.trimmed {
                line.refinedTarget = target
            }
        }
        if matchedAny {
            if let glossaryJSON {
                record.glossaryJSON = glossaryJSON
            }
            record.refinedAt = .now
        }
        do {
            try persist(context)
        } catch {
            // SwiftData's in-memory `context.rollback()` does not reliably revert in-place property
            // mutations on already-materialized `@Model` references, so detach inserted lines and
            // restore existing fields explicitly before rolling back the context.
            let inserted = record.lines.filter { !existingLineIDs.contains($0.sectionId) }
            for line in inserted {
                line.record = nil
                context.delete(line)
            }
            for orig in originalLines {
                orig.line.speaker = orig.speaker
                orig.line.sourceText = orig.sourceText
                orig.line.targetText = orig.targetText
                orig.line.spokenAt = orig.spokenAt
                orig.line.orderIndex = orig.orderIndex
                orig.line.segmentId = orig.segmentId
                orig.line.startOffsetSec = orig.startOffsetSec
                orig.line.endOffsetSec = orig.endOffsetSec
                orig.line.refinedSource = orig.refinedSource
                orig.line.refinedTarget = orig.refinedTarget
            }
            record.glossaryJSON = originalGlossary
            record.refinedAt = originalRefinedAt
            record.endedAt = originalEndedAt
            record.lineCount = originalLineCount
            context.rollback()
            throw error
        }
    }

    /// Restore only the affected fields if this write fails; other meeting work is independent.
    func saveRefinement(_ outcome: TranscriptRefiner.Outcome, to record: MeetingRecord,
                        persist: (ModelContext) throws -> Void = { try $0.save() }) throws {
        let originals = record.lines.map { ($0, $0.refinedSource, $0.refinedTarget) }
        let originalGlossary = record.glossaryJSON
        let originalDate = record.refinedAt
        for line in record.lines {
            guard let refined = outcome.byIndex[line.orderIndex] else { continue }
            let source = refined.source.trimmed
            line.refinedSource = source
            if !record.translateToChinese { line.refinedTarget = source }
            if let target = refined.target?.trimmed { line.refinedTarget = target }
        }
        record.glossaryJSON = outcome.glossaryJSON
        record.refinedAt = .now
        do { try persist(context) }
        catch {
            for (line, source, target) in originals {
                line.refinedSource = source
                line.refinedTarget = target
            }
            record.glossaryJSON = originalGlossary
            record.refinedAt = originalDate
            throw error
        }
    }

    func saveGeneratedTitle(_ title: String, to record: MeetingRecord) throws {
        let original = record.aiTitle
        record.aiTitle = title
        do { try context.save() }
        catch { record.aiTitle = original; throw error }
    }

    /// Keeps a failed write from leaking uncommitted model mutations into the next
    /// operation. The coordinator's `CaptionStore` remains the retry source of truth.
    func save() throws {
        do {
            try context.save()
        } catch {
            context.rollback()
            throw error
        }
    }
}
