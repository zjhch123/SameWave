import Foundation
import SwiftData

/// Attachments are managed UTF-8 text copies, independent of the original file URL.
@Model
final class MeetingDocument {
    @Attribute(.unique) var id: UUID
    var fileName: String
    var content: String
    var importedAt: Date
    var record: MeetingRecord?

    init(fileName: String, content: String) {
        id = UUID()
        self.fileName = fileName
        self.content = content
        importedAt = Date()
    }

    var source: VocabularySourceDocument {
        VocabularySourceDocument(fileName: fileName, content: content)
    }
}

@Model
final class MeetingVocabularyTerm {
    @Attribute(.unique) var id: UUID
    var phrase: String
    var record: MeetingRecord?

    init(phrase: String) {
        id = UUID()
        self.phrase = phrase
    }
}

enum InsightScope: String, Codable, CaseIterable, Identifiable, Sendable {
    case cumulative
    case latestExchange
    var id: String { rawValue }
    var label: String { self == .cumulative ? String(localized: "Meeting so far") : String(localized: "Latest exchange") }
}

@Model
final class InsightDefinition {
    @Attribute(.unique) var id: UUID
    var title: String
    var prompt: String
    var automaticallyUpdates: Bool
    var scope: String
    var createdAt: Date
    var orderIndex: Int = 0
    var record: MeetingRecord?

    init(id: UUID = UUID(), title: String, prompt: String, automaticallyUpdates: Bool = false,
         scope: InsightScope = .cumulative, createdAt: Date = Date(), orderIndex: Int = 0) {
        self.id = id
        self.title = title
        self.prompt = prompt
        self.automaticallyUpdates = automaticallyUpdates
        self.scope = scope.rawValue
        self.createdAt = createdAt
        self.orderIndex = orderIndex
    }

    var configuration: InsightConfiguration {
        InsightConfiguration(id: id, title: title, prompt: prompt,
                             scope: InsightScope(rawValue: scope)!)
    }

    var undoSnapshot: InsightDefinitionSnapshot {
        InsightDefinitionSnapshot(
            id: id,
            title: title,
            prompt: prompt,
            automaticallyUpdates: automaticallyUpdates,
            scope: InsightScope(rawValue: scope) ?? .cumulative,
            createdAt: createdAt,
            orderIndex: orderIndex
        )
    }
}

/// Immutable snapshot used to restore a removed meeting insight with identical UUID and order.
struct InsightDefinitionSnapshot: Equatable, Sendable {
    let id: UUID
    let title: String
    let prompt: String
    let automaticallyUpdates: Bool
    let scope: InsightScope
    let createdAt: Date
    let orderIndex: Int
}

struct InsightConfiguration: Codable, Equatable, Sendable {
    var id: UUID
    var title: String
    var prompt: String
    var scope: InsightScope

    /// The built-in summary title is UI copy; editable titles remain meeting content.
    var displayTitle: String { id == Self.summary.id ? String(localized: "Meeting Insights") : title }

    static let summary = InsightConfiguration(
        id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
        title: "Meeting Insights",
        prompt: "Summarize the complete meeting: final decisions, agreed actions and owners, stated dates, unresolved questions, and remaining disagreements. Reflect later changes and retractions. Leave missing owners and dates unknown.",
        scope: .cumulative
    )
}

extension MeetingRecord {
    var orderedDocuments: [MeetingDocument] {
        documents.sorted {
            $0.importedAt == $1.importedAt ? $0.id.uuidString < $1.id.uuidString : $0.importedAt < $1.importedAt
        }
    }

    var confirmedVocabulary: [String] {
        vocabulary.sorted { $0.phrase.localizedStandardCompare($1.phrase) == .orderedAscending }
            .map(\.phrase)
    }

    func effectiveVocabulary(global: [String]) -> [String] {
        SpeechVocabularySettings.normalized(confirmedVocabulary + global)
    }

