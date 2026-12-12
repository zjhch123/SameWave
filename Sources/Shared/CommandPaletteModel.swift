import Foundation
import Observation

enum CommandPaletteActionID: String, Hashable, CaseIterable, Sendable {
    case newMeeting
    case toggleRecording
    case finishRecording
    case toggleFloatingSubtitles
    case toggleClickThrough
    case toggleSidebar
    case toggleInspector
    case toggleRefinedOriginal
    case refineTranscript
    case generateInsights
    case addInsight
    case searchTranscript
    case openMeetingSetup
    case exportMarkdown
    case openSettings
    case undoLastAction
}

struct CommandPaletteItem: Identifiable, Equatable, Sendable {
    enum Section: String, CaseIterable, Sendable {
        case actions
        case meetings
    }

    let id: String
    let section: Section
    let title: String
    let subtitle: String?
    let systemImage: String
    let shortcutDisplay: String?
    let keywords: [String]
    let isEnabled: Bool
    let actionID: CommandPaletteActionID?
    let meetingID: UUID?

    init(
        id: String,
        section: Section,
        title: String,
        subtitle: String? = nil,
        systemImage: String,
        shortcutDisplay: String? = nil,
        keywords: [String] = [],
        isEnabled: Bool = true,
        actionID: CommandPaletteActionID? = nil,
        meetingID: UUID? = nil
    ) {
        self.id = id
        self.section = section
        self.title = title
        self.subtitle = subtitle
        self.systemImage = systemImage
        self.shortcutDisplay = shortcutDisplay
        self.keywords = keywords
        self.isEnabled = isEnabled
        self.actionID = actionID
        self.meetingID = meetingID
    }
}

/// Pure, deterministic fuzzy matching for `⌘K` Command Palette items.
enum CommandPaletteMatcher {
    static func filter(_ items: [CommandPaletteItem], query: String) -> [CommandPaletteItem] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return items }
        let scored: [(item: CommandPaletteItem, score: Int, index: Int)] = items.enumerated().compactMap { index, item in
            guard let score = score(query: trimmed, item: item) else { return nil }
            return (item, score, index)
        }
        return scored.sorted { lhs, rhs in
            if lhs.item.section != rhs.item.section {
                return lhs.item.section == .actions
            }
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.index < rhs.index
        }.map(\.item)
    }

    static func score(query: String, item: CommandPaletteItem) -> Int? {
        let normalizedQuery = normalize(query)
        guard !normalizedQuery.isEmpty else { return 0 }

        var best: Int?
        if let titleScore = matchScore(query: normalizedQuery, target: normalize(item.title)) {
            best = max(best ?? .min, titleScore + 40)
        }
        if let subtitle = item.subtitle,
           let subtitleScore = matchScore(query: normalizedQuery, target: normalize(subtitle)) {
            best = max(best ?? .min, subtitleScore + 10)
        }
        for keyword in item.keywords {
            if let keywordScore = matchScore(query: normalizedQuery, target: normalize(keyword)) {
                best = max(best ?? .min, keywordScore)
            }
        }
        return best
    }

    private static func normalize(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func matchScore(query: String, target: String) -> Int? {
        guard !query.isEmpty, !target.isEmpty else { return nil }
        if target == query { return 1_000 }
        if target.hasPrefix(query) { return 850 - min(target.count - query.count, 100) }
        if let range = target.range(of: query) {
            let startOffset = target.distance(from: target.startIndex, to: range.lowerBound)
            let atBoundary = startOffset == 0 || isBoundary(target[target.index(before: range.lowerBound)])
            return (atBoundary ? 720 : 580) - min(startOffset, 120)
        }

        // Ordered subsequence fuzzy match (handles acronyms like "gi" -> "Generate Insights").
        let queryChars = Array(query)
        let targetChars = Array(target)
        var qIndex = 0
        var consecutive = 0
        var totalScore = 260
        var firstMatch = -1
        var lastMatch = -1

        for (tIndex, ch) in targetChars.enumerated() where qIndex < queryChars.count {
            if ch == queryChars[qIndex] {
                if firstMatch < 0 { firstMatch = tIndex }
                if lastMatch >= 0 && tIndex == lastMatch + 1 {
                    consecutive += 1
                    totalScore += 18 + consecutive * 6
                } else {
                    consecutive = 0
                    if tIndex == 0 || isBoundary(targetChars[tIndex - 1]) {
                        totalScore += 28
                    } else if lastMatch >= 0 {
                        totalScore -= min(tIndex - lastMatch - 1, 12)
                    }
                }
                lastMatch = tIndex
                qIndex += 1
            }
        }

        guard qIndex == queryChars.count else { return nil }
        let span = max(0, lastMatch - firstMatch)
        return max(1, totalScore - min(span * 2, 120))
    }

    private static func isBoundary(_ character: Character) -> Bool {
        character.isWhitespace || character == "-" || character == "/" || character == "·" || character == "("
    }
}

/// Shared main-window UI coordination state connecting menu bar commands,
/// keyboard shortcuts, the `⌘K` command palette, `⌘F` transcript search, and sheets.
@MainActor
@Observable
final class WorkspaceUIState {
    var sidebarOpen = true
    var isCommandPalettePresented = false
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

    func openCommandPalette() {
        isCommandPalettePresented = true
    }

    func closeCommandPalette() {
        isCommandPalettePresented = false
    }

    func toggleCommandPalette() {
        isCommandPalettePresented.toggle()
    }

    func openTranscriptSearch() {
        isTranscriptSearchPresented = true
    }

    func closeTranscriptSearch() {
        isTranscriptSearchPresented = false
        transcriptSearch.reset()
    }
}
