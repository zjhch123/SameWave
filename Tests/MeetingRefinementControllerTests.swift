import SwiftData
import XCTest
@testable import SameWave

@MainActor
final class MeetingRefinementControllerTests: XCTestCase {
    func testSwitchingAndConcurrentMeetingsRetainProgressAndSaveToTheirOwners() async throws {
        let (history, coordinator, settings, provider) = try environment()
        let first = try meeting(history, name: "First", count: 41, needsTitle: true)
        let second = try meeting(history, name: "Second")
        await coordinator.openHistory(first)
        let refinement = try XCTUnwrap(coordinator.refinement(for: first, settings: settings, providerFactory: { provider }))
        refinement.start()
        refinement.start()
        try await Phase2Fixture.waitUntil { await provider.count == 2 }
        await provider.completeGlossary()
        try await Phase2Fixture.waitUntil { await provider.count == 4 }
        XCTAssertTrue(refinement.isRefining)
        XCTAssertTrue(refinement.isGeneratingTitle)
        await coordinator.openHistory(second)
        let other = try XCTUnwrap(coordinator.refinement(for: second, settings: settings, providerFactory: { provider }))
        other.start()
        try await Phase2Fixture.waitUntil { await provider.count == 5 }
        XCTAssertTrue(coordinator.backgroundActivity(for: first.id)?.contains("Refining transcript") == true)
        await provider.completeTranscript(containing: "First 0", indices: 0..<21, prefix: "First refined")
        try await Phase2Fixture.waitUntil { refinement.refiner.state == .refining(done: 1, total: 2) }
        await provider.completeTranscript(containing: "Second 0", indices: 0..<1, prefix: "Second refined")
        try await Phase2Fixture.waitUntil { !other.isRefining }
        XCTAssertEqual(second.lines.first?.refinedSource, "Second refined 0")
        XCTAssertEqual(second.lines.first?.refinedTarget, "Second refined 0")
        await coordinator.openHistory(first)
        XCTAssertTrue(coordinator.refinement(for: first, settings: settings) === refinement)
        XCTAssertEqual(refinement.refiner.state, .refining(done: 1, total: 2))
        await coordinator.openHistory(second)
        await provider.completeTitle("First Meeting Title")
        await provider.completeTranscript(containing: "[21]", indices: 21..<41, prefix: "First refined")
        try await Phase2Fixture.waitUntil { !refinement.isRefining && !refinement.isGeneratingTitle }
        XCTAssertNotNil(first.refinedAt)
        XCTAssertEqual(first.aiTitle, "First Meeting Title")
        XCTAssertEqual(first.lines.sorted { $0.orderIndex < $1.orderIndex }.map(\.refinedSource),
                       (0..<41).map { "First refined \($0)" })
        XCTAssertEqual(first.lines.first { $0.orderIndex == 0 }?.sourceText, "First 0")
        XCTAssertNil(coordinator.backgroundActivity(for: first.id))
        XCTAssertEqual(coordinator.workspaceRecord?.id, second.id)
    }

    func testDeletionInvalidatesRefinementAndTitleEvenWhenProviderIgnoresCancellation() async throws {
        let (history, coordinator, settings, provider) = try environment()
        let record = try meeting(history, name: "Deleted", count: 9, needsTitle: true)
        let id = record.id
        await coordinator.openHistory(record)
        let refinement = try XCTUnwrap(coordinator.refinement(for: record, settings: settings, providerFactory: { provider }))
        refinement.start()
        try await Phase2Fixture.waitUntil { await provider.count == 2 }
        coordinator.delete(record)
        XCTAssertNil(coordinator.refinements[id])
        XCTAssertFalse(refinement.isRefining)
        await provider.completeTranscript(containing: "Deleted 0", indices: 0..<8, prefix: "Late")
        await provider.completeTitle("Late Title")
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertNil(try history.record(id: id))
        XCTAssertTrue(try history.context.fetch(FetchDescriptor<TranscriptLine>()).isEmpty)
        let count = await provider.count
        XCTAssertEqual(count, 2, "Cancellation must prevent late writes or additional requests")
        XCTAssertNil(coordinator.backgroundActivity(for: id))
    }

    func testFailureSurvivesNavigationAndRetryDoesNotAffectAnotherMeeting() async throws {
        let (history, coordinator, settings, provider) = try environment()
        let record = try meeting(history, name: "Retry")
        let other = try meeting(history, name: "Other")
        let refinement = try XCTUnwrap(coordinator.refinement(for: record, settings: settings, providerFactory: { provider }))
        refinement.start()
        try await Phase2Fixture.waitUntil { await provider.count == 1 }
        await coordinator.openHistory(other)
        await provider.failAll()
        try await Phase2Fixture.waitUntil { !refinement.isRefining }
        XCTAssertEqual(refinement.errorMessage, LLMError.rateLimited.localizedDescription)
        await coordinator.openHistory(record)
        XCTAssertTrue(coordinator.refinements[record.id] === refinement)
        XCTAssertNil(record.refinedAt)
        refinement.start()
        XCTAssertNil(refinement.errorMessage)
        try await Phase2Fixture.waitUntil { await provider.count == 2 }
        await provider.completeTranscript(containing: "Retry 0", indices: 0..<1, prefix: "Recovered")
        try await Phase2Fixture.waitUntil { !refinement.isRefining }
        XCTAssertEqual(record.lines.first?.refinedSource, "Recovered 0")
        XCTAssertNil(other.refinedAt)
    }