    var orderedDefinitions: [InsightDefinition] {
        definitions.sorted {
            if $0.orderIndex != $1.orderIndex { return $0.orderIndex < $1.orderIndex }
            if $0.createdAt != $1.createdAt { return $0.createdAt > $1.createdAt }
            return $0.id.uuidString < $1.id.uuidString
        }
    }

    var hasReusableSetup: Bool { !documents.isEmpty || !vocabulary.isEmpty || !definitions.isEmpty }
}

extension MeetingHistoryStore {
    func createDraft(translateToChinese: Bool, insightTemplates: [InsightTemplate],
                     now: Date = .now) throws -> MeetingRecord {
        let record = MeetingRecord(startedAt: now, endedAt: now, translateToChinese: translateToChinese,
                                   lineCount: 0, status: .draft)
        record.createdAt = now
        try updateWorkspace {
            context.insert(record)
            for (index, template) in insightTemplates.enumerated() {
                let definition = InsightDefinition(title: template.title, prompt: template.prompt,
                    automaticallyUpdates: template.automaticallyUpdates, scope: template.scope)
                definition.orderIndex = index
                definition.record = record
                context.insert(definition)
            }
            record.defaultInsightTemplatesData = try JSONEncoder().encode(record.orderedDefinitions.map(\.template))
        }
        return record
    }

    func attach(_ documents: [VocabularySourceDocument], to record: MeetingRecord) throws {
        let existing = record.orderedDocuments.map(\.source)
        let merged = try VocabularyDocumentLoader.merging(documents, into: existing)
        var files: [URL] = []
        do {
            try updateWorkspace {
                try insertDocuments(Array(merged.dropFirst(existing.count)), into: record, createdFiles: &files)
            }
        } catch {
            try cleanUpCreatedFiles(files, after: error)
        }
    }

    func removeAttachment(_ document: MeetingDocument) throws {
        let url = managedDocumentURL(for: document)
        document.record?.documents.removeAll { $0.id == document.id }
        context.delete(document)
        try save()
        if let url { removeManagedDocumentItem(at: url) }
    }

    func managedDocumentURL(for document: MeetingDocument) -> URL? {
        guard let owner = document.record else { return nil }
        return documentsDirectory?.appending(path: owner.id.uuidString, directoryHint: .isDirectory)
            .appending(path: "\(document.id.uuidString).md")
    }

    func moveDefinition(id: UUID, to index: Int, in record: MeetingRecord) throws {
        var ordered = record.orderedDefinitions
        guard let source = ordered.firstIndex(where: { $0.id == id }), ordered.indices.contains(index) else {
            throw LLMError.invalidRequest(String(localized: "This insight is no longer available."))
        }
        ordered.insert(ordered.remove(at: source), at: index)
        try updateWorkspace {
            for (index, definition) in ordered.enumerated() { definition.orderIndex = index }
        }
    }

    @discardableResult
    func removeDefinition(_ definition: InsightDefinition, from record: MeetingRecord) throws -> InsightDefinitionSnapshot {
        let ordered = record.orderedDefinitions
        let position = ordered.firstIndex(where: { $0.id == definition.id }) ?? definition.orderIndex
        let snapshot = InsightDefinitionSnapshot(
            id: definition.id,
            title: definition.title,
            prompt: definition.prompt,
            automaticallyUpdates: definition.automaticallyUpdates,
            scope: InsightScope(rawValue: definition.scope) ?? .cumulative,
            createdAt: definition.createdAt,
            orderIndex: position
        )
        try updateWorkspace {
            record.definitions.removeAll { $0.id == definition.id }
            context.delete(definition)
            for (index, remaining) in record.orderedDefinitions.enumerated() {
                remaining.orderIndex = index
            }
        }
        return snapshot
    }

