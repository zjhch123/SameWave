import CoreData
import SwiftData
import XCTest
@testable import SameWave

@MainActor
final class MeetingHistoryStoreTests: XCTestCase {
    func testPersistentHistoryReopensWithoutTouchingSharedDefaultStore() throws {
        let support = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: support) }
        let sharedStore = support.appending(path: "default.store")
        let sharedConfiguration = ModelConfiguration(url: sharedStore)
        do {
            let history = try MeetingHistoryStore(configuration: sharedConfiguration)
            let record = try history.createDraft(translateToChinese: false)
            record.userTitle = "Shared-path fixture"
            try history.save()
        }

        let configuration = try MeetingHistoryStore.persistentConfiguration(applicationSupportDirectory: support)
        XCTAssertEqual(configuration.url, support.appending(path: "SameWave/MeetingHistory.store"))
        let id: UUID
        do {
            let history = try MeetingHistoryStore(configuration: configuration)
            let record = try history.createDraft(translateToChinese: true)
            id = record.id
            record.userTitle = "Persistent meeting"
            var section = Section(id: 7, speaker: .remote)
            section.committedSource = ["Keep this transcript"]
            try history.finish(record, sections: [section], endedAt: .now)
        }

        // Reproduce the incident's real automatic schema replacement, on a temp file.
        let foreign = try ModelContainer(for: ForeignStorageRecord.self, configurations: sharedConfiguration)
        foreign.mainContext.insert(ForeignStorageRecord(text: "Other application's data"))
        try foreign.mainContext.save()
        XCTAssertThrowsError(try MeetingHistoryStore(configuration: sharedConfiguration)) { error in
            XCTAssertEqual(error as? MeetingHistoryStore.StorageError, .unexpectedDataModel)
        }
        let reopened = try MeetingHistoryStore(configuration:
            MeetingHistoryStore.persistentConfiguration(applicationSupportDirectory: support))
        let record = try XCTUnwrap(reopened.context.fetch(FetchDescriptor<MeetingRecord>()).first)
        XCTAssertEqual(record.id, id)
        XCTAssertEqual(record.userTitle, "Persistent meeting")
        XCTAssertEqual(record.lines.map(\.sourceText), ["Keep this transcript"])
        XCTAssertEqual(record.meetingStatus, .ended)
        XCTAssertEqual(try foreign.mainContext.fetch(FetchDescriptor<ForeignStorageRecord>()).map(\.text),
                       ["Other application's data"])
    }

    func testUnexpectedStoreModelIsRejectedBeforeAutomaticMigration() throws {
        let support = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        addTeardownBlock { try FileManager.default.removeItem(at: support) }
        let configuration = try MeetingHistoryStore.persistentConfiguration(applicationSupportDirectory: support)
        let foreign = try ModelContainer(for: ForeignStorageRecord.self, configurations: configuration)
        foreign.mainContext.insert(ForeignStorageRecord(text: "Preserve this row"))
        try foreign.mainContext.save()
        let metadata = try NSPersistentStoreCoordinator.metadataForPersistentStore(
            ofType: NSSQLiteStoreType, at: configuration.url, options: [NSReadOnlyPersistentStoreOption: true])
        let before = try storeFiles(at: configuration.url)

        XCTAssertThrowsError(try MeetingHistoryStore(configuration: configuration)) { error in
            XCTAssertEqual(error as? MeetingHistoryStore.StorageError, .unexpectedDataModel)
        }

        XCTAssertEqual(try storeFiles(at: configuration.url), before)
        let after = try NSPersistentStoreCoordinator.metadataForPersistentStore(
            ofType: NSSQLiteStoreType, at: configuration.url, options: [NSReadOnlyPersistentStoreOption: true])
        XCTAssertEqual(after[NSStoreModelVersionHashesKey] as? [String: Data],
                       metadata[NSStoreModelVersionHashesKey] as? [String: Data])
        XCTAssertEqual(try foreign.mainContext.fetch(FetchDescriptor<ForeignStorageRecord>()).map(\.text),
                       ["Preserve this row"])
    }

    func testUnreadableStoreIsReportedWithoutReplacement() throws {
        let support = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        addTeardownBlock { try FileManager.default.removeItem(at: support) }
        let configuration = try MeetingHistoryStore.persistentConfiguration(applicationSupportDirectory: support)
        let bytes = Data("Invalid database contents".utf8)
        try bytes.write(to: configuration.url)

        XCTAssertThrowsError(try MeetingHistoryStore(configuration: configuration))
        XCTAssertEqual(try Data(contentsOf: configuration.url), bytes)
    }

    private func storeFiles(at url: URL) throws -> [String: Data] {
        var files: [String: Data] = [:]
        for suffix in ["", "-wal"] {
            let path = URL(fileURLWithPath: url.path + suffix)
            if FileManager.default.fileExists(atPath: path.path) {
                files[suffix] = try Data(contentsOf: path)
            }
        }
        return files
    }

    func testPersistentStorageDirectoryFailureIsReported() throws {
        let support = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: support) }
        try Data("Blocking file".utf8).write(to: support.appending(path: "SameWave"))
        XCTAssertThrowsError(try MeetingHistoryStore.persistentConfiguration(applicationSupportDirectory: support))
    }

    func testMultiSpeakerAndAcousticOffsetsPersistAcrossSyncFinishAndRestore() throws {
        let history = try Phase2Fixture.history()
        let record = try history.createDraft(translateToChinese: true)
        let store = CaptionStore()

        var s0 = Section(id: 0, speaker: .remote(label: "S1"))
        s0.segmentID = 0
        s0.startOffsetSec = 0.0
        s0.endOffsetSec = 1.4
        s0.committedSource = ["The release is ready."]
        s0.committedTarget = "版本已经准备好了。"
        s0.targetText = "版本已经准备好了。"
        s0.contentState = .sealed
        s0.translationState = .done

        var s1 = Section(id: 1, speaker: .mine)
        s1.segmentID = 1
        s1.startOffsetSec = 1.6
        s1.endOffsetSec = 2.4
        s1.committedSource = ["My reply."]
        s1.committedTarget = "我的回复。"
        s1.targetText = "我的回复。"
        s1.contentState = .sealed
        s1.translationState = .done

        var s2 = Section(id: 2, speaker: .remote(label: "S2"))
        s2.segmentID = 2
        s2.startOffsetSec = 4.2
        s2.endOffsetSec = 5.5
        s2.committedSource = ["Let's review Monday."]
        s2.committedTarget = "我们周一复审。"
        s2.targetText = "我们周一复审。"
        s2.contentState = .sealed
        s2.translationState = .done

        store.upsert(s0)
        store.upsert(s1)
        try history.sync(record: record, sections: store.sections, endedAt: .now)
        let firstRowID = try XCTUnwrap(record.lines.first { $0.sectionId == 0 }).persistentModelID

        store.upsert(s2)
        try history.finish(record, sections: store.sections, endedAt: .now)

        let lines = record.lines.sorted { $0.orderIndex < $1.orderIndex }
        XCTAssertEqual(lines.map(\.sectionId), [0, 1, 2])
        XCTAssertEqual(lines.map(\.segmentId), [0, 1, 2])
        XCTAssertEqual(lines.map(\.speaker), ["S1", "me", "S2"])
        XCTAssertEqual(lines.map(\.startOffsetSec), [0.0, 1.6, 4.2])
        XCTAssertEqual(lines.map(\.endOffsetSec), [1.4, 2.4, 5.5])
        XCTAssertEqual(lines[0].persistentModelID, firstRowID)
        XCTAssertEqual(record.meetingStatus, .ended)

        let restored = CaptionStore()
        restored.restore(sections: lines.map {
            (id: $0.sectionId, speaker: $0.speakerIdentity,
             source: $0.sourceText, target: $0.targetText, startedAt: $0.spokenAt,
             segmentID: $0.segmentId, startOffsetSec: $0.startOffsetSec, endOffsetSec: $0.endOffsetSec,
             refinedSource: $0.refinedSource, refinedTarget: $0.refinedTarget)
        })
        XCTAssertEqual(restored.sections.map(\.speaker), [.remote(label: "S1"), .mine, .remote(label: "S2")])
        XCTAssertEqual(restored.sections.map(\.segmentID), [0, 1, 2])
        XCTAssertEqual(restored.nextSectionID, 3)

        // Saved history uses the exact same segmentId + acoustic paragraph grouping as live captions.
        let historyTranscript = HistoryTranscript(record: record)
        XCTAssertEqual(historyTranscript.paragraphs.map(\.sectionIDs), [[0], [1], [2]])
        XCTAssertEqual(historyTranscript.paragraphs.map(\.speaker), [.remote(label: "S1"), .mine, .remote(label: "S2")])

        let markdown = TranscriptExporter.markdown(record: record)
        XCTAssertTrue(markdown.contains("**1. [\(lines[0].timeText)] S1:** 版本已经准备好了。"))
        XCTAssertTrue(markdown.contains("**2. [\(lines[1].timeText)] Me:** 我的回复。"))
        XCTAssertTrue(markdown.contains("**3. [\(lines[2].timeText)] S2:** 我们周一复审。"))
    }

    func testSyncUpsertsBySectionIDAndDeletesPrunedLines() throws {
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true)
        let history = try MeetingHistoryStore(configuration: configuration)
        let record = try history.createDraft(
            translateToChinese: true
        )

        var first = Section(id: 10, speaker: .remote)
        first.committedSource = ["Hello"]
        var second = Section(id: 11, speaker: .mine)
        second.committedSource = ["Hi"]
        try history.sync(record: record, sections: [first, second], endedAt: .now)

        first.targetText = "你好"
        try history.sync(record: record, sections: [first], endedAt: .now)

        XCTAssertEqual(record.lineCount, 1)
        XCTAssertEqual(record.lines.count, 1)
        XCTAssertEqual(record.lines[0].sectionId, 10)
        XCTAssertEqual(record.lines[0].targetText, "你好")
    }

    func testFinishRetainsEmptyMeeting() throws {
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true)
        let history = try MeetingHistoryStore(configuration: configuration)
        let record = try history.createDraft(
            translateToChinese: false
        )

        try history.finish(record, sections: [], endedAt: .now)

        let records = try history.context.fetch(FetchDescriptor<MeetingRecord>())
        XCTAssertEqual(records.map(\.id), [record.id])
        XCTAssertEqual(records.first?.meetingStatus, .ended)
    }

    func testFinishPersistsTranscriptAndEndedStatusTogether() throws {
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true)
        let history = try MeetingHistoryStore(configuration: configuration)
        let record = try history.createDraft(
            translateToChinese: true
        )
        var section = Section(id: 7, speaker: .remote(label: "S1"))
        section.committedSource = ["Finished"]

        try history.finish(record, sections: [section], endedAt: .now)

        XCTAssertEqual(record.meetingStatus, .ended)
        XCTAssertEqual(record.translateToChinese, true)
        XCTAssertEqual(record.lineCount, 1)
        XCTAssertEqual(record.lines.first?.sectionId, 7)
        XCTAssertEqual(record.lines.first?.speaker, "S1")
    }

    func testAITitlePersistsAndReplacesDateWhileDateRemainsInMetadata() throws {
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true)
        let history = try MeetingHistoryStore(configuration: configuration)
        let record = try history.createDraft(translateToChinese: true, now: Date(timeIntervalSince1970: 1_700_000_000))

        XCTAssertEqual(record.displayTitle, record.displayDate)
        XCTAssertEqual(record.displayMetaText, record.metaText)
        XCTAssertFalse(record.hasAITitle)

        record.aiTitle = "项目交付时间与风险讨论"
        try history.save()

        let fetched = try XCTUnwrap(
            history.context.fetch(FetchDescriptor<MeetingRecord>()).first
        )
        XCTAssertEqual(fetched.aiTitle, "项目交付时间与风险讨论")
        XCTAssertTrue(fetched.hasAITitle)
        XCTAssertEqual(fetched.displayTitle, "项目交付时间与风险讨论")
        XCTAssertTrue(fetched.displayMetaText.hasPrefix(fetched.displayDate))
    }

    func testBlankAITitleFallsBackToDate() {
        let record = MeetingRecord(
            startedAt: Date(timeIntervalSince1970: 1_700_000_000),
            endedAt: Date(timeIntervalSince1970: 1_700_000_010),
            translateToChinese: true,
            lineCount: 1,
            status: .ended,
            aiTitle: "  \n "
        )

        XCTAssertEqual(record.displayTitle, record.displayDate)
        XCTAssertFalse(record.hasAITitle)
    }
}

@Model
private final class ForeignStorageRecord {
    var text: String
    init(text: String) { self.text = text }
}
