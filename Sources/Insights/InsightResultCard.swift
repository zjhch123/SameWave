import AppKit
import SwiftUI

/// One stable view identity owns one definition's reading state.
struct InsightResultCard: View {
    let meetingID: UUID
    let configuration: InsightConfiguration
    let snapshots: [InsightSnapshot]
    var tone = 3
    var state: InsightEngine.State?
    var unsaved: [InsightSnapshotValue] = []
    var canGenerate = false
    var automatic = false
    var isCompactWhenEmpty = false
    var primaryCTA = false
    var emptyMessage = String(localized: "No saved insight yet. Generate from the conversation so far.")
    var generate: (() -> Void)?
    var stop: (() -> Void)?
    var retrySave: ((UUID) -> Void)?
    var edit: (() -> Void)?
    var moveUp: (() -> Void)?
    var moveDown: (() -> Void)?
    var remove: (() -> Void)?

    @State private var reading = InsightCardReadingState()
    @State private var isHovered = false
    @State private var copied = false

    private var orderedSnapshots: [InsightSnapshot] { snapshots.sorted { $0.requestedAt > $1.requestedAt } }
    private var selectedSnapshot: InsightSnapshot? { reading.timeline.selected(from: snapshots) }
    private var isGenerating: Bool { state == .generating }
    private var isQueued: Bool { state == .queued }
    private var isInProgress: Bool { isGenerating || isQueued }
    private var isFailed: Bool { if case .failed = state { true } else { false } }
    private var isSummaryConfig: Bool { configuration.id == InsightConfiguration.summary.id }
    private var shouldShowHistoryFooter: Bool { snapshots.count > 1 || reading.timeline.snapshotID != nil }