    @discardableResult
    func restoreDefinition(_ snapshot: InsightDefinitionSnapshot, into record: MeetingRecord) throws -> InsightDefinition {
        guard !record.isDeleted, record.modelContext === context else {
            throw LLMError.invalidRequest(String(localized: "This meeting is no longer available."))
        }
        if let existing = record.definitions.first(where: { $0.id == snapshot.id }) {
            return existing
        }
        var ordered = record.orderedDefinitions
        let restored = InsightDefinition(
            id: snapshot.id,
            title: snapshot.title,
            prompt: snapshot.prompt,
            automaticallyUpdates: snapshot.automaticallyUpdates,
            scope: snapshot.scope,
            createdAt: snapshot.createdAt,
            orderIndex: snapshot.orderIndex
        )
        let insertionIndex = min(max(0, snapshot.orderIndex), ordered.count)
        ordered.insert(restored, at: insertionIndex)
        try updateWorkspace {
            restored.record = record
            context.insert(restored)
            for (index, item) in ordered.enumerated() {
                item.orderIndex = index
            }
        }
        return restored
    }

    func renameMeeting(_ record: MeetingRecord, title: String) throws {
        guard !record.isDeleted, record.modelContext === context else {
            throw LLMError.invalidRequest(String(localized: "This meeting is no longer available."))
        }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        try updateWorkspace {
            record.userTitle = trimmed
        }
    }

    func mostRecentRecord(excluding excludedIDs: Set<UUID>) throws -> MeetingRecord? {
        if excludedIDs.isEmpty { return try mostRecentRecord() }
        let descriptor = FetchDescriptor<MeetingRecord>(sortBy: [SortDescriptor(\.startedAt, order: .reverse)])
        return try context.fetch(descriptor).first { !excludedIDs.contains($0.id) }
    }

    @discardableResult
    func inheritConfiguration(from source: MeetingRecord, into target: MeetingRecord,
                              persist: (ModelContext) throws -> Void = { try $0.save() }) throws -> InheritedMeetingSetup {
        guard source.id != target.id, target.meetingStatus == .draft else {
            throw LLMError.invalidRequest(String(localized: "Setup can only be inherited into another draft meeting."))
        }
        guard !source.isDeleted, source.modelContext === context,
              target.modelContext == nil || (!target.isDeleted && target.modelContext === context) else {
            throw LLMError.invalidRequest(String(localized: "This meeting is no longer available."))
        }
        let existingDocuments = target.orderedDocuments.map(\.source)
        let merged = try VocabularyDocumentLoader.merging(source.orderedDocuments.map(\.source), into: existingDocuments)
        let additions = Array(merged.dropFirst(existingDocuments.count))
        let phrases = SpeechVocabularySettings.newPhrases(from: source.confirmedVocabulary, excluding: target.confirmedVocabulary)
        let originalDefinitions = target.orderedDefinitions
        let untouchedDefaults = try target.defaultInsightTemplatesData.map {
            try JSONDecoder().decode([InsightTemplate].self, from: $0) == originalDefinitions.map(\.template)
        } ?? false
        let replaceDefinitions = target.definitions.isEmpty || untouchedDefaults
        var copiedDefinitions: [InsightDefinition] = []
        for definition in source.orderedDefinitions {
            if replaceDefinitions || !(originalDefinitions + copiedDefinitions).contains(where: {
                $0.title == definition.title && $0.prompt == definition.prompt
            }) {
                copiedDefinitions.append(definition)
            }
        }
        var files: [URL] = []
        do {
            try updateWorkspace(persist: persist) {
                if target.modelContext == nil { context.insert(target) }
                try insertDocuments(additions, into: target, createdFiles: &files)
                for phrase in phrases {
                    let term = MeetingVocabularyTerm(phrase: phrase)
                    term.record = target
                    context.insert(term)
                }
                if replaceDefinitions {
                    for definition in originalDefinitions { context.delete(definition) }
                    target.definitions = []
                }
                let startIndex = replaceDefinitions ? 0 : originalDefinitions.count
                if !replaceDefinitions && !copiedDefinitions.isEmpty {
                    for (index, definition) in originalDefinitions.enumerated() { definition.orderIndex = index }
                }
                // Tied indices use newest-first dates; reverse creation with deterministic timestamps preserves source order.
                let creationOrder = replaceDefinitions ? Array(copiedDefinitions.reversed()) : copiedDefinitions
                let creationBase = Date()
                for (offset, original) in creationOrder.enumerated() {
                    let definition = InsightDefinition(title: original.title, prompt: original.prompt,
                        automaticallyUpdates: original.automaticallyUpdates, scope: original.configuration.scope)
                    definition.createdAt = creationBase.addingTimeInterval(Double(offset) / 1_000)
                    definition.orderIndex = replaceDefinitions ? original.orderIndex : startIndex + offset
                    definition.record = target
                    context.insert(definition)
                }
                target.defaultInsightTemplatesData = nil
            }
        } catch {
            try cleanUpCreatedFiles(files, after: error)
        }
        return InheritedMeetingSetup(documents: additions.count, terms: phrases.count, insights: copiedDefinitions.count)
    }

