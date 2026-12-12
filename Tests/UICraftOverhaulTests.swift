import SwiftData
import XCTest
@testable import SameWave

@MainActor
final class UICraftOverhaulTests: XCTestCase {
    // MARK: - UndoToastCenter

    func testUndoToastRestoresAndPreventsCommit() {
        let center = UndoToastCenter()
        var committed = false
        var undone = false

        center.enqueue(
            message: "Removed insight",
            duration: 10,
            onUndo: { undone = true },
            onCommit: { committed = true }
        )

        XCTAssertTrue(center.canUndo)
        XCTAssertEqual(center.currentToast?.message, "Removed insight")
        XCTAssertTrue(center.undo())
        XCTAssertTrue(undone)
        XCTAssertFalse(committed)
        XCTAssertFalse(center.canUndo)
        XCTAssertNil(center.currentToast)
    }

    func testUndoToastCommitsPreviousWhenReplacedOrExplicitlyCommitted() {
        let center = UndoToastCenter()
        var firstCommitted = false
        var secondCommitted = false

        center.enqueue(message: "First", duration: 10, onUndo: {}, onCommit: { firstCommitted = true })
        XCTAssertFalse(firstCommitted)

        center.enqueue(message: "Second", duration: 10, onUndo: {}, onCommit: { secondCommitted = true })
        XCTAssertTrue(firstCommitted, "Replacing an active undo toast must commit the previous pending action")
        XCTAssertFalse(secondCommitted)

        center.commitPending()
        XCTAssertTrue(secondCommitted)
        XCTAssertFalse(center.canUndo)
    }

    func testUndoToastAutoCommitsAfterDuration() async throws {
        let center = UndoToastCenter()
        var committed = false

        center.enqueue(message: "Auto commit", duration: 0.08, onUndo: {}, onCommit: { committed = true })
        try await Phase2Fixture.waitUntil { committed }
        XCTAssertFalse(center.canUndo)
    }

    // MARK: - CommandPaletteMatcher

    func testCommandPaletteFuzzyMatchingAndRanking() {
        let items: [CommandPaletteItem] = [
            CommandPaletteItem(
                id: "new",
                section: .actions,
                title: "New Meeting",
                subtitle: "Create a fresh meeting draft",
                systemImage: "plus",
                keywords: ["draft", "create"],
                actionID: .newMeeting
            ),
            CommandPaletteItem(
                id: "gen",
                section: .actions,
                title: "Generate Insights",
                subtitle: "Analyze meeting summary",
                systemImage: "sparkles",
                keywords: ["ai", "summary"],
                actionID: .generateInsights
            ),
            CommandPaletteItem(
                id: "m1",
                section: .meetings,
                title: "Q4 XPay Architecture Review",
                subtitle: "Today",
                systemImage: "clock",
                meetingID: UUID()
            )
        ]

        // Empty query preserves section order
        XCTAssertEqual(CommandPaletteMatcher.filter(items, query: "").map(\.id), ["new", "gen", "m1"])

        // Prefix match ranks first
        XCTAssertEqual(CommandPaletteMatcher.filter(items, query: "gen").map(\.id), ["gen"])

        // Subsequence fuzzy match works and ranks exact initials first
        XCTAssertEqual(CommandPaletteMatcher.filter(items, query: "nm").first?.id, "new")
        XCTAssertEqual(CommandPaletteMatcher.filter(items, query: "nwm").map(\.id), ["new"])
        XCTAssertEqual(CommandPaletteMatcher.filter(items, query: "xpay").map(\.id), ["m1"])

        // Keyword match works
        XCTAssertEqual(CommandPaletteMatcher.filter(items, query: "summary").map(\.id), ["gen"])

        // Unmatched query yields empty state
        XCTAssertTrue(CommandPaletteMatcher.filter(items, query: "zzzz-no-match").isEmpty)
    }

    // MARK: - TranscriptSearchEngine & State

    func testTranscriptSearchFindsAndCyclesMatchesCaseInsensitively() {
        let text = "We checked XPay metrics.\nThen xpay rollout passed.\nFinal XPAY check."
        let ranges = TranscriptSearchEngine.matchRanges(query: "xpay", in: text)
        XCTAssertEqual(ranges.count, 3)

        let state = TranscriptSearchState()
        state.query = "xpay"
        state.syncMatchCount(ranges.count)
        XCTAssertEqual(state.activeIndex, 0)
        XCTAssertEqual(state.countDisplayText, "1 / 3")

        state.nextMatch()
        XCTAssertEqual(state.activeIndex, 1)
        XCTAssertEqual(state.countDisplayText, "2 / 3")

        state.nextMatch()
        XCTAssertEqual(state.activeIndex, 2)
        state.nextMatch()
        XCTAssertEqual(state.activeIndex, 0, "Next wraps around from last match to first")

        state.previousMatch()
        XCTAssertEqual(state.activeIndex, 2, "Previous wraps around from first match to last")

        state.syncMatchCount(0)
        XCTAssertEqual(state.countDisplayText, String(localized: "No matches"))
    }

    // MARK: - Optimistic Delete & Undo Restoration