    var body: some View {
        let selection = selectedSnapshot.map { snapshot in Result { try snapshot.decoded() } }
        let selectedSummary = if case .success(let value)? = selection { value.result.summary } else { nil as MeetingSummary? }
        let usesSections = isSummaryConfig
            || selectedSummary != nil
            || unsaved.contains { $0.result.summary != nil }

        VStack(alignment: .leading, spacing: 12) {
            if usesSections {
                sections(selection: selection)
            } else if isCompactWhenEmpty && selection == nil && unsaved.isEmpty && !isInProgress && !isFailed {
                compactRow
            } else {
                card(selection: selection)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(configuration.displayTitle)
    }

    // MARK: - Summary / Structured Insight Layout

    private func sections(selection: Result<InsightSnapshotValue, Error>?) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if selection == nil && unsaved.isEmpty {
                summaryEmptyOrProgressCard
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .center, spacing: 4) {
                        Text(configuration.displayTitle)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(SameWaveColors.secondaryText)
                        Spacer(minLength: 4)
                        if case .success(let value)? = selection {
                            copyButton(for: value)
                        }
                        generateButton
                    }
                    if state != nil || automatic { generationStatus(usesSections: true) }
                    if selectedSnapshot != nil && shouldShowHistoryFooter { historyFooter }
                }
                ForEach(unsaved) { value in
                    unsavedBlock(value)
                }
                if let selection {
                    savedContent(selection)
                        .padding(.top, 2)
                }
            }
        }
    }

    private var summaryEmptyOrProgressCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "sparkles")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(SameWaveColors.accent)
                    .frame(width: 24, height: 24)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(SameWaveColors.accent.opacity(0.14))
                    )
                VStack(alignment: .leading, spacing: 1) {
                    Text(configuration.displayTitle)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(SameWaveColors.primaryText)
                    Text(summaryCardSubtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(SameWaveColors.secondaryText)
                }
                Spacer(minLength: 4)
                if isInProgress, let stop {
                    Button("Stop", action: stop)
                        .controlSize(.small)
                        .buttonStyle(.bordered)
                }
            }

            if isInProgress {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text(isQueued ? String(localized: "Queued…") : String(localized: "Generating…"))
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(SameWaveColors.secondaryText)
                    }
                    InsightShimmerPlaceholder(lineCount: 4)
                }
            } else {
                if case .failed(let message) = state {
                    inlineErrorBanner(message)
                } else if state == .cancelled {
                    Text("Update stopped")
                        .font(.system(size: 11))
                        .foregroundStyle(SameWaveColors.secondaryText)
                }

                if let generate {
                    Button(action: generate) {
                        HStack(spacing: 6) {
                            Image(systemName: isFailed ? "arrow.clockwise" : "sparkles")
                                .font(.system(size: 11.5, weight: .semibold))
                            Text(summaryCTATitle)
                                .font(.system(size: 12.5, weight: .semibold))
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                        .foregroundStyle(.white)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(SameWaveColors.accent.opacity(canGenerate ? 1 : 0.45))
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(!canGenerate || isInProgress || !unsaved.isEmpty)
                    .help(isFailed
                          ? String(localized: "Retry \(configuration.displayTitle)")
                          : String(localized: "Generate \(configuration.displayTitle)"))
                    .accessibilityLabel("Generate \(configuration.displayTitle)")
                    .accessibilityIdentifier("insight.generate.\(configuration.id)")
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(SameWaveColors.cardSurface)
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(SameWaveColors.borderStrong, lineWidth: 1)
                )
        )
    }

    private var summaryCardSubtitle: String {
        if isInProgress {
            return String(localized: "Building structured summary…")
        }
        if generate == nil {
            return emptyMessage
        }
        return String(localized: "Extract topics, actions, decisions, and open questions.")
    }

    private var summaryCTATitle: String {
        if isFailed { return String(localized: "Retry") }
        return primaryCTA ? String(localized: "Generate Insights") : String(localized: "Generate")
    }

    // MARK: - Compact Ungenerated Custom Insight Row

    private var compactRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .center, spacing: 8) {
                Circle()
                    .fill(InsightCardPalette.accent(tone))
                    .frame(width: 7, height: 7)

                Text(configuration.displayTitle)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(SameWaveColors.primaryText)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(1)

                Spacer(minLength: 6)

                if let generate {
                    Button(action: generate) {
                        HStack(spacing: 3) {
                            Image(systemName: "sparkles")
                                .font(.system(size: 10, weight: .semibold))
                            Text("Run")
                                .font(.system(size: 11, weight: .medium))
                                .lineLimit(1)
                        }
                        .fixedSize()
                        .foregroundStyle(canGenerate ? SameWaveColors.accent : SameWaveColors.tertiaryText)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3.5)
                        .background(Capsule().fill(SameWaveColors.accent.opacity(canGenerate ? 0.12 : 0.05)))
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                    .disabled(!canGenerate || isInProgress || !unsaved.isEmpty)
                    .help(String(localized: "Generate \(configuration.displayTitle)"))
                    .accessibilityLabel("Generate \(configuration.displayTitle)")
                    .accessibilityIdentifier("insight.generate.\(configuration.id)")
                }
            }

            HStack(alignment: .center, spacing: 6) {
                Text(automatic ? String(localized: "Auto · \(configuration.scope.label)") : configuration.scope.label)
                    .font(.system(size: 10.5))
                    .foregroundStyle(SameWaveColors.tertiaryText)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .padding(.leading, 15)

                Spacer(minLength: 6)

                inlineManagementButtons
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(isHovered ? InsightCardPalette.fill(tone) : SameWaveColors.cardSurface)
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(isHovered ? InsightCardPalette.border(tone) : SameWaveColors.borderSubtle, lineWidth: 1)
                )
        )
        .onHover { isHovered = $0 }
        .contextMenu { cardContextMenu(value: nil) }
    }

    // MARK: - Full Custom Insight Card

    private func card(selection: Result<InsightSnapshotValue, Error>?) -> some View {
        let resolvedValue: InsightSnapshotValue? = if case .success(let value)? = selection { value } else { nil }
        return VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .center, spacing: 6) {
                Circle()
                    .fill(InsightCardPalette.accent(tone))
                    .frame(width: 7, height: 7)
                Text(configuration.displayTitle)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(SameWaveColors.primaryText)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                HStack(spacing: 4) {
                    if let resolvedValue {
                        copyButton(for: resolvedValue)
                    }
                    generateButton
                    inlineManagementButtons
                }
            }
            generationStatus(usesSections: false)
            ForEach(unsaved) { value in
                unsavedBlock(value)
            }
            if let selection {
                savedContent(selection)
                if shouldShowHistoryFooter {
                    Divider().overlay(SameWaveColors.borderSubtle)
                    historyFooter
                }
            } else if unsaved.isEmpty {
                if isInProgress {
                    InsightShimmerPlaceholder(lineCount: 3)
                } else {
                    Text(emptyMessage)
                        .font(.system(size: 12.5))
                        .foregroundStyle(SameWaveColors.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .font(.system(size: 13))
        .foregroundStyle(SameWaveColors.primaryText)
        .padding(13)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(InsightCardPalette.fill(tone))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(InsightCardPalette.border(tone), lineWidth: 1)
                )
        )
        .onHover { isHovered = $0 }
        .contextMenu { cardContextMenu(value: resolvedValue) }
    }

    // MARK: - Card Actions (Progressive Disclosure + Full AX Tree)

    @ViewBuilder private var generateButton: some View {
        if let generate {
            Button(action: generate) {
                Group {
                    if isInProgress {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 11, weight: .medium))
                    }
                }
                .foregroundStyle(isFailed ? SameWaveColors.danger : SameWaveColors.secondaryText)
                .frame(width: 22, height: 22)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canGenerate || isInProgress || !unsaved.isEmpty)
            .opacity(isSummaryConfig || isHovered || isFailed || isInProgress ? 0.8 : 0.001)
            .help(isFailed ? String(localized: "Retry \(configuration.displayTitle)")
                  : String(localized: "Regenerate \(configuration.displayTitle)"))
            .accessibilityLabel(isFailed ? String(localized: "Retry \(configuration.displayTitle)")
                                : String(localized: "Regenerate \(configuration.displayTitle)"))
            .accessibilityIdentifier("insight.generate.\(configuration.id)")
        }
    }

    @ViewBuilder private var inlineManagementButtons: some View {
        if edit != nil || moveUp != nil || moveDown != nil || remove != nil {
            HStack(spacing: 2) {
                if let edit {
                    Button(action: edit) {
                        Image(systemName: "pencil")
                            .font(.system(size: 10.5, weight: .medium))
                            .frame(width: 20, height: 20)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(SameWaveColors.secondaryText)
                    .help(String(localized: "Edit \(configuration.displayTitle)"))
                    .accessibilityLabel("Edit \(configuration.displayTitle)")
                    .accessibilityIdentifier("insight.edit.\(configuration.id)")
                }
                if let moveUp {
                    Button(action: moveUp) {
                        Image(systemName: "chevron.up")
                            .font(.system(size: 10, weight: .semibold))
                            .frame(width: 18, height: 20)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(SameWaveColors.secondaryText)
                    .help(String(localized: "Move Up"))
                    .accessibilityLabel("Move \(configuration.displayTitle) up")
                    .accessibilityIdentifier("insight.moveUp.\(configuration.id)")
                }
                if let moveDown {
                    Button(action: moveDown) {
                        Image(systemName: "chevron.down")
                            .font(.system(size: 10, weight: .semibold))
                            .frame(width: 18, height: 20)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(SameWaveColors.secondaryText)
                    .help(String(localized: "Move Down"))
                    .accessibilityLabel("Move \(configuration.displayTitle) down")
                    .accessibilityIdentifier("insight.moveDown.\(configuration.id)")
                }
                if let remove {
                    Button(role: .destructive, action: remove) {
                        Image(systemName: "trash")
                            .font(.system(size: 10.5, weight: .medium))
                            .frame(width: 20, height: 20)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(SameWaveColors.secondaryText)
                    .help(String(localized: "Remove Insight"))
                    .accessibilityLabel("Remove \(configuration.displayTitle)")
                    .accessibilityIdentifier("insight.remove.\(configuration.id)")
                }
            }
            .opacity(isHovered ? 1 : 0.001)
        }
    }

    private func copyButton(for value: InsightSnapshotValue) -> some View {
        Button {
            copySnapshot(value)
        } label: {
            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(copied ? SameWaveColors.success : SameWaveColors.secondaryText)
                .frame(width: 22, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(isSummaryConfig || isHovered || copied ? 0.8 : 0.001)
        .help(String(localized: "Copy Insight"))
        .accessibilityLabel("Copy \(configuration.displayTitle)")
        .accessibilityIdentifier("insight.copy.\(configuration.id)")
    }

    @ViewBuilder
    private func cardContextMenu(value: InsightSnapshotValue?) -> some View {
        if let generate {
            Button(isFailed ? String(localized: "Retry") : String(localized: "Regenerate"), systemImage: "arrow.clockwise") {
                generate()
            }
            .disabled(!canGenerate || isInProgress || !unsaved.isEmpty)
        }
        if let value {
            Button("Copy Insight", systemImage: "doc.on.doc") {
                copySnapshot(value)
            }
        }
        if let edit {
            Button("Edit Prompt…", systemImage: "pencil", action: edit)
        }
        if moveUp != nil || moveDown != nil {
            Divider()
            if let moveUp {
                Button("Move Up", systemImage: "chevron.up", action: moveUp)
            }
            if let moveDown {
                Button("Move Down", systemImage: "chevron.down", action: moveDown)
            }
        }
        if let remove {
            Divider()
            Button("Remove Insight", systemImage: "trash", role: .destructive, action: remove)
        }
    }

    private func copySnapshot(_ value: InsightSnapshotValue) {
        var lines: [String] = [configuration.displayTitle]
        if let summary = value.result.summary {
            for part in summary.parts where !part.items.isEmpty {
                lines.append("")
                lines.append(String(localized: String.LocalizationValue(part.title)))
                lines.append(contentsOf: part.items.map { "• \($0)" })
            }
        } else {
            if !value.result.conclusion.isEmpty {
                lines.append(value.result.conclusion)
            }
            if !value.result.points.isEmpty {
                lines.append(contentsOf: value.result.points.map { "• \($0)" })
            }
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(lines.joined(separator: "\n"), forType: .string)
        copied = true
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            copied = false
        }
    }

    // MARK: - Status & Content

    private func unsavedBlock(_ value: InsightSnapshotValue) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Unsaved result")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(SameWaveColors.warning)
                Spacer(minLength: 0)
                Button("Retry Save") { retrySave?(value.id) }
                    .controlSize(.small)
            }
            versionContent(value)
        }
    }

    private func inlineErrorBanner(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11.5))
                .foregroundStyle(SameWaveColors.danger)
                .padding(.top, 1)
            Text(message)
                .font(.system(size: 11.5))
                .foregroundStyle(SameWaveColors.danger)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            if let generate, canGenerate {
                Button("Retry", action: generate)
                    .controlSize(.small)
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("insight.retry.\(configuration.id)")
            }
        }
        .padding(9)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(SameWaveColors.danger.opacity(0.08))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(SameWaveColors.danger.opacity(0.20), lineWidth: 0.75)
                )
        )
    }

    @ViewBuilder private func savedContent(_ selection: Result<InsightSnapshotValue, Error>) -> some View {
        switch selection {
        case .success(let value): versionContent(value)
        case .failure:
            Text("This saved result could not be decoded. Its stored data has been retained.")
                .font(.caption).foregroundStyle(SameWaveColors.danger)
        }
    }

    @ViewBuilder private func versionContent(_ value: InsightSnapshotValue) -> some View {
        if let summary = value.result.summary {
            MeetingSummaryCards(summary: summary)
        } else {
            resultContent(value).font(.system(size: 13)).foregroundStyle(CaptionsView.fg)
        }
    }

    @ViewBuilder private func generationStatus(usesSections: Bool) -> some View {
        switch state {
        case .queued:
            HStack(spacing: 6) {
                Text("Queued")
                Spacer(minLength: 0)
                if let stop { Button("Stop", action: stop).buttonStyle(.plain) }
            }
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(SameWaveColors.secondaryText)
        case .generating:
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text("Generating…")
                Spacer(minLength: 0)
                if let stop { Button("Stop", action: stop).buttonStyle(.plain) }
            }
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(SameWaveColors.secondaryText)
        case .failed(let message):
            inlineErrorBanner(message)
        case .unsaved(let message):
            Text(message)
                .font(.caption)
                .foregroundStyle(SameWaveColors.warning)
                .textSelection(.enabled)
        case .cancelled:
            Text("Update stopped")
                .font(.system(size: 10.5))
                .foregroundStyle(SameWaveColors.secondaryText)
        case .saved, .none:
            if generate == nil {
                if !snapshots.isEmpty && !usesSections {
                    Text("Saved history")
                        .font(.system(size: 10.5))
                        .foregroundStyle(SameWaveColors.secondaryText)
                }
            } else if !usesSections || automatic {
                Text(automatic ? String(localized: "Automatic updates on") : String(localized: "Manual"))
                    .font(.system(size: 10.5))
                    .foregroundStyle(SameWaveColors.tertiaryText)
            }
        }
    }

    private func resultContent(_ value: InsightSnapshotValue) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(reading.conclusionExpanded || value.result.conclusion.count <= 240
                 ? value.result.conclusion : String(value.result.conclusion.prefix(240)) + "…")
                .lineSpacing(3)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            if value.result.conclusion.count > 240 {
                Button(reading.conclusionExpanded ? String(localized: "Show less") : String(localized: "Read full conclusion")) {
                    reading.conclusionExpanded.toggle()
                }.buttonStyle(.plain).font(.caption).foregroundStyle(CaptionsView.accent)
            }
            if !value.result.points.isEmpty {
                InsightKeyPoints(key: InsightKey(meetingID: meetingID, definitionID: configuration.id),
                                 points: value.result.points)
            }
        }
    }

    private var historyFooter: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                Menu {
                    Button("Latest") { reading.timeline.snapshotID = nil }
                    Divider()
                    ForEach(Array(orderedSnapshots.enumerated()), id: \.element.id) { index, snapshot in
                        Button("v\(snapshots.count - index) · \(snapshot.requestedAt.formatted(date: .abbreviated, time: .standard))") {
                            reading.timeline.snapshotID = snapshot.id
                        }
                    }
                } label: {
                    HStack(spacing: 3) {
                        Text(historyLabel)
                            .font(.system(size: 10.5, weight: .medium))
                            .lineLimit(1)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8, weight: .semibold))
                    }
                    .foregroundStyle(SameWaveColors.secondaryText)
                    .padding(.vertical, 2)
                    .contentShape(Rectangle())
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("History for \(configuration.displayTitle)")
                Spacer(minLength: 0)
            }
            if reading.timeline.snapshotID != nil {
                if selectedSnapshot?.id != orderedSnapshots.first?.id {
                    Text("Newer result available").font(.system(size: 10)).foregroundStyle(CaptionsView.muted)
                }
                Button("View Latest") { reading.timeline.snapshotID = nil }
                    .buttonStyle(.plain).font(.system(size: 10)).foregroundStyle(CaptionsView.accent)
            }
        }
    }

    private var historyLabel: String {
        guard let id = reading.timeline.snapshotID,
              let index = orderedSnapshots.firstIndex(where: { $0.id == id }) else {
            return String(localized: "Latest · v\(snapshots.count)")
        }
        return String(localized: "Viewing v\(snapshots.count - index)")
    }
}

private struct InsightKeyPoints: View {
    let points: [String]
    @AppStorage private var expanded: Bool

    init(key: InsightKey, points: [String]) {
        self.points = points
        _expanded = AppStorage(wrappedValue: true, key.pointsExpansionStorageKey)
    }

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 9) {
                ForEach(Array(points.enumerated()), id: \.offset) { _, point in
                    HStack(alignment: .top, spacing: 7) {
                        Text("•").foregroundStyle(CaptionsView.muted)
                        Text(point).textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }.padding(.top, 6)
        } label: {
            Text("\(points.count) key points")
                .font(.system(size: 11)).foregroundStyle(CaptionsView.muted)
        }
    }
}