    func testDeletionDuringGlossaryScanPreventsBatchDispatch() async throws {
        let (history, coordinator, settings, provider) = try environment()
        let record = try meeting(history, name: "Deleted scan", count: 81)
        let id = record.id
        let controller = try XCTUnwrap(coordinator.refinement(for: record, settings: settings, providerFactory: { provider }))
        controller.start()
        try await Phase2Fixture.waitUntil { await provider.count == 1 }
        coordinator.delete(record)
        await provider.completeGlossary()
        try await Task.sleep(for: .milliseconds(30))
        let count = await provider.count
        XCTAssertEqual(count, 1)
        XCTAssertFalse(controller.isRefining)
        XCTAssertNil(try history.record(id: id))
    }

    func testUserTitleSavedInAnotherViewRejectsBackgroundTitleWithoutAffectingRefinement() async throws {
        let (history, coordinator, settings, provider) = try environment()
        let record = try meeting(history, name: "User", needsTitle: true)
        let refinement = try XCTUnwrap(coordinator.refinement(for: record, settings: settings, providerFactory: { provider }))
        refinement.start()
        try await Phase2Fixture.waitUntil { await provider.count == 2 }
        await coordinator.startNewMeeting()
        record.userTitle = "My Saved Title"
        try history.save()
        await provider.completeTitle("Obsolete AI Title")
        await provider.completeTranscript(containing: "User 0", indices: 0..<1, prefix: "Refined")
        try await Phase2Fixture.waitUntil { !refinement.isRefining && !refinement.isGeneratingTitle }
        XCTAssertEqual(record.displayTitle, "My Saved Title")
        XCTAssertNil(record.aiTitle)
        XCTAssertNotNil(record.refinedAt)
        XCTAssertNil(refinement.titleErrorMessage)
    }

    func testFailedBatchPreservesSuccessfulBatchesAndOriginalLines() async throws {
        let (history, coordinator, settings, provider) = try environment()
        let record = try meeting(history, name: "Partial", count: 41)
        let refinement = try XCTUnwrap(coordinator.refinement(for: record, settings: settings, providerFactory: { provider }))
        refinement.start()
        try await Phase2Fixture.waitUntil { await provider.count == 1 }
        await provider.completeGlossary()
        try await Phase2Fixture.waitUntil { await provider.count == 3 }
        await provider.completeTranscript(containing: "Partial 0", indices: 0..<21, prefix: "Refined")
        try await Phase2Fixture.waitUntil { refinement.refiner.state == .refining(done: 1, total: 2) }
        await provider.failAll()
        try await Phase2Fixture.waitUntil { !refinement.isRefining }
        XCTAssertNotNil(record.refinedAt)
        XCTAssertEqual(record.lines.filter { $0.refinedSource != nil }.count, 21)
        XCTAssertEqual(record.lines.first { $0.orderIndex == 40 }?.sourceText, "Partial 40")
        XCTAssertNil(record.lines.first { $0.orderIndex == 40 }?.refinedSource)
    }

    func testRefinementFreezesMergedMeetingAndPersonalVocabulary() async throws {
        let defaults = Phase2Fixture.defaults(self)
        let personal = SpeechVocabularySettings(defaults: defaults)
        personal.save(["PersonalTerm", "SharedTerm"])
        let history = try Phase2Fixture.history()
        let record = try meeting(history, name: "Vocabulary")
        try history.replaceVocabulary(["MeetingTerm", "SharedTerm"], in: record)
        let provider = ControlledRefinementProvider()
        let controller = MeetingRefinementController(
            meetingID: record.id, settings: AISettings(defaults: defaults), vocabulary: personal,
            history: history, providerFactory: { provider }
        )
        controller.start()
        personal.save(["LaterTerm"])
        try await Phase2Fixture.waitUntil { await provider.count == 1 }
        let systems = await provider.systems
        let system = try XCTUnwrap(systems.first)
        XCTAssertTrue(system.contains("- PersonalTerm"))
        XCTAssertTrue(system.contains("- MeetingTerm"))
        XCTAssertEqual(system.components(separatedBy: "- SharedTerm").count - 1, 1)
        XCTAssertFalse(system.contains("LaterTerm"))
        await provider.completeTranscript(containing: "Vocabulary 0", indices: 0..<1, prefix: "Refined")
        try await Phase2Fixture.waitUntil { !controller.isRefining }
    }

