import SwiftUI

struct InsightInspector: View {
    let coordinator: CaptureCoordinator
    @Environment(AISettings.self) private var aiSettings
    @Environment(SettingsNavigation.self) private var settingsNavigation
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var palettes: [UUID: InsightCardPalette] = [:]
    @State private var editingDefinition: InsightDefinition?
    @State private var addingInsight = false
    @State private var showArchivedSheet = false
    @State private var addButtonHovered = false

    private var record: MeetingRecord? { coordinator.workspaceRecord }

    var body: some View {
        VStack(spacing: 0) {
            inspectorHeader

            if let record {
                inspectorContent(for: record)
                    .id(record.id)
            } else {
                noMeetingSelectedState
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(SameWaveColors.inspectorSurface)
        .onAppear(perform: ensurePalette)
        .onChange(of: record?.id) { _, _ in ensurePalette() }
        .onChange(of: record?.orderedDefinitions.map(\.id)) { _, _ in ensurePalette() }
        .onChange(of: coordinator.uiState.isAddInsightPresented) { _, presented in
            if presented, record != nil, coordinator.history != nil {
                addingInsight = true
                coordinator.uiState.isAddInsightPresented = false
            }
        }
        .sheet(isPresented: $addingInsight) {
            if let record, let history = coordinator.history {
                InsightDefinitionEditor(record: record, history: history, definition: nil, coordinator: coordinator)
            }
        }
        .sheet(item: $editingDefinition) { definition in
            if let record, let history = coordinator.history {
                InsightDefinitionEditor(record: record, history: history, definition: definition, coordinator: coordinator)
            }
        }
        .sheet(isPresented: $showArchivedSheet) {
            if let record {
                ArchivedInsightsSheet(record: record)
            }
        }
    }

    // MARK: - Header (Single Settings Entry Rule: NO Gear Icon Here)

    private var inspectorHeader: some View {
        HStack(spacing: 8) {
            Image(systemName: "sparkles")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(SameWaveColors.accent)
            Text("AI Insights")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(SameWaveColors.primaryText)
            Spacer()
            if record != nil && coordinator.history != nil {
                Button {
                    addingInsight = true
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(SameWaveColors.secondaryText)
                        .frame(width: 26, height: 26)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(addButtonHovered ? SameWaveColors.hoverFill : .clear)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { addButtonHovered = $0 }
                .help(String(localized: "Add Insight"))
                .accessibilityLabel(String(localized: "Add Insight"))
                .accessibilityIdentifier("inspector.addInsightButton")
            }
        }
        .frame(height: 48)
        .padding(.horizontal, 16)
        .background(SameWaveColors.inspectorSurface)
        .overlay(alignment: .bottom) {
            Rectangle().fill(SameWaveColors.borderSubtle).frame(height: 1)
        }
        .zIndex(1)
    }

    // MARK: - Content

    @ViewBuilder
    private func inspectorContent(for record: MeetingRecord) -> some View {
        let orderedDefinitions = record.orderedDefinitions
        let hasTranscript = meetingHasTranscript(record)
        let archivedCount = archivedGroups(for: record).count

        ScrollView {
            // Measure expanded cards together so scrolling never revises estimated heights.
            VStack(alignment: .leading, spacing: 16) {
                if !aiSettings.isAvailable {
                    aiUnavailableBanner
                }

                if record.meetingStatus == .ended && !hasTranscript && record.insightSnapshots.isEmpty {
                    emptyTranscriptNotice
                }

                // Ended meetings lead with the intent-driven Meeting Insights summary card
                // whenever there is transcript to analyze or saved/unsaved summary content.
                if record.meetingStatus == .ended {
                    let hasSavedSummary = record.insightSnapshots.contains { $0.definitionID == InsightConfiguration.summary.id }
                    let hasUnsavedSummary = unsavedSnapshots(for: InsightConfiguration.summary.id, in: record).isEmpty == false
                    if hasSavedSummary || hasUnsavedSummary || (aiSettings.isEnabled && hasTranscript) {
                        card(
                            .summary,
                            record: record,
                            primaryCTA: !hasSavedSummary && !hasUnsavedSummary,
                            allowsGeneration: hasTranscript
                        )
                    } else if !aiSettings.isEnabled && record.insightSnapshots.isEmpty && orderedDefinitions.isEmpty {
                        offlineNoSavedInsightsCard
                    }
                }

                // Custom Insights section with inline Add Insight (zero dead-end copy).
                VStack(alignment: .leading, spacing: 10) {
                    customInsightsHeader(record)

                    if orderedDefinitions.isEmpty {
                        emptyCustomInsightsCard(isDraft: record.meetingStatus == .draft)
                    } else {
                        ForEach(Array(orderedDefinitions.enumerated()), id: \.element.id) { index, definition in
                            card(
                                definition.configuration,
                                record: record,
                                tone: palettes[record.id]?.slots[definition.id] ?? index,
                                automatic: definition.automaticallyUpdates,
                                isCompactWhenEmpty: true,
                                allowsGeneration: hasTranscript || record.meetingStatus != .ended,
                                definition: definition,
                                canMoveUp: index > 0,
                                canMoveDown: index < orderedDefinitions.count - 1
                            )
                        }
                        if record.meetingStatus == .draft {
                            Text("Generation unlocks once recording starts.")
                                .font(.system(size: 11))
                                .foregroundStyle(SameWaveColors.tertiaryText)
                                .padding(.top, 2)
                                .padding(.horizontal, 2)
                        }
                    }
                }

                // Removing a definition must not hide a generated value that failed to save.
                ForEach(orphanedUnsavedConfigurations(record), id: \.id) { configuration in
                    card(configuration, record: record, allowsGeneration: false)
                }

                if archivedCount > 0 {
                    Button {
                        showArchivedSheet = true
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "clock.arrow.circlepath")
                                .font(.system(size: 11))
                            Text("Archived Results (\(archivedCount))")
                                .font(.system(size: 11.5, weight: .medium))
                            Spacer(minLength: 0)
                            Image(systemName: "chevron.right")
                                .font(.system(size: 10, weight: .semibold))
                        }
                        .foregroundStyle(SameWaveColors.secondaryText)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 8)
                        .background(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .fill(SameWaveColors.cardSurface)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                                        .strokeBorder(SameWaveColors.borderSubtle, lineWidth: 1)
                                )
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("inspector.archivedButton")
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 16)
            .padding(.bottom, 20)
        }
        .scrollEdgeEffectStyle(.none, for: .top)
        .clipped()
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: orderedDefinitions.map(\.id))
    }

    // MARK: - Banners & Edge States

    private var aiUnavailableBanner: some View {
        VStack(alignment: .leading, spacing: 6) {
            if aiSettings.isEnabled {
                HStack(spacing: 8) {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(SameWaveColors.accent)
                    Text("Configure an AI provider to generate insights.")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(SameWaveColors.primaryText)
                }
                Button(aiSettings.settingsActionTitle) { settingsNavigation.openAISettings() }
                    .font(.caption.weight(.medium))
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
            } else {
                Text("AI services are off.")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(SameWaveColors.primaryText)
            }
            Text("Saved analysis stays readable.")
                .font(.system(size: 11))
                .foregroundStyle(SameWaveColors.secondaryText)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(SameWaveColors.cardSurface)
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(SameWaveColors.borderSubtle, lineWidth: 1)
                )
        )
    }