    func createMeeting(inheritingFrom source: MeetingRecord, translateToChinese: Bool? = nil,
                       now: Date = .now) throws -> MeetingRecord {
        let record = MeetingRecord(startedAt: now, endedAt: now,
            translateToChinese: translateToChinese ?? source.translateToChinese, lineCount: 0, status: .draft)
        try inheritConfiguration(from: source, into: record)
        return record
    }

    private func insertDocuments(_ documents: [VocabularySourceDocument], into record: MeetingRecord,
                                 createdFiles: inout [URL]) throws {
        let importedAt = max(Date(), record.orderedDocuments.last?.importedAt ?? .distantPast)
        for (index, document) in documents.enumerated() {
            let attachment = MeetingDocument(fileName: document.fileName, content: document.content)
            attachment.importedAt = importedAt.addingTimeInterval(Double(index + 1) / 1_000)
            attachment.record = record
            context.insert(attachment)
            if let url = managedDocumentURL(for: attachment) {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                createdFiles.append(url)
                // Saved UTF-8 content is canonical, even if an external or managed file is missing.
                try Data(document.content.utf8).write(to: url, options: .atomic)
            }
        }
    }

    private func cleanUpCreatedFiles(_ files: [URL], after failure: Error) throws {
        for url in files where FileManager.default.fileExists(atPath: url.path) {
            do { try FileManager.default.removeItem(at: url) }
            catch {
                throw LLMError.invalidRequest(String(localized: "Could not finish saving setup: \(failure.localizedDescription) File cleanup also failed: \(error.localizedDescription)"))
            }
        }
        throw failure
    }

    private func updateWorkspace(persist: (ModelContext) throws -> Void = { try $0.save() },
                                 _ operation: () throws -> Void) throws {
        context.processPendingChanges()
        let previousUndoManager = context.undoManager
        let undoManager = UndoManager()
        context.undoManager = undoManager
        defer { context.undoManager = previousUndoManager }
        undoManager.beginUndoGrouping()
        do {
            try operation()
            context.processPendingChanges()
            undoManager.endUndoGrouping()
            try persist(context)
        } catch {
            if undoManager.groupingLevel > 0 {
                context.processPendingChanges()
                undoManager.endUndoGrouping()
            }
            undoManager.undo()
            context.processPendingChanges()
            throw error
        }
    }

    /// Restore only this operation on failure, preserving unrelated model edits.
    func replaceVocabulary(_ phrases: [String], in record: MeetingRecord,
                           persist: (ModelContext) throws -> Void = { try $0.save() }) throws {
        let normalized = SpeechVocabularySettings.normalized(phrases)
        let original = record.vocabulary
        let removed = original.filter { !normalized.contains($0.phrase) }
        let inserted = normalized.filter { phrase in !original.contains { $0.phrase == phrase } }
            .map { MeetingVocabularyTerm(phrase: $0) }
        guard !removed.isEmpty || !inserted.isEmpty else { return }
        try updateWorkspace(persist: persist) {
            for term in removed { context.delete(term) }
            for term in inserted { context.insert(term); term.record = record }
            record.vocabulary = original.filter { normalized.contains($0.phrase) } + inserted
        }
    }
}

struct InheritedMeetingSetup {
    let documents: Int
    let terms: Int
    let insights: Int
}
