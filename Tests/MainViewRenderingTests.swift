import AppKit
import SwiftData
import SwiftUI
import Vision
import XCTest
@testable import SameWave

@MainActor
final class MainViewRenderingTests: XCTestCase {
    private var validatesAccessibility = false

    func testRemainingIssuesLightAndDark() async throws {
        try await renderRemainingIssueSurfaces()
    }

    func testRemainingIssuesNativeAccessibilityWhenUnlocked() async throws {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        try XCTSkipIf(session?["CGSSessionScreenIsLocked"] as? Bool == true,
                      "The screen is locked; native accessibility requires an unlocked WindowServer session.")
        validatesAccessibility = true
        defer { validatesAccessibility = false }
        try await renderRemainingIssueSurfaces()
    }

    private func renderRemainingIssueSurfaces() async throws {
        let defaults = Phase2Fixture.defaults(self)
        defaults.set(true, forKey: "inspectorOpen")
        defaults.set(300.0, forKey: "inspectorWidth")
        let history = try Phase2Fixture.history()
        let ai = AISettings(defaults: defaults, initialAPIKey: "test-key")
        let vocabulary = SpeechVocabularySettings(defaults: defaults)
        let coordinator = CaptureCoordinator(speechVocabularySettings: vocabulary, defaults: defaults)
        coordinator.history = history
        coordinator.insights = InsightEngine(settings: ai, history: history)
        let navigation = Phase2Fixture.settingsNavigation(ai, defaults: defaults)
        let record = try history.createDraft(translateToChinese: false, insightTemplates: [
            .init(title: "Delivery Risks", prompt: "Review delivery risks"),
            .init(title: "Decisions", prompt: "Review decisions")
        ])
        record.userTitle = "Weekly Planning"
        var section = Section(id: 0, speaker: .mine)
        section.committedSource = ["Original planning transcript."]
        try history.finish(record, sections: [section], endedAt: .now)
        record.refinedAt = .now
        record.lines[0].refinedSource = "Saved refined transcript."
        try history.save()
        try history.appendInsight(.init(id: UUID(),
            input: Phase2Fixture.input(record: record, configuration: record.orderedDefinitions[0].configuration, kind: .manual),
            completedAt: .now, result: .init(conclusion: "Saved analysis stays readable.", points: [])))
        try history.appendInsight(.init(id: UUID(),
            input: Phase2Fixture.input(record: record), completedAt: .now,
            result: .init(conclusion: "Saved meeting summary.", points: [],
                summary: .init(topics: ["Saved meeting summary."], decisions: [], actionItems: [], openQuestions: [], suggestions: []))))
        try history.attach([.init(fileName: "planning.md", content: "# Planning context")], to: record)
        try history.replaceVocabulary(["SameWave", "Roadmap"], in: record)
        let draft = try history.createMeeting(inheritingFrom: record)
        try navigation.defaultInsights.save(.init(title: "Delivery Risks", prompt: "Review risks"))
        let chinese = Bundle.main.preferredLocalizations.first == "zh-Hans"
        let suffix = chinese ? "zh" : "en"
        for (theme, name) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            let appearance = NSAppearance(named: name)
            for enabled in [true, false] {
                ai.isEnabled = enabled
                defaults.set(true, forKey: "inspectorOpen")
                coordinator.selectedHistoryRecord = record
                let generationIDs = ["stage.refineButton", "inspector.generateAll"]
                    + record.orderedDefinitions.map { "insight.generate.\($0.id)" }
                    + ["insight.generate.\(InsightConfiguration.summary.id)"]
                try await render(MainView(coordinator: coordinator).defaultAppStorage(defaults)
                    .environment(ai).environment(navigation).modelContainer(history.container),
                    size: NSSize(width: 1160, height: 800), name: "issues-main-ai-\(enabled)-\(theme)-\(suffix)",
                    expectedLabels: ["Saved refined transcript.", "Saved analysis stays readable."]
                        + [String(localized: "Original"), String(localized: "Refined")],
                    absentLabels: (enabled ? [] : ["Generate", "Refresh", "Enable AI Services", "Configure AI Services", "生成", "刷新", "启用 AI 服务", "配置 AI 服务"])
                        + ["Add an insight in Meeting Preparation.", "No content yet.", "Latest · v1", "最新 · v1", "⌘N", "⌘,", "⌘K", "⌘⇧G", "⌘Z"],
                    appearance: appearance,
                    expectedAccessibilityIDs: ["Settings", "stage.endedDock", "stage.setupButton", "stage.exportButton", "stage.findButton",
                                               "stage.inspectorToggle", "inspector.addInsightButton"] + (enabled ? generationIDs : []),
                    absentAccessibilityIDs: ["sidebar.settingsButton", "inspector.aiSettingsButton", "sidebar.commandPaletteButton"]
                        + (enabled ? [] : generationIDs))
            }
            defaults.set(false, forKey: "inspectorOpen")
            coordinator.uiState.sidebarOpen = false
            try await render(MainView(coordinator: coordinator).defaultAppStorage(defaults)
                .environment(ai).environment(navigation).modelContainer(history.container),
                size: NSSize(width: 1000, height: 640), name: "issues-collapsed-\(theme)-\(suffix)",
                expectedLabels: ["Saved refined transcript."],
                absentLabels: ["Custom Insights", "自定义洞察", "⌘N", "⌘,", "⌘K"], appearance: appearance,
                expectedAccessibilityIDs: ["Settings", "stage.sidebarToggle", "stage.inspectorToggle"],
                absentAccessibilityIDs: ["sidebar.settingsButton", "inspector.aiSettingsButton"])
            coordinator.uiState.sidebarOpen = true
            try await render(MeetingPreparationView(record: draft, history: history,
                editor: coordinator.vocabularyEditor(for: draft, settings: ai), onDone: {})
                .environment(navigation), size: NSSize(width: 620, height: 900),
                name: "issues-preparation-\(theme)-\(suffix)",
                expectedLabels: (chinese ? ["继承配置", "Delivery Risks", "Decisions", "编辑"]
                    : ["Inherit Setup", "Delivery Risks", "Decisions", "Edit"])
                    + [String(localized: "Attach Markdown…").replacingOccurrences(of: "…", with: "")],
                absentLabels: ["Enable AI Services", "启用 AI 服务"], appearance: appearance,
                expectedAccessibilityIDs: draft.orderedDefinitions.flatMap { definition in
                    ["insight.edit.\(definition.id)", "insight.moveUp.\(definition.id)",
                     "insight.moveDown.\(definition.id)", "insight.remove.\(definition.id)"]
                })
            navigation.selectedTab = .insights
            try await render(SettingsView().environment(navigation), size: NSSize(width: 600, height: 540),
                name: "issues-defaults-\(theme)-\(suffix)",
                expectedLabels: chinese ? ["默认洞察", "Delivery Risks", "编辑"] : ["Default Insights", "Delivery Risks", "Edit"],
                appearance: appearance,
                expectedAccessibilityIDs: navigation.defaultInsights.templates.flatMap { template in
                    ["insight.edit.\(template.id)", "insight.moveUp.\(template.id)",
                     "insight.moveDown.\(template.id)", "insight.remove.\(template.id)"]
                })
            try await render(VocabularyEditorView(editor: coordinator.vocabularyEditor(for: draft, settings: ai),
                meetingDocuments: draft.orderedDocuments.map(\.source)).environment(navigation),
                size: NSSize(width: 600, height: 540), name: "issues-vocabulary-off-\(theme)-\(suffix)",
                expectedLabels: [String(localized: "Add Terms"), "planning.md"],
                absentLabels: ["Extract Vocabulary", "Enable AI Services", "Configure AI Services", "提取词汇", "启用 AI 服务", "配置 AI 服务"],
                appearance: appearance, expectedAccessibilityIDs: ["vocabulary.addTerms"],
                absentAccessibilityIDs: ["vocabulary.extract"])
        }
        try history.moveDefinition(id: XCTUnwrap(record.orderedDefinitions.last?.id), to: 0, in: record)
        try await render(InsightInspector(coordinator: coordinator).defaultAppStorage(defaults)
            .environment(ai).environment(navigation), size: NSSize(width: 300, height: 900),
            name: "issues-reordered-inspector-\(suffix)",
            expectedLabels: ["Delivery Risks", "Decisions", "Saved analysis stays readable."],
            appearance: NSAppearance(named: .aqua), orderedLabels: ("Decisions", "Delivery Risks"))
        let emptyHistory = try Phase2Fixture.history()
        let emptyCoordinator = CaptureCoordinator(speechVocabularySettings: vocabulary, defaults: defaults)
        try await render(MeetingSidebar(coordinator: emptyCoordinator, selectedRecord: .constant(nil))
            .environment(navigation).modelContainer(emptyHistory.container),
            size: NSSize(width: 240, height: 400), name: "issues-empty-sidebar-\(suffix)",
            expectedLabels: [String(localized: "No meetings yet"), String(localized: "New Meeting")],
            absentLabels: [String(localized: "Settings"), "⌘N", "⌘,", "⌘K"],
            absentAccessibilityIDs: ["sidebar.settingsButton", "sidebar.commandPaletteButton"])
        defaults.set(false, forKey: "inspectorOpen")
        emptyCoordinator.uiState.sidebarOpen = false
        try await render(MainView(coordinator: emptyCoordinator).defaultAppStorage(defaults)
            .environment(ai).environment(navigation).modelContainer(emptyHistory.container),
            size: NSSize(width: 960, height: 600), name: "issues-empty-main-collapsed-\(suffix)",
            expectedLabels: [String(localized: "New Meeting")],
            absentLabels: ["⌘N", "⌘,", "⌘K"],
            expectedAccessibilityIDs: ["Settings", "stage.sidebarToggle", "stage.inspectorToggle"],
            absentAccessibilityIDs: ["sidebar.settingsButton", "inspector.aiSettingsButton"])
        emptyCoordinator.uiState.sidebarOpen = true
        ai.isEnabled = true
        ai.selectedProviderID = "custom"
        ai.customAPIAddress = ""
        XCTAssertFalse(ai.isConfigured)
        defaults.set(true, forKey: "inspectorOpen")
        try await render(MainView(coordinator: coordinator).defaultAppStorage(defaults)
            .environment(ai).environment(navigation).modelContainer(history.container),
            size: NSSize(width: 1160, height: 800), name: "issues-unconfigured-\(suffix)",
            expectedLabels: [chinese ? "配置" : "Configure", "Saved analysis stays readable."],
            absentLabels: [String(localized: "Enable AI Services")], appearance: NSAppearance(named: .aqua))
        try await render(VocabularyEditorView(editor: coordinator.vocabularyEditor(for: draft, settings: ai),
            meetingDocuments: draft.orderedDocuments.map(\.source)).environment(navigation),
            size: NSSize(width: 600, height: 540), name: "issues-vocabulary-unconfigured-\(suffix)",
            expectedLabels: chinese ? ["配置", "提取词汇"] : ["Configure", "Extract Vocabulary"],
            absentLabels: [String(localized: "Enable AI Services")], appearance: NSAppearance(named: .aqua))
    }

    func testAudioSourceControlsInDraftAndPausedLightAndDark() async throws {
        let defaults = Phase2Fixture.defaults(self)
        let settings = EngineSettings(defaults: defaults)
        let vocabulary = SpeechVocabularySettings(defaults: defaults)
        let coordinator = CaptureCoordinator(
            speechVocabularySettings: vocabulary, engineSettings: settings, defaults: defaults
        )
        let history = try Phase2Fixture.history()
        coordinator.history = history
        await coordinator.startNewMeeting()
        let aiSettings = AISettings(defaults: defaults)
        let navigation = SettingsNavigation(
            aiSettings: aiSettings, defaultInsights: coordinator.defaultInsights,
            vocabularyEditor: VocabularyEditorStore(aiSettings: aiSettings, settings: vocabulary),
            languageSettings: AppLanguageSettings(suiteName: "SourceSwitchRendering.\(UUID())"),
            engineSettings: settings, coordinator: coordinator
        )
        let chinese = Bundle.main.preferredLocalizations.first == "zh-Hans"
        let locale = chinese ? "zh" : "en"
        for paused in [false, true] {
            if paused {
                let record = try XCTUnwrap(coordinator.workspaceRecord)
                try history.setStatus(record, .paused)
                let other = try history.createDraft()
                await coordinator.loadSession(other)
                await coordinator.loadSession(record)
            }
            XCTAssertTrue(coordinator.canSwitchAudioSource)
            for mode in AudioSourceMode.allCases {
                await coordinator.setAudioSource(mode)
                for (theme, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                    let name = "source-switch-\(locale)-\(paused ? "paused" : "draft")-\(mode.rawValue)-\(theme)"
                    let labels = [chinese ? "翻译为中文" : "Translate to Chinese"]
                    let absent = ["Start Recording", "Finish", "开始录制", "结束",
                                  "System Audio", "Microphone", "Both", "系统音频", "麦克风", "两者"]
                    let transportIDs = paused ? ["meeting.pauseResume", "meeting.end", "stage.setupButton"] : ["meeting.start"]
                    let dockIDs = ["meeting.translation", "meeting.audioSource"] + transportIDs
                    try await render(MeetingControlDock(coordinator: coordinator).padding(.top, 12),
                        size: NSSize(width: 350, height: 110), name: "\(name)-dock",
                        expectedLabels: labels,
                        absentLabels: absent,
                        appearance: NSAppearance(named: appearance),
                        expectedAccessibilityIDs: dockIDs)
                    try await render(MeetingControlDock(coordinator: coordinator).padding(.top, 12),
                        size: NSSize(width: 620, height: 80), name: "\(name)-dock-wide",
                        expectedLabels: labels,
                        absentLabels: absent,
                        appearance: NSAppearance(named: appearance),
                        expectedAccessibilityIDs: dockIDs)
                    try await render(FloatingSubtitleView(
                        coordinator: coordinator, settings: settings,
                        onApplyWindowBehavior: {}, onLockClickThrough: {},
                        onReturnToMainWindow: {}, onClose: {}, previewHoverChrome: true
                    ), size: NSSize(width: 440, height: 240), name: "\(name)-floating",
                        appearance: NSAppearance(named: appearance))
                }
            }
            try await render(SettingsView().environment(navigation),
                size: NSSize(width: 600, height: 540), name: "source-switch-\(locale)-settings-\(paused)",
                expectedLabels: chinese ? ["音频源"] : ["Audio Source"])
        }
    }

    func testLocalizedDefaultInsightsSettingsAndEditor() async throws {
        let defaults = Phase2Fixture.defaults(self)
        let aiSettings = AISettings(defaults: defaults)
        aiSettings.isEnabled = false
        let navigation = Phase2Fixture.settingsNavigation(aiSettings, defaults: defaults)
        navigation.selectedTab = .insights
        let settings = navigation.defaultInsights
        let chinese = Bundle.main.preferredLocalizations.first == "zh-Hans"
        let suffix = chinese ? "zh-Hans" : "en"
        let item = InsightTemplate(title: "Delivery risks and unresolved dependencies before the next release",
            prompt: "Identify delivery risks and unresolved dependencies raised in the discussion.",
            automaticallyUpdates: true, scope: .latestExchange)
        try settings.save(item)
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            try await render(SettingsView().environment(navigation), size: NSSize(width: 600, height: 540),
                name: "default-insights-list-\(suffix)-\(name)", expectedLabels: chinese
                    ? ["默认洞察", "添加洞察", "完成"] : ["Default Insights", "Add Insight", "Done", "Latest exchange"],
                absentLabels: ["Remove Insight", "移除洞察"],
                appearance: NSAppearance(named: appearance))
            try await render(InsightDefinitionEditor(template: item, isDefault: true, onSave: { _ in }, onRemove: {}),
                size: NSSize(width: 500, height: 490), name: "default-insights-editor-\(suffix)-\(name)",
                expectedLabels: chinese ? ["编辑默认洞察", "取消", "保存", "自动生成", "移除洞察"]
                    : ["Edit Default Insight", "Cancel", "Save", "Generate automatically during recording", "Remove Insight"],
                appearance: NSAppearance(named: appearance))
        }
        for template in settings.templates { try settings.remove(id: template.id) }
        try await render(SettingsView().environment(navigation), size: NSSize(width: 600, height: 540),
            name: "default-insights-empty-\(suffix)", expectedLabels: chinese
                ? ["暂无默认洞察", "添加洞察", "完成"] : ["No default insights", "Add Insight", "Done"])
    }

    func testLocalizedPreparationSheetAlignsTitleAndDone() async throws {
        let chinese = Bundle.main.preferredLocalizations.first == "zh-Hans"
        let defaults = Phase2Fixture.defaults(self)
        let history = try Phase2Fixture.history()
        let settings = AISettings(defaults: defaults)
        let record = try history.createDraft(translateToChinese: false)
        let coordinator = CaptureCoordinator(speechVocabularySettings: SpeechVocabularySettings(defaults: defaults), defaults: defaults)
        coordinator.history = history
        let title = chinese ? "会议准备" : "Meeting Preparation"
        let done = chinese ? "完成" : "Done"
        let view = MeetingPreparationView(record: record, history: history,
            editor: coordinator.vocabularyEditor(for: record, settings: settings), onDone: {})
            .environment(Phase2Fixture.settingsNavigation(settings, defaults: defaults))
        try await render(view, size: NSSize(width: 620, height: 640),
            name: "preparation-sheet-aligned-\(chinese ? "zh-Hans" : "en")",
            expectedLabels: [title, done, chinese ? "仅用于提取词汇" : "vocabulary extraction only"], alignedLabels: (title, done))
    }

    func testLocalizedAISettingsShowConnectionAndDisabledGuidance() async throws {
        let chinese = Bundle.main.preferredLocalizations.first == "zh-Hans"
        let defaults = Phase2Fixture.defaults(self)
        let settings = AISettings(defaults: defaults)
        let navigation = Phase2Fixture.settingsNavigation(settings, defaults: defaults)
        navigation.selectedTab = .ai
        for enabled in [true, false] {
            settings.isEnabled = enabled
            try await render(SettingsView().environment(navigation), size: NSSize(width: 600, height: 540),
                name: "compact-ai-settings-\(enabled)-\(chinese ? "zh-Hans" : "en")",
                expectedLabels: (chinese ? ["服务", "测试连接", "完成"] : ["Services", "Test Connection", "Done"])
                    + (enabled ? [] : (chinese ? ["通用", "编辑这些设置"] : ["in General", "edit these settings"])),
                absentLabels: ["Cancel", "取消", "Save Changes", "保存更改", "Revert", "还原", "Audio is never uploaded", "One configuration for insights"])
        }
        settings.isEnabled = true
        navigation.aiController.providerID = "custom"
        navigation.aiController.customAPIAddress = "https://example.com/v1"
        navigation.aiController.customModel = "example-model"
        try await render(SettingsView().environment(navigation), size: NSSize(width: 600, height: 540),
            name: "native-ai-control-subtitles-\(chinese ? "zh-Hans" : "en")",
            expectedLabels: chinese ? ["完整端点", "Structured Outputs", "1,000,000", "完成"]
                : ["base URL or full endpoint", "Structured Outputs", "1,000,000", "Done"])
    }

    func testLocalizedSettingsHaveOnlyDoneAndInlineValidation() async throws {
        let chinese = Bundle.main.preferredLocalizations.first == "zh-Hans"
        let defaults = Phase2Fixture.defaults(self)
        let navigation = Phase2Fixture.settingsNavigation(AISettings(defaults: defaults), defaults: defaults)
        navigation.aiController.customModel = "saved-model"
        for appearance in [NSAppearance(named: .aqua)!, NSAppearance(named: .darkAqua)!] {
            for tab in [SettingsNavigation.Tab.general, .ai, .vocabulary, .insights] {
                navigation.selectedTab = tab
                try await render(SettingsView().environment(navigation), size: NSSize(width: 600, height: 540),
                    name: "settings-autosave-\(tab)-\(appearance.name.rawValue)-\(chinese ? "zh-Hans" : "en")",
                    expectedLabels: chinese ? ["完成"] : ["Done"],
                    absentLabels: ["Cancel", "取消", "Draft", "草稿", "unsaved", "未保存", "Save Changes", "Revert"],
                    appearance: appearance, textRegion: CGRect(x: 0, y: 0, width: 1, height: 0.15))
            }
            navigation.selectedTab = .ai
            navigation.aiController.contextBudgetText = "invalid"
            try await render(SettingsView().environment(navigation), size: NSSize(width: 600, height: 540),
                name: "settings-invalid-window-\(appearance.name.rawValue)-\(chinese ? "zh-Hans" : "en")",
                expectedLabels: chinese ? ["完成", "16,384", "2,000,000"] : ["Done", "Enter a context window"],
                absentLabels: ["Save Changes", "Revert", "保存更改", "还原", "草稿"], appearance: appearance)
            navigation.aiController.contextBudgetText = "1000000"
        }
    }

    func testLocalizedGeneratedInsightContent() async throws {
        let chinese = Bundle.main.preferredLocalizations.first == "zh-Hans"
        let suffix = chinese ? "zh-Hans" : "en"
        let conclusion = chinese ? "发布前完成审核。" : "Complete review before launch."
        let point = chinese ? "确认审核负责人。" : "Confirm the review owner."
        let labels = chinese ? ["发布前完成审核", "确认审核负责人"] : ["Complete review before launch", "Confirm the review owner"]
        let history = try Phase2Fixture.history()
        let defaults = Phase2Fixture.defaults(self)
        let record = try history.createDraft(translateToChinese: false)
        let configuration = InsightConfiguration(id: UUID(), title: "Launch Risks", prompt: "Identify risks", scope: .cumulative)
        let value = InsightSnapshotValue(id: UUID(), input: Phase2Fixture.input(record: record, configuration: configuration, kind: .manual),
            completedAt: .now, result: InsightResult(conclusion: conclusion, points: [point]))
        try history.appendInsight(value)
        try await render(InsightResultCard(meetingID: record.id, configuration: configuration, snapshots: record.insightSnapshots)
            .defaultAppStorage(defaults), size: NSSize(width: 240, height: 340), name: "localized-generated-insight-\(suffix)",
            expectedLabels: labels)
        let summary = MeetingSummary(topics: [conclusion], decisions: [], actionItems: [point], openQuestions: [], suggestions: [])
        try await render(MeetingSummaryCards(summary: summary), size: NSSize(width: 240, height: 820),
            name: "localized-generated-summary-\(suffix)", expectedLabels: labels)
    }

    func testLocalizedGeneralLanguageChoices() async throws {
        let chinese = Bundle.main.preferredLocalizations.first == "zh-Hans"
        let suffix = chinese ? "zh-Hans" : "en"
        let domain = "LanguageRenderingTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain) }
        let aiSettings = AISettings(defaults: defaults)
        let languageSettings = AppLanguageSettings(suiteName: domain)
        let navigation = SettingsNavigation(aiSettings: aiSettings, defaultInsights: DefaultInsightSettings(defaults: defaults), vocabularyEditor:
            VocabularyEditorStore(aiSettings: aiSettings, settings: SpeechVocabularySettings(defaults: defaults)),
            languageSettings: languageSettings)
        XCTAssertEqual(navigation.selectedTab, .general)
        for (language, english, translated) in [
            (AppLanguage.system, "Follow System", "跟随系统"),
            (.english, "English", "英文"),
            (.chinese, "Chinese", "中文")
        ] {
            languageSettings.language = language
            try await render(SettingsView().environment(navigation), size: NSSize(width: 600, height: 540),
                name: "localized-general-\(language.rawValue)-\(suffix)",
                expectedLabels: chinese ? ["通用", "应用语言", translated, "退出并重新打开 SameWave", "启用", "关闭后会停止", "完成"]
                    : ["General", "App Language", english, "Quit and reopen SameWave", "Enable", "Turning off stops", "keeps your configuration", "Done"])
        }
    }

    func testLocalizedWorkspaceSettingsVocabularyAndSummary() async throws {
        let chinese = Bundle.main.preferredLocalizations.first == "zh-Hans"
        let suffix = chinese ? "zh-Hans" : "en"
        let defaults = Phase2Fixture.defaults(self)
        let history = try Phase2Fixture.history()
        let settings = AISettings(defaults: defaults)
        let vocabulary = SpeechVocabularySettings(defaults: defaults)
        let coordinator = CaptureCoordinator(speechVocabularySettings: vocabulary, defaults: defaults)
        coordinator.history = history
        let navigation = Phase2Fixture.settingsNavigation(settings, defaults: defaults)
        let record = try history.createDraft(translateToChinese: false)
        record.userTitle = "Settings"
        await coordinator.loadSession(record)
        try await render(MainView(coordinator: coordinator).defaultAppStorage(defaults).environment(settings).environment(navigation)
            .modelContainer(history.container), size: NSSize(width: 940, height: 480), name: "localized-workspace-\(suffix)",
            expectedLabels: chinese ? ["会议准备", "新建会议", "Settings"] : ["Meeting Preparation", "New Meeting", "Settings"])
        navigation.selectedTab = .ai
        try await render(SettingsView().environment(navigation), size: NSSize(width: 600, height: 540),
            name: "localized-settings-\(suffix)", expectedLabels: chinese ? ["设置", "词汇", "连接"] : ["Settings", "Connection", "Vocabulary"])
        try await render(VocabularyEditorView(editor: navigation.vocabularyEditor).environment(navigation),
            size: NSSize(width: 600, height: 540), name: "localized-vocabulary-\(suffix)",
            expectedLabels: chinese ? ["个人词汇", "已保存的词汇"] : ["Personal Vocabulary", "Saved Vocabulary"])
        try await render(MeetingSummaryCards(summary: .empty), size: NSSize(width: 240, height: 820),
            name: "localized-summary-\(suffix)", expectedLabels: chinese ? ["议题", "行动项", "决策", "待解决问题"] : ["Topics", "Action Items", "Decisions", "Open Questions"])
        try await render(InsightDefinitionEditor(record: record, history: history, definition: nil).environment(navigation),
            size: NSSize(width: 500, height: 440), name: "localized-insight-editor-\(suffix)",
            expectedLabels: chinese ? ["添加洞察", "分析重点", "新结果使用应用语言", "保存"]
                : ["Add Insight", "Focus", "New results use the app language", "Save"])
    }

    func testChronologicalCaptionsShowSourceAndTranslationWithoutBusyText() async throws {
        let store = CaptionStore()
        var s0 = Section(id: 0, speaker: .remote(label: "S1"))
        s0.startOffsetSec = 0.0
        s0.endOffsetSec = 1.0
        s0.committedSource = ["The release is ready"]
        s0.translationState = .translating

        var s1 = Section(id: 1, speaker: .mine)
        s1.startOffsetSec = 1.2
        s1.endOffsetSec = 2.0
        s1.committedSource = ["I have a question"]
        s1.translationState = .translating

        var s2 = Section(id: 2, speaker: .remote(label: "S2"))
        s2.startOffsetSec = 2.2
        s2.endOffsetSec = 3.0
        s2.committedSource = ["for review"]
        s2.translationState = .translating

        store.upsert(s0)
        store.upsert(s1)
        store.upsert(s2)
        try await render(CaptionsView(store: store, isListening: true),
            size: NSSize(width: 700, height: 500), name: "chronological-captions-pending",
            expectedLabels: ["S1", "You", "S2", "The release is ready", "I have a question", "for review"],
            absentLabels: ["Translating"])

        s0.committedTarget = "Ready to release"
        s0.targetText = "Ready to release"
        s0.translationState = .done
        store.upsert(s0)
        try await render(CaptionsView(store: store, isListening: true),
            size: NSSize(width: 700, height: 500), name: "chronological-captions-complete",
            expectedLabels: ["Ready to release", "The release is ready", "I have a question", "for review"],
            absentLabels: ["Translating"])

        s0.committedTarget = ""
        s0.pendingTarget = ""
        s0.targetText = ""
        s0.translationState = .failed
        store.upsert(s0)
        try await render(CaptionsView(store: store, isListening: true),
            size: NSSize(width: 700, height: 500), name: "chronological-captions-failure",
            expectedLabels: ["Translation failed", "The release is ready", "I have a question", "for review"],
            absentLabels: ["Translating", "Ready to release"])
    }

    func testBackgroundRefinementRemainsVisibleWhileAnotherMeetingIsSelected() async throws {
        let history = try Phase2Fixture.history()
        let defaults = Phase2Fixture.defaults(self)
        let settings = AISettings(defaults: defaults)
        let coordinator = CaptureCoordinator(speechVocabularySettings: SpeechVocabularySettings(defaults: defaults), defaults: defaults)
        coordinator.history = history
        let first = try history.createDraft(translateToChinese: false)
        first.userTitle = "Release Planning"
        var section = Section(id: 0, speaker: .remote)
        section.committedSource = ["Review the release plan."]
        try history.finish(first, sections: [section], endedAt: .now)
        let second = try history.createDraft(translateToChinese: false)
        second.userTitle = "Design Review"
        try history.finish(second, sections: [section], endedAt: .now)
        let provider = ControlledRefinementProvider()
        addTeardownBlock { await provider.failAll() }
        let refinement = try XCTUnwrap(coordinator.refinement(for: first, settings: settings, providerFactory: { provider }))
        refinement.start()
        await coordinator.openHistory(second)
        try await Phase2Fixture.waitUntil { await provider.count == 1 }
        XCTAssertEqual(coordinator.backgroundActivity(for: first.id), "Refining transcript")
        XCTAssertNil(coordinator.backgroundActivity(for: second.id))
        try await render(MainView(coordinator: coordinator)
            .environment(settings)
            .environment(Phase2Fixture.settingsNavigation(settings, defaults: defaults))
            .modelContainer(history.container), size: NSSize(width: 940, height: 480), name: "background-refinement-switch",
            expectedLabels: ["Release Planning", "Design Review", "Review the", "release plan."])
        await coordinator.openHistory(first)
        try await render(MainView(coordinator: coordinator)
            .environment(settings)
            .environment(Phase2Fixture.settingsNavigation(settings, defaults: defaults))
            .modelContainer(history.container), size: NSSize(width: 1120, height: 760), name: "background-refinement-return",
            expectedLabels: ["Release Planning", "Review the release plan."])
    }

    func testUserNamedHistoryKeepsItsDateInSidebar() async throws {
        let history = try Phase2Fixture.history()
        let defaults = Phase2Fixture.defaults(self)
        let record = try history.createDraft(translateToChinese: false, now: Date(timeIntervalSince1970: 1_000))
        record.userTitle = "User named meeting"
        try history.finish(record, sections: [], endedAt: record.startedAt)
        let coordinator = CaptureCoordinator(speechVocabularySettings: SpeechVocabularySettings(defaults: defaults), defaults: defaults)
        coordinator.history = history
        coordinator.selectedHistoryRecord = record
        try await render(MeetingSidebar(coordinator: coordinator, selectedRecord: .constant(record))
            .environment(Phase2Fixture.settingsNavigation(AISettings(defaults: defaults), defaults: defaults))
            .modelContainer(history.container), size: NSSize(width: 240, height: 400), name: "v2-user-title-sidebar",
            expectedLabels: ["User named meeting", record.displayDate])
    }

    func testMixedSavedAndUnsavedInsightShapesKeepBothVersionsReadable() async throws {
        let history = try Phase2Fixture.history()
        let record = try history.createDraft(translateToChinese: false)
        let config = record.definitions[0].configuration
        let input = Phase2Fixture.input(record: record, configuration: config, kind: .manual)
        let focused = InsightSnapshotValue(id: UUID(), input: input, completedAt: .now,
            result: .init(conclusion: "Focused release conclusion", points: ["Retain the rollback checklist."]))
        let structured = InsightSnapshotValue(id: UUID(), input: input, completedAt: .now,
            result: .init(conclusion: "Structured release overview", points: [], summary: Phase2Fixture.summary))
        for (saved, unsaved, name) in [(focused, structured, "focused-history"), (structured, focused, "focused-unsaved")] {
            try await render(InsightResultCard(meetingID: record.id, configuration: config,
                snapshots: [try InsightSnapshot(saved)], unsaved: [unsaved]),
                size: NSSize(width: 360, height: 1_150), name: "v2-mixed-insights-\(name)",
                expectedLabels: ["Focused release conclusion", "Retain the rollback checklist.", "Security review", "Retry Save"],
                absentLabels: ["No content yet."])
        }
    }

    func testPreparationVocabularyPreviewWrapsTwelveTermsAtRegularAndNarrowWidths() async throws {
        let history = try Phase2Fixture.history()
        let defaults = Phase2Fixture.defaults(self)
        let settings = AISettings(defaults: defaults)
        let record = try history.createDraft(translateToChinese: false)
        let phrases = ["ApcPrivateToPublic", "AscPublicToPrivate", "AscSharedItemProcessorP1",
                       "CrawlStateEvent", "CreateGrainTask", "CreateMoveToDeadLetterQueueResponse",
                       "DeadLetterItemDynamicCrawler", "DocProcessor", "EventHub", "GraphAPI",
                       "ItemProcessor", "MailboxSync"] + (1...18).map { "Remaining term \($0)" }
        try history.replaceVocabulary(phrases, in: record)
        let editor = VocabularyEditorStore(scope: .meeting, aiSettings: settings,
            readPhrases: { record.confirmedVocabulary },
            replacePhrases: { try history.replaceVocabulary($0, in: record) })
        let view = MeetingPreparationView(record: record, history: history, editor: editor)
            .environment(Phase2Fixture.settingsNavigation(settings, defaults: defaults))
        for width in [600.0, 400.0] {
            try await render(view, size: NSSize(width: width, height: 920),
                name: "preparation-vocabulary-preview-\(Int(width))",
                // OCR can read the l in Crawl as |; check stable text across the preview.
                expectedLabels: ["30 saved terms", "ApcPrivateToPublic", "StateEvent", "MailboxSync", "+18", "Attach Markdown"],
                absentLabels: ["Remaining term", "+27"])
        }
    }

    func testMeetingVocabularyListsAllContextFilesWithoutDocumentControlsOrPreviews() async throws {
        let history = try Phase2Fixture.history()
        let defaults = Phase2Fixture.defaults(self)
        let settings = AISettings(defaults: defaults)
        let record = try history.createDraft(translateToChinese: false)
        let names = ["release-plan.md", "technical-notes.md", "project-roadmap.md",
                     "security-review.md", "meeting-agenda.md", "deployment-guide.md"]
        try history.attach(names.map { .init(fileName: $0, content: String(repeating: "Private document body. ", count: 100)) }, to: record)
        for document in record.documents {
            document.importedAt = Date(timeIntervalSince1970: Double(try XCTUnwrap(names.firstIndex(of: document.fileName))))
        }
        XCTAssertEqual(record.orderedDocuments.map(\.fileName), names)
        let editor = VocabularyEditorStore(scope: .meeting, aiSettings: settings,
            readPhrases: { record.confirmedVocabulary },
            replacePhrases: { try history.replaceVocabulary($0, in: record) })
        try await render(MeetingVocabularyView(record: record, editor: editor, manageContext: {})
            .environment(Phase2Fixture.settingsNavigation(settings, defaults: defaults)),
            size: NSSize(width: 600, height: 540), name: "preparation-vocabulary-context-files",
            expectedLabels: names + ["6 documents in Context", "Manage Context", "Extract Vocabulary", "KB"],
            absentLabels: ["Private document body", "Selected files", "Remove", "Choose Markdown"])
    }

    func testPhase2PreparationAndOfflineInsightHistoryRender() async throws {
        let defaults = Phase2Fixture.defaults(self)
        let history = try Phase2Fixture.history()
        let settings = AISettings(defaults: defaults)
        let coordinator = CaptureCoordinator(speechVocabularySettings: SpeechVocabularySettings(defaults: defaults),
                                             defaults: defaults)
        coordinator.history = history
        coordinator.translateToChinese = false
        await coordinator.startNewMeeting()
        let record = try XCTUnwrap(coordinator.workspaceRecord)
        record.userTitle = "Release Readiness Review"
        try history.attach([.init(fileName: "release-plan.md", content: "XPay requires security review before launch.")], to: record)
        try history.replaceVocabulary(["XPay", "OAuth"], in: record)
        for (index, title) in ["Launch Risks", "Decisions", "Next Steps"].enumerated() {
            let item = InsightDefinition(title: title, prompt: "Analyze \(title)")
            item.createdAt = record.orderedDefinitions[0].createdAt.addingTimeInterval(Double(index + 1))
            item.record = record
            history.context.insert(item)
        }
        try history.save()
        let host = NSHostingView(rootView: MainView(coordinator: coordinator)
            .modelContainer(history.container).environment(settings)
            .environment(Phase2Fixture.settingsNavigation(settings, defaults: defaults)).defaultAppStorage(defaults))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1120, height: 760),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        await Task.yield()
        try capture(host, name: "Phase 2 preparation")
        try savePNG(host, name: "phase2-preparation")

        window.setContentSize(NSSize(width: 940, height: 480))
        await Task.yield()
        try capture(host, name: "Compact preparation")
        try savePNG(host, name: "phase2-preparation-compact")
        window.setContentSize(NSSize(width: 1120, height: 760))

        var section = Section(id: 1, speaker: .remote)
        section.committedSource = ["Launch Friday, subject to security review."]
        section.targetText = "计划周五发布，但需要先完成安全审核。"
        record.language = MeetingRecord.persistedLanguageValue(translateToChinese: true)
        try history.finish(record, sections: [section], endedAt: record.startedAt.addingTimeInterval(65))
        let definition = try XCTUnwrap(record.orderedDefinitions.first)
        let template = Phase2Fixture.snapshot(record: record, configuration: definition.configuration, kind: .manual)
        let insight = InsightSnapshotValue(id: template.id, input: template.input, completedAt: template.completedAt,
            result: InsightResult(conclusion: template.result.conclusion,
                points: [], summary: Phase2Fixture.summary))
        try history.appendInsight(insight)
        for item in record.orderedDefinitions where item.id != definition.id {
            try history.appendInsight(Phase2Fixture.snapshot(record: record, configuration: item.configuration, kind: .manual))
        }
        try history.appendInsight(Phase2Fixture.snapshot(record: record))
        await coordinator.openHistory(record)
        await Task.yield()
        try capture(host, name: "Phase 2 offline insight history")
        try savePNG(host, name: "phase2-offline-history")
        XCTAssertTrue(try visibleText(host).contains("Custom Insights"))
        XCTAssertFalse(settings.isConfigured)
        XCTAssertEqual(record.insightSnapshots.count, 5)
        window.setContentSize(NSSize(width: 940, height: 480))
        await Task.yield()
        try capture(host, name: "Compact offline insight history")
        try savePNG(host, name: "phase2-insights-compact")

        coordinator.delete(record)
        await Task.yield()
        try capture(host, name: "Empty meetings after deletion")
        try savePNG(host, name: "phase2-empty-meetings")
        XCTAssertNil(coordinator.workspaceRecord)
    }

    func testEnglishMeetingViewsAtMinimumWindowSize() async throws {
        let suite = "SameWaveTests.EnglishUI.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let container = try ModelContainer(for: MeetingRecord.self, TranscriptLine.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let coordinator = CaptureCoordinator(speechVocabularySettings: SpeechVocabularySettings(defaults: defaults),
                                             defaults: defaults)
        coordinator.translateToChinese = false
        let settings = AISettings(defaults: defaults)
        let host = NSHostingView(rootView: MainView(coordinator: coordinator)
            .modelContainer(container)
            .environment(settings)
            .environment(Phase2Fixture.settingsNavigation(settings, defaults: defaults))
            .defaultAppStorage(defaults))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 940, height: 480),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        await Task.yield()
        try capture(host, name: "English empty state at minimum window size")

        let record = MeetingRecord(startedAt: .now, endedAt: .now.addingTimeInterval(65),
                                   translateToChinese: false, lineCount: 1, status: .ended,
                                   aiTitle: "Product Delivery Timeline and Release Readiness Review",
                                   refinedAt: .now,
                                   lines: [TranscriptLine(speaker: .mine, sourceText: "Review the release plan.",
                                                          targetText: "Review the release plan.", spokenAt: .now,
                                                          orderIndex: 0, sectionId: 0)])
        container.mainContext.insert(record)
        try container.mainContext.save()
        coordinator.selectedHistoryRecord = record
        await Task.yield()
        try capture(host, name: "English history at minimum window size")
    }

    func testSettingsSheetContentKeepsAllTabsAndFixedActionsVisible() async throws {
        let defaults = Phase2Fixture.defaults(self)
        let settings = AISettings(defaults: defaults)
        let navigation = Phase2Fixture.settingsNavigation(settings, defaults: defaults)
        for tab in [SettingsNavigation.Tab.general, .subtitles, .models, .ai, .vocabulary, .insights] {
            navigation.selectedTab = tab
            let labels: [String]
            switch tab {
            case .general: labels = ["General", "App Language", "Follow System", "Done"]
            case .subtitles: labels = ["Subtitles", "Live Preview", "Floating Subtitle Appearance", "Done"]
            case .models: labels = ["Models", "Engine Tiers", "Local Models", "Done"]
            case .ai: labels = ["Settings", "Services", "Vocabulary", "Test Connection", "Done"]
            case .vocabulary: labels = ["Extract from Markdown", "Choose Markdown", "Add Terms", "Done"]
            case .insights: labels = ["Default Insights", "Add Insight", "Done"]
            }
            try await render(SettingsView().environment(navigation),
                size: NSSize(width: 600, height: 540), name: "phase2-settings-\(tab)",
                expectedLabels: labels)
        }
    }

    func testInsightEditorsArchiveAndFailureRenderWithoutDetails() async throws {
        let history = try Phase2Fixture.history()
        let defaults = Phase2Fixture.defaults(self)
        let settings = AISettings(defaults: defaults)
        let record = try history.createDraft(translateToChinese: false)
        try history.attach([.init(fileName: "release-plan.md", content: "XPay requires security review.")], to: record)
        let definition = try XCTUnwrap(record.orderedDefinitions.first)
        let snapshot = Phase2Fixture.snapshot(record: record, configuration: definition.configuration, kind: .manual)
        try history.appendInsight(snapshot)
        let coordinator = CaptureCoordinator(speechVocabularySettings: SpeechVocabularySettings(defaults: defaults), defaults: defaults)
        coordinator.history = history
        let editor = coordinator.vocabularyEditor(for: record, settings: settings)
        try await render(MeetingVocabularyView(record: record, editor: editor, manageContext: {})
            .environment(Phase2Fixture.settingsNavigation(settings, defaults: defaults)), size: NSSize(width: 600, height: 540), name: "phase2-vocabulary-management",
            expectedLabels: ["1 document in Context", "release-plan.md", "Meeting Vocabulary", "Add Terms"],
            absentLabels: ["XPay requires security review.", "Remove Attachment", "Review", "Suggested Terms", "Request Details"])
        try await render(InsightDefinitionEditor(record: record, history: history, definition: definition),
                         size: NSSize(width: 500, height: 440), name: "phase2-insight-editor")
        try await render(InsightResultCard(meetingID: record.id, configuration: definition.configuration, snapshots: record.insightSnapshots,
            tone: 1, state: .failed("The AI service is unavailable. Try again."), canGenerate: true, generate: {}),
            size: NSSize(width: 240, height: 360), name: "phase2-insight-failure",
            expectedLabels: ["Launch depends on", "Retry"], absentLabels: ["Details"])
        history.context.delete(definition)
        try history.save()
        try await render(ArchivedInsightResults(record: record),
                         size: NSSize(width: 500, height: 440), name: "phase2-archived-insights",
                         expectedLabels: ["Launch depends on"], absentLabels: ["Details"])
    }

    func testMeetingVocabularySuggestionsSaveInlineAndKeepUncheckedTerms() async throws {
        let defaults = Phase2Fixture.defaults(self)
        let settings = AISettings(defaults: defaults)
        let history = try Phase2Fixture.history()
        let record = try history.createDraft(translateToChinese: false)
        record.userTitle = "XPay integration"
        try history.replaceVocabulary(["SameWave"], in: record)
        let directory = FileManager.default.temporaryDirectory.appending(path: "VocabularyFlow-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        let documents = ["release-plan.md", "technical-notes.md"].map {
            VocabularySourceDocument(fileName: $0, content: String(repeating: "XPay ", count: 3_600))
        }
        try history.attach(documents, to: record)
        let urls = try documents.map { document in
            let url = directory.appending(path: document.fileName)
            try document.content.write(to: url, atomically: true, encoding: .utf8)
            return url
        }
        var failSave = true
        let editor = VocabularyEditorStore(scope: .meeting, aiSettings: settings,
            readPhrases: { record.confirmedVocabulary }, replacePhrases: { phrases in
                if failSave { throw CocoaError(.fileWriteOutOfSpace) }
                try history.replaceVocabulary(phrases, in: record)
            })
        let importer = editor.importer
        let provider = ControlledVocabularyProvider([
            .content(#"{"phrases":["XPay","SwiftData","OAuth"]}"#), .held(#"{"phrases":[]}"#)
        ])
        defer { importer.reset() }
        addTeardownBlock { await provider.release() }
        importer.start(from: urls, using: provider)
        try await Phase2Fixture.waitUntil { await provider.count == 2 }
        let view = MeetingVocabularyView(record: record, editor: editor, manageContext: {})
            .environment(Phase2Fixture.settingsNavigation(settings, defaults: defaults))
        let size = NSSize(width: 600, height: 540)
        try await render(view, size: size, name: "phase2-vocabulary-extracting",
            expectedLabels: ["documents in Context", "Suggested Terms", "Add to Vocabulary", "Stop", "Done"],
            absentLabels: ["Review", "Request Details", "Source"])
        importer.candidates[0].text = "XPay Pro"
        importer.candidates[2].isSelected = false
        let uncheckedID = importer.candidates[2].id
        importer.saveSelected()
        XCTAssertTrue(importer.isRunning)
        XCTAssertEqual(importer.candidates.count, 3)
        try await render(view, size: size, name: "phase2-vocabulary-save-failure",
            expectedLabels: ["Could not save terms", "Add to Vocabulary", "Done"], absentLabels: ["Review"])
        failSave = false
        importer.saveSelected()
        XCTAssertTrue(importer.isRunning)
        XCTAssertEqual(Set(record.confirmedVocabulary), ["SameWave", "XPay Pro", "SwiftData"])
        XCTAssertEqual(importer.candidates.map(\.id), [uncheckedID])
        XCTAssertFalse(importer.candidates[0].isSelected)
        await provider.release()
        try await Phase2Fixture.waitUntil { !importer.isRunning }
        try await render(view, size: size, name: "phase2-vocabulary-saved-inline",
            expectedLabels: ["Suggested Terms", "OAuth", "Meeting Vocabulary", "New terms saved: 2"],
            absentLabels: ["Review", "Could not save terms", "Request Details"])
        importer.selectAll(true)
        importer.saveSelected()
        try await render(view, size: size, name: "phase2-vocabulary-all-saved",
            expectedLabels: ["Meeting Vocabulary", "Suggested Terms", "New terms saved: 1", "Done"],
            absentLabels: ["Add to Vocabulary", "Review"])
    }

    func testMeetingVocabularyEmptyReadyAndLongListsKeepTheirContextAndActions() async throws {
        let defaults = Phase2Fixture.defaults(self)
        let settings = AISettings(defaults: defaults)
        let history = try Phase2Fixture.history()
        let record = try history.createDraft(translateToChinese: false)
        record.userTitle = "XPay integration"
        let editor = VocabularyEditorStore(scope: .meeting, aiSettings: settings,
            readPhrases: { record.confirmedVocabulary },
            replacePhrases: { try history.replaceVocabulary($0, in: record) })
        let importer = editor.importer
        let view = MeetingVocabularyView(record: record, editor: editor, manageContext: {})
            .environment(Phase2Fixture.settingsNavigation(settings, defaults: defaults))
        let size = NSSize(width: 600, height: 540)
        try await render(view, size: size, name: "phase2-vocabulary-empty",
            expectedLabels: ["Go to Context", "Meeting Vocabulary", "No saved terms yet.", "Add Terms", "Done"],
            absentLabels: ["Review", "Suggested Terms", "Add to Vocabulary"])
        try history.replaceVocabulary(["SameWave"], in: record)
        try history.attach([.init(fileName: "release-plan.md", content: "XPay SwiftData OAuth"),
                            .init(fileName: "technical-notes.md", content: "SameWave")], to: record)
        let url = FileManager.default.temporaryDirectory.appending(path: "VocabularyStates-\(UUID()).md")
        try "XPay SwiftData OAuth".write(to: url, atomically: true, encoding: .utf8)
        addTeardownBlock { try FileManager.default.removeItem(at: url) }
        defer { importer.reset() }
        importer.start(from: [url], using: ControlledVocabularyProvider([.content(#"{"phrases":["XPay","SwiftData","OAuth"]}"#)]))
        try await Phase2Fixture.waitUntil { !importer.isRunning }
        try await render(view, size: size, name: "phase2-vocabulary-ready",
            expectedLabels: ["Suggested Terms", "XPay", "SwiftData", "OAuth", "Meeting Vocabulary", "Add to Vocabulary"],
            absentLabels: ["Review", "No new terms found."])
        importer.saveSelected()
        importer.start(from: [url], using: ControlledVocabularyProvider([.content(#"{"phrases":["SameWave"]}"#)]))
        try await Phase2Fixture.waitUntil { !importer.isRunning }
        try await render(view, size: size, name: "phase2-vocabulary-no-new-terms",
            expectedLabels: ["No new terms found.", "Meeting Vocabulary", "Configure", "Done"],
            absentLabels: ["Suggested Terms", "Review", "Request Details"])
        importer.reset()
        importer.candidates = (1...40).map { .init(originalPhrase: "Term \($0)", text: "Term \($0)") }
        try await render(view, size: size, name: "phase2-vocabulary-long-list",
            expectedLabels: ["Suggested Terms", "Discard Suggestions", "40 selected", "Done", "Add to Vocabulary"],
            absentLabels: ["Review"])
    }

    func testPersonalVocabularyUsesSameEditorAndLocalFileControls() async throws {
        let defaults = Phase2Fixture.defaults(self)
        let settings = AISettings(defaults: defaults)
        let personal = SpeechVocabularySettings(defaults: defaults)
        personal.save(["SameWave"])
        let editor = VocabularyEditorStore(aiSettings: settings, settings: personal)
        let url = FileManager.default.temporaryDirectory.appending(path: "Personal-\(UUID()).md")
        try "PRIVATE CONTENT NOT SHOWN".write(to: url, atomically: true, encoding: .utf8)
        addTeardownBlock { try FileManager.default.removeItem(at: url) }
        editor.chooseFiles(.success([url]))
        try await Phase2Fixture.waitUntil { !editor.isLoadingFiles }
        editor.importer.candidates = [.init(originalPhrase: "XPay", text: "XPay")]
        let view = VocabularyEditorView(editor: editor)
            .environment(Phase2Fixture.settingsNavigation(settings, defaults: defaults))
        try await render(view, size: NSSize(width: 600, height: 540), name: "unified-vocabulary-personal",
            expectedLabels: ["Personal Vocabulary", "Across meetings", "Choose Markdown", "temporary file selected",
                             "Suggested Terms", "Add to Vocabulary", "Discard Suggestions", "Done"],
            absentLabels: ["PRIVATE CONTENT NOT SHOWN", "Review", "Request Details", "Manage Context"])
        editor.importer.reset()
        editor.isAddingTerms = true
        editor.manualText = "Paste one phrase per line\nXPay"
        try await render(view, size: NSSize(width: 600, height: 540), name: "unified-vocabulary-manual",
            expectedLabels: ["Personal Vocabulary", "Saved Vocabulary", "One entry per line", "Add Terms", "Hide"],
            absentLabels: ["Review", "PRIVATE CONTENT NOT SHOWN"])
    }

    func testVocabularyLongReviewPreservesPositionAcrossArrivalAndReopen() async throws {
        let defaults = Phase2Fixture.defaults(self)
        let settings = AISettings(defaults: defaults)
        let personal = SpeechVocabularySettings(defaults: defaults)
        personal.save([])
        let editor = VocabularyEditorStore(aiSettings: settings, settings: personal)
        editor.importer.candidates = (1...100).map { .init(originalPhrase: "Term \($0)", text: "Term \($0)") }
        let navigation = SettingsNavigation(aiSettings: settings, defaultInsights: DefaultInsightSettings(defaults: defaults), vocabularyEditor: editor)
        navigation.selectedTab = .vocabulary
        func makeController() -> NSHostingController<some View> {
            NSHostingController(rootView: SettingsView().environment(navigation)
                .background(Color(nsColor: .windowBackgroundColor)))
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 540),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        var controller = makeController()
        window.contentViewController = controller
        var host = controller.view
        window.orderFront(nil)
        try await Task.sleep(for: .milliseconds(60))
        host.layoutSubtreeIfNeeded()
        var scroll = try XCTUnwrap(findVocabularyScroll(in: host))
        // Position the native clip view directly: a synthetic wheel event inherits
        // the desktop pointer location and can be rejected outside this test window.
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 650))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(editor.scrollOffset, 650, accuracy: 1)
        navigation.openAISettings()
        try await Task.sleep(for: .milliseconds(60))
        editor.importer.candidates.append(.init(originalPhrase: "New Arrival", text: "New Arrival"))
        navigation.selectedTab = .vocabulary
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(scroll.contentView.bounds.origin.y, 650, accuracy: 1)
        window.contentViewController = nil
        window.close()
        try await Task.sleep(for: .milliseconds(30))
        controller = makeController()
        window.contentViewController = controller
        host = controller.view
        window.orderFront(nil)
        try await Task.sleep(for: .milliseconds(80))
        host.layoutSubtreeIfNeeded()
        scroll = try XCTUnwrap(findVocabularyScroll(in: host))
        XCTAssertEqual(scroll.contentView.bounds.origin.y, 650, accuracy: 1)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 1_300))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(editor.scrollOffset, 1_300, accuracy: 1)
        let document = try XCTUnwrap(scroll.documentView)
        let bottom = document.frame.height - scroll.contentView.bounds.height
        scroll.contentView.scroll(to: NSPoint(x: 0, y: bottom))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await Task.sleep(for: .milliseconds(60))
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try data.write(to: URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: ".build/embedded-vocabulary-long-bottom.png"))
        let labels = try visibleText(host)
        XCTAssertTrue(labels.contains("Discard Suggestions"), labels)
        XCTAssertTrue(labels.contains("Add to Vocabulary"), labels)
        XCTAssertTrue(labels.contains("Deselect All"), labels)
        XCTAssertTrue(labels.contains("Done"), labels)
    }

    private func findVocabularyScroll(in view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView { return scroll }
        // Settings keeps both tabs mounted; this fixture's 100-term list is taller than the AI form.
        return view.subviews.compactMap { self.findVocabularyScroll(in: $0) }
            .max { ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0) }
    }

    func testVocabularyIsEmbeddedDirectlyInSettings() async throws {
        let defaults = Phase2Fixture.defaults(self)
        let settings = AISettings(defaults: defaults)
        let personal = SpeechVocabularySettings(defaults: defaults)
        personal.save(["XPay"])
        let editor = VocabularyEditorStore(aiSettings: settings, settings: personal)
        let navigation = SettingsNavigation(aiSettings: settings, defaultInsights: DefaultInsightSettings(defaults: defaults), vocabularyEditor: editor)
        navigation.selectedTab = .vocabulary
        try await render(SettingsView().environment(navigation), size: NSSize(width: 600, height: 540),
            name: "embedded-vocabulary-settings",
            expectedLabels: ["Settings", "Services", "Vocabulary", "Across meetings", "Extract from Markdown",
                             "Choose Markdown", "Saved Vocabulary", "Add Terms", "Done"],
            absentLabels: ["Personal Vocabulary", "Manage Vocabulary", "separate window", "Review", "Request Details"])
        editor.beginEditing("XPay")
        editor.editedText = ""
        try await render(SettingsView().environment(navigation), size: NSSize(width: 600, height: 540),
            name: "vocabulary-invalid-term",
            expectedLabels: ["Invalid term", "Save", "Cancel", "Done"])
        editor.cancelEditing()
        editor.importer.candidates = [.init(originalPhrase: "SwiftData", text: "SwiftData")]
        navigation.aiController.customModel = "Pending model"
        try await render(SettingsView().environment(navigation), size: NSSize(width: 600, height: 540),
            name: "embedded-vocabulary-suggestions",
            expectedLabels: ["Suggested Terms", "Add to Vocabulary", "Discard Suggestions", "Done"])
    }

    func testLocalizedVocabularySettingsKeepActionsVisibleInBothAppearances() async throws {
        let chinese = Bundle.main.preferredLocalizations.first == "zh-Hans"
        let defaults = Phase2Fixture.defaults(self)
        let settings = AISettings(defaults: defaults)
        let personal = SpeechVocabularySettings(defaults: defaults)
        personal.save([])
        let editor = VocabularyEditorStore(aiSettings: settings, settings: personal)
        let navigation = SettingsNavigation(aiSettings: settings, defaultInsights: DefaultInsightSettings(defaults: defaults), vocabularyEditor: editor)
        navigation.selectedTab = .vocabulary
        for scheme in [ColorScheme.light, .dark] {
            let view = SettingsView().environment(navigation).environment(\.colorScheme, scheme)
            let appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
            let suffix = "\(chinese ? "zh-Hans" : "en")-\(scheme)"
            try await render(view, size: NSSize(width: 600, height: 540), name: "grouped-vocabulary-empty-\(suffix)",
                expectedLabels: chinese ? ["设置", "通用", "从 Markdown 提取", "已保存的词汇", "尚无已保存的术语", "完成"]
                    : ["Settings", "General", "Extract from Markdown", "Saved Vocabulary", "No saved terms yet.", "Done"],
                absentLabels: chinese ? ["个人词汇"] : ["Personal Vocabulary"], appearance: appearance)
            editor.importer.candidates = [.init(originalPhrase: "SwiftData", text: "SwiftData")]
            try await render(view, size: NSSize(width: 600, height: 540), name: "grouped-vocabulary-review-\(suffix)",
                expectedLabels: chinese ? ["建议术语", "取消全选", "丢弃建议", "添加到词汇表", "SwiftData", "完成"]
                    : ["Suggested Terms", "Deselect All", "Discard Suggestions", "Add to Vocabulary", "SwiftData", "Done"],
                appearance: appearance)
            editor.importer.reset()
            editor.isAddingTerms = true
            editor.manualText = "SwiftData\nScreenCaptureKit"
            try await render(view, size: NSSize(width: 600, height: 540), name: "grouped-vocabulary-manual-\(suffix)",
                expectedLabels: chinese ? ["新增词汇术语", "每行一条", "收起", "添加术语", "完成"]
                    : ["New vocabulary terms", "One entry per line", "Hide", "Add Terms", "Done"], appearance: appearance)
            editor.isAddingTerms = false
        }
    }

    func testMultipartOverviewAndFullSummaryRenderWithoutDisclosure() async throws {
        let history = try Phase2Fixture.history()
        let record = try history.createDraft(translateToChinese: false)
        let definition = try XCTUnwrap(record.definitions.first)
        let input = Phase2Fixture.input(record: record, configuration: definition.configuration, kind: .automatic)
        let value = InsightSnapshotValue(id: UUID(), input: input, completedAt: .now,
            result: InsightResult(conclusion: "Friday’s launch remains conditional on security review.",
                                  points: [], summary: Phase2Fixture.summary))
        try history.appendInsight(value)
        try await render(InsightResultCard(meetingID: record.id, configuration: definition.configuration, snapshots: record.insightSnapshots,
            tone: 0, state: .saved, automatic: true, generate: {}),
            size: NSSize(width: 256, height: 980), name: "phase2-live-overview-parts",
            expectedLabels: ["Topics", "Suggestions"], absentLabels: ["Details"])
        try history.appendInsight(Phase2Fixture.snapshot(record: record))
        let summarySnapshots = record.insightSnapshots.filter { $0.definitionID == InsightConfiguration.summary.id }
        try await render(InsightResultCard(meetingID: record.id, configuration: .summary, snapshots: summarySnapshots,
            state: .saved, generate: {}),
            size: NSSize(width: 216, height: 740), name: "phase2-full-summary-parts",
            expectedLabels: ["Topics", "Suggestions", "Action Items", "Decisions", "Open Questions"],
            absentLabels: ["Full Meeting Summary", "Launch depends on security review.", "Details"])
    }

    func testMeetingSectionsExistBeforeGenerationAndThroughFailure() async throws {
        let meetingID = UUID()
        let states: [(String, InsightEngine.State?, [String])] = [
            ("empty", nil, ["Meeting Insights", "Generate Insights"]),
            ("generating", .generating, ["Generating", "Stop"]),
            ("failed", .failed("The AI service is unavailable. Try again."), ["Meeting Insights", "Retry"]),
            ("cancelled", .cancelled, ["Meeting Insights", "Update stopped"])
        ]
        for (name, state, expected) in states {
            try await render(InsightResultCard(meetingID: meetingID, configuration: .summary, snapshots: [],
                state: state, canGenerate: true, primaryCTA: state == nil, generate: {}, stop: {}),
                size: NSSize(width: 240, height: 420), name: "phase2-sections-\(name)",
                expectedLabels: expected,
                absentLabels: ["Full Meeting Summary", "No content yet.", "No decisions recorded.", "Details"])
        }
        let history = try Phase2Fixture.history()
        let record = try history.createDraft(translateToChinese: false)
        let unsaved = Phase2Fixture.snapshot(record: record)
        try await render(InsightResultCard(meetingID: record.id, configuration: .summary, snapshots: [],
            state: .unsaved("The result could not be saved."), unsaved: [unsaved], generate: {}, retrySave: { _ in }),
            size: NSSize(width: 240, height: 820), name: "phase2-sections-unsaved",
            expectedLabels: ["Topics", "Suggestions", "Action Items", "Decisions", "Open Questions", "Retry Save"],
            absentLabels: ["Full Meeting Summary", "No content yet.", "Details"])
    }

    func testCustomSavedAndUnsavedPointsRemainVisibleWithoutDetails() async throws {
        let history = try Phase2Fixture.history()
        let record = try history.createDraft(translateToChinese: false)
        let configuration = InsightConfiguration(id: UUID(), title: "Launch Risks", prompt: "Identify risks", scope: .cumulative)
        let value = InsightSnapshotValue(id: UUID(), input: Phase2Fixture.input(record: record, configuration: configuration, kind: .manual),
            completedAt: .now, result: InsightResult(conclusion: "Security review is pending.", points: ["Confirm the review owner."]))
        try history.appendInsight(value)
        try await render(InsightResultCard(meetingID: record.id, configuration: configuration, snapshots: record.insightSnapshots),
            size: NSSize(width: 240, height: 340), name: "phase2-custom-content",
            expectedLabels: ["Security review is pending.", "1 key point", "Confirm the review owner."], absentLabels: ["Details"])
        try await render(InsightResultCard(meetingID: record.id, configuration: configuration, snapshots: [],
            state: .unsaved("Save failed."), unsaved: [value], retrySave: { _ in }),
            size: NSSize(width: 240, height: 340), name: "phase2-custom-unsaved-content",
            expectedLabels: ["Confirm the review owner.", "Retry Save"], absentLabels: ["Details", "No saved insight yet."])
    }

    func testCustomInsightBatchHeaderParallelAndQueuedCardsRender() async throws {
        let defaults = Phase2Fixture.defaults(self)
        let history = try Phase2Fixture.history()
        let record = try history.createDraft(translateToChinese: false)
        try history.beginCapture(record, translateToChinese: false)
        let definition = InsightDefinition(title: "Launch Risks", prompt: "Identify risks")
        definition.createdAt = record.orderedDefinitions[0].createdAt.addingTimeInterval(1)
        definition.record = record
        history.context.insert(definition)
        try history.save()
        let provider = ControlledInsightProvider()
        addTeardownBlock { await provider.releaseAll() }
        let settings = AISettings(defaults: defaults)
        let engine = InsightEngine(settings: settings, history: history, providerFactory: { provider })
        let coordinator = CaptureCoordinator(speechVocabularySettings: SpeechVocabularySettings(defaults: defaults), defaults: defaults)
        coordinator.history = history
        coordinator.insights = engine
        coordinator.selectedHistoryRecord = record
        engine.generateAll(record: record, sources: Phase2Fixture.source(), vocabulary: [], elapsedSeconds: 20)
        try await Phase2Fixture.waitUntil { await provider.count == 2 }
        XCTAssertEqual(engine.states.values.filter { $0 == .generating }.count, 2)
        try await render(InsightInspector(coordinator: coordinator)
            .environment(settings).environment(Phase2Fixture.settingsNavigation(settings, defaults: defaults)).defaultAppStorage(defaults),
            size: NSSize(width: 260, height: 620), name: "phase2-custom-batch",
            expectedLabels: ["Custom Insights", "Stop", "Generating"],
            absentLabels: ["No content yet."])
        engine.cancelBatch(record.id)
        try await render(InsightResultCard(meetingID: record.id, configuration: definition.configuration, snapshots: [],
            state: .queued, generate: {}, stop: {}), size: NSSize(width: 260, height: 340), name: "phase2-custom-queued",
            expectedLabels: ["Queued", "Stop"],
            absentLabels: ["No content yet."])
    }

    func testKeyPointExpansionRestoresAcrossViewsAndVersionsWithoutAffectingOtherInsights() async throws {
        let suite = "SameWaveTests.PointExpansion.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let history = try Phase2Fixture.history()
        let record = try history.createDraft(translateToChinese: false)
        let configuration = try XCTUnwrap(record.definitions.first).configuration
        let key = InsightKey(meetingID: record.id, definitionID: configuration.id)
        let point = "Confirm the review owner."
        let value = InsightSnapshotValue(id: UUID(),
            input: Phase2Fixture.input(record: record, configuration: configuration, kind: .manual),
            completedAt: .now, result: InsightResult(conclusion: "Review is pending.", points: [point]))
        try history.appendInsight(value)
        defaults.set(false, forKey: key.pointsExpansionStorageKey)
        let restoredDefaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        try await render(InsightResultCard(meetingID: record.id, configuration: configuration, snapshots: record.insightSnapshots)
            .defaultAppStorage(restoredDefaults), size: NSSize(width: 240, height: 340), name: "phase2-points-collapsed",
            expectedLabels: ["1 key point"], absentLabels: [point])

        let newValue = InsightSnapshotValue(id: UUID(),
            input: Phase2Fixture.input(record: record, configuration: configuration, kind: .manual,
                                       now: value.input.requestedAt.addingTimeInterval(1)),
            completedAt: .now, result: value.result)
        try history.appendInsight(newValue)
        try await render(InsightResultCard(meetingID: record.id, configuration: configuration, snapshots: record.insightSnapshots)
            .defaultAppStorage(restoredDefaults), size: NSSize(width: 240, height: 340), name: "phase2-points-new-version",
            expectedLabels: ["1 key point"], absentLabels: [point])
        try await render(InsightResultCard(meetingID: UUID(), configuration: configuration, snapshots: record.insightSnapshots)
            .defaultAppStorage(restoredDefaults), size: NSSize(width: 240, height: 340), name: "phase2-points-other-meeting",
            expectedLabels: [point])
        var otherConfiguration = configuration
        otherConfiguration.id = UUID()
        try await render(InsightResultCard(meetingID: record.id, configuration: otherConfiguration, snapshots: record.insightSnapshots)
            .defaultAppStorage(restoredDefaults), size: NSSize(width: 240, height: 340), name: "phase2-points-other-insight",
            expectedLabels: [point])
        restoredDefaults.set(true, forKey: key.pointsExpansionStorageKey)
        try await render(InsightResultCard(meetingID: record.id, configuration: configuration, snapshots: record.insightSnapshots)
            .defaultAppStorage(defaults), size: NSSize(width: 240, height: 340), name: "phase2-points-expanded",
            expectedLabels: [point])
    }

    func testVisualAuditLightAndDark() async throws {
        let auditDir: URL? = ProcessInfo.processInfo.environment["SAMEWAVE_DUMP_UI_AUDIT"] == "1"
            ? URL(fileURLWithPath: "/tmp/samewave-ui-audit", isDirectory: true)
            : nil
        if let auditDir {
            try FileManager.default.createDirectory(at: auditDir, withIntermediateDirectories: true)
        }

        let defaults = Phase2Fixture.defaults(self)
        defaults.set(true, forKey: "inspectorOpen")
        defaults.set(300.0, forKey: "inspectorWidth")

        let aiSettings = AISettings(defaults: defaults, initialAPIKey: "test-key")
        aiSettings.isEnabled = true
        aiSettings.selectedProviderID = "custom"
        aiSettings.customAPIAddress = "https://example.com/v1"
        aiSettings.customModel = "gpt-5"
        let engineSettings = EngineSettings(defaults: defaults)
        engineSettings.translateToChinese = true
        engineSettings.overlayLayout = .stacked
        engineSettings.overlayOpacity = 0.78
        engineSettings.overlayShowEnglish = true
        engineSettings.overlayShowSpeakerLabels = true

        let history = try Phase2Fixture.history()
        let vocabSettings = SpeechVocabularySettings(defaults: defaults)
        let coordinator = CaptureCoordinator(
            speechVocabularySettings: vocabSettings,
            engineSettings: engineSettings,
            defaults: defaults
        )
        coordinator.history = history
        coordinator.insights = InsightEngine(settings: aiSettings, history: history)

        let floating = FloatingSubtitlePanelController(
            coordinator: coordinator,
            settings: engineSettings,
            onShowMainWindow: {}
        )
        let navigation = Phase2Fixture.settingsNavigation(aiSettings, defaults: defaults)
        navigation.engineSettings.translateToChinese = true
        navigation.engineSettings.overlayOpacity = 0.78

        // 1. Seed a rich ended meeting (History) + a Draft meeting (Preparation) + a live paused meeting
        let ended = MeetingRecord(
            startedAt: Date().addingTimeInterval(-3_600),
            endedAt: Date().addingTimeInterval(-1_850),
            translateToChinese: true,
            lineCount: 3,
            status: .ended,
            aiTitle: "Q4 XPay & Wallet Rollout Readiness",
            refinedAt: Date().addingTimeInterval(-1_700),
            lines: [
                TranscriptLine(
                    speaker: .remote(label: "S1"),
                    sourceText: "We verified the XPay rollout metrics and Wallet balance alerts in Kusto.",
                    targetText: "我们已在 Kusto 中验证了 XPay 发布指标和 Wallet 余额告警。",
                    spokenAt: Date().addingTimeInterval(-3_550),
                    orderIndex: 0, sectionId: 0, segmentId: 0, startOffsetSec: 0, endOffsetSec: 4,
                    refinedSource: "We verified the XPay rollout metrics and Wallet balance alerts in Kusto.",
                    refinedTarget: "我们已在 Kusto 中核实了 XPay 发布指标与 Wallet 余额告警。"
                ),
                TranscriptLine(
                    speaker: .mine,
                    sourceText: "Sounds great. Let's check Scorecard before running bootstrap on Friday.",
                    targetText: "太好了，我们在周五运行 bootstrap 之前再核对一下 Scorecard。",
                    spokenAt: Date().addingTimeInterval(-3_500),
                    orderIndex: 1, sectionId: 1, segmentId: 1, startOffsetSec: 6, endOffsetSec: 10,
                    refinedSource: "Sounds great. Let's check Scorecard before running bootstrap on Friday.",
                    refinedTarget: "太好了。周五执行 bootstrap 之前，我们先复核 Scorecard。"
                ),
                TranscriptLine(
                    speaker: .remote(label: "S2"),
                    sourceText: "Yujie Liu confirmed Entra policies for M365 Copilot are already approved.",
                    targetText: "Yujie Liu 确认 M365 Copilot 的 Entra 策略已经获批。",
                    spokenAt: Date().addingTimeInterval(-3_440),
                    orderIndex: 2, sectionId: 2, segmentId: 2, startOffsetSec: 12, endOffsetSec: 16
                ),
            ]
        )
        history.context.insert(ended)
        let summaryVal = InsightSnapshotValue(
            id: UUID(),
            input: Phase2Fixture.input(record: ended, configuration: .summary, kind: .summary),
            completedAt: .now,
            result: InsightResult(
                conclusion: "XPay and Wallet rollout passed Kusto checks; Scorecard review set before Friday bootstrap.",
                points: [],
                summary: MeetingSummary(
                    topics: ["XPay rollout metrics & Wallet alerts", "M365 Copilot Entra policy approval"],
                    decisions: ["Proceed with Friday bootstrap pending Scorecard review"],
                    actionItems: ["You: Verify Scorecard before Friday", "Yujie Liu: Monitor Entra policy sync"],
                    openQuestions: ["Confirm cold-cache latency threshold for Bestla"],
                    suggestions: ["Share Kusto dashboard link in channel"]
                )
            )
        )
        try history.appendInsight(summaryVal)

        let draft = try history.createDraft(translateToChinese: true, insightTemplates: [
            InsightTemplate(title: "Risks & Decisions", prompt: "List risks and decisions", automaticallyUpdates: true, scope: .cumulative),
        ])
        draft.userTitle = "Weekly Architecture Sync"
        try history.attach([
            VocabularySourceDocument(fileName: "xpay-rollout-plan.md", content: "# XPay Rollout\nWallet and Scorecard checklist."),
            VocabularySourceDocument(fileName: "bestla-architecture.md", content: "# Bestla\nIAS integration notes."),
        ], to: draft)
        try history.replaceVocabulary(["Bestla", "IAS", "XPay", "Wallet", "Scorecard", "bootstrap", "M365 Copilot", "Entra", "Kusto"], in: draft)

        // Populate live captions with multi-speaker committed + tentative spans
        var s0 = Section(id: 0, speaker: .remote(label: "S1"))
        s0.segmentID = 0; s0.startOffsetSec = 0; s0.endOffsetSec = 3.5; s0.startedAt = Date().addingTimeInterval(-45)
        s0.committedSource = ["Welcome everyone. We verified the XPay checkout flow and Wallet balance metrics in Kusto."]
        s0.committedTarget = "欢迎大家。我们已在 Kusto 中验证了 XPay 结账流程和 Wallet 余额指标。"
        s0.targetText = s0.committedTarget; s0.contentState = .sealed; s0.translationState = .done

        var s1 = Section(id: 1, speaker: .mine)
        s1.segmentID = 1; s1.startOffsetSec = 5.2; s1.endOffsetSec = 9.0; s1.startedAt = Date().addingTimeInterval(-25)
        s1.committedSource = ["Awesome. Before we trigger bootstrap on Friday, can we review the Scorecard with Yujie Liu?"]
        s1.committedTarget = "太好了。在周五触发 bootstrap 之前，我们能和 Yujie Liu 一起核对 Scorecard 吗？"
        s1.targetText = s1.committedTarget; s1.contentState = .sealed; s1.translationState = .done

        var s2 = Section(id: 2, speaker: .remote(label: "S2"))
        s2.segmentID = 2; s2.startOffsetSec = 10.8; s2.endOffsetSec = 14.0; s2.startedAt = Date().addingTimeInterval(-5)
        s2.committedSource = ["Yes, FileItem sync in M365 Copilot is green and"]
        s2.interimSource = "Entra policies are ready."
        s2.committedTarget = "是的，M365 Copilot 中的 FileItem 同步已正常"
        s2.pendingTarget = "，Entra 策略也已就绪。"
        s2.targetText = s2.committedTarget + s2.pendingTarget; s2.contentState = .open; s2.translationState = .translating

        let liveRecord = MeetingRecord(
            startedAt: Date().addingTimeInterval(-320),
            endedAt: Date(),
            translateToChinese: true,
            lineCount: 3,
            status: .paused,
            aiTitle: "Live Design Review",
            lines: [
                TranscriptLine(speaker: s0.speaker, sourceText: s0.sourceText, targetText: s0.targetText, spokenAt: s0.startedAt, orderIndex: 0, sectionId: 0, segmentId: 0, startOffsetSec: 0, endOffsetSec: 3.5),
                TranscriptLine(speaker: s1.speaker, sourceText: s1.sourceText, targetText: s1.targetText, spokenAt: s1.startedAt, orderIndex: 1, sectionId: 1, segmentId: 1, startOffsetSec: 5.2, endOffsetSec: 9.0),
                TranscriptLine(speaker: s2.speaker, sourceText: s2.sourceText, targetText: s2.targetText, spokenAt: s2.startedAt, orderIndex: 2, sectionId: 2, segmentId: 2, startOffsetSec: 10.8, endOffsetSec: 14.0),
            ]
        )
        let liveDef = InsightDefinition(title: "Live Action Items", prompt: "Capture action items", automaticallyUpdates: true, scope: .cumulative)
        liveDef.record = liveRecord
        history.context.insert(liveRecord)
        history.context.insert(liveDef)
        try history.save()
        try history.appendInsight(InsightSnapshotValue(
            id: UUID(),
            input: Phase2Fixture.input(record: liveRecord, configuration: liveDef.configuration, kind: .automatic),
            completedAt: .now,
            result: InsightResult(
                conclusion: "Kusto metrics and FileItem sync are green; confirm Scorecard with Yujie Liu before Friday bootstrap.",
                points: ["Verify Scorecard with Yujie Liu before Friday", "Monitor Entra policy rollout in M365 Copilot"]
            )
        ))

        func dumpAudit<V: View>(_ view: V, size: NSSize, filename: String, appearance: NSAppearance.Name) async throws {
            let nsApp = NSAppearance(named: appearance)
            let scheme: ColorScheme = appearance == .darkAqua ? .dark : .light
            let host = NSHostingView(rootView: view
                .environment(\.colorScheme, scheme)
                .frame(width: size.width, height: size.height, alignment: .topLeading))
            host.sizingOptions = []
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                                  styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = nsApp
            window.contentView = host
            defer { window.close() }
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(60))
            host.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            XCTAssertEqual(bitmap.pixelsWide > 0, true)
            if let auditDir, let png = bitmap.representation(using: .png, properties: [:]) {
                try png.write(to: auditDir.appending(path: filename))
            }
        }

        // Main Window views in Light & Dark (including all 5 UI craft audit states)
        let chinese = Bundle.main.preferredLocalizations.first == "zh-Hans"
        let localeTag = chinese ? "zh" : "en"

        // Ungenerated ended meeting (directly validates fix for owner's screenshot critique)
        let ungeneratedEnded = MeetingRecord(
            startedAt: Date().addingTimeInterval(-7_200),
            endedAt: Date().addingTimeInterval(-5_400),
            translateToChinese: true,
            lineCount: 2,
            status: .ended,
            aiTitle: "Q4 Architecture & Platform Sync",
            lines: [
                TranscriptLine(
                    speaker: .remote(label: "S1"),
                    sourceText: "Let's finalize the rollout milestones and check if security review is green.",
                    targetText: "我们来确认发布里程碑，并检查安全审核是否已通过。",
                    spokenAt: Date().addingTimeInterval(-7_150),
                    orderIndex: 0, sectionId: 0, segmentId: 0, startOffsetSec: 0, endOffsetSec: 4
                ),
                TranscriptLine(
                    speaker: .mine,
                    sourceText: "All dashboards look healthy and we are ready for Friday's bootstrap.",
                    targetText: "所有监控面板都正常，我们已准备好周五执行 bootstrap。",
                    spokenAt: Date().addingTimeInterval(-7_080),
                    orderIndex: 1, sectionId: 1, segmentId: 1, startOffsetSec: 6, endOffsetSec: 11
                ),
            ]
        )
        let customA = InsightDefinition(title: "Delivery Risks", prompt: "List delivery risks", orderIndex: 0)
        customA.record = ungeneratedEnded
        let customB = InsightDefinition(title: "Executive Summary", prompt: "Summarize key points", orderIndex: 1)
        customB.record = ungeneratedEnded
        history.context.insert(ungeneratedEnded)
        history.context.insert(customA)
        history.context.insert(customB)

        // Empty-transcript ended meeting edge state
        let emptyEnded = MeetingRecord(
            startedAt: Date().addingTimeInterval(-9_000),
            endedAt: Date().addingTimeInterval(-8_950),
            translateToChinese: false,
            lineCount: 0,
            status: .ended,
            aiTitle: "Quick Mic Check"
        )
        history.context.insert(emptyEnded)
        try history.save()

        let mainSize = NSSize(width: 1220, height: 760)
        let mainView = MainView(coordinator: coordinator)
            .modelContainer(history.container)
            .environment(aiSettings)
            .environment(floating)
            .environment(navigation)
            .defaultAppStorage(defaults)

        for (tag, appName) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            // (a) Ended meeting with ungenerated insights (Light + Dark)
            await coordinator.openHistory(ungeneratedEnded)
            coordinator.uiState.closeTranscriptSearch()
            try await dumpAudit(mainView, size: mainSize, filename: "audit-ended-ungenerated-\(tag)-\(localeTag).png", appearance: appName)

            // Live captions workspace
            await coordinator.loadSession(liveRecord)
            coordinator.store.upsert(s0); coordinator.store.upsert(s1); coordinator.store.upsert(s2)
            try await dumpAudit(mainView, size: mainSize, filename: "main-live-\(tag)-\(localeTag).png", appearance: appName)

            // Populated history view
            await coordinator.openHistory(ended)
            try await dumpAudit(mainView, size: mainSize, filename: "main-history-\(tag)-\(localeTag).png", appearance: appName)

            // Preparation / Draft view
            await coordinator.loadSession(draft)
            try await dumpAudit(mainView, size: mainSize, filename: "main-preparation-\(tag)-\(localeTag).png", appearance: appName)

            // Settings: Subtitles, Models, Vocabulary
            navigation.selectedTab = .subtitles
            try await dumpAudit(
                SettingsView().environment(navigation).environment(floating),
                size: NSSize(width: 600, height: 540),
                filename: "settings-subtitles-\(tag)-\(localeTag).png",
                appearance: appName
            )
            navigation.selectedTab = .models
            try await dumpAudit(
                SettingsView().environment(navigation).environment(floating),
                size: NSSize(width: 600, height: 540),
                filename: "settings-models-\(tag)-\(localeTag).png",
                appearance: appName
            )
            navigation.vocabularyEditor.isAddingTerms = true
            navigation.selectedTab = .vocabulary
            try await dumpAudit(
                SettingsView().environment(navigation).environment(floating),
                size: NSSize(width: 600, height: 540),
                filename: "settings-vocabulary-\(tag)-\(localeTag).png",
                appearance: appName
            )
            navigation.vocabularyEditor.isAddingTerms = false
        }

        // (b) Ended meeting with populated insights + ⌘F transcript search bar (Light + Dark)
        await coordinator.openHistory(ended)
        coordinator.uiState.openTranscriptSearch()
        coordinator.uiState.transcriptSearch.query = "XPay"
        try await dumpAudit(mainView, size: mainSize, filename: "audit-ended-populated-search-light-\(localeTag).png", appearance: .aqua)
        try await dumpAudit(mainView, size: mainSize, filename: "audit-ended-populated-search-dark-\(localeTag).png", appearance: .darkAqua)
        coordinator.uiState.closeTranscriptSearch()

        // (c) Both sidebars collapsed (verifies far-right single Settings button remains accessible)
        defaults.set(false, forKey: "inspectorOpen")
        coordinator.uiState.sidebarOpen = false
        try await dumpAudit(mainView, size: mainSize, filename: "audit-both-collapsed-light-\(localeTag).png", appearance: .aqua)
        try await dumpAudit(mainView, size: mainSize, filename: "audit-both-collapsed-dark-\(localeTag).png", appearance: .darkAqua)
        coordinator.uiState.sidebarOpen = true
        defaults.set(true, forKey: "inspectorOpen")

        // (d) Undo Toast visible above EndedMeetingDock after optimistic delete (Light + Dark)
        // Drain each prior window's asynchronous onDisappear before triggering optimistic delete.
        for (tag, appName): (String, NSAppearance.Name) in [("light", .aqua), ("dark", .darkAqua)] {
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(50))
            let tempEnded = MeetingRecord(
                startedAt: Date().addingTimeInterval(-90),
                endedAt: Date().addingTimeInterval(-30),
                translateToChinese: false,
                lineCount: 0,
                status: .ended,
                aiTitle: "Quick Mic Check"
            )
            history.context.insert(tempEnded)
            try history.save()
            coordinator.requestDelete(tempEnded)
            try await dumpAudit(mainView, size: mainSize, filename: "audit-undo-toast-\(tag)-\(localeTag).png", appearance: appName)
            coordinator.undoCenter.commitPending()
        }

        // (e) Draft & Empty edge states (Light + Dark) + Meeting Vocabulary sheet with Undo toast
        await coordinator.loadSession(draft)
        try await dumpAudit(mainView, size: mainSize, filename: "audit-draft-light-\(localeTag).png", appearance: .aqua)
        try await dumpAudit(mainView, size: mainSize, filename: "audit-draft-dark-\(localeTag).png", appearance: .darkAqua)

        let vocabUndoCenter = UndoToastCenter()
        let vocabEditor = VocabularyEditorStore(
            scope: .meeting,
            aiSettings: aiSettings,
            readPhrases: { draft.confirmedVocabulary },
            replacePhrases: { try history.replaceVocabulary($0, in: draft) }
        )
        vocabEditor.remove("Kusto", undoCenter: vocabUndoCenter)
        XCTAssertNil(vocabEditor.vocabularyMessage)
        let vocabSheet = ZStack(alignment: .bottom) {
            VocabularyEditorView(
                editor: vocabEditor,
                meetingDocuments: draft.orderedDocuments.map(\.source),
                manageContext: {},
                undoCenter: vocabUndoCenter
            )
            UndoToastView(center: vocabUndoCenter)
                .padding(.bottom, 56)
        }
        .environment(navigation)
        try await dumpAudit(vocabSheet, size: NSSize(width: 600, height: 540), filename: "audit-meeting-vocab-undo-light-\(localeTag).png", appearance: .aqua)
        try await dumpAudit(vocabSheet, size: NSSize(width: 600, height: 540), filename: "audit-meeting-vocab-undo-dark-\(localeTag).png", appearance: .darkAqua)
        vocabUndoCenter.undo()

        await coordinator.openHistory(emptyEnded)
        try await dumpAudit(mainView, size: mainSize, filename: "audit-ended-empty-transcript-light-\(localeTag).png", appearance: .aqua)
        try await dumpAudit(mainView, size: mainSize, filename: "audit-ended-empty-transcript-dark-\(localeTag).png", appearance: .darkAqua)

        let emptyHistory = try Phase2Fixture.history()
        let emptyCoordinator = CaptureCoordinator(speechVocabularySettings: vocabSettings, engineSettings: engineSettings, defaults: defaults)
        emptyCoordinator.history = emptyHistory
        let emptyMainView = MainView(coordinator: emptyCoordinator)
            .modelContainer(emptyHistory.container)
            .environment(aiSettings)
            .environment(floating)
            .environment(navigation)
            .defaultAppStorage(defaults)
        try await dumpAudit(emptyMainView, size: mainSize, filename: "audit-empty-meetings-light-\(localeTag).png", appearance: .aqua)

        // Floating Subtitle Window states (over realistic bright slide & dark backdrop)
        await coordinator.loadSession(liveRecord)
        coordinator.store.upsert(s0); coordinator.store.upsert(s1); coordinator.store.upsert(s2)
        let floatSize = NSSize(width: 820, height: 260)

        engineSettings.overlayLayout = .stacked
        engineSettings.overlayClickThrough = false
        engineSettings.overlayOpacity = 0.80
        try await dumpAudit(
            ZStack {
                Color(red: 0.94, green: 0.95, blue: 0.97)
                FloatingSubtitleView(
                    coordinator: coordinator, settings: engineSettings,
                    onApplyWindowBehavior: {}, onLockClickThrough: {}, onReturnToMainWindow: {}, onClose: {}
                ).padding(16)
            },
            size: floatSize, filename: "floating-stacked-over-light.png", appearance: .darkAqua
        )

        engineSettings.overlayLayout = .sideBySide
        try await dumpAudit(
            ZStack {
                Color(red: 0.12, green: 0.14, blue: 0.18)
                FloatingSubtitleView(
                    coordinator: coordinator, settings: engineSettings,
                    onApplyWindowBehavior: {}, onLockClickThrough: {}, onReturnToMainWindow: {}, onClose: {}
                ).padding(16)
            },
            size: floatSize, filename: "floating-sidebyside-over-dark.png", appearance: .darkAqua
        )

        engineSettings.overlayLayout = .stacked
        try await dumpAudit(
            ZStack {
                Color(red: 0.15, green: 0.18, blue: 0.24)
                FloatingSubtitleView(
                    coordinator: coordinator, settings: engineSettings,
                    onApplyWindowBehavior: {}, onLockClickThrough: {}, onReturnToMainWindow: {}, onClose: {},
                    previewHoverChrome: true
                ).padding(16)
            },
            size: floatSize, filename: "floating-hover-controls.png", appearance: .darkAqua
        )

        try await dumpAudit(
            FloatingAppearancePopover(settings: engineSettings, translationEnabled: true, onApplyWindowBehavior: {})
                .background(Color(nsColor: .windowBackgroundColor)),
            size: NSSize(width: 292, height: 425), filename: "floating-appearance-popover-dark.png", appearance: .darkAqua
        )
        try await dumpAudit(
            FloatingAppearancePopover(settings: engineSettings, translationEnabled: true, onApplyWindowBehavior: {})
                .background(Color(nsColor: .windowBackgroundColor)),
            size: NSSize(width: 292, height: 425), filename: "floating-appearance-popover-light.png", appearance: .aqua
        )

        engineSettings.overlayClickThrough = true
        try await dumpAudit(
            ZStack {
                Color(red: 0.95, green: 0.95, blue: 0.96)
                FloatingSubtitleView(
                    coordinator: coordinator, settings: engineSettings,
                    onApplyWindowBehavior: {}, onLockClickThrough: {}, onReturnToMainWindow: {}, onClose: {}
                ).padding(16)
            },
            size: floatSize, filename: "floating-locked.png", appearance: .darkAqua
        )

        // Bottom floating docks with floating subtitles visible / locked (Light + Dark)
        defer { floating.close() }
        for (tag, appName) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            await coordinator.loadSession(draft)
            floating.show()
            floating.setClickThrough(true)
            try await dumpAudit(
                ZStack(alignment: .bottom) {
                    SameWaveColors.canvas
                    MeetingControlDock(coordinator: coordinator)
                        .environment(floating)
                        .padding(.bottom, 22)
                },
                size: NSSize(width: 560, height: 92),
                filename: "audit-dock-draft-locked-\(tag)-\(localeTag).png",
                appearance: appName
            )

            await coordinator.loadSession(liveRecord)
            coordinator.store.upsert(s0); coordinator.store.upsert(s1); coordinator.store.upsert(s2)
            floating.show()
            floating.setClickThrough(true)
            try await dumpAudit(
                ZStack(alignment: .bottom) {
                    SameWaveColors.canvas
                    MeetingControlDock(coordinator: coordinator)
                        .environment(floating)
                        .padding(.bottom, 22)
                },
                size: NSSize(width: 680, height: 92),
                filename: "audit-dock-live-locked-\(tag)-\(localeTag).png",
                appearance: appName
            )

            await coordinator.openHistory(ended)
            floating.show()
            floating.setClickThrough(false)
            try await dumpAudit(
                ZStack(alignment: .bottom) {
                    SameWaveColors.canvas
                    EndedMeetingDock(coordinator: coordinator, record: ended, canSearchTranscript: true)
                        .environment(aiSettings)
                        .environment(navigation)
                        .environment(floating)
                        .padding(.bottom, 22)
                },
                size: NSSize(width: 520, height: 92),
                filename: "audit-dock-ended-visible-\(tag)-\(localeTag).png",
                appearance: appName
            )

            floating.setClickThrough(true)
            try await dumpAudit(
                ZStack(alignment: .bottom) {
                    SameWaveColors.canvas
                    EndedMeetingDock(coordinator: coordinator, record: ended, canSearchTranscript: true)
                        .environment(aiSettings)
                        .environment(navigation)
                        .environment(floating)
                        .padding(.bottom, 22)
                },
                size: NSSize(width: 520, height: 92),
                filename: "audit-dock-ended-locked-\(tag)-\(localeTag).png",
                appearance: appName
            )
            floating.hide()
        }
    }

    func testFloatingSubtitleDockControlsAutoHideAndUnlockLightAndDark() async throws {
        let defaults = Phase2Fixture.defaults(self)
        let settings = EngineSettings(defaults: defaults)
        let aiSettings = AISettings(defaults: defaults, initialAPIKey: "test-key")
        let vocabSettings = SpeechVocabularySettings(defaults: defaults)
        let history = try Phase2Fixture.history()
        let coordinator = CaptureCoordinator(
            speechVocabularySettings: vocabSettings,
            engineSettings: settings,
            defaults: defaults
        )
        coordinator.history = history
        let navigation = Phase2Fixture.settingsNavigation(aiSettings, defaults: defaults)
        let floating = FloatingSubtitlePanelController(
            coordinator: coordinator,
            settings: settings,
            onShowMainWindow: {}
        )
        defer { floating.close() }

        let draft = try history.createDraft(translateToChinese: true)
        let endedA = try history.createDraft(translateToChinese: false)
        var s0 = Section(id: 0, speaker: .mine)
        s0.committedSource = ["First ended meeting."]
        try history.finish(endedA, sections: [s0], endedAt: .now)
        let endedB = try history.createDraft(translateToChinese: false)
        try history.finish(endedB, sections: [s0], endedAt: .now)

        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        let screenUnlocked = session?["CGSSessionScreenIsLocked"] as? Bool != true
        let previousValidate = validatesAccessibility
        validatesAccessibility = screenUnlocked
        defer { validatesAccessibility = previousValidate }

        func findAccessibleElement(id: String, in roots: [Any]) -> (any NSAccessibilityProtocol)? {
            var visited = Set<ObjectIdentifier>()
            func walk(_ value: Any) -> (any NSAccessibilityProtocol)? {
                guard let element = value as? any NSAccessibilityProtocol,
                      visited.insert(ObjectIdentifier(element)).inserted else { return nil }
                if element.accessibilityIdentifier() == id { return element }
                for child in element.accessibilityChildren() ?? [] {
                    if let match = walk(child) { return match }
                }
                return nil
            }
            for root in roots {
                if let match = walk(root) { return match }
            }
            return nil
        }

        // 1. MeetingControlDock: unlock icon visible iff floating subtitles visible & locked; clicking unlocks.
        await coordinator.loadSession(draft)
        for (theme, appearanceName) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            let appearance = NSAppearance(named: appearanceName)
            floating.hide()
            try await render(
                MeetingControlDock(coordinator: coordinator).environment(floating).padding(.top, 12),
                size: NSSize(width: 560, height: 84),
                name: "floating-dock-draft-hidden-\(theme)",
                absentLabels: ["⌘", "⇧"],
                appearance: appearance,
                expectedAccessibilityIDs: ["meeting.floatingSubtitles"],
                absentAccessibilityIDs: ["meeting.unlockFloatingSubtitles"]
            )

            floating.show()
            floating.setClickThrough(false)
            try await render(
                MeetingControlDock(coordinator: coordinator).environment(floating).padding(.top, 12),
                size: NSSize(width: 560, height: 84),
                name: "floating-dock-draft-unlocked-\(theme)",
                absentLabels: ["⌘", "⇧"],
                appearance: appearance,
                expectedAccessibilityIDs: ["meeting.floatingSubtitles"],
                absentAccessibilityIDs: ["meeting.unlockFloatingSubtitles"]
            )

            floating.setClickThrough(true)
            try await render(
                MeetingControlDock(coordinator: coordinator).environment(floating).padding(.top, 12),
                size: NSSize(width: 560, height: 84),
                name: "floating-dock-draft-locked-\(theme)",
                absentLabels: ["⌘", "⇧"],
                appearance: appearance,
                expectedAccessibilityIDs: ["meeting.floatingSubtitles", "meeting.unlockFloatingSubtitles"]
            )
            floating.hide()
        }

        // 2. EndedMeetingDock: hidden when panel hidden; close button when visible; unlock button when visible & locked.
        await coordinator.openHistory(endedA)
        for (theme, appearanceName) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            let appearance = NSAppearance(named: appearanceName)
            floating.hide()
            try await render(
                EndedMeetingDock(coordinator: coordinator, record: endedA, canSearchTranscript: true)
                    .environment(aiSettings).environment(navigation).environment(floating).padding(.top, 12),
                size: NSSize(width: 520, height: 84),
                name: "floating-ended-dock-hidden-\(theme)",
                absentLabels: ["⌘", "⇧"],
                appearance: appearance,
                expectedAccessibilityIDs: ["stage.endedDock", "stage.setupButton"],
                absentAccessibilityIDs: ["stage.endedFloatingSubtitles", "stage.endedUnlockFloatingSubtitles"]
            )

            floating.show()
            floating.setClickThrough(false)
            try await render(
                EndedMeetingDock(coordinator: coordinator, record: endedA, canSearchTranscript: true)
                    .environment(aiSettings).environment(navigation).environment(floating).padding(.top, 12),
                size: NSSize(width: 520, height: 84),
                name: "floating-ended-dock-visible-\(theme)",
                absentLabels: ["⌘", "⇧"],
                appearance: appearance,
                expectedAccessibilityIDs: ["stage.endedDock", "stage.endedFloatingSubtitles"],
                absentAccessibilityIDs: ["stage.endedUnlockFloatingSubtitles"]
            )

            floating.setClickThrough(true)
            try await render(
                EndedMeetingDock(coordinator: coordinator, record: endedA, canSearchTranscript: true)
                    .environment(aiSettings).environment(navigation).environment(floating).padding(.top, 12),
                size: NSSize(width: 520, height: 84),
                name: "floating-ended-dock-locked-\(theme)",
                absentLabels: ["⌘", "⇧"],
                appearance: appearance,
                expectedAccessibilityIDs: ["stage.endedDock", "stage.endedFloatingSubtitles", "stage.endedUnlockFloatingSubtitles"]
            )
            floating.hide()
        }

        // 3. Interactive click checks on native accessible buttons (when WindowServer is unlocked)
        if screenUnlocked {
            await coordinator.loadSession(draft)
            floating.show()
            floating.setClickThrough(true)
            let draftHost = NSHostingView(
                rootView: MeetingControlDock(coordinator: coordinator)
                    .environment(floating)
                    .frame(width: 560, height: 84)
            )
            draftHost.sizingOptions = []
            let draftWindow = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 560, height: 84),
                styleMask: [.titled, .closable], backing: .buffered, defer: false
            )
            draftWindow.isReleasedWhenClosed = false
            draftWindow.contentView = draftHost
            draftWindow.orderFront(nil)
            defer { draftWindow.close() }
            await Task.yield()
            draftHost.layoutSubtreeIfNeeded()
            let unlockButton = try XCTUnwrap(findAccessibleElement(id: "meeting.unlockFloatingSubtitles", in: [draftWindow, draftHost]))
            XCTAssertEqual(unlockButton.accessibilityLabel(), String(localized: "Unlock Floating Subtitles"))
            XCTAssertTrue(unlockButton.accessibilityPerformPress())
            await Task.yield()
            XCTAssertFalse(floating.settings.overlayClickThrough, "Pressing meeting.unlockFloatingSubtitles must unlock click-through")
            XCTAssertTrue(floating.isVisible, "Unlocking must keep floating subtitles visible")

            await coordinator.openHistory(endedA)
            floating.setClickThrough(true)
            let endedHost = NSHostingView(
                rootView: EndedMeetingDock(coordinator: coordinator, record: endedA, canSearchTranscript: true)
                    .environment(aiSettings).environment(navigation).environment(floating)
                    .frame(width: 520, height: 84)
            )
            endedHost.sizingOptions = []
            let endedWindow = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 520, height: 84),
                styleMask: [.titled, .closable], backing: .buffered, defer: false
            )
            endedWindow.isReleasedWhenClosed = false
            endedWindow.contentView = endedHost
            endedWindow.orderFront(nil)
            defer { endedWindow.close() }
            await Task.yield()
            endedHost.layoutSubtreeIfNeeded()

            let endedUnlock = try XCTUnwrap(findAccessibleElement(id: "stage.endedUnlockFloatingSubtitles", in: [endedWindow, endedHost]))
            XCTAssertEqual(endedUnlock.accessibilityLabel(), String(localized: "Unlock Floating Subtitles"))
            XCTAssertTrue(endedUnlock.accessibilityPerformPress())
            await Task.yield()
            XCTAssertFalse(floating.settings.overlayClickThrough, "Pressing stage.endedUnlockFloatingSubtitles must unlock click-through")
            XCTAssertTrue(floating.isVisible)

            let endedClose = try XCTUnwrap(findAccessibleElement(id: "stage.endedFloatingSubtitles", in: [endedWindow, endedHost]))
            XCTAssertEqual(endedClose.accessibilityLabel(), String(localized: "Hide Floating Subtitles"))
            XCTAssertTrue(endedClose.accessibilityPerformPress())
            await Task.yield()
            XCTAssertFalse(floating.isVisible, "Pressing stage.endedFloatingSubtitles must hide floating subtitles")
        }

        // 4. End-to-end SwiftUI .onChange auto-hide inside MainView
        await coordinator.loadSession(draft)
        let mainHost = NSHostingView(
            rootView: MainView(coordinator: coordinator)
                .modelContainer(history.container)
                .environment(aiSettings)
                .environment(floating)
                .environment(navigation)
                .defaultAppStorage(defaults)
                .frame(width: 1000, height: 640)
        )
        mainHost.sizingOptions = []
        let mainWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1000, height: 640),
            styleMask: [.titled, .closable], backing: .buffered, defer: false
        )
        mainWindow.isReleasedWhenClosed = false
        mainWindow.contentView = mainHost
        mainWindow.orderFront(nil)
        defer { mainWindow.close() }
        try await Task.sleep(for: .milliseconds(60))

        // Draft -> Ended A auto-hides & resets click-through lock
        floating.show()
        floating.setClickThrough(true)
        await coordinator.openHistory(endedA)
        try await Phase2Fixture.waitUntil { !floating.isVisible }
        XCTAssertFalse(floating.settings.overlayClickThrough)

        // Manual show() while staying on Ended A is NOT blocked
        floating.show()
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertTrue(floating.isVisible)

        // Ended A -> Ended B auto-hides
        await coordinator.openHistory(endedB)
        try await Phase2Fixture.waitUntil { !floating.isVisible }
    }

    private func render<V: View>(_ view: V, size: NSSize, name: String,
                                 expectedLabels: [String] = [], absentLabels: [String] = [],
                                 alignedLabels: (String, String)? = nil, appearance: NSAppearance? = nil,
                                 textRegion: CGRect? = nil, expectedAccessibilityIDs: [String] = [],
                                 absentAccessibilityIDs: [String] = [],
                                 orderedLabels: (String, String)? = nil) async throws {
        let host = NSHostingView(rootView: view
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            .background(Color(nsColor: .windowBackgroundColor)))
        host.sizingOptions = []
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = appearance
        window.contentView = host
        defer { window.close() }
        if validatesAccessibility && (!expectedAccessibilityIDs.isEmpty || !absentAccessibilityIDs.isEmpty) { window.orderFront(nil) }
        await Task.yield()
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(host.bounds.size, size)
        try capture(host, name: name)
        try savePNG(host, name: name)
        if validatesAccessibility && (!expectedAccessibilityIDs.isEmpty || !absentAccessibilityIDs.isEmpty) {
            var visited = Set<ObjectIdentifier>()
            func elements(_ value: Any) -> [(String, NSRect)] {
                guard let element = value as? any NSAccessibilityProtocol,
                      visited.insert(ObjectIdentifier(element)).inserted else { return [] }
                let own: [(String, NSRect)] = element.accessibilityIdentifier().map { [($0, element.accessibilityFrame())] } ?? []
                return own + (element.accessibilityChildren() ?? []).flatMap { elements($0) }
            }
            let found = elements(window) + elements(host)
            let allIDs = found.map(\.0)
            let ids = Set(allIDs)
            for id in expectedAccessibilityIDs { XCTAssertTrue(ids.contains(id), "Missing native accessible control \(id) in \(ids)") }
            for id in absentAccessibilityIDs { XCTAssertFalse(ids.contains(id), "Unexpected native accessible control \(id)") }
            if expectedAccessibilityIDs.contains("Settings") {
                XCTAssertEqual(allIDs.filter { $0 == "Settings" }.count, 1,
                               "Main window must expose exactly one Settings entry")
                if expectedAccessibilityIDs.contains("stage.inspectorToggle"),
                   let settingsFrame = found.first(where: { $0.0 == "Settings" })?.1,
                   let inspectorFrame = found.first(where: { $0.0 == "stage.inspectorToggle" })?.1 {
                    XCTAssertLessThan(settingsFrame.minX, inspectorFrame.minX,
                                      "Settings must sit to the left of the far-right inspector toggle ([⚙] [◫])")
                }
            }
        }
        if !expectedLabels.isEmpty || !absentLabels.isEmpty {
            // OCR normalizes typographic spaces and reports wrapped labels as separate lines.
            func normalized(_ value: String) -> String { value.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
            let labels = normalized(try visibleTextObservations(host, region: textRegion)
                .compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n"))
            for label in expectedLabels { XCTAssertTrue(labels.contains(normalized(label)), "Missing \(label) in \(labels)") }
            for label in absentLabels { XCTAssertFalse(labels.contains(normalized(label)), "Unexpected \(label) in \(labels)") }
        }
        if let (title, action) = alignedLabels {
            let observations = try visibleTextObservations(host)
            let heading = try XCTUnwrap(observations.first { $0.topCandidates(1).first?.string.contains(title) == true })
            let button = try XCTUnwrap(observations.first { $0.topCandidates(1).first?.string.contains(action) == true })
            XCTAssertEqual(heading.boundingBox.minY, button.boundingBox.minY, accuracy: 0.015,
                           "The preparation title and Done must share a header row")
            XCTAssertGreaterThan(heading.boundingBox.minY, 0.9, "No empty row above the heading")
        }
        if let (first, second) = orderedLabels {
            let observations = try visibleTextObservations(host)
            func top(_ label: String) throws -> CGFloat {
                try XCTUnwrap(observations.filter { $0.topCandidates(1).first?.string.contains(label) == true }
                    .map(\.boundingBox.midY).max())
            }
            XCTAssertGreaterThan(try top(first), try top(second), "Inspector cards must follow the persisted preparation order")
        }
    }

    private func visibleText(_ view: NSView) throws -> String {
        try visibleTextObservations(view).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
    }

    private func visibleTextObservations(_ view: NSView, region: CGRect? = nil) throws -> [VNRecognizedTextObservation] {
        // Verify the pixels: hidden test windows do not publish a SwiftUI accessibility tree.
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        if let region { request.regionOfInterest = region }
        request.recognitionLanguages = Bundle.main.preferredLocalizations.first == "zh-Hans" ? ["zh-Hans", "en-US"] : ["en-US"]
        try VNImageRequestHandler(cgImage: XCTUnwrap(bitmap.cgImage), options: [:]).perform([request])
        return request.results ?? []
    }

    private func capture<V: View>(_ host: NSHostingView<V>, name: String) throws {
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let image = NSImage(size: host.bounds.size)
        image.addRepresentation(bitmap)
        let attachment = XCTAttachment(image: image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func savePNG<V: View>(_ host: NSHostingView<V>, name: String) throws {
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        try data.write(to: root.appendingPathComponent(".build/\(name).png"))
        if name.hasPrefix("source-switch-"),
           ProcessInfo.processInfo.environment["SAMEWAVE_DUMP_SOURCE_SWITCH_AUDIT"] == "1" {
            let directory = URL(filePath: "/tmp/samewave-source-switch-audit", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: directory.appending(path: "\(name).png"))
        }
        if name.hasPrefix("issues-"),
           ProcessInfo.processInfo.environment["SAMEWAVE_DUMP_ISSUES_AUDIT"] == "1" {
            let directory = URL(filePath: "/tmp/samewave-issues-audit", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: directory.appending(path: "\(name).png"))
        }
    }
}
