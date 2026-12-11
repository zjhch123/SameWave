import SwiftData
import XCTest
@testable import SameWave

@MainActor
final class MeetingWorkspaceMigrationTests: XCTestCase {
    func testPreOrderingStoreMigratesAndReopensWithoutLosingAnyOwnedArtifacts() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "MeetingHistory.store")
        let id = UUID()
        let olderID = UUID()
        let newerID = UUID()
        let snapshot = Phase2Fixture.snapshot(record: MeetingRecord(id: id, startedAt: .now, endedAt: .now,
            translateToChinese: true, lineCount: 0, status: .ended))
        do {
            let schema = Schema([PreOrderingWorkspace.MeetingRecord.self, PreOrderingWorkspace.TranscriptLine.self,
                PreOrderingWorkspace.MeetingDocument.self, PreOrderingWorkspace.MeetingVocabularyTerm.self,
                PreOrderingWorkspace.InsightDefinition.self, PreOrderingWorkspace.InsightSnapshot.self])
            XCTAssertFalse(try XCTUnwrap(schema.entities.first { $0.name == "InsightDefinition" })
                .properties.contains { $0.name == "orderIndex" })
            let container = try ModelContainer(for: schema, configurations: ModelConfiguration(url: url))
            let record = PreOrderingWorkspace.MeetingRecord()
            record.id = id
            record.userTitle = "Preserved legacy meeting"
            record.aiTitle = "Preserved AI title"
            record.refinedAt = Date(timeIntervalSince1970: 300)
            record.glossaryJSON = #"{"XPay":"XPay"}"#
            record.lineCount = 1
            container.mainContext.insert(record)
            let line = PreOrderingWorkspace.TranscriptLine()
            line.sourceText = "Original legacy source"
            line.refinedSource = "Refined legacy source"
            line.record = record
            let document = PreOrderingWorkspace.MeetingDocument()
            document.fileName = "legacy.md"
            document.content = "# Preserved Markdown"
            document.record = record
            let term = PreOrderingWorkspace.MeetingVocabularyTerm()
            term.phrase = "XPay"
            term.record = record
            let older = PreOrderingWorkspace.InsightDefinition()
            older.id = olderID
            older.title = "Older insight"
            older.createdAt = Date(timeIntervalSince1970: 100)
            older.record = record
            let newer = PreOrderingWorkspace.InsightDefinition()
            newer.id = newerID
            newer.title = "Newer insight"
            newer.createdAt = Date(timeIntervalSince1970: 200)
            newer.record = record
            let saved = PreOrderingWorkspace.InsightSnapshot()
            saved.id = snapshot.id
            saved.definitionID = snapshot.input.configuration.id
            saved.definitionTitle = snapshot.input.configuration.title
            saved.payload = try JSONEncoder().encode(snapshot)
            saved.record = record
            for model: any PersistentModel in [line, document, term, older, newer, saved] {
                container.mainContext.insert(model)
            }
            try container.mainContext.save()
        }
        do {
            let migrated = try MeetingHistoryStore(configuration: ModelConfiguration(url: url))
            let record = try XCTUnwrap(migrated.record(id: id))
            XCTAssertEqual(record.userTitle, "Preserved legacy meeting")
            XCTAssertEqual(record.aiTitle, "Preserved AI title")
            XCTAssertEqual(record.refinedAt, Date(timeIntervalSince1970: 300))
            XCTAssertEqual(record.glossaryJSON, #"{"XPay":"XPay"}"#)
            XCTAssertEqual(record.lines.first?.sourceText, "Original legacy source")
            XCTAssertEqual(record.lines.first?.refinedSource, "Refined legacy source")
            XCTAssertEqual(record.documents.first?.content, "# Preserved Markdown")
            XCTAssertEqual(record.confirmedVocabulary, ["XPay"])
            XCTAssertEqual(try record.insightSnapshots.first?.decoded(), snapshot)
            XCTAssertEqual(record.orderedDefinitions.map(\.id), [newerID, olderID])
            XCTAssertEqual(record.orderedDefinitions.map(\.orderIndex), [0, 0])
            XCTAssertNil(record.defaultInsightTemplatesData)
            try migrated.moveDefinition(id: olderID, to: 0, in: record)
        }
        let reopened = try MeetingHistoryStore(configuration: ModelConfiguration(url: url))
        let record = try XCTUnwrap(reopened.record(id: id))
        XCTAssertEqual(record.orderedDefinitions.map(\.id), [olderID, newerID])
        XCTAssertEqual(record.orderedDefinitions.map(\.orderIndex), [0, 1])
        XCTAssertEqual(record.lines.count, 1)
        XCTAssertEqual(record.documents.count, 1)
        XCTAssertEqual(record.vocabulary.count, 1)
        XCTAssertEqual(try record.insightSnapshots.first?.decoded(), snapshot)
    }
}

// Exact six-entity property set before persisted insight ordering.
private enum PreOrderingWorkspace {
    @Model final class MeetingRecord {
        @Attribute(.unique) var id: UUID = UUID()
        var createdAt: Date = Date()
        var userTitle: String = ""
        var startedAt: Date = Date()
        var endedAt: Date = Date()
        var language: String = "english"
        var lineCount: Int = 0
        var status: String = "ended"
        var aiTitle: String?
        var refinedAt: Date?
        var glossaryJSON: String?
        @Relationship(deleteRule: .cascade, inverse: \TranscriptLine.record) var lines: [TranscriptLine] = []
        @Relationship(deleteRule: .cascade, inverse: \MeetingDocument.record) var documents: [MeetingDocument] = []
        @Relationship(deleteRule: .cascade, inverse: \MeetingVocabularyTerm.record) var vocabulary: [MeetingVocabularyTerm] = []
        @Relationship(deleteRule: .cascade, inverse: \InsightDefinition.record) var definitions: [InsightDefinition] = []
        @Relationship(deleteRule: .cascade, inverse: \InsightSnapshot.record) var insightSnapshots: [InsightSnapshot] = []
        init() {}
    }

    @Model final class TranscriptLine {
        var speaker: String = "me"
        var sourceText: String = ""
        var targetText: String = ""
        var spokenAt: Date = Date()
        var orderIndex: Int = 0
        var sectionId: Int = 0
        var segmentId: Int?
        var startOffsetSec: Double?
        var endOffsetSec: Double?
        var refinedSource: String?
        var refinedTarget: String?
        var record: MeetingRecord?
        init() {}
    }

    @Model final class MeetingDocument {
        @Attribute(.unique) var id: UUID = UUID()
        var fileName: String = ""
        var content: String = ""
        var importedAt: Date = Date()
        var record: MeetingRecord?
        init() {}
    }

    @Model final class MeetingVocabularyTerm {
        @Attribute(.unique) var id: UUID = UUID()
        var phrase: String = ""
        var record: MeetingRecord?
        init() {}
    }

    @Model final class InsightDefinition {
        @Attribute(.unique) var id: UUID = UUID()
        var title: String = ""
        var prompt: String = "Review the meeting"
        var automaticallyUpdates: Bool = false
        var scope: String = "cumulative"
        var createdAt: Date = Date()
        var record: MeetingRecord?
        init() {}
    }

    @Model final class InsightSnapshot {
        @Attribute(.unique) var id: UUID = UUID()
        var definitionID: UUID = UUID()
        var definitionTitle: String = ""
        var kind: String = "summary"
        var requestedAt: Date = Date()
        var completedAt: Date = Date()
        var payload: Data = Data()
        var record: MeetingRecord?
        init() {}
    }
}
