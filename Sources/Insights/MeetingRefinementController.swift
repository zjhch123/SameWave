import Foundation
import Observation

/// App-session work for one saved meeting. Views only observe and start it.
@MainActor
@Observable
final class MeetingRefinementController {
    let refiner: TranscriptRefiner
    private(set) var isRefining = false
    private(set) var isGeneratingTitle = false
    private(set) var errorMessage: String?
    private(set) var titleErrorMessage: String?
    private let meetingID: UUID
    private let history: MeetingHistoryStore
    private let settings: AISettings
    private let vocabularySettings: SpeechVocabularySettings
    private let providerFactory: () -> (any LLMProvider)?
    @ObservationIgnored private var refinementTask: Task<Void, Never>?
    @ObservationIgnored private var titleTask: Task<Void, Never>?
    @ObservationIgnored private var token = UUID()

    init(meetingID: UUID, settings: AISettings, vocabulary: SpeechVocabularySettings,
         history: MeetingHistoryStore, providerFactory: (() -> (any LLMProvider)?)? = nil) {
        self.meetingID = meetingID
        self.history = history
        self.settings = settings
        self.vocabularySettings = vocabulary
        self.providerFactory = providerFactory ?? { settings.makeProvider() }
        refiner = TranscriptRefiner(settings: settings, vocabularySettings: vocabulary,
                                    providerFactory: providerFactory)
    }

    /// Refine the meeting transcript. When `forceAll` is false and some lines were already
    /// refined during live rolling refinement, only remaining unrefined lines are sent;
    /// when `forceAll` is true (or all lines are already refined), the full transcript is re-refined.
    func start(forceAll: Bool = false) {
        guard !isRefining else { return }
        guard settings.isEnabled else {
            errorMessage = LLMError.disabled.localizedDescription
            return
        }
        do {
            guard let record = try history.record(id: meetingID), record.meetingStatus == .ended else { return }
            let expectedToken = token
            let allLines = record.lines
            let unrefinedLines = allLines.filter { $0.refinedSource == nil && !$0.sourceText.trimmed.isEmpty }
            let linesToRefine = (!forceAll && !unrefinedLines.isEmpty && unrefinedLines.count < allLines.count)
                ? unrefinedLines
                : allLines
            let translateToChinese = record.translateToChinese
            let glossary = record.glossaryJSON
            let vocabulary = record.effectiveVocabulary(global: vocabularySettings.phrases)
            errorMessage = nil
            isRefining = true
            refinementTask = Task { @MainActor [weak self] in
                guard let self else { return }
                defer {
                    if token == expectedToken { isRefining = false; refinementTask = nil }
                }
                do {
                    try Task.checkCancellation()
                    let outcome = try await refiner.refine(lines: linesToRefine, translateToChinese: translateToChinese,
                                                          priorGlossaryJSON: glossary, vocabulary: vocabulary)
                    try Task.checkCancellation()
                    guard token == expectedToken, let owner = try history.record(id: meetingID) else { return }
                    try history.saveRefinement(outcome, to: owner)
                } catch {
                    guard token == expectedToken, !Task.isCancelled else { return }
                    errorMessage = error.localizedDescription
                }
            }
            if record.needsAITitle && !isGeneratingTitle {
                titleErrorMessage = nil
                isGeneratingTitle = true
                let provider = providerFactory()
                titleTask = Task { @MainActor [weak self] in
                    guard let self else { return }
                    defer {
                        if token == expectedToken { isGeneratingTitle = false; titleTask = nil }
                    }
                    do {
                        try Task.checkCancellation()
                        guard let title = try await MeetingTitleGenerator.generateIfNeeded(for: record, provider: provider) else { return }
                        try Task.checkCancellation()
                        guard token == expectedToken, let owner = try history.record(id: meetingID),
                              owner.needsAITitle else { return }
                        try history.saveGeneratedTitle(title, to: owner)
                    } catch {
                        guard token == expectedToken, !Task.isCancelled, record.needsAITitle else { return }
                        titleErrorMessage = String(localized: "Title generation failed. Transcript refinement is unaffected. \(error.localizedDescription)")
                    }
                }
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func invalidate() {
        token = UUID()
        refinementTask?.cancel()
        titleTask?.cancel()
        refinementTask = nil
        titleTask = nil
        refiner.cancel()
        isRefining = false
        isGeneratingTitle = false
        errorMessage = nil
        titleErrorMessage = nil
    }
}
