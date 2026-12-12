import SwiftData
import XCTest
@testable import SameWave

@MainActor
final class MeetingWorkspaceTests: XCTestCase {
    func testFailedInheritedCreationReportsErrorAndKeepsHistorySelection() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        let history = try MeetingHistoryStore(configuration: ModelConfiguration(url: directory.appending(path: "history.store")))
        let source = try history.createDraft()
        try history.attach([.init(fileName: "source.md", content: "Preserved setup")], to: source)
        try history.finish(source, sections: [], endedAt: .now)
        let documents = try XCTUnwrap(history.documentsDirectory)
        try FileManager.default.moveItem(at: documents, to: directory.appending(path: "preserved-documents"))
        try Data("Blocking file".utf8).write(to: documents)
        let defaults = Phase2Fixture.defaults(self)
        let coordinator = CaptureCoordinator(speechVocabularySettings: SpeechVocabularySettings(defaults: defaults), defaults: defaults)
        coordinator.history = history
        await coordinator.openHistory(source)
        let created = await coordinator.startNewMeeting(inheritingFrom: source)
        XCTAssertFalse(created)
        XCTAssertFalse(coordinator.statusMessage.isEmpty)
        XCTAssertEqual(coordinator.selectedRecordID, source.id)
        XCTAssertEqual(try history.context.fetchCount(FetchDescriptor<MeetingRecord>()), 1)
        XCTAssertEqual(source.documents.first?.content, "Preserved setup")
    }

    func testCoordinatorSelectsInheritedDraftAndOpenVocabularyEditorReadsMergedTermsWithoutLosingEdits() async throws {
        let defaults = Phase2Fixture.defaults(self)
        let ai = AISettings(defaults: defaults)
        ai.isEnabled = false
        let history = try Phase2Fixture.history()
        let source = try history.createDraft()
        try history.replaceVocabulary(["Shared term"], in: source)
        let coordinator = CaptureCoordinator(speechVocabularySettings: SpeechVocabularySettings(defaults: defaults), defaults: defaults)
        coordinator.history = history
        await coordinator.startNewMeeting(inheritingFrom: source)
        let target = try XCTUnwrap(coordinator.workspaceRecord)
        XCTAssertNotEqual(target.id, source.id)
        XCTAssertEqual(target.meetingStatus, .draft)
        XCTAssertEqual(coordinator.selectedRecordID, target.id)
        let editor = coordinator.vocabularyEditor(for: target, settings: ai)
        editor.manualText = "Retain this pending edit"
        try history.replaceVocabulary(["Shared term", "New term"], in: source)
        try history.inheritConfiguration(from: source, into: target)
        XCTAssertEqual(editor.phrases, ["New term", "Shared term"])
        XCTAssertEqual(editor.manualText, "Retain this pending edit")
        XCTAssertTrue(coordinator.vocabularyEditor(for: target, settings: ai) === editor)
        XCTAssertFalse(editor.importer.isRunning)
    }

    func testFileCreationFailureLeavesDraftSetupAndSourceFilesIntact() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        let history = try MeetingHistoryStore(configuration: ModelConfiguration(url: directory.appending(path: "history.store")))
        let source = try history.createDraft()
        try history.attach([.init(fileName: "source.md", content: "Preserved source")], to: source)
        let sourceURL = try XCTUnwrap(history.managedDocumentURL(for: source.documents[0]))
        let target = try history.createDraft()
        let definitions = target.orderedDefinitions.map(\.template)
        let blockingURL = try XCTUnwrap(history.documentsDirectory).appending(path: target.id.uuidString)
        try Data("Blocking file".utf8).write(to: blockingURL)
        XCTAssertThrowsError(try history.inheritConfiguration(from: source, into: target))
        XCTAssertEqual(target.orderedDefinitions.map(\.template), definitions)
        XCTAssertTrue(target.documents.isEmpty)
        XCTAssertEqual(try String(contentsOf: sourceURL, encoding: .utf8), "Preserved source")
        XCTAssertEqual(try Data(contentsOf: blockingURL), Data("Blocking file".utf8))
        XCTAssertEqual(try history.context.fetchCount(FetchDescriptor<MeetingDocument>()), 1)
    }

    func testInheritedSetupOwnsIndependentFilesAndNeverCopiesGeneratedContent() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        let history = try MeetingHistoryStore(configuration: ModelConfiguration(url: directory.appending(path: "history.store")))
        let source = try history.createDraft(translateToChinese: true, insightTemplates: [
            .init(title: "Decisions", prompt: "Track decisions", automaticallyUpdates: true, scope: .latestExchange),
            .init(title: "Risks", prompt: "Track risks")
        ])
        source.userTitle = "Source title"
        source.aiTitle = "Generated source title"
        source.refinedAt = .now
        source.glossaryJSON = #"{"source":"only"}"#
        try history.attach([.init(fileName: "context.md", content: "# Independent setup")], to: source)
        try history.replaceVocabulary(["XPay", "Wallet"], in: source)
        try history.appendInsight(Phase2Fixture.snapshot(record: source))
        var section = Section(id: 1, speaker: .mine)
        section.committedSource = ["Do not copy this transcript."]
        try history.finish(source, sections: [section], endedAt: .now)
        try history.moveDefinition(id: source.orderedDefinitions[1].id, to: 0, in: source)
        let definitions = source.orderedDefinitions.map(\.template)
        let sourceURL = try XCTUnwrap(history.managedDocumentURL(for: source.documents[0]))
        XCTAssertEqual(try String(contentsOf: sourceURL, encoding: .utf8), "# Independent setup")
        try FileManager.default.removeItem(at: sourceURL)

        let target = try history.createMeeting(inheritingFrom: source)
        let targetURL = try XCTUnwrap(history.managedDocumentURL(for: target.documents[0]))
        XCTAssertNotEqual(sourceURL, targetURL)
        XCTAssertTrue(targetURL.path.contains("/MeetingDocuments/\(target.id)/"))
        XCTAssertEqual(target.meetingStatus, .draft)
        XCTAssertEqual(target.orderedDefinitions.map(\.title), definitions.map(\.title))
        XCTAssertEqual(target.orderedDefinitions.map(\.prompt), definitions.map(\.prompt))
        XCTAssertEqual(target.orderedDefinitions.map(\.automaticallyUpdates), definitions.map(\.automaticallyUpdates))
        XCTAssertEqual(target.orderedDefinitions.map(\.scope), definitions.map { $0.scope.rawValue })
        XCTAssertEqual(target.orderedDefinitions.map(\.orderIndex), [0, 1])
        XCTAssertTrue(Set(target.definitions.map(\.id)).isDisjoint(with: definitions.map(\.id)))
        XCTAssertEqual(target.confirmedVocabulary, source.confirmedVocabulary)
        XCTAssertTrue(target.lines.isEmpty)
        XCTAssertTrue(target.insightSnapshots.isEmpty)
        XCTAssertEqual(target.lineCount, 0)
        XCTAssertEqual(target.userTitle, "")
        XCTAssertNil(target.aiTitle)
        XCTAssertNil(target.refinedAt)
        XCTAssertNil(target.glossaryJSON)
        let targetID = target.id
        try history.delete(source)
        XCTAssertEqual(try String(contentsOf: targetURL, encoding: .utf8), "# Independent setup")
        XCTAssertFalse(FileManager.default.fileExists(atPath: sourceURL.deletingLastPathComponent().path))
        let reopened = try MeetingHistoryStore(configuration: ModelConfiguration(url: directory.appending(path: "history.store")))
        let saved = try XCTUnwrap(reopened.record(id: targetID))
        XCTAssertEqual(saved.documents.first?.content, "# Independent setup")
        XCTAssertEqual(saved.orderedDefinitions.map(\.title), ["Risks", "Decisions"])
        XCTAssertEqual(saved.confirmedVocabulary, ["Wallet", "XPay"])
    }

    func testInheritanceReplacesOnlyUntouchedDefaultsAndDeduplicatesRepeatedSetup() throws {
        let history = try Phase2Fixture.history()
        let source = try history.createDraft()
        let custom = InsightDefinition(title: "Risks", prompt: "Track risks", automaticallyUpdates: true)
        custom.record = source
        history.context.insert(custom)
        try history.save()
        try history.attach([.init(fileName: "context.md", content: "Same content")], to: source)
        try history.replaceVocabulary(["XPay", "Wallet"], in: source)
        let target = try history.createDraft()
        try history.replaceVocabulary(["xpay", "Existing"], in: target)
        let result = try history.inheritConfiguration(from: source, into: target)
        XCTAssertEqual(result.documents, 1)
        XCTAssertEqual(result.terms, 1)
        XCTAssertEqual(result.insights, 2)
        XCTAssertEqual(target.confirmedVocabulary, ["Existing", "Wallet", "xpay"])
        XCTAssertEqual(target.orderedDefinitions.map(\.title), source.orderedDefinitions.map(\.title))
        XCTAssertEqual(target.orderedDefinitions.map(\.orderIndex), source.orderedDefinitions.map(\.orderIndex))
        XCTAssertEqual(target.definitions.filter { $0.title == String(localized: "Meeting Overview") }.count, 1)
        let repeated = try history.inheritConfiguration(from: source, into: target)
        XCTAssertEqual(repeated.documents + repeated.terms + repeated.insights, 0)
        XCTAssertEqual(target.orderedDefinitions.map(\.orderIndex), source.orderedDefinitions.map(\.orderIndex))
        XCTAssertEqual(target.definitions.count, 2)
        let customized = try history.createDraft()
        customized.definitions[0].prompt = "My edited instructions"
        try history.save()
        try history.inheritConfiguration(from: source, into: customized)
        XCTAssertEqual(customized.orderedDefinitions.first?.prompt, "My edited instructions")
        XCTAssertEqual(customized.definitions.count, 3)
    }

    func testFailedInheritanceRestoresOnlyItsModelsAndRemovesCreatedFiles() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        let history = try MeetingHistoryStore(configuration: ModelConfiguration(url: directory.appending(path: "history.store")))
        let source = try history.createDraft()
        try history.attach([.init(fileName: "context.md", content: "Saved setup")], to: source)
        try history.replaceVocabulary(["Source term"], in: source)
        let target = try history.createDraft()
        let originalDefinitions = target.orderedDefinitions.map(\.template)
        let originalBaseline = target.defaultInsightTemplatesData
        source.userTitle = "Unrelated pending title"
        XCTAssertThrowsError(try history.inheritConfiguration(from: source, into: target, persist: { _ in
            throw CocoaError(.fileWriteNoPermission)
        }))
        XCTAssertEqual(target.orderedDefinitions.map(\.template), originalDefinitions)
        XCTAssertEqual(target.defaultInsightTemplatesData, originalBaseline)
        XCTAssertTrue(target.documents.isEmpty)
        XCTAssertTrue(target.vocabulary.isEmpty)
        XCTAssertEqual(source.userTitle, "Unrelated pending title")
        let targetDirectory = try XCTUnwrap(history.documentsDirectory).appending(path: target.id.uuidString)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: targetDirectory.path).isEmpty)
        try history.inheritConfiguration(from: source, into: target)
        XCTAssertEqual(target.documents.count, 1)
        XCTAssertEqual(target.confirmedVocabulary, ["Source term"])
        XCTAssertEqual(try history.context.fetchCount(FetchDescriptor<MeetingDocument>()), 2)
    }

    func testDefinitionReorderingPersistsAndUndoableRemovalPreservesSavedVersions() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "history.store")
        let id: UUID
        let titles = ["Risks", "Decisions", "Follow-ups"]
        do {
            let history = try MeetingHistoryStore(configuration: ModelConfiguration(url: url))
            let record = try history.createDraft(translateToChinese: false,
                insightTemplates: titles.map { .init(title: $0, prompt: "Review \($0)") })
            id = record.id
            let moved = record.orderedDefinitions[2]
            try history.appendInsight(Phase2Fixture.snapshot(record: record, configuration: moved.configuration, kind: .manual))
            try history.moveDefinition(id: moved.id, to: 0, in: record)
            XCTAssertEqual(record.orderedDefinitions.map(\.title), ["Follow-ups", "Risks", "Decisions"])
            XCTAssertEqual(record.orderedDefinitions.map(\.orderIndex), [0, 1, 2])
            let snapshot = try history.removeDefinition(moved, from: record)
            XCTAssertEqual(record.definitions.count, 2)
            XCTAssertEqual(record.insightSnapshots.count, 1)
            XCTAssertEqual(record.archivedInsightConfigurations.first?.title, "Follow-ups")
            // Undoing restores exact identity and order.
            try history.restoreDefinition(snapshot, into: record)
            XCTAssertEqual(record.orderedDefinitions.map(\.title), ["Follow-ups", "Risks", "Decisions"])
            XCTAssertEqual(record.orderedDefinitions[0].id, snapshot.id)
            // Finalizing removal leaves archived saved versions readable.
            _ = try history.removeDefinition(record.orderedDefinitions[0], from: record)
            XCTAssertEqual(record.definitions.count, 2)
            XCTAssertEqual(record.insightSnapshots.count, 1)
            XCTAssertEqual(record.archivedInsightConfigurations.first?.title, "Follow-ups")
        }
        let reopened = try MeetingHistoryStore(configuration: ModelConfiguration(url: url))
        let saved = try XCTUnwrap(reopened.record(id: id))
        XCTAssertEqual(saved.orderedDefinitions.map(\.title), ["Risks", "Decisions"])
        XCTAssertEqual(saved.orderedDefinitions.map(\.orderIndex), [0, 1])
        XCTAssertEqual(saved.insightSnapshots.count, 1)
    }

    func testReadingOlderSnapshotDoesNotFollowNewArrivalUntilLatestIsSelected() throws {
        let history = try Phase2Fixture.history()
        let record = try history.createDraft(translateToChinese: false)
        let first = try InsightSnapshot(Phase2Fixture.snapshot(record: record, now: Date(timeIntervalSince1970: 100)))
        let second = try InsightSnapshot(Phase2Fixture.snapshot(record: record, now: Date(timeIntervalSince1970: 200)))
        var selection = InsightTimelineSelection(snapshotID: first.id)
        XCTAssertEqual(selection.selected(from: [first])?.id, first.id)
        XCTAssertEqual(selection.selected(from: [second, first])?.id, first.id)
        selection.snapshotID = nil
        XCTAssertEqual(selection.selected(from: [first, second])?.id, second.id)
    }

    func testPreparedDraftAndSnapshotsSurviveDatabaseReopen() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("meetings.store")
        let id: UUID
        let value: InsightSnapshotValue
        do {
            let history = try MeetingHistoryStore(configuration: ModelConfiguration(url: url))
            let draft = try history.createDraft(translateToChinese: true,
                                                 now: Date(timeIntervalSince1970: 100))
            draft.userTitle = "Release Review"
            draft.definitions[0].prompt = "Identify release risks"
            draft.definitions[0].automaticallyUpdates = true
            try history.attach([.init(fileName: "context.md", content: "XPay launch plan")], to: draft)
            try history.replaceVocabulary(["XPay"], in: draft)
            value = Phase2Fixture.snapshot(record: draft, configuration: draft.definitions[0].configuration, kind: .manual)
            try history.appendInsight(value)
            id = draft.id
        }
        let reopened = try MeetingHistoryStore(configuration: ModelConfiguration(url: url))
        let saved = try XCTUnwrap(reopened.record(id: id))
        XCTAssertEqual(saved.meetingStatus, .draft)
        XCTAssertEqual(saved.userTitle, "Release Review")
        XCTAssertEqual(saved.documents.first?.content, "XPay launch plan")
        XCTAssertEqual(saved.confirmedVocabulary, ["XPay"])
        XCTAssertEqual(saved.definitions[0].prompt, "Identify release risks")
        XCTAssertTrue(saved.definitions[0].automaticallyUpdates)
        XCTAssertEqual(try saved.insightSnapshots[0].decoded(), value)
    }

    func testDraftSurvivesStartupFailureAndEmptyFinishWithSeparateCreationTime() throws {
        let history = try Phase2Fixture.history()
        let created = Date(timeIntervalSince1970: 100)
        let started = created.addingTimeInterval(3_600)
        let record = try history.createDraft(translateToChinese: false, now: created)
        record.userTitle = "Prepared title"
        try history.attach([.init(fileName: "notes.md", content: "Preparation")], to: record)
        try history.beginCapture(record, translateToChinese: false, now: started)
        try history.setStatus(record, .draft)
        let defaults = Phase2Fixture.defaults(self)
        defaults.set(record.id.uuidString, forKey: "selectedMeetingID")
        let coordinator = CaptureCoordinator(speechVocabularySettings: SpeechVocabularySettings(defaults: defaults), defaults: defaults)
        coordinator.history = history
        coordinator.restoreSelection()
        XCTAssertEqual(coordinator.workspaceRecord?.meetingStatus, .draft)
        XCTAssertEqual(coordinator.sessionState, .idle)
        XCTAssertEqual(record.createdAt, created)
        XCTAssertEqual(record.startedAt, started)
        try history.finish(record, sections: [], endedAt: started)
        XCTAssertNotNil(try history.record(id: record.id))
        XCTAssertEqual(record.documents.count, 1)
        XCTAssertEqual(record.userTitle, "Prepared title")
    }

    func testMeetingVocabularyIsolationPrecedenceAndTermRetentionAfterAttachmentRemoval() throws {
        let history = try Phase2Fixture.history()
        let a = try history.createDraft(translateToChinese: false)
        let b = try history.createDraft(translateToChinese: false)
        let defaults = Phase2Fixture.defaults(self)
        let global = SpeechVocabularySettings(defaults: defaults)
        global.save(["xpay", "Personal"])
        try history.attach([.init(fileName: "a.md", content: "XPay")], to: a)
        try history.replaceVocabulary(["XPay"], in: a)
        XCTAssertEqual(a.effectiveVocabulary(global: global.phrases), ["XPay", "Personal"])
        XCTAssertEqual(b.effectiveVocabulary(global: global.phrases), ["xpay", "Personal"])
        XCTAssertEqual(global.phrases, ["xpay", "Personal"])
        try history.removeAttachment(a.documents[0])
        XCTAssertTrue(a.documents.isEmpty)
        XCTAssertEqual(try history.context.fetchCount(FetchDescriptor<MeetingDocument>()), 0)
        XCTAssertEqual(a.confirmedVocabulary, ["XPay"])
    }

    func testDuplicateAttachmentsAreSkippedAndOversizeImportIsAtomic() throws {
        let history = try Phase2Fixture.history()
        let record = try history.createDraft(translateToChinese: false)
        let source = VocabularySourceDocument(fileName: "notes.md", content: "Original")
        try history.attach([source], to: record)
        try history.attach([source], to: record)
        XCTAssertEqual(record.documents.count, 1)
        XCTAssertThrowsError(try history.attach([
            .init(fileName: "small.md", content: "Small"),
            .init(fileName: "large.md", content: String(repeating: "a", count: 3_000_001))
        ], to: record))
        XCTAssertEqual(record.documents.count, 1)
        XCTAssertEqual(record.documents[0].content, "Original")
        record.documents[0].importedAt = .now.addingTimeInterval(3_600)
        try history.attach([.init(fileName: "notes.md", content: "Changed content")], to: record)
        XCTAssertEqual(record.orderedDocuments.map(\.content), ["Original", "Changed content"])
    }

    func testRepeatedNewAttachmentCountsOnceNearMeetingLimit() throws {
        let history = try Phase2Fixture.history()
        let record = try history.createDraft(translateToChinese: false)
        let content = String(repeating: "a", count: VocabularyDocumentLoader.maximumFileBytes)
        try history.attach((1...9).map { .init(fileName: "existing-\($0).md", content: content) }, to: record)
        let added = VocabularySourceDocument(fileName: "new.md", content: content)
        try history.attach([added, added], to: record)
        XCTAssertEqual(record.documents.count, 10)
        XCTAssertEqual(record.documents.filter { $0.fileName == "new.md" }.count, 1)
        XCTAssertThrowsError(try history.attach([.init(fileName: "overflow.md", content: "x")], to: record))
        XCTAssertEqual(record.documents.count, 10)
    }

    func testDeletingDefinitionRetainsHistoryAndMeetingDeletionCascades() throws {
        let history = try Phase2Fixture.history()
        let record = try history.createDraft(translateToChinese: false)
        try history.attach([.init(fileName: "notes.md", content: "XPay")], to: record)
        try history.replaceVocabulary(["XPay"], in: record)
        let definition = record.definitions[0]
        try history.appendInsight(Phase2Fixture.snapshot(record: record, configuration: definition.configuration, kind: .manual))
        history.context.delete(definition)
        try history.save()
        XCTAssertEqual(record.insightSnapshots.count, 1)
        try history.delete(record)
        XCTAssertTrue(try history.context.fetch(FetchDescriptor<MeetingDocument>()).isEmpty)
        XCTAssertTrue(try history.context.fetch(FetchDescriptor<MeetingVocabularyTerm>()).isEmpty)
        XCTAssertTrue(try history.context.fetch(FetchDescriptor<InsightDefinition>()).isEmpty)
        XCTAssertTrue(try history.context.fetch(FetchDescriptor<InsightSnapshot>()).isEmpty)
    }

    func testUserTitleAlwaysTakesPrecedenceOverAITitle() throws {
        let history = try Phase2Fixture.history()
        let record = try history.createDraft(translateToChinese: false)
        record.userTitle = "My chosen title"
        record.aiTitle = "Generated title"
        try history.save()
        XCTAssertEqual(record.displayTitle, "My chosen title")
    }
}
