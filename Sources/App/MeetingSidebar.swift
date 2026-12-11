import SwiftData
import SwiftUI

struct MeetingSidebar: View {
    let coordinator: CaptureCoordinator
    @Binding var selectedRecord: MeetingRecord?
    @Query(sort: \MeetingRecord.createdAt, order: .reverse) private var records: [MeetingRecord]
    @State private var meetingToDelete: MeetingRecord?
    @State private var hoveredRecordID: UUID?
    @State private var creationError: String?
    @Environment(SettingsNavigation.self) private var settingsNavigation

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Color.clear.frame(height: 48)
            HStack(alignment: .firstTextBaseline) {
                Text("Meetings")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(SameWaveColors.secondaryText)
                Spacer()
                if !records.isEmpty {
                    Text("\(records.count)")
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(SameWaveColors.tertiaryText)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(SameWaveColors.subtlePillFill))
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 10)

            if records.isEmpty {
                emptyState
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        ForEach(records) { record in recordRow(record) }
                    }
                    .padding(.horizontal, 10)
                    .padding(.bottom, 8)
                }
            }
            newMeetingButton
            Rectangle().fill(SameWaveColors.borderSubtle).frame(height: 1)
            Button { settingsNavigation.openSettings() } label: {
                Label("Settings", systemImage: "gearshape")
                    .font(.system(size: 12.5))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16).padding(.vertical, 12)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(SameWaveColors.secondaryText)
            .accessibilityIdentifier("sidebar.settingsButton")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(SameWaveColors.sidebarSurface)
        .overlay(alignment: .trailing) {
            Rectangle().fill(SameWaveColors.borderSubtle).frame(width: 1)
        }
        .alert("Delete meeting?", isPresented: Binding(
            get: { meetingToDelete != nil },
            set: { if !$0 { meetingToDelete = nil } }
        ), presenting: meetingToDelete) { record in
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) {
                coordinator.delete(record)
            }
        } message: { record in
            Text("\u{201c}\(record.displayTitle)\u{201d} and its transcript, documents, vocabulary, and insights will be permanently deleted. This cannot be undone.")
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
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(SameWaveColors.secondaryText)
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    private var newMeetingButton: some View {
        let activelyRecording = coordinator.sessionState == .recording
        return VStack(spacing: 0) {
            Rectangle().fill(SameWaveColors.borderSubtle).frame(height: 1)
            Button {
                createMeeting()
            } label: {
                Label("New Meeting", systemImage: "plus.circle.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(
                        activelyRecording ? SameWaveColors.tertiaryText.opacity(0.6) : SameWaveColors.accent
                    )
                    .frame(maxWidth: .infinity)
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

        return Button {
            if isCurrent {
                selectedRecord = nil
            } else if isUnfinished {
                Task {
                    await coordinator.loadSession(record)
                }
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
        .onHover { hovering in
            hoveredRecordID = hovering ? record.id : (hoveredRecordID == record.id ? nil : hoveredRecordID)
        }
        .contextMenu {
            Button("New Meeting with This Setup", systemImage: "doc.on.doc") {
                createMeeting(inheritingFrom: record)
            }
            .disabled(coordinator.isTransitioning || coordinator.sessionState == .recording)
            if !isCurrent || !coordinator.isRunning {
                Button("Delete", systemImage: "trash", role: .destructive) {
                    meetingToDelete = record
                }
            }
        }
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
                Spacer(minLength: 4)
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
    @State private var dimmed = false

    var body: some View {
        Circle()
            .fill(SameWaveColors.danger)
            .frame(width: 6, height: 6)
            .opacity(dimmed ? 0.35 : 1.0)
            .animation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true), value: dimmed)
            .onAppear { dimmed = true }
    }
}
