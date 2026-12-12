import AppKit
import Observation
import SwiftUI
import XCTest
@testable import SameWave

@MainActor
final class SettingsPresentationTests: XCTestCase {
    func testInsightRemovalUsesOptimisticUndoToastWithoutModalAlert() async throws {
        let history = try Phase2Fixture.history()
        let record = try history.createDraft()
        let defaults = DefaultInsightSettings(defaults: Phase2Fixture.defaults(self))
        for isDefault in [false, true] {
            for name in [NSAppearance.Name.aqua, .darkAqua] {
                let template = InsightTemplate(title: "Delivery Risks", prompt: "Review delivery risks")
                if isDefault {
                    try defaults.save(template)
                } else {
                    let definition = InsightDefinition(id: template.id, title: template.title, prompt: template.prompt, orderIndex: record.definitions.count)
                    definition.record = record
                    history.context.insert(definition)
                    try history.save()
                }
                let undoCenter = UndoToastCenter()
                let window = testWindow()
                window.appearance = NSAppearance(named: name)
                window.contentViewController = NSHostingController(rootView:
                    ZStack(alignment: .bottom) {
                        Text(isDefault ? "Default Insights" : "Meeting Preparation")
                            .frame(width: 620, height: 540)
                        UndoToastView(center: undoCenter)
                            .padding(.bottom, 20)
                    }
                )
                defer { window.close() }

                if isDefault {
                    let removed = try XCTUnwrap(try defaults.removeWithSnapshot(id: template.id))
                    undoCenter.enqueue(
                        message: String(localized: "Removed \u{201c}\(template.title)\u{201d}"),
                        duration: 10,
                        onUndo: { try? defaults.restore(removed.template, at: removed.index) }
                    )
                    XCTAssertFalse(defaults.templates.contains { $0.id == template.id })
                } else {
                    let def = try XCTUnwrap(record.definitions.first { $0.id == template.id })
                    let snapshot = try history.removeDefinition(def, from: record)
                    undoCenter.enqueue(
                        message: String(localized: "Removed \u{201c}\(template.title)\u{201d}"),
                        duration: 10,
                        onUndo: { try? history.restoreDefinition(snapshot, into: record) }
                    )
                    XCTAssertFalse(record.definitions.contains { $0.id == template.id })
                }

                await Task.yield()
                XCTAssertNil(window.attachedSheet, "Removing an insight must use a non-blocking Undo toast rather than a modal alert")
                XCTAssertTrue(undoCenter.canUndo)

                // Undo restores the item cleanly.
                XCTAssertTrue(undoCenter.undo())
                if isDefault {
                    XCTAssertTrue(defaults.templates.contains { $0.id == template.id })
                    try defaults.remove(id: template.id)
                } else {
                    XCTAssertTrue(record.definitions.contains { $0.id == template.id })
                    _ = try history.removeDefinition(try XCTUnwrap(record.definitions.first { $0.id == template.id }), from: record)
                }
            }
        }
    }

    func testInspectorGrabStripHitTestingStaysAboveHistoryScrollerWithoutChangingLayout() async throws {
        let inspectorWidth = 296.0
        let host = NSHostingView(rootView: HStack(spacing: 0) {
            HistoryTranscriptView(text: NSAttributedString(string: String(repeating: "Transcript line.\n", count: 100)))
            Color.clear.frame(width: 1)
            Color.clear.frame(width: inspectorWidth)
        }.overlay(alignment: .trailing) {
            InspectorResizeHandle(width: .constant(inspectorWidth), minWidth: 248, maxWidth: 620)
                .offset(x: -inspectorWidth + 6)
        })
        host.sizingOptions = []
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 500),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer { window.close() }
        await Task.yield()
        host.layoutSubtreeIfNeeded()

