import AppKit
import SwiftData
import SwiftUI

struct CommandPaletteView: View {
    let coordinator: CaptureCoordinator
    @Binding var inspectorOpen: Bool
    let onDismiss: () -> Void

    @Query(sort: \MeetingRecord.createdAt, order: .reverse) private var records: [MeetingRecord]
    @Environment(AISettings.self) private var aiSettings
    @Environment(SettingsNavigation.self) private var settingsNavigation
    @Environment(FloatingSubtitlePanelController.self) private var floatingSubtitles: FloatingSubtitlePanelController?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var query = ""
    @State private var selectedIndex = 0
    @FocusState private var searchFocused: Bool

    private var visibleRecords: [MeetingRecord] {
        records.filter { !coordinator.pendingDeletedRecordIDs.contains($0.id) }
    }

    private var allItems: [CommandPaletteItem] {
        var items: [CommandPaletteItem] = []

        if coordinator.undoCenter.canUndo, let toast = coordinator.undoCenter.currentToast {
            items.append(CommandPaletteItem(
                id: "action.undo",
                section: .actions,
                title: String(localized: "Undo: \(toast.message)"),
                subtitle: String(localized: "Restore the last removed item"),
                systemImage: "arrow.uturn.backward.circle",
                shortcutDisplay: "⌘Z",
                keywords: ["undo", "restore", "revert"],
                actionID: .undoLastAction
            ))
        }

        items.append(CommandPaletteItem(
            id: "action.newMeeting",
            section: .actions,
            title: String(localized: "New Meeting"),
            subtitle: String(localized: "Create a fresh meeting draft"),
            systemImage: "plus.circle",
            shortcutDisplay: "⌘N",
            keywords: ["new", "create", "meeting", "draft"],
            isEnabled: coordinator.sessionState != .recording && !coordinator.isTransitioning,
            actionID: .newMeeting
        ))

        if coordinator.isRunning {
            items.append(CommandPaletteItem(
                id: "action.toggleRecording",
                section: .actions,
                title: coordinator.isPaused ? String(localized: "Resume Recording") : String(localized: "Pause Recording"),
                subtitle: coordinator.isPaused ? String(localized: "Continue capturing live captions") : String(localized: "Pause audio capture"),
                systemImage: coordinator.isPaused ? "play.circle" : "pause.circle",
                shortcutDisplay: "⌘⇧R",
                keywords: ["record", "pause", "resume", "capture"],
                isEnabled: coordinator.sessionState.acceptsCaptureControls,
                actionID: .toggleRecording
            ))
            items.append(CommandPaletteItem(
                id: "action.finishRecording",
                section: .actions,
                title: String(localized: "Finish Recording"),
                subtitle: String(localized: "End and save the current meeting"),
                systemImage: "stop.circle",
                shortcutDisplay: "⌘⇧.",
                keywords: ["stop", "end", "finish", "save"],
                isEnabled: !coordinator.isTransitioning,
                actionID: .finishRecording
            ))
        } else if coordinator.workspaceRecord?.meetingStatus != .ended {
            items.append(CommandPaletteItem(
                id: "action.toggleRecording",
                section: .actions,
                title: String(localized: "Start Recording"),
                subtitle: String(localized: "Begin live speech capture and captions"),
                systemImage: "record.circle",
                shortcutDisplay: "⌘⇧R",
                keywords: ["start", "record", "capture", "live"],
                isEnabled: !coordinator.isTransitioning,
                actionID: .toggleRecording
            ))
        }

        if let record = coordinator.workspaceRecord {
            let hasTranscript = (coordinator.selectedHistoryRecord != nil && !record.lines.isEmpty)
                || (coordinator.selectedHistoryRecord == nil && coordinator.store.hasContent)
            if hasTranscript {
                items.append(CommandPaletteItem(
                    id: "action.searchTranscript",
                    section: .actions,
                    title: String(localized: "Find in Transcript"),
                    subtitle: String(localized: "Search lines and jump between matches"),
                    systemImage: "magnifyingglass",
                    shortcutDisplay: "⌘F",
                    keywords: ["find", "search", "transcript", "text"],
                    actionID: .searchTranscript
                ))
            }

            if record.meetingStatus != .draft {
                items.append(CommandPaletteItem(
                    id: "action.meetingSetup",
                    section: .actions,
                    title: String(localized: "Open Meeting Setup"),
                    subtitle: String(localized: "Edit title, context documents, vocabulary, and insights"),
                    systemImage: "slider.horizontal.3",
                    shortcutDisplay: "⌘⇧P",
                    keywords: ["setup", "preparation", "vocabulary", "context", "documents"],
                    actionID: .openMeetingSetup
                ))
            }

            let hasRefinedToggle = (coordinator.selectedHistoryRecord?.hasRefinement == true)
                || (coordinator.selectedHistoryRecord == nil && coordinator.store.hasRefinedSections)
            if hasRefinedToggle {
                items.append(CommandPaletteItem(
                    id: "action.toggleRefined",
                    section: .actions,
                    title: String(localized: "Switch Refined / Original"),
                    subtitle: String(localized: "Toggle between refined and raw transcript text"),
                    systemImage: "text.badge.checkmark",
                    shortcutDisplay: "⌘⇧O",
                    keywords: ["refined", "original", "raw", "toggle"],
                    actionID: .toggleRefinedOriginal
                ))
            }

            if aiSettings.isEnabled {
                if let ended = coordinator.selectedHistoryRecord, !ended.lines.isEmpty {
                    items.append(CommandPaletteItem(
                        id: "action.refineTranscript",
                        section: .actions,
                        title: String(localized: "Refine Transcript"),
                        subtitle: String(localized: "Clean up transcript phrasing and translation with AI"),
                        systemImage: "wand.and.stars",
                        shortcutDisplay: "⌘⇧T",
                        keywords: ["refine", "polish", "translate", "ai"],
                        isEnabled: aiSettings.isAvailable && coordinator.refinements[ended.id]?.isRefining != true,
                        actionID: .refineTranscript
                    ))
                }
                if record.meetingStatus != .draft {
                    items.append(CommandPaletteItem(
                        id: "action.generateInsights",
                        section: .actions,
                        title: String(localized: "Generate Insights"),
                        subtitle: String(localized: "Run summary and configured custom insights"),
                        systemImage: "sparkles",
                        shortcutDisplay: "⌘⇧G",
                        keywords: ["generate", "insights", "summary", "analyze", "ai"],
                        isEnabled: aiSettings.isAvailable && hasTranscript && !coordinator.isTransitioning,
                        actionID: .generateInsights
                    ))
                }
            }

            if coordinator.history != nil {
                items.append(CommandPaletteItem(
                    id: "action.addInsight",
                    section: .actions,
                    title: String(localized: "Add Insight"),
                    subtitle: String(localized: "Create a custom insight prompt for this meeting"),
                    systemImage: "plus.square.on.square",
                    shortcutDisplay: "⌘⇧A",
                    keywords: ["add", "insight", "prompt", "custom"],
                    actionID: .addInsight
                ))
            }

            if coordinator.selectedHistoryRecord != nil || coordinator.store.hasContent {
                items.append(CommandPaletteItem(
                    id: "action.exportMarkdown",
                    section: .actions,
                    title: String(localized: "Export Markdown"),
                    subtitle: String(localized: "Save transcript and insights as a Markdown file"),
                    systemImage: "square.and.arrow.up",
                    shortcutDisplay: "⌘⇧E",
                    keywords: ["export", "markdown", "share", "save"],
                    actionID: .exportMarkdown
                ))
            }
        }

        if let floatingSubtitles {
            items.append(CommandPaletteItem(
                id: "action.toggleFloatingSubtitles",
                section: .actions,
                title: floatingSubtitles.isVisible
                    ? String(localized: "Hide Floating Subtitles")
                    : String(localized: "Show Floating Subtitles"),
                subtitle: String(localized: "Toggle the translucent caption overlay"),
                systemImage: floatingSubtitles.isVisible ? "pip.fill" : "pip",
                shortcutDisplay: "⌘⇧F",
                keywords: ["floating", "subtitles", "overlay", "pip"],
                actionID: .toggleFloatingSubtitles
            ))
            if floatingSubtitles.isVisible {
                items.append(CommandPaletteItem(
                    id: "action.toggleClickThrough",
                    section: .actions,
                    title: floatingSubtitles.settings.overlayClickThrough
                        ? String(localized: "Unlock Floating Subtitles")
                        : String(localized: "Lock Floating Subtitles"),
                    subtitle: String(localized: "Toggle click-through lock on floating subtitles"),
                    systemImage: floatingSubtitles.settings.overlayClickThrough ? "lock.open" : "lock",
                    shortcutDisplay: "⌘⇧L",
                    keywords: ["lock", "unlock", "click-through", "subtitles"],
                    actionID: .toggleClickThrough
                ))
            }
        }

        items.append(CommandPaletteItem(
            id: "action.toggleSidebar",
            section: .actions,
            title: coordinator.uiState.sidebarOpen ? String(localized: "Hide Sidebar") : String(localized: "Show Sidebar"),
            systemImage: "sidebar.left",
            shortcutDisplay: "⌘⌥S",
            keywords: ["sidebar", "meetings", "panel"],
            actionID: .toggleSidebar
        ))

        items.append(CommandPaletteItem(
            id: "action.toggleInspector",
            section: .actions,
            title: inspectorOpen ? String(localized: "Hide AI Insights") : String(localized: "Show AI Insights"),
            systemImage: "sidebar.right",
            shortcutDisplay: "⌘⇧I",
            keywords: ["inspector", "insights", "panel", "right"],
            actionID: .toggleInspector
        ))

        items.append(CommandPaletteItem(
            id: "action.openSettings",
            section: .actions,
            title: String(localized: "Open Settings"),
            subtitle: String(localized: "Configure language, models, AI services, and defaults"),
            systemImage: "gearshape",
            shortcutDisplay: "⌘,",
            keywords: ["settings", "preferences", "models", "ai", "language"],
            actionID: .openSettings
        ))

        for record in visibleRecords {
            let statusSymbol: String = switch record.meetingStatus {
            case .recording: "record.circle.fill"
            case .paused: "pause.circle.fill"
            case .draft: "doc.text"
            case .ended: "clock"
            }
            items.append(CommandPaletteItem(
                id: "meeting.\(record.id.uuidString)",
                section: .meetings,
                title: record.displayTitle,
                subtitle: record.meetingStatus == .ended ? record.displayMetaText : record.displayDate,
                systemImage: statusSymbol,
                keywords: [record.displayDate, record.metaText],
                meetingID: record.id
            ))
        }

        return items
    }

