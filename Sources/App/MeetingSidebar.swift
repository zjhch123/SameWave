import SwiftData
import SwiftUI

struct MeetingSidebar: View {
    let coordinator: CaptureCoordinator
    @Binding var selectedRecord: MeetingRecord?
    @Query(sort: \MeetingRecord.createdAt, order: .reverse) private var records: [MeetingRecord]
    @State private var hoveredRecordID: UUID?
    @State private var renamingRecordID: UUID?
    @State private var renameDraft = ""
    @State private var filterText = ""
    @State private var creationError: String?
    @FocusState private var renameFieldFocused: Bool
    @Environment(SettingsNavigation.self) private var settingsNavigation

    private var visibleRecords: [MeetingRecord] {
        records.filter { !coordinator.pendingDeletedRecordIDs.contains($0.id) }
    }

    private var filteredRecords: [MeetingRecord] {
        let trimmed = filterText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return visibleRecords }
        return visibleRecords.filter { record in
            record.displayTitle.localizedCaseInsensitiveContains(trimmed)
                || record.displayDate.localizedCaseInsensitiveContains(trimmed)
        }
    }

    private var showsFilterField: Bool {
        visibleRecords.count >= 5 || !filterText.isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Color.clear.frame(height: 48)
            HStack(alignment: .center, spacing: 6) {
                Text("Meetings")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(SameWaveColors.secondaryText)
                if !visibleRecords.isEmpty {
                    Text("\(visibleRecords.count)")
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(SameWaveColors.tertiaryText)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(SameWaveColors.subtlePillFill))
                }
                Spacer()
                Button {
                    coordinator.uiState.openCommandPalette()
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 10, weight: .semibold))
                        Text("⌘K")
                            .font(.system(size: 10, weight: .medium, design: .rounded))
                    }
                    .foregroundStyle(SameWaveColors.tertiaryText)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(SameWaveColors.subtlePillFill)
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(SameWaveColors.borderSubtle, lineWidth: 0.75)
                            )
                    )
                }
                .buttonStyle(.plain)
                .help(String(localized: "Command Palette (⌘K)"))
                .accessibilityLabel(String(localized: "Command Palette"))
                .accessibilityIdentifier("sidebar.commandPaletteButton")
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 10)

            if showsFilterField {
                sidebarFilterField
                    .padding(.horizontal, 12)
                    .padding(.bottom, 8)
            }

            if visibleRecords.isEmpty {
                emptyState
            } else if filteredRecords.isEmpty {
                emptyFilterState
            } else {
                ZStack(alignment: .bottom) {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 3) {
                            ForEach(filteredRecords) { record in recordRow(record) }
                        }
                        .padding(.horizontal, 10)
                        .padding(.bottom, 22)
                    }

                    // Soft bottom fade prevents rows from clipping harshly against the footer hairline.
                    LinearGradient(
                        colors: [SameWaveColors.sidebarSurface.opacity(0), SameWaveColors.sidebarSurface],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(height: 22)
                    .allowsHitTesting(false)
                }
            }
            newMeetingButton
            Rectangle().fill(SameWaveColors.borderSubtle).frame(height: 1)
            Button { settingsNavigation.openSettings() } label: {
                HStack(spacing: 8) {
                    Label("Settings", systemImage: "gearshape")
                        .font(.system(size: 12.5))
                    Spacer()
                    Text("⌘,")
                        .font(.system(size: 10.5, weight: .medium, design: .rounded))
                        .foregroundStyle(SameWaveColors.tertiaryText)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16).padding(.vertical, 12)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(SameWaveColors.secondaryText)
            .help(String(localized: "Settings (⌘,)"))
            .accessibilityLabel(String(localized: "Settings"))
            .accessibilityIdentifier("sidebar.settingsButton")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(SameWaveColors.sidebarSurface)
        .overlay(alignment: .trailing) {
            Rectangle().fill(SameWaveColors.borderSubtle).frame(width: 1)
        }
        .alert("Could not create the meeting", isPresented: Binding(
            get: { creationError != nil },
            set: { if !$0 { creationError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(creationError ?? "")
        }
    }

    private var sidebarFilterField: some View {
        HStack(spacing: 6) {
            Image(systemName: "line.3.horizontal.decrease")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(SameWaveColors.tertiaryText)
            TextField("Filter meetings…", text: $filterText)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .foregroundStyle(SameWaveColors.primaryText)
                .accessibilityIdentifier("sidebar.filterField")
            if !filterText.isEmpty {
                Button {
                    filterText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(SameWaveColors.tertiaryText)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(String(localized: "Clear Filter"))
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5.5)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(SameWaveColors.cardInner)
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(SameWaveColors.borderSubtle, lineWidth: 0.75)
                )
        )
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Spacer()
            ZStack {
                Circle()
                    .fill(SameWaveColors.subtlePillFill)
                    .frame(width: 44, height: 44)
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(SameWaveColors.tertiaryText)
            }
            Text("No meetings yet")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(SameWaveColors.secondaryText)
            Text("Create a meeting below or press ⌘N.")
                .font(.system(size: 11))
                .foregroundStyle(SameWaveColors.tertiaryText)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 16)
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    private var emptyFilterState: some View {
        VStack(spacing: 8) {
            Spacer()
            Image(systemName: "magnifyingglass")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(SameWaveColors.tertiaryText)
            Text("No Matching Meetings")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(SameWaveColors.secondaryText)
            Button("Clear Filter") { filterText = "" }
                .controlSize(.small)
                .buttonStyle(.bordered)
            Spacer()
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 14)
    }

    private var newMeetingButton: some View {
        let activelyRecording = coordinator.sessionState == .recording
        return VStack(spacing: 0) {
            Rectangle().fill(SameWaveColors.borderSubtle).frame(height: 1)
            Button {
                createMeeting()
            } label: {
                HStack(spacing: 6) {
                    Label("New Meeting", systemImage: "plus.circle.fill")
                        .font(.system(size: 13, weight: .semibold))
                    Spacer(minLength: 4)
                    Text("⌘N")
                        .font(.system(size: 10, weight: .medium, design: .rounded))
                        .opacity(0.65)
                }
                .foregroundStyle(
                    activelyRecording ? SameWaveColors.tertiaryText.opacity(0.6) : SameWaveColors.accent
                )
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(SameWaveColors.accent.opacity(activelyRecording ? 0.04 : 0.11))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(SameWaveColors.accent.opacity(activelyRecording ? 0.0 : 0.18), lineWidth: 0.75)
                        )
                )
            }
            .buttonStyle(.plain)
            .disabled(activelyRecording || coordinator.isTransitioning)
            .help(String(localized: "New Meeting (⌘N)"))
            .accessibilityLabel(String(localized: "New Meeting"))
            .accessibilityIdentifier("sidebar.newMeetingButton")
            .padding(12)
        }
    }

    private func recordRow(_ record: MeetingRecord) -> some View {
        let isCurrent = record.id == coordinator.activeRecordID
        let isUnfinished = record.meetingStatus != .ended
        let isRecording = isCurrent && coordinator.sessionState == .recording
        let isPaused = (isCurrent && coordinator.isPaused) || (!isCurrent && record.meetingStatus == .paused)
        let isDraft = record.meetingStatus == .draft
        let isSelected = isCurrent ? selectedRecord == nil : selectedRecord?.id == record.id
        let isHovered = hoveredRecordID == record.id
        let isRenaming = renamingRecordID == record.id

        let subtitle: String
        let detail: String?
        if isUnfinished {
            subtitle = isDraft
                ? String(localized: "Preparation")
                : isRecording ? String(localized: "Recording…") : String(localized: "Paused")
            detail = nil
        } else if record.hasTitle {
            subtitle = record.displayDate
            detail = record.metaText
        } else {
            subtitle = record.metaText
            detail = nil
        }

        return ZStack(alignment: .topTrailing) {
            if isRenaming {
                inlineRenameRow(record: record, selected: isSelected)
            } else {
                Button {
                    if isCurrent {
                        selectedRecord = nil
                    } else if isUnfinished {
                        Task { await coordinator.loadSession(record) }
                    } else {
                        Task { await coordinator.openHistory(record) }
                    }
                } label: {
                    sidebarRow(
                        title: record.displayTitle,
                        subtitle: subtitle,
                        detail: detail,
                        highlighted: isUnfinished,
                        selected: isSelected,
                        hovered: isHovered,
                        showsRecordingDot: isRecording,
                        isPaused: isPaused,
                        liveDuration: (isRecording || isPaused) ? liveDurationText(record: record, isCurrent: isCurrent) : nil,
                        activity: coordinator.backgroundActivity(for: record.id)
                    )
                }
                .buttonStyle(.plain)

                // Progressive-disclosure quick actions menu (always published to AX tree).
                Menu {
                    rowActionsMenuContent(record: record, isCurrent: isCurrent)
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(SameWaveColors.secondaryText)
                        .frame(width: 22, height: 22)
                        .background(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(isHovered ? SameWaveColors.subtlePillFill : .clear)
                        )
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .padding(.top, 6)
                .padding(.trailing, 6)
                .opacity(isHovered ? 1 : 0.01)
                .accessibilityLabel(String(localized: "Actions for \(record.displayTitle)"))
                .accessibilityIdentifier("sidebar.rowActions.\(record.id)")
            }
        }
        .onHover { hovering in
            hoveredRecordID = hovering ? record.id : (hoveredRecordID == record.id ? nil : hoveredRecordID)
        }
        .contextMenu {
            rowActionsMenuContent(record: record, isCurrent: isCurrent)
        }
    }

    @ViewBuilder
    private func rowActionsMenuContent(record: MeetingRecord, isCurrent: Bool) -> some View {
        Button("Rename…", systemImage: "pencil") {
            renameDraft = record.userTitle
            renamingRecordID = record.id
            renameFieldFocused = true
        }
        if record.meetingStatus == .ended {
            Button("Export Markdown…", systemImage: "square.and.arrow.up") {
                TranscriptExporter.exportRecord(record)
            }
        }
        Button("New Meeting with This Setup", systemImage: "doc.on.doc") {
            createMeeting(inheritingFrom: record)
        }
        .disabled(coordinator.isTransitioning || coordinator.sessionState == .recording)
        if !isCurrent || !coordinator.isRunning {
            Divider()
            Button("Delete", systemImage: "trash", role: .destructive) {
                coordinator.requestDelete(record)
            }
        }
    }

    private func inlineRenameRow(record: MeetingRecord, selected: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            TextField("Meeting title", text: $renameDraft)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 12.5))
                .focused($renameFieldFocused)
                .onSubmit { commitRename(record) }
                .onExitCommand { renamingRecordID = nil }
            HStack(spacing: 6) {
                Spacer()
                Button("Cancel") { renamingRecordID = nil }
                    .controlSize(.small)
                Button("Save") { commitRename(record) }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(9)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(selected ? SameWaveColors.accent.opacity(0.11) : SameWaveColors.cardSurface)
                .overlay(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(SameWaveColors.accent.opacity(0.35), lineWidth: 1)
                )
        )
    }

    private func commitRename(_ record: MeetingRecord) {
        coordinator.renameMeeting(record, title: renameDraft)
        renamingRecordID = nil
    }

    private func createMeeting(inheritingFrom source: MeetingRecord? = nil) {
        Task {
            let created = await coordinator.startNewMeeting(inheritingFrom: source)
            if !created { creationError = coordinator.statusMessage }
        }
    }

    private func liveDurationText(record: MeetingRecord, isCurrent: Bool) -> String {
        let sec = isCurrent ? max(0, Int(coordinator.elapsedSeconds)) : record.durationSec
        return String(format: "%02d:%02d", sec / 60, sec % 60)
    }

    private func sidebarRow(
        title: String,
        subtitle: String,
        detail: String? = nil,
        highlighted: Bool,
        selected: Bool,
        hovered: Bool,
        showsRecordingDot: Bool = false,
        isPaused: Bool = false,
        liveDuration: String? = nil,
        activity: String? = nil
    ) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(title)
                    .font(.system(size: 13, weight: selected ? .semibold : .medium))
                    .foregroundStyle(selected ? SameWaveColors.accent : SameWaveColors.primaryText)
                    .lineLimit(1)
                Spacer(minLength: hovered ? 22 : 4)
                if let activity {
                    ProgressView().controlSize(.mini)
                        .help(activity)
                        .accessibilityLabel(activity)
                } else if let liveDuration {
                    Text(liveDuration)
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(showsRecordingDot ? SameWaveColors.danger : SameWaveColors.warning)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(
                            Capsule().fill((showsRecordingDot ? SameWaveColors.danger : SameWaveColors.warning).opacity(0.14))
                        )
                }
            }
            HStack(spacing: 5) {
                if showsRecordingDot {
                    SidebarLiveDot()
                } else if isPaused {
                    Circle().fill(SameWaveColors.warning).frame(width: 5, height: 5)
                }
                Text(subtitle)
                    .lineLimit(1)
            }
            .font(.system(size: 11, weight: highlighted ? .medium : .regular))
            .foregroundStyle(
                showsRecordingDot ? SameWaveColors.danger
                : highlighted ? SameWaveColors.accent.opacity(0.9)
                : SameWaveColors.tertiaryText
            )
            if let detail {
                Text(detail)
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(SameWaveColors.tertiaryText)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(
                    selected
                        ? SameWaveColors.accent.opacity(0.13)
                        : (hovered ? SameWaveColors.hoverFill : .clear)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(selected ? SameWaveColors.accent.opacity(0.22) : .clear, lineWidth: 0.75)
                )
        )
        .contentShape(Rectangle())
    }
}

private struct SidebarLiveDot: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dimmed = false

    var body: some View {
        Circle()
            .fill(SameWaveColors.danger)
            .frame(width: 6, height: 6)
            .opacity(dimmed ? 0.35 : 1.0)
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) {
                    dimmed = true
                }
            }
    }
}