        func historyView(in view: NSView) -> HistoryTextScrollView? {
            if let history = view as? HistoryTextScrollView { return history }
            return view.subviews.lazy.compactMap { historyView(in: $0) }.first
        }
        let history = try XCTUnwrap(historyView(in: host))
        XCTAssertEqual(history.frame.width, 703, accuracy: 0.1)
        for offset in [-2.0, 0, 6.0] {
            let before = history.frame
            let seam = history.convert(NSPoint(x: history.bounds.maxX, y: 250), to: nil)
            let point = host.convert(NSPoint(x: seam.x + offset, y: seam.y), from: nil)
            let target = try XCTUnwrap(host.hitTest(point))
            XCTAssertFalse(target === history || target.isDescendant(of: history),
                           "Grab offset \(offset) must hit SwiftUI's handle, not the native history scrollbar")
            XCTAssertEqual(history.frame, before, "Hit testing must not change either pane's geometry")
        }
    }

    func testDefaultInsightEditorCancelSaveAndFailedSaveStayScopedToTheItem() async throws {
        let defaults = Phase2Fixture.defaults(self)
        let settings = DefaultInsightSettings(defaults: defaults)
        let item = InsightTemplate(title: "  Follow-ups  ", prompt: "\nIdentify next steps.\n",
                                   automaticallyUpdates: true, scope: .latestExchange)
        let presentation = PreparationPresentation()
        var failSave = false
        var saveAttempts = 0
        let window = testWindow()
        window.contentViewController = NSHostingController(rootView: Text("Settings").frame(width: 600, height: 540)
            .sheet(isPresented: Binding(get: { presentation.isPresented }, set: { presentation.isPresented = $0 })) {
                InsightDefinitionEditor(template: item, isDefault: true, onSave: { value in
                    saveAttempts += 1
                    if failSave { throw CocoaError(.fileWriteNoPermission) }
                    try settings.save(value)
                })
            })
        defer { window.close() }

        func press(_ key: String, in sheet: NSWindow) throws {
            sheet.makeKeyAndOrderFront(nil)
            sheet.makeFirstResponder(nil)
            sheet.sendEvent(try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: sheet.windowNumber, context: nil,
                characters: key, charactersIgnoringModifiers: key, isARepeat: false,
                keyCode: key == "\r" ? 36 : 53)))
        }

        presentation.isPresented = true
        try await Phase2Fixture.waitUntil { window.attachedSheet != nil }
        try press("\u{1b}", in: XCTUnwrap(window.attachedSheet))
        try await Phase2Fixture.waitUntil { window.attachedSheet == nil }
        XCTAssertEqual(saveAttempts, 0)
        XCTAssertEqual(settings.templates.count, 1)

        failSave = true
        presentation.isPresented = true
        try await Phase2Fixture.waitUntil { window.attachedSheet != nil }
        let sheet = try XCTUnwrap(window.attachedSheet)
        try press("\r", in: sheet)
        try await Phase2Fixture.waitUntil { saveAttempts == 1 }
        XCTAssertTrue(window.attachedSheet === sheet)
        XCTAssertEqual(settings.templates.count, 1)

        failSave = false
        try press("\r", in: sheet)
        try await Phase2Fixture.waitUntil { window.attachedSheet == nil }
        XCTAssertEqual(saveAttempts, 2)
        XCTAssertEqual(settings.templates.last, item.normalized)
        XCTAssertEqual(DefaultInsightSettings(defaults: defaults).templates.last, item.normalized)
    }

    func testReturnAndEscapeCloseEveryTabWithPreferencesAlreadyPersisted() async throws {
        let defaults = Phase2Fixture.defaults(self)
        let settings = AISettings(defaults: defaults, initialAPIKey: "test-key")
        let navigation = Phase2Fixture.settingsNavigation(settings, defaults: defaults)
        let controller = navigation.aiController
        let window = testWindow()
        window.contentViewController = NSHostingController(rootView: Text("Workspace").frame(width: 600, height: 540)
            .modifier(SettingsSheet()).environment(navigation))
        defer { window.close() }
        for tab in [SettingsNavigation.Tab.general, .ai, .vocabulary, .insights] {
            navigation.selectedTab = tab
            for key in ["\r", "\u{1b}"] {
                controller.customModel = "pending-model"
                controller.contextBudgetText = "invalid"
                navigation.vocabularyEditor.manualText = "Pending vocabulary"
                navigation.openSettings()
                try await Phase2Fixture.waitUntil { window.attachedSheet != nil }
                let sheet = try XCTUnwrap(window.attachedSheet)
                sheet.makeKeyAndOrderFront(nil)
                sheet.makeFirstResponder(nil)
                let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: sheet.windowNumber, context: nil,
                    characters: key, charactersIgnoringModifiers: key, isARepeat: false,
                    keyCode: key == "\r" ? 36 : 53))
                sheet.sendEvent(event)
                try await Phase2Fixture.waitUntil { window.attachedSheet == nil }
                XCTAssertEqual(settings.customModel, "pending-model")
                XCTAssertNil(settings.insightContextTokenBudget)
                XCTAssertEqual(controller.customModel, "pending-model")
                XCTAssertEqual(controller.contextBudgetText, "invalid")
                XCTAssertEqual(navigation.vocabularyEditor.manualText, "Pending vocabulary")
            }
        }
    }

    func testReturnInConnectionFieldEndsEditingBeforeClosingSettings() async throws {
        let defaults = Phase2Fixture.defaults(self)
        let settings = AISettings(defaults: defaults)
        let navigation = Phase2Fixture.settingsNavigation(settings, defaults: defaults)
        navigation.aiController.contextBudgetText = "invalid"
        let window = testWindow()
        window.contentViewController = NSHostingController(rootView: Text("Workspace").frame(width: 600, height: 540)
            .modifier(SettingsSheet()).environment(navigation))
        defer { window.close() }
        navigation.openAISettings()
        try await Phase2Fixture.waitUntil { window.attachedSheet != nil }
        let sheet = try XCTUnwrap(window.attachedSheet)
        let field = try XCTUnwrap(textField(in: sheet.contentView, value: "invalid"))
        sheet.makeKeyAndOrderFront(nil)
        sheet.makeFirstResponder(field)
        let enter = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: sheet.windowNumber, context: nil,
            characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        sheet.sendEvent(enter)
        await Task.yield()
        XCTAssertTrue(window.attachedSheet === sheet)
        XCTAssertEqual(navigation.aiController.contextBudgetText, "invalid")
        XCTAssertNil(settings.insightContextTokenBudget)
        sheet.sendEvent(enter)
        try await Phase2Fixture.waitUntil { window.attachedSheet == nil }
        XCTAssertEqual(navigation.aiController.contextBudgetText, "invalid")
    }

    func testNativeTextEditingPersistsBeforeFocusLeavesTheField() async throws {
        let defaults = Phase2Fixture.defaults(self)
        let settings = AISettings(defaults: defaults, initialAPIKey: "test-key")
        let navigation = Phase2Fixture.settingsNavigation(settings, defaults: defaults)
        navigation.aiController.providerID = "custom"
        navigation.aiController.customAPIAddress = "https://example.com/v1"
        navigation.aiController.customModel = "retained-model"
        let window = testWindow()
        window.contentViewController = NSHostingController(rootView: Text("Workspace").frame(width: 600, height: 540)
            .modifier(SettingsSheet()).environment(navigation))
        defer { window.close() }
        navigation.openAISettings()
        try await Phase2Fixture.waitUntil { window.attachedSheet != nil }
        let sheet = try XCTUnwrap(window.attachedSheet)
        let field = try XCTUnwrap(textField(in: sheet.contentView, value: "1000000"))
        sheet.makeKeyAndOrderFront(nil)
        field.selectText(nil)
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        for input in ["65,536", "invalid", "128000"] {
            editor.insertText(input, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
            try await Phase2Fixture.waitUntil { settings.contextBudgetText == input }
            XCTAssertTrue(field.currentEditor() === editor)
            XCTAssertEqual(AISettings(defaults: defaults).contextBudgetText, input)
        }
        XCTAssertEqual(settings.insightContextTokenBudget, 128_000)

        let fields = try ["test-key", "https://example.com/v1", "retained-model", "128000"].map { value in
            try XCTUnwrap(textField(in: sheet.contentView, value: value))
        }
        navigation.aiController.isEnabled = false
        try await Phase2Fixture.waitUntil { fields.allSatisfy { !$0.isEnabled } }
        XCTAssertFalse(AISettings(defaults: defaults).isEnabled)
        XCTAssertEqual(settings.customModel, "retained-model")
        XCTAssertEqual(settings.contextBudgetText, "128000")
        navigation.aiController.isEnabled = true
        try await Phase2Fixture.waitUntil { fields.allSatisfy(\.isEnabled) }
        field.selectText(nil)
        XCTAssertNotNil(field.currentEditor())
    }

    private func textField(in view: NSView?, value: String) -> NSTextField? {
        guard let view else { return nil }
        if let field = view as? NSTextField, field.stringValue == value { return field }
        return view.subviews.lazy.compactMap { self.textField(in: $0, value: value) }.first
    }

    func testVocabularyEscapeCancelsOnlyTheRowBeforeClosingSettings() async throws {
        let defaults = Phase2Fixture.defaults(self)
        let settings = AISettings(defaults: defaults)
        let saved = SpeechVocabularySettings(defaults: defaults)
        saved.save(["SameWave"])
        let editor = VocabularyEditorStore(aiSettings: settings, settings: saved)
        let navigation = SettingsNavigation(aiSettings: settings, defaultInsights: DefaultInsightSettings(defaults: defaults), vocabularyEditor: editor)
        navigation.selectedTab = .vocabulary
        navigation.aiController.customModel = "pending-model"
        editor.beginEditing("SameWave")
        editor.editedText = "Uncommitted term"
        editor.focusedField = .saved
        let window = testWindow()
        window.contentViewController = NSHostingController(rootView: Text("Workspace").frame(width: 600, height: 540)
            .modifier(SettingsSheet()).environment(navigation))
        defer { window.close() }
        navigation.openSettings()
        try await Phase2Fixture.waitUntil { window.attachedSheet != nil }
        let sheet = try XCTUnwrap(window.attachedSheet)
        sheet.makeKeyAndOrderFront(nil)
        try await Phase2Fixture.waitUntil { (sheet.firstResponder as? NSTextView)?.string == "Uncommitted term" }
        let escape = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: sheet.windowNumber, context: nil,
            characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        sheet.sendEvent(escape)
        try await Phase2Fixture.waitUntil { editor.editingPhrase == nil }
        XCTAssertTrue(window.attachedSheet === sheet)
        XCTAssertEqual(saved.phrases, ["SameWave"])
        XCTAssertEqual(navigation.aiController.customModel, "pending-model")
        sheet.sendEvent(escape)
        try await Phase2Fixture.waitUntil { window.attachedSheet == nil }
    }

    func testDismissingSettingsEndsModelLoadingAndKeepsPreferences() async throws {
        let defaults = Phase2Fixture.defaults(self)
        let settings = AISettings(defaults: defaults)
        let navigation = Phase2Fixture.settingsNavigation(settings, defaults: defaults)
        let controller = navigation.aiController
        controller.providerID = "custom"
        controller.apiKey = "test-key"
        controller.customAPIAddress = "https://example.com/v1"
        controller.customModel = "retained-model"
        let window = testWindow()
        window.contentViewController = NSHostingController(rootView: Text("Workspace").frame(width: 600, height: 540)
            .modifier(SettingsSheet()).environment(navigation))
        defer { window.close() }
        navigation.openSettings()
        try await Phase2Fixture.waitUntil { window.attachedSheet != nil }
        controller.fetchModels {
            try await Task.sleep(for: .seconds(60))
            return []
        }
        XCTAssertEqual(controller.modelDiscoveryState, .loading)
        navigation.presentedHost = nil
        try await Phase2Fixture.waitUntil { window.attachedSheet == nil }
        XCTAssertEqual(controller.modelDiscoveryState, .idle)
        XCTAssertTrue(controller.canFetchModels)
        XCTAssertEqual(controller.customModel, "retained-model")
    }

    func testSettingsRoutesToInnermostHostAndWaitsForMainWindow() {
        let defaults = Phase2Fixture.defaults(self)
        let navigation = Phase2Fixture.settingsNavigation(AISettings(defaults: defaults), defaults: defaults)
        navigation.openSettings()
        XCTAssertNil(navigation.presentedHost)
        let main = UUID(), preparation = UUID(), vocabulary = UUID()
        let mainWindow = testWindow(), preparationWindow = testWindow(), vocabularyWindow = testWindow()
        defer { mainWindow.close(); preparationWindow.close(); vocabularyWindow.close() }
        navigation.register(main, window: mainWindow)
        XCTAssertEqual(navigation.presentedHost, main)
        navigation.presentedHost = nil
        navigation.register(preparation, window: preparationWindow)
        navigation.register(vocabulary, window: vocabularyWindow)
        navigation.selectedTab = .vocabulary
        navigation.openAISettings()
        XCTAssertEqual(navigation.selectedTab, .ai)
        XCTAssertEqual(navigation.presentedHost, vocabulary)
        navigation.openSettings()
        XCTAssertEqual(navigation.presentedHost, vocabulary)
        vocabularyWindow.orderOut(nil)
        navigation.presentedHost = nil
        navigation.openSettings()
        XCTAssertEqual(navigation.presentedHost, preparation)
        navigation.openSettings()
        XCTAssertEqual(navigation.presentedHost, preparation)
        preparationWindow.orderOut(nil)
        navigation.presentedHost = nil
        navigation.openSettings()
        XCTAssertEqual(navigation.presentedHost, main)
        navigation.aiController.isEnabled = false
        navigation.openAISettings()
        XCTAssertEqual(navigation.selectedTab, .general)
        XCTAssertEqual(navigation.presentedHost, main)
        navigation.aiController.isEnabled = true
        navigation.openAISettings()
        XCTAssertEqual(navigation.selectedTab, .ai)
        XCTAssertEqual(navigation.presentedHost, main)
    }

    func testEmbeddedVocabularyKeepsOneSettingsSheetAndIndependentVocabularyEdits() async throws {
        let defaults = Phase2Fixture.defaults(self)
        let settings = AISettings(defaults: defaults)
        let saved = SpeechVocabularySettings(defaults: defaults)
        saved.save([])
        let editor = VocabularyEditorStore(aiSettings: settings, settings: saved)
        let navigation = SettingsNavigation(aiSettings: settings, defaultInsights: DefaultInsightSettings(defaults: defaults), vocabularyEditor: editor)
        let window = testWindow()
        window.contentViewController = NSHostingController(rootView: Text("Workspace").frame(width: 600, height: 540)
            .modifier(SettingsSheet()).environment(navigation))
        defer { window.close() }
        navigation.openSettings()
        try await Phase2Fixture.waitUntil { window.attachedSheet != nil }
        let settingsSheet = try XCTUnwrap(window.attachedSheet)
        let initialSize = settingsSheet.frame.size
        navigation.aiController.customModel = "Pending model"
        navigation.aiController.contextBudgetText = "64,000"
        navigation.selectedTab = .vocabulary
        await Task.yield()
        XCTAssertNil(settingsSheet.attachedSheet)
        XCTAssertEqual(settingsSheet.frame.size, initialSize)
        editor.manualText = "XPay"
        editor.addTerms()
        editor.manualText = "Pending manual edit"
        editor.isAddingTerms = true
        editor.focusedField = .manual
        navigation.selectedTab = .general
        await Task.yield()
        XCTAssertTrue(window.attachedSheet === settingsSheet)
        XCTAssertEqual(settingsSheet.frame.size, initialSize)
        XCTAssertEqual(editor.manualText, "Pending manual edit")
        XCTAssertEqual(navigation.aiController.customModel, "Pending model")
        navigation.openAISettings()
        await Task.yield()
        XCTAssertTrue(window.attachedSheet === settingsSheet)
        XCTAssertNil(settingsSheet.attachedSheet)
        XCTAssertEqual(navigation.selectedTab, .ai)
        XCTAssertEqual(navigation.aiController.customModel, "Pending model")
        XCTAssertEqual(settings.insightContextTokenBudget, 64_000)
        XCTAssertEqual(settings.customModel, "Pending model")
        navigation.selectedTab = .vocabulary
        await Task.yield()
        XCTAssertEqual(editor.manualText, "Pending manual edit")
        XCTAssertEqual(settingsSheet.frame.size, initialSize)
        navigation.presentedHost = nil
        try await Phase2Fixture.waitUntil { window.attachedSheet == nil }
        navigation.openSettings()
        try await Phase2Fixture.waitUntil { window.attachedSheet != nil }
        XCTAssertNil(window.attachedSheet?.attachedSheet)
        XCTAssertEqual(navigation.selectedTab, .vocabulary)
        XCTAssertEqual(editor.manualText, "Pending manual edit")
        XCTAssertEqual(saved.phrases, ["XPay"])
        XCTAssertEqual(SpeechVocabularySettings(defaults: defaults).phrases, ["XPay"])
        XCTAssertEqual(AISettings(defaults: defaults).customModel, "Pending model")
        let reopened = try XCTUnwrap(window.attachedSheet)
        reopened.makeKeyAndOrderFront(nil)
        try await Phase2Fixture.waitUntil { (reopened.firstResponder as? NSTextView)?.string == "Pending manual edit" }
        navigation.openAISettings()
        try await Phase2Fixture.waitUntil { (reopened.firstResponder as? NSTextView)?.string != "Pending manual edit" }
        navigation.selectedTab = .vocabulary
        try await Phase2Fixture.waitUntil { (reopened.firstResponder as? NSTextView)?.string == "Pending manual edit" }
        let escape = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: reopened.windowNumber, context: nil,
            characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        reopened.sendEvent(escape)
        try await Phase2Fixture.waitUntil { window.attachedSheet == nil }
        XCTAssertEqual(editor.manualText, "Pending manual edit")
    }

    private func testWindow() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 540),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.orderFront(nil)
        return window
    }

    func testNativeSettingsSheetReturnsToPreparationAndLeavesMarkdownWorkIndependent() async throws {
        let defaults = Phase2Fixture.defaults(self)
        let navigation = Phase2Fixture.settingsNavigation(AISettings(defaults: defaults), defaults: defaults)
        let presentation = PreparationPresentation()
        let host = NSHostingView(rootView: SettingsTestSurface(presentation: presentation)
            .modifier(SettingsSheet()).environment(navigation))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 600),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer { window.close() }
        await Task.yield()
        navigation.openSettings()
        try await Phase2Fixture.waitUntil { window.attachedSheet != nil }
        let settings = try XCTUnwrap(window.attachedSheet)
        XCTAssertEqual(settings.frame.width, 600, accuracy: 2)
        navigation.presentedHost = nil
        try await Phase2Fixture.waitUntil { window.attachedSheet == nil }
        presentation.isPresented = true
        try await Phase2Fixture.waitUntil { window.attachedSheet != nil }
        let preparation = try XCTUnwrap(window.attachedSheet)
        await Task.yield()
        navigation.openAISettings()
        try await Phase2Fixture.waitUntil { preparation.attachedSheet != nil }
        XCTAssertTrue(window.attachedSheet === preparation)
        navigation.vocabularyEditor.manualText = "Pending manual edit"
        navigation.vocabularyEditor.importer.candidates = [
            VocabularyCandidate(originalPhrase: "XPay", text: "XPay")
        ]
        navigation.presentedHost = nil
        try await Phase2Fixture.waitUntil { preparation.attachedSheet == nil }
        XCTAssertTrue(window.attachedSheet === preparation)
        XCTAssertEqual(navigation.vocabularyEditor.manualText, "Pending manual edit")
        XCTAssertEqual(navigation.vocabularyEditor.importer.candidates.map(\.text), ["XPay"])
        presentation.isPresented = false
        try await Phase2Fixture.waitUntil { window.attachedSheet == nil }
        navigation.openSettings()
        try await Phase2Fixture.waitUntil { window.attachedSheet != nil }
        navigation.presentedHost = nil
        try await Phase2Fixture.waitUntil { window.attachedSheet == nil }
    }

}

@MainActor @Observable
private final class PreparationPresentation {
    var isPresented = false
}

private struct SettingsTestSurface: View {
    @Bindable var presentation: PreparationPresentation
    var body: some View {
        Text("Meeting workspace").frame(width: 700, height: 600)
            .sheet(isPresented: $presentation.isPresented) {
                Text("Meeting Preparation").frame(width: 620, height: 540)
                    .modifier(SettingsSheet())
            }
    }
}