    func testOptimisticMeetingDeleteRestoresOnUndoAndCommitsWhenFinalized() async throws {
        let defaults = Phase2Fixture.defaults(self)
        let history = try Phase2Fixture.history()
        let coordinator = CaptureCoordinator(
            speechVocabularySettings: SpeechVocabularySettings(defaults: defaults),
            defaults: defaults
        )
        coordinator.history = history

        let first = try history.createDraft(translateToChinese: false)
        first.userTitle = "Quarterly Review"
        var section = Section(id: 0, speaker: .mine)
        section.committedSource = ["Launch approved for Friday."]
        try history.finish(first, sections: [section], endedAt: .now)
        try history.replaceVocabulary(["XPay"], in: first)
        try history.attach([.init(fileName: "plan.md", content: "# Plan")], to: first)
        try history.appendInsight(Phase2Fixture.snapshot(record: first))

        let second = try history.createDraft(translateToChinese: false)
        second.userTitle = "Design Sync"
        try history.finish(second, sections: [section], endedAt: .now)

        await coordinator.openHistory(first)
        XCTAssertEqual(coordinator.selectedHistoryRecord?.id, first.id)

        // Optimistic delete hides the meeting immediately and switches selection.
        coordinator.requestDelete(first)
        XCTAssertTrue(coordinator.pendingDeletedRecordIDs.contains(first.id))
        XCTAssertNotEqual(coordinator.selectedHistoryRecord?.id, first.id)
        XCTAssertTrue(coordinator.undoCenter.canUndo)

        // Undoing restores visibility, selection, lines, docs, vocab, and snapshots intact.
        XCTAssertTrue(coordinator.undoCenter.undo())
        XCTAssertFalse(coordinator.pendingDeletedRecordIDs.contains(first.id))
        XCTAssertEqual(coordinator.selectedHistoryRecord?.id, first.id)
        XCTAssertEqual(first.lines.count, 1)
        XCTAssertEqual(first.documents.count, 1)
        XCTAssertEqual(first.confirmedVocabulary, ["XPay"])
        XCTAssertEqual(first.insightSnapshots.count, 1)

        // Requesting delete again and committing permanently deletes the SwiftData record.
        coordinator.requestDelete(first)
        coordinator.undoCenter.commitPending()
        XCTAssertFalse(coordinator.pendingDeletedRecordIDs.contains(first.id))
        XCTAssertNil(try history.record(id: first.id))
    }

    func testOptimisticInsightDefinitionRemovalRestoresIdentityAndOrderOnUndo() async throws {
        let defaults = Phase2Fixture.defaults(self)
        let history = try Phase2Fixture.history()
        let coordinator = CaptureCoordinator(
            speechVocabularySettings: SpeechVocabularySettings(defaults: defaults),
            defaults: defaults
        )
        coordinator.history = history

        let record = try history.createDraft(translateToChinese: false, insightTemplates: [
            .init(title: "Risks", prompt: "List risks"),
            .init(title: "Decisions", prompt: "List decisions"),
            .init(title: "Follow-ups", prompt: "List follow-ups")
        ])
        let middle = record.orderedDefinitions[1]
        let middleID = middle.id
        let middleOrder = middle.orderIndex

        coordinator.removeDefinition(middle, from: record)
        XCTAssertEqual(record.orderedDefinitions.map(\.title), ["Risks", "Follow-ups"])
        XCTAssertTrue(coordinator.undoCenter.canUndo)

        XCTAssertTrue(coordinator.undoCenter.undo())
        XCTAssertEqual(record.orderedDefinitions.map(\.title), ["Risks", "Decisions", "Follow-ups"])
        XCTAssertEqual(record.orderedDefinitions[1].id, middleID)
        XCTAssertEqual(record.orderedDefinitions[1].orderIndex, middleOrder)
    }

    func testOptimisticVocabularyRemovalRestoresOnUndo() throws {
        let defaults = Phase2Fixture.defaults(self)
        let aiSettings = AISettings(defaults: defaults)
        let vocabSettings = SpeechVocabularySettings(defaults: defaults)
        vocabSettings.save(["XPay", "SwiftData", "Kusto"])
        let editor = VocabularyEditorStore(aiSettings: aiSettings, settings: vocabSettings)
        let undoCenter = UndoToastCenter()

        editor.remove("SwiftData", undoCenter: undoCenter)
        XCTAssertEqual(editor.phrases, ["XPay", "Kusto"])
        XCTAssertTrue(undoCenter.canUndo)

        XCTAssertTrue(undoCenter.undo())
        XCTAssertEqual(Set(editor.phrases), ["XPay", "SwiftData", "Kusto"])
    }

    func testOptimisticMeetingRenamePersists() throws {
        let defaults = Phase2Fixture.defaults(self)
        let history = try Phase2Fixture.history()
        let coordinator = CaptureCoordinator(
            speechVocabularySettings: SpeechVocabularySettings(defaults: defaults),
            defaults: defaults
        )
        coordinator.history = history
        let record = try history.createDraft(translateToChinese: false)

        coordinator.renameMeeting(record, title: "  Q4 Launch Readiness  ")
        XCTAssertEqual(record.userTitle, "Q4 Launch Readiness")
        XCTAssertEqual(try history.record(id: record.id)?.userTitle, "Q4 Launch Readiness")
    }
}
