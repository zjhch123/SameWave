import SwiftUI

struct InsightInspector: View {
    let coordinator: CaptureCoordinator
    @Environment(AISettings.self) private var aiSettings
    @Environment(SettingsNavigation.self) private var settingsNavigation
    @State private var palettes: [UUID: InsightCardPalette] = [:]

    private var record: MeetingRecord? { coordinator.workspaceRecord }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "sparkles")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(SameWaveColors.accent)
                Text("AI Insights")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(SameWaveColors.primaryText)
                Spacer()
                if aiSettings.isEnabled {
                    Button { settingsNavigation.openAISettings() } label: {
                        Image(systemName: "gearshape")
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundStyle(SameWaveColors.secondaryText)
                            .frame(width: 26, height: 26)
                    }
                    .buttonStyle(.plain)
                    .help("AI Service Settings")
                    .accessibilityLabel("AI Service Settings")
                    .accessibilityIdentifier("inspector.aiSettingsButton")
                }
            }
            .frame(height: 48)
            .padding(.horizontal, 16)
            .overlay(alignment: .bottom) {
                Rectangle().fill(SameWaveColors.borderSubtle).frame(height: 1)
            }

            if let record {
                ScrollView {
                    // Measure expanded cards together so scrolling never revises estimated heights.
                    VStack(alignment: .leading, spacing: 12) {
                        if !aiSettings.isAvailable {
                            VStack(alignment: .leading, spacing: 6) {
                                if aiSettings.isEnabled {
                                    Button(aiSettings.settingsActionTitle) { settingsNavigation.openAISettings() }
                                        .font(.caption.weight(.medium))
                                        .controlSize(.small)
                                } else {
                                    Text("AI services are off.").font(.caption.weight(.medium))
                                }
                                Text("Saved results are available offline.")
                                    .font(.system(size: 11))
                                    .foregroundStyle(SameWaveColors.secondaryText)
                            }
                            .padding(11)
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
                        if record.definitions.isEmpty {
                            Text("Add an insight in Meeting Preparation.")
                                .font(.callout)
                                .foregroundStyle(SameWaveColors.secondaryText)
                        } else {
                            customInsightsHeader(record)
                        }
                        ForEach(record.orderedDefinitions) { definition in
                            card(definition.configuration, record: record,
                                 tone: palettes[record.id]?.slots[definition.id] ?? 0,
                                 automatic: definition.automaticallyUpdates)
                        }
                        // Removing a definition must not hide a generated value that failed to save.
                        ForEach(orphanedUnsavedConfigurations(record), id: \.id) { configuration in
                            card(configuration, record: record, allowsGeneration: false)
                        }
                        if record.meetingStatus == .ended {
                            card(.summary, record: record)
                        }
                    }.padding(14)
                }.id(record.id)
            } else {
                VStack(spacing: 10) {
                    Spacer()
                    ZStack {
                        Circle()
                            .fill(SameWaveColors.subtlePillFill)
                            .frame(width: 44, height: 44)
                        Image(systemName: "sparkles")
                            .font(.system(size: 18, weight: .medium))
                            .foregroundStyle(SameWaveColors.tertiaryText)
                    }
                    Text("No meeting selected.\nYour insights will appear here.")
                        .font(.system(size: 12.5))
                        .foregroundStyle(SameWaveColors.secondaryText)
                        .multilineTextAlignment(.center)
                    Spacer()
                }
                .frame(maxWidth: .infinity)
                .padding(16)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(SameWaveColors.inspectorSurface)
        .onAppear(perform: ensurePalette)
        .onChange(of: record?.id) { _, _ in ensurePalette() }
        .onChange(of: record?.orderedDefinitions.map(\.id)) { _, _ in ensurePalette() }
    }

    private func customInsightsHeader(_ record: MeetingRecord) -> some View {
        let generating = coordinator.insights?.batchMeetingIDs.contains(record.id) == true
        return HStack(alignment: .firstTextBaseline) {
            Text("Custom Insights").font(.system(size: 11, weight: .medium))
                .foregroundStyle(CaptionsView.muted)
            Spacer(minLength: 0)
            if aiSettings.isEnabled {
                if generating { ProgressView().controlSize(.mini) }
                Button(generating ? String(localized: "Stop") : String(localized: "Generate")) {
                    if generating { coordinator.insights?.cancelBatch(record.id) }
                    else { coordinator.generateAllInsights() }
                }
                .controlSize(.small)
                .disabled(!generating && (!aiSettings.isAvailable || coordinator.isTransitioning
                    || coordinator.insights?.canGenerateAll(record) != true))
                .help(generating ? String(localized: "Stop generating custom insights") : String(localized: "Generate all custom insights"))
                .accessibilityLabel(generating ? String(localized: "Stop all custom insights") : String(localized: "Generate all custom insights"))
                .accessibilityIdentifier("inspector.generateAll")
            }
        }
    }

    private func card(_ configuration: InsightConfiguration, record: MeetingRecord,
                      tone: Int = 3, automatic: Bool = false, allowsGeneration: Bool = true) -> some View {
        let key = InsightKey(meetingID: record.id, definitionID: configuration.id)
        let isSummary = configuration.id == InsightConfiguration.summary.id
        return InsightResultCard(
            meetingID: record.id,
            configuration: configuration,
            snapshots: record.insightSnapshots.filter { $0.definitionID == configuration.id },
            tone: tone, state: coordinator.insights?.states[key],
            unsaved: coordinator.insights?.unsaved.values.filter {
                $0.input.meetingID == record.id && $0.input.configuration.id == configuration.id
            }.sorted { $0.input.requestedAt < $1.input.requestedAt } ?? [],
            canGenerate: aiSettings.isAvailable && !coordinator.isTransitioning
                && coordinator.insights?.batchMeetingIDs.contains(record.id) != true
                && record.meetingStatus != .draft && (!isSummary || record.meetingStatus == .ended),
            automatic: automatic,
            emptyMessage: !aiSettings.isEnabled ? String(localized: "No saved insight yet.")
                : isSummary ? String(localized: "Generate a summary of the complete meeting.")
                : (record.meetingStatus == .draft ? String(localized: "Ready when the conversation starts.")
                   : String(localized: "No saved insight yet. Generate when you’re ready.")),
            generate: allowsGeneration && aiSettings.isEnabled ? { coordinator.generateInsight(configuration, summary: isSummary) } : nil,
            stop: { coordinator.insights?.cancel(key) },
            retrySave: { coordinator.insights?.retrySave($0) }
        )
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
