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

    // MARK: - WorkspaceUIState

    func testWorkspaceUIStateControlsSearchSidebarAndSheets() {
        let state = WorkspaceUIState()
        XCTAssertTrue(state.sidebarOpen)
        XCTAssertFalse(state.isTranscriptSearchPresented)
        XCTAssertTrue(state.showEndedRefined)

        state.openTranscriptSearch()
        XCTAssertTrue(state.isTranscriptSearchPresented)
        state.transcriptSearch.query = "XPay"

        state.closeTranscriptSearch()
        XCTAssertFalse(state.isTranscriptSearchPresented)
        XCTAssertEqual(state.transcriptSearch.query, "")

        state.sidebarOpen = false
        XCTAssertFalse(state.sidebarOpen)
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
        XCTAssertNil(editor.vocabularyMessage, "Undo toast handles removal confirmation without a duplicate inline message")

        XCTAssertTrue(undoCenter.undo())
        XCTAssertEqual(Set(editor.phrases), ["XPay", "SwiftData", "Kusto"])
        XCTAssertNil(editor.vocabularyMessage)

        editor.remove("XPay", undoCenter: nil)
        XCTAssertEqual(editor.vocabularyMessage, String(localized: "Term removed"))
    }

    func testZeroVisibleShortcutGlyphsInUIStringsAndTooltips() throws {
        let repoRoot = URL(filePath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let sourcesDir = repoRoot.appending(path: "Sources")
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(
            at: sourcesDir,
            includingPropertiesForKeys: nil
        ))
        let forbidden = ["⌘", "⇧", "⌥", "⌃", "Cmd+", "Ctrl+", "Option+", "Shift+", "Command+", "(Return)", "(Esc)"]
        var violations: [String] = []

        for case let fileURL as URL in enumerator where fileURL.pathExtension == "swift" {
            let text = try String(contentsOf: fileURL, encoding: .utf8)
            for (index, rawLine) in text.components(separatedBy: .newlines).enumerated() {
                let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("//") { continue }
                let codePart = rawLine.components(separatedBy: "//").first ?? rawLine
                for token in forbidden where codePart.contains(token) {
                    violations.append("\(fileURL.lastPathComponent):\(index + 1) contains '\(token)'")
                }
            }
        }
        XCTAssertTrue(violations.isEmpty, "Visible UI strings/tooltips must not display keyboard shortcuts:\n\(violations.joined(separator: "\n"))")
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

    // MARK: - Floating Subtitle Lock/Unlock & Auto-Hide Transitions

    func testFloatingSubtitleControllerResetsClickThroughOnInitAndHide() {
        let defaults = Phase2Fixture.defaults(self)
        let settings = EngineSettings(defaults: defaults)
        settings.overlayClickThrough = true

        let coordinator = CaptureCoordinator(
            speechVocabularySettings: SpeechVocabularySettings(defaults: defaults),
            engineSettings: settings,
            defaults: defaults
        )
        let controller = FloatingSubtitlePanelController(
            coordinator: coordinator,
            settings: settings,
            onShowMainWindow: {}
        )
        defer { controller.close() }

        XCTAssertFalse(controller.isVisible)
        XCTAssertFalse(settings.overlayClickThrough, "Init must clear a stale persisted click-through lock while hidden")

        controller.show()
        controller.setClickThrough(true)
        XCTAssertTrue(controller.isVisible)
        XCTAssertTrue(settings.overlayClickThrough)
        XCTAssertEqual(controller.panelIgnoresMouseEvents, true)

        controller.hide()
        XCTAssertFalse(controller.isVisible)
        XCTAssertFalse(settings.overlayClickThrough, "Hiding floating subtitles must reset click-through to unlocked")
        XCTAssertEqual(controller.panelIgnoresMouseEvents, false)

        controller.show()
        controller.setClickThrough(true)
        controller.close()
        XCTAssertFalse(controller.isVisible)
        XCTAssertFalse(settings.overlayClickThrough, "Closing floating subtitles must reset click-through to unlocked")
    }

    func testFloatingSubtitleWorkspaceModeAndAutoHideTransitions() throws {
        let history = try Phase2Fixture.history()
        let draft = try history.createDraft(translateToChinese: false)
        let endedA = try history.createDraft(translateToChinese: false)
        try history.finish(endedA, sections: [], endedAt: .now)
        let endedB = try history.createDraft(translateToChinese: false)
        try history.finish(endedB, sections: [], endedAt: .now)

        XCTAssertEqual(
            FloatingSubtitleWorkspaceMode(selectedRecord: nil, workspaceRecord: draft, isRunning: false),
            .activeOrDraft
        )
        XCTAssertEqual(
            FloatingSubtitleWorkspaceMode(selectedRecord: nil, workspaceRecord: draft, isRunning: true),
            .activeOrDraft
        )
        XCTAssertEqual(
            FloatingSubtitleWorkspaceMode(selectedRecord: endedA, workspaceRecord: endedA, isRunning: true),
            .activeOrDraft,
            "Active capture takes precedence while running"
        )
        XCTAssertEqual(
            FloatingSubtitleWorkspaceMode(selectedRecord: endedA, workspaceRecord: endedA, isRunning: false),
            .ended(endedA.id)
        )
        XCTAssertEqual(
            FloatingSubtitleWorkspaceMode(selectedRecord: nil, workspaceRecord: nil, isRunning: false),
            .empty
        )

        // Draft/Recording/Paused -> Ended (including stop() finishing into Ended)
        XCTAssertTrue(shouldAutoHideFloatingSubtitles(from: .activeOrDraft, to: .ended(endedA.id)))
        // Ended A -> Ended B
        XCTAssertTrue(shouldAutoHideFloatingSubtitles(from: .ended(endedA.id), to: .ended(endedB.id)))
        // Active/Draft -> Empty (deleting last meeting)
        XCTAssertTrue(shouldAutoHideFloatingSubtitles(from: .activeOrDraft, to: .empty))
        // Ended -> Empty
        XCTAssertTrue(shouldAutoHideFloatingSubtitles(from: .ended(endedA.id), to: .empty))

        // Staying on Ended (e.g. explicit manual show() via menu or shortcut) must NOT auto-hide
        XCTAssertFalse(shouldAutoHideFloatingSubtitles(from: .ended(endedA.id), to: .ended(endedA.id)))
        // Staying on Empty must NOT auto-hide
        XCTAssertFalse(shouldAutoHideFloatingSubtitles(from: .empty, to: .empty))
        // Returning to Draft/Active from Ended or Empty must NOT auto-hide
        XCTAssertFalse(shouldAutoHideFloatingSubtitles(from: .ended(endedA.id), to: .activeOrDraft))
        XCTAssertFalse(shouldAutoHideFloatingSubtitles(from: .empty, to: .activeOrDraft))
        XCTAssertFalse(shouldAutoHideFloatingSubtitles(from: .activeOrDraft, to: .activeOrDraft))
    }
}