    private var filteredItems: [CommandPaletteItem] {
        CommandPaletteMatcher.filter(allItems, query: query)
    }

    private var actionItems: [CommandPaletteItem] {
        filteredItems.filter { $0.section == .actions }
    }

    private var meetingItems: [CommandPaletteItem] {
        filteredItems.filter { $0.section == .meetings }
    }

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.opacity(0.28)
                .ignoresSafeArea()
                .onTapGesture { onDismiss() }

            VStack(spacing: 0) {
                searchHeader
                Rectangle().fill(SameWaveColors.borderSubtle).frame(height: 1)

                if filteredItems.isEmpty {
                    emptyResultsView
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            VStack(alignment: .leading, spacing: 4) {
                                if !actionItems.isEmpty {
                                    sectionHeader(String(localized: "Actions"))
                                    ForEach(actionItems) { item in
                                        let index = filteredItems.firstIndex(where: { $0.id == item.id }) ?? 0
                                        row(for: item, index: index)
                                            .id(item.id)
                                    }
                                }
                                if !meetingItems.isEmpty {
                                    sectionHeader(String(localized: "Meetings"))
                                        .padding(.top, actionItems.isEmpty ? 0 : 8)
                                    ForEach(meetingItems) { item in
                                        let index = filteredItems.firstIndex(where: { $0.id == item.id }) ?? 0
                                        row(for: item, index: index)
                                            .id(item.id)
                                    }
                                }
                            }
                            .padding(8)
                        }
                        .frame(maxHeight: 360)
                        .onChange(of: selectedIndex) { _, idx in
                            guard filteredItems.indices.contains(idx) else { return }
                            proxy.scrollTo(filteredItems[idx].id, anchor: .center)
                        }
                    }
                }

                Rectangle().fill(SameWaveColors.borderSubtle).frame(height: 1)
                footerHints
            }
            .frame(width: 540)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            colors: [SameWaveColors.dockHighlightTop, SameWaveColors.dockHighlightBottom],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 1
                    )
            )
            .shadow(color: SameWaveColors.dockShadow, radius: 28, y: 14)
            .padding(.top, 76)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("commandPalette.overlay")
        .onAppear { searchFocused = true }
        .onChange(of: query) { _, _ in selectedIndex = 0 }
        .onExitCommand { onDismiss() }
        .onKeyPress(.upArrow) {
            moveSelection(-1)
            return .handled
        }
        .onKeyPress(.downArrow) {
            moveSelection(1)
            return .handled
        }
        .onKeyPress(.return) {
            executeSelected()
            return .handled
        }
    }

    private var searchHeader: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(SameWaveColors.accent)

            TextField("Type a command or jump to a meeting…", text: $query)
                .textFieldStyle(.plain)
                .font(.system(size: 14.5))
                .foregroundStyle(SameWaveColors.primaryText)
                .focused($searchFocused)
                .onSubmit { executeSelected() }
                .accessibilityIdentifier("commandPalette.searchField")

            if !query.isEmpty {
                Button {
                    query = ""
                    searchFocused = true
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(SameWaveColors.tertiaryText)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(String(localized: "Clear Search"))
            }

            keycap("ESC")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(SameWaveColors.tertiaryText)
            .textCase(.uppercase)
            .padding(.horizontal, 10)
            .padding(.top, 4)
            .padding(.bottom, 2)
    }

    private func row(for item: CommandPaletteItem, index: Int) -> some View {
        let isSelected = index == clampedIndex
        return Button {
            execute(item)
        } label: {
            HStack(spacing: 10) {
                Image(systemName: item.systemImage)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(
                        !item.isEnabled ? SameWaveColors.tertiaryText.opacity(0.5)
                        : isSelected ? SameWaveColors.accent : SameWaveColors.secondaryText
                    )
                    .frame(width: 22, height: 22)

                VStack(alignment: .leading, spacing: 1.5) {
                    Text(item.title)
                        .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(item.isEnabled ? SameWaveColors.primaryText : SameWaveColors.tertiaryText)
                        .lineLimit(1)
                    if let subtitle = item.subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.system(size: 11))
                            .foregroundStyle(SameWaveColors.secondaryText)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 8)

                if let shortcut = item.shortcutDisplay {
                    keycap(shortcut)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isSelected ? SameWaveColors.accent.opacity(0.13) : .clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!item.isEnabled)
        .onHover { hovering in
            if hovering { selectedIndex = index }
        }
        .accessibilityIdentifier("commandPalette.item.\(item.id)")
    }

    private var emptyResultsView: some View {
        VStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(SameWaveColors.tertiaryText)
            Text("No Matching Commands or Meetings")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(SameWaveColors.primaryText)
            Text("Try another keyword or clear your search.")
                .font(.system(size: 11.5))
                .foregroundStyle(SameWaveColors.secondaryText)
            Button("Clear Search") {
                query = ""
                searchFocused = true
            }
            .controlSize(.small)
            .buttonStyle(.bordered)
            .padding(.top, 2)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 36)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("commandPalette.emptyState")
    }

    private var footerHints: some View {
        HStack(spacing: 14) {
            HStack(spacing: 4) {
                keycap("↑↓")
                Text("Navigate")
            }
            HStack(spacing: 4) {
                keycap("↩")
                Text("Select")
            }
            HStack(spacing: 4) {
                keycap("ESC")
                Text("Close")
            }
            Spacer()
        }
        .font(.system(size: 10.5))
        .foregroundStyle(SameWaveColors.tertiaryText)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    private func keycap(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .medium, design: .rounded))
            .foregroundStyle(SameWaveColors.secondaryText)
            .padding(.horizontal, 6)
            .padding(.vertical, 2.5)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(SameWaveColors.subtlePillFill)
                    .overlay(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .strokeBorder(SameWaveColors.borderSubtle, lineWidth: 0.75)
                    )
            )
    }

    private var clampedIndex: Int {
        guard !filteredItems.isEmpty else { return 0 }
        return min(max(0, selectedIndex), filteredItems.count - 1)
    }

    private func moveSelection(_ delta: Int) {
        guard !filteredItems.isEmpty else { return }
        selectedIndex = (clampedIndex + delta + filteredItems.count) % filteredItems.count
    }

    private func executeSelected() {
        guard filteredItems.indices.contains(clampedIndex) else { return }
        execute(filteredItems[clampedIndex])
    }

    private func execute(_ item: CommandPaletteItem) {
        guard item.isEnabled else { return }
        onDismiss()

        if let meetingID = item.meetingID, let record = visibleRecords.first(where: { $0.id == meetingID }) {
            if record.id == coordinator.activeRecordID {
                coordinator.selectedHistoryRecord = nil
            } else if record.meetingStatus != .ended {
                Task { await coordinator.loadSession(record) }
            } else {
                Task { await coordinator.openHistory(record) }
            }
            return
        }

        guard let action = item.actionID else { return }
        switch action {
        case .undoLastAction:
            coordinator.undoCenter.undo()
        case .newMeeting:
            Task { await coordinator.startNewMeeting() }
        case .toggleRecording:
            Task {
                if !coordinator.isRunning {
                    await coordinator.startGlobal()
                } else if coordinator.isPaused {
                    await coordinator.resume()
                } else {
                    await coordinator.pause()
                }
            }
        case .finishRecording:
            Task { await coordinator.stop() }
        case .toggleFloatingSubtitles:
            floatingSubtitles?.toggle()
        case .toggleClickThrough:
            floatingSubtitles?.toggleClickThrough()
        case .toggleSidebar:
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
                coordinator.uiState.sidebarOpen.toggle()
            }
        case .toggleInspector:
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
                inspectorOpen.toggle()
            }
        case .toggleRefinedOriginal:
            if coordinator.selectedHistoryRecord != nil {
                coordinator.uiState.showEndedRefined.toggle()
            } else {
                coordinator.showLiveRefined.toggle()
            }
        case .refineTranscript:
            if let record = coordinator.selectedHistoryRecord, aiSettings.isAvailable {
                let hasUnrefined = record.lines.contains { $0.refinedSource == nil && !$0.sourceText.trimmed.isEmpty }
                coordinator.refinement(for: record, settings: aiSettings)?
                    .start(forceAll: record.hasRefinement && !hasUnrefined)
            }
        case .generateInsights:
            if !inspectorOpen { inspectorOpen = true }
            coordinator.generatePrimaryInsights()
        case .addInsight:
            if !inspectorOpen { inspectorOpen = true }
            coordinator.uiState.isAddInsightPresented = true
        case .searchTranscript:
            coordinator.uiState.openTranscriptSearch()
        case .openMeetingSetup:
            coordinator.uiState.isMeetingSetupPresented = true
        case .exportMarkdown:
            if let record = coordinator.selectedHistoryRecord {
                TranscriptExporter.exportRecord(record)
            } else if coordinator.store.hasContent {
                TranscriptExporter.exportWithPanel(
                    store: coordinator.store,
                    showsSourceEcho: coordinator.translateToChinese
                )
            }
        case .openSettings:
            settingsNavigation.openSettings()
        }
    }
}
