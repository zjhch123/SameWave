import Foundation
import Observation

/// Shared main-window UI coordination state connecting menu bar commands,
/// keyboard shortcuts, `⌘F` transcript search, and contextual sheets.
@MainActor
@Observable
final class WorkspaceUIState {
    var sidebarOpen = true
    var isTranscriptSearchPresented = false
    var isMeetingSetupPresented = false
    var isAddInsightPresented = false
    var showEndedRefined = true
    var inspectorToggleToken = 0
    var inspectorRevealToken = 0
    let transcriptSearch = TranscriptSearchState()

    func toggleInspector() {
        inspectorToggleToken += 1
    }

    func revealInspector() {
        inspectorRevealToken += 1
    }

    func openTranscriptSearch() {
        isTranscriptSearchPresented = true
    }

    func closeTranscriptSearch() {
        isTranscriptSearchPresented = false
        transcriptSearch.reset()
    }
}