    private var emptyTranscriptNotice: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "text.bubble")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(SameWaveColors.secondaryText)
                .padding(.top, 1)
            Text("No speech was captured in this meeting, so there is no transcript to analyze.")
                .font(.system(size: 11.5))
                .foregroundStyle(SameWaveColors.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(SameWaveColors.cardSurface)
                .overlay(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(SameWaveColors.borderSubtle, lineWidth: 1)
                )
        )
    }

    private var offlineNoSavedInsightsCard: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("No Saved Insights")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(SameWaveColors.primaryText)
            Text("Insights generated for this meeting will remain viewable here offline.")
                .font(.system(size: 11.5))
                .foregroundStyle(SameWaveColors.secondaryText)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(SameWaveColors.cardSurface)
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(SameWaveColors.borderSubtle, lineWidth: 1)
                )
        )
    }

    private func emptyCustomInsightsCard(isDraft: Bool) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Track recurring questions, risks, or follow-ups tailored to this meeting.")
                .font(.system(size: 12))
                .foregroundStyle(SameWaveColors.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
            if coordinator.history != nil {
                Button {
                    addingInsight = true
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "plus")
                            .font(.system(size: 10.5, weight: .semibold))
                        Text("Add Insight")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .foregroundStyle(SameWaveColors.accent)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(SameWaveColors.accent.opacity(0.11))
                    )
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("inspector.inlineAddInsightButton")
            }
            if isDraft {
                Text("Generation unlocks once recording starts.")
                    .font(.system(size: 11))
                    .foregroundStyle(SameWaveColors.tertiaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(SameWaveColors.cardSurface)
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(SameWaveColors.borderSubtle, lineWidth: 1)
                )
        )
    }

    private var noMeetingSelectedState: some View {
        VStack(spacing: 12) {
            Spacer()
            ZStack {
                Circle()
                    .fill(SameWaveColors.subtlePillFill)
                    .frame(width: 46, height: 46)
                Image(systemName: "sparkles")
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(SameWaveColors.tertiaryText)
            }
            Text("No Meeting Selected")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(SameWaveColors.primaryText)
            Text("Select a meeting or start a new one to view AI insights.")
                .font(.system(size: 12))
                .foregroundStyle(SameWaveColors.secondaryText)
                .multilineTextAlignment(.center)
            Spacer()
        }
        .frame(maxWidth: .infinity)
        .padding(20)
    }

    // MARK: - Section Header & Card Factory

    private func customInsightsHeader(_ record: MeetingRecord) -> some View {
        let generating = coordinator.insights?.batchMeetingIDs.contains(record.id) == true
        let hasDefinitions = !record.definitions.isEmpty
        return HStack(alignment: .center, spacing: 6) {
            Text("Custom Insights")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(SameWaveColors.secondaryText)
            Spacer(minLength: 4)
            if aiSettings.isEnabled && hasDefinitions && record.meetingStatus != .draft {
                if generating { ProgressView().controlSize(.mini) }
                Button(generating ? String(localized: "Stop") : String(localized: "Generate All")) {
                    if generating { coordinator.insights?.cancelBatch(record.id) }
                    else { coordinator.generateAllInsights() }
                }
                .controlSize(.small)
                .buttonStyle(.bordered)
                .disabled(!generating && (!aiSettings.isAvailable || coordinator.isTransitioning
                    || !meetingHasTranscript(record)
                    || coordinator.insights?.canGenerateAll(record) != true))
                .help(generating ? String(localized: "Stop generating custom insights") : String(localized: "Generate all custom insights"))
                .accessibilityLabel(generating ? String(localized: "Stop all custom insights") : String(localized: "Generate all custom insights"))
                .accessibilityIdentifier("inspector.generateAll")
            }
        }
    }

    private func card(
        _ configuration: InsightConfiguration,
        record: MeetingRecord,
        tone: Int = 3,
        automatic: Bool = false,
        isCompactWhenEmpty: Bool = false,
        primaryCTA: Bool = false,
        allowsGeneration: Bool = true,
        definition: InsightDefinition? = nil,
        canMoveUp: Bool = false,
        canMoveDown: Bool = false
    ) -> some View {
        let key = InsightKey(meetingID: record.id, definitionID: configuration.id)
        let isSummary = configuration.id == InsightConfiguration.summary.id
        let definitionOrder = record.orderedDefinitions
        let currentIndex = definition.flatMap { def in definitionOrder.firstIndex(where: { $0.id == def.id }) }
        return InsightResultCard(
            meetingID: record.id,
            configuration: configuration,
            snapshots: record.insightSnapshots.filter { $0.definitionID == configuration.id },
            tone: tone,
            state: coordinator.insights?.states[key],
            unsaved: unsavedSnapshots(for: configuration.id, in: record),
            canGenerate: allowsGeneration && aiSettings.isAvailable && !coordinator.isTransitioning
                && coordinator.insights?.batchMeetingIDs.contains(record.id) != true
                && record.meetingStatus != .draft && (!isSummary || record.meetingStatus == .ended),
            automatic: automatic,
            isCompactWhenEmpty: isCompactWhenEmpty,
            primaryCTA: primaryCTA,
            emptyMessage: !aiSettings.isEnabled ? String(localized: "No saved insight yet.")
                : isSummary ? String(localized: "Generate a summary of the complete meeting.")
                : (record.meetingStatus == .draft ? String(localized: "Ready when the conversation starts.")
                   : String(localized: "Generate from the conversation so far.")),
            generate: (aiSettings.isEnabled && record.meetingStatus != .draft) ? {
                if isSummary && primaryCTA {
                    coordinator.generatePrimaryInsights()
                } else {
                    coordinator.generateInsight(configuration, summary: isSummary)
                }
            } : nil,
            stop: { coordinator.insights?.cancel(key) },
            retrySave: { coordinator.insights?.retrySave($0) },
            edit: definition != nil && coordinator.history != nil ? { editingDefinition = definition } : nil,
            moveUp: definition != nil && canMoveUp && coordinator.history != nil ? {
                guard let def = definition, let idx = currentIndex, idx > 0 else { return }
                moveDefinition(def.id, to: idx - 1, in: record)
            } : nil,
            moveDown: definition != nil && canMoveDown && coordinator.history != nil ? {
                guard let def = definition, let idx = currentIndex, idx + 1 < definitionOrder.count else { return }
                moveDefinition(def.id, to: idx + 1, in: record)
            } : nil,
            remove: definition != nil && coordinator.history != nil ? {
                guard let def = definition else { return }
                coordinator.removeDefinition(def, from: record)
            } : nil
        )
    }

    private func moveDefinition(_ id: UUID, to index: Int, in record: MeetingRecord) {
        guard let history = coordinator.history else { return }
        do {
            try history.moveDefinition(id: id, to: index, in: record)
        } catch {
            coordinator.undoCenter.showNotice(error.localizedDescription)
        }
    }

    private func meetingHasTranscript(_ record: MeetingRecord) -> Bool {
        if coordinator.selectedHistoryRecord == nil && record.id == coordinator.activeRecordID {
            return !coordinator.store.sections.isEmpty || !record.lines.isEmpty
        }
        return !record.lines.isEmpty
    }

    private func unsavedSnapshots(for definitionID: UUID, in record: MeetingRecord) -> [InsightSnapshotValue] {
        coordinator.insights?.unsaved.values.filter {
            $0.input.meetingID == record.id && $0.input.configuration.id == definitionID
        }.sorted { $0.input.requestedAt < $1.input.requestedAt } ?? []
    }

    private func archivedGroups(for record: MeetingRecord) -> [(id: UUID, title: String, snapshots: [InsightSnapshot])] {
        let activeIDs = Set(record.definitions.map(\.id) + [InsightConfiguration.summary.id])
        let grouped = Dictionary(grouping: record.insightSnapshots.filter { !activeIDs.contains($0.definitionID) }, by: \.definitionID)
        return grouped.compactMap { id, items in
            let sorted = items.sorted { $0.requestedAt > $1.requestedAt }
            guard let latest = sorted.first else { return nil }
            let title = (try? latest.decoded().input.configuration.displayTitle) ?? String(localized: "Removed Insight")
            return (id: id, title: title, snapshots: sorted)
        }.sorted { ($0.snapshots.first?.requestedAt ?? .distantPast) > ($1.snapshots.first?.requestedAt ?? .distantPast) }
    }

    private func ensurePalette() {
        guard let record else { return }
        palettes[record.id, default: InsightCardPalette()].include(record.orderedDefinitions.map(\.id))
    }

    private func orphanedUnsavedConfigurations(_ record: MeetingRecord) -> [InsightConfiguration] {
        var seen = Set(record.definitions.map(\.id) + [InsightConfiguration.summary.id])
        return (coordinator.insights?.unsaved.values.sorted { $0.input.requestedAt < $1.input.requestedAt } ?? [])
            .filter { $0.input.meetingID == record.id }
            .compactMap { value in
                seen.insert(value.input.configuration.id).inserted ? value.input.configuration : nil
            }
    }
}

private struct ArchivedInsightsSheet: View {
    let record: MeetingRecord
    @Environment(\.dismiss) private var dismiss

    private var groups: [(id: UUID, config: InsightConfiguration, snapshots: [InsightSnapshot])] {
        let activeIDs = Set(record.definitions.map(\.id) + [InsightConfiguration.summary.id])
        let grouped = Dictionary(grouping: record.insightSnapshots.filter { !activeIDs.contains($0.definitionID) }, by: \.definitionID)
        return grouped.compactMap { id, items in
            let sorted = items.sorted { $0.requestedAt > $1.requestedAt }
            guard let latest = sorted.first, let decoded = try? latest.decoded() else { return nil }
            return (id: id, config: decoded.input.configuration, snapshots: sorted)
        }.sorted { ($0.snapshots.first?.requestedAt ?? .distantPast) > ($1.snapshots.first?.requestedAt ?? .distantPast) }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Archived Insight Results")
                    .font(.headline)
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(16)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(groups, id: \.id) { group in
                        InsightResultCard(
                            meetingID: record.id,
                            configuration: group.config,
                            snapshots: group.snapshots
                        )
                    }
                }
                .padding(16)
            }
            .clipped()
        }
        .frame(width: 480, height: 520)
    }
}