    func testOmittedFillerClearsHallucinatedTargetThroughPersistenceAndDisplay() async throws {
        let (history, coordinator, settings, provider) = try environment()
        let record = try meeting(history, name: "Filler", count: 2, translateToChinese: true)
        let filler = try XCTUnwrap(record.lines.first { $0.orderIndex == 1 })
        filler.sourceText = "Um"
        filler.targetText = "This was an unrelated hallucinated translation."
        try history.save()
        let controller = try XCTUnwrap(coordinator.refinement(for: record, settings: settings, providerFactory: { provider }))
        controller.start()
        try await Phase2Fixture.waitUntil { await provider.count == 1 }
        await provider.completeTranscript(containing: "Filler 0", indices: 0..<1, prefix: "Clean")
        try await Phase2Fixture.waitUntil { !controller.isRefining }
        XCTAssertEqual(filler.refinedSource, "")
        XCTAssertEqual(filler.refinedTarget, "")
        XCTAssertEqual(filler.displaySource(refined: true), "")
        XCTAssertEqual(filler.displayTarget(refined: true), "")
        XCTAssertEqual(filler.displayTarget(refined: false), "This was an unrelated hallucinated translation.")
        XCTAssertEqual(filler.sourceText, "Um")
    }

    func testRefinementSaveFailureRestoresOnlyItsFieldsAndCanBeRetried() throws {
        let history = try Phase2Fixture.history()
        let record = try meeting(history, name: "Original", translateToChinese: true)
        let other = try meeting(history, name: "Other")
        other.userTitle = "Unrelated pending edit"
        let data = Data(#"{"i":0,"source":"Corrected","target":"修正"}"#.utf8)
        let line = try JSONDecoder().decode(TranscriptRefiner.RefinedLine.self, from: data)
        let outcome = TranscriptRefiner.Outcome(byIndex: [0: line], glossaryJSON: "[]")
        XCTAssertThrowsError(try history.saveRefinement(outcome, to: record, persist: { _ in
            throw CocoaError(.fileWriteOutOfSpace)
        }))
        XCTAssertNil(record.refinedAt)
        XCTAssertNil(record.lines.first?.refinedSource)
        XCTAssertNil(record.glossaryJSON)
        XCTAssertEqual(other.userTitle, "Unrelated pending edit")
        try history.saveRefinement(outcome, to: record)
        XCTAssertEqual(record.lines.first?.refinedSource, "Corrected")
        XCTAssertEqual(record.lines.first?.refinedTarget, "修正")
        XCTAssertEqual(record.lines.first?.sourceText, "Original 0")
    }

    private func environment() throws -> (MeetingHistoryStore, CaptureCoordinator, AISettings, ControlledRefinementProvider) {
        let defaults = Phase2Fixture.defaults(self)
        let settings = AISettings(defaults: defaults)
        let history = try Phase2Fixture.history()
        let coordinator = CaptureCoordinator(speechVocabularySettings: SpeechVocabularySettings(defaults: defaults), defaults: defaults)
        coordinator.history = history
        let provider = ControlledRefinementProvider()
        addTeardownBlock { await provider.failAll() }
        return (history, coordinator, settings, provider)
    }

    private func meeting(_ history: MeetingHistoryStore, name: String, count: Int = 1,
                         needsTitle: Bool = false, translateToChinese: Bool = false) throws -> MeetingRecord {
        let record = try history.createDraft(translateToChinese: translateToChinese)
        record.userTitle = needsTitle ? "" : name
        let sections = (0..<count).map { index in
            var section = Section(id: index, speaker: .remote)
            section.committedSource = ["\(name) \(index)"]
            return section
        }
        try history.finish(record, sections: sections, endedAt: .now)
        return record
    }
}

actor ControlledRefinementProvider: LLMProvider {
    private var requests: [(user: String, schema: String)] = []
    private var pending: [Int: CheckedContinuation<String, Error>] = [:]
    var count: Int { requests.count }
    private(set) var systems: [String] = []

    func complete(system: String, user: String, schema: LLMResponseSchema) async throws -> String {
        let index = requests.count
        requests.append((user, schema.name))
        systems.append(system)
        // Deliberately ignore cancellation so the app must enforce ownership itself.
        return try await withCheckedThrowingContinuation { pending[index] = $0 }
    }

    func completeTranscript(containing text: String, indices: Range<Int>, prefix: String) {
        guard let index = pending.keys.sorted().first(where: {
            requests[$0].schema != "meeting_title" && requests[$0].schema != "transcript_glossary"
                && requests[$0].user.contains(text)
        }) else { return }
        let lines = indices.map { "{\"i\":\($0),\"source\":\"\(prefix) \($0)\",\"target\":null}" }.joined(separator: ",")
        pending.removeValue(forKey: index)?.resume(returning: "{\"glossary\":[],\"lines\":[\(lines)]}")
    }

    func completeGlossary() {
        guard let index = pending.keys.first(where: { requests[$0].schema == "transcript_glossary" }) else { return }
        pending.removeValue(forKey: index)?.resume(returning: #"{"glossary":[]}"#)
    }

    func completeTitle(_ title: String) {
        guard let index = pending.keys.first(where: { requests[$0].schema == "meeting_title" }) else { return }
        pending.removeValue(forKey: index)?.resume(returning: "{\"title\":\"\(title)\"}")
    }

    func failAll() {
        for continuation in pending.values { continuation.resume(throwing: LLMError.rateLimited) }
        pending.removeAll()
    }
}
