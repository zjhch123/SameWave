import SwiftData
import SwiftUI

struct HistoryDetailView: View {
    let record: MeetingRecord
    var showRefined: Bool = false
    var paragraphConfig: AcousticParagraphConfig = AcousticParagraphConfig()
    var searchState: TranscriptSearchState? = nil
    var onNewMeeting: (() -> Void)? = nil
    var onDeleteMeeting: (() -> Void)? = nil

    var body: some View {
        let isEmpty = record.lines.isEmpty
        let baseText: NSAttributedString = {
            guard !isEmpty else { return NSAttributedString(string: "") }
            let transcript = HistoryTranscript(
                record: record,
                showRefined: showRefined,
                paragraphConfig: paragraphConfig
            )
            return transcript.attributedText(hideSourceEcho: !record.showsSourceEcho)
        }()
        let query = isEmpty ? "" : (searchState?.query ?? "")
        let matchRanges = TranscriptSearchEngine.matchRanges(query: query, in: baseText.string)
        let clampedIndex = matchRanges.isEmpty
            ? 0
            : min(max(0, searchState?.activeIndex ?? 0), matchRanges.count - 1)
        let highlighted = matchRanges.isEmpty
            ? baseText
            : TranscriptSearchEngine.applyHighlights(to: baseText, ranges: matchRanges, activeIndex: clampedIndex)
        let activeRange = matchRanges.indices.contains(clampedIndex) ? matchRanges[clampedIndex] : nil

        ZStack {
            HistoryTranscriptView(
                text: highlighted,
                activeMatchRange: activeRange,
                searchScrollToken: clampedIndex
            )
            .background(CaptionsView.bg)
            .opacity(isEmpty ? 0 : 1)
            .allowsHitTesting(!isEmpty)

            if isEmpty {
                emptyTranscriptView
            }
        }
        .onChange(of: matchRanges.count, initial: true) { _, count in
            searchState?.syncMatchCount(count)
        }
    }

    private var emptyTranscriptView: some View {
        VStack(spacing: 14) {
            Spacer()
            ZStack {
                Circle()
                    .fill(SameWaveColors.subtlePillFill)
                    .frame(width: 58, height: 58)
                Image(systemName: "waveform.slash")
                    .font(.system(size: 22, weight: .medium))
                    .foregroundStyle(SameWaveColors.tertiaryText)
            }
            Text("No Speech Captured")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(SameWaveColors.primaryText)
            Text("This meeting ended without any recorded transcript.")
                .font(.system(size: 13))
                .foregroundStyle(SameWaveColors.secondaryText)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 320)
            if onNewMeeting != nil || onDeleteMeeting != nil {
                HStack(spacing: 10) {
                    if let onNewMeeting {
                        Button {
                            onNewMeeting()
                        } label: {
                            Label("New Meeting", systemImage: "plus")
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.regular)
                    }
                    if let onDeleteMeeting {
                        Button(role: .destructive, action: onDeleteMeeting) {
                            Label("Delete Meeting", systemImage: "trash")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.regular)
                    }
                }
                .padding(.top, 4)
            }
            Spacer()
        }
        .padding(.bottom, 56)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(CaptionsView.bg)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("history.emptyTranscript")
    }
}

struct HistoryTranscript {
    let paragraphs: [CaptionParagraph]
    private let sections: [Int: Section]

    init(
        record: MeetingRecord,
        showRefined: Bool = false,
        paragraphConfig: AcousticParagraphConfig = AcousticParagraphConfig()
    ) {
        let lines = record.lines.sorted { $0.orderIndex < $1.orderIndex }
        var originals: [Section] = []
        var displayed: [Int: Section] = [:]
        originals.reserveCapacity(lines.count)
        displayed.reserveCapacity(lines.count)
        for line in lines {
            var section = Section(id: line.sectionId, speaker: line.speakerIdentity)
            section.segmentID = line.segmentId
            section.startOffsetSec = line.startOffsetSec
            section.endOffsetSec = line.endOffsetSec
            section.committedSource = [line.sourceText]
            section.startedAt = line.spokenAt
            section.contentState = .sealed
            originals.append(section)
            section.committedSource = [line.displaySource(refined: showRefined)]
            section.targetText = line.displayTarget(refined: showRefined)
            section.committedTarget = section.targetText
            let previous = displayed.updateValue(section, forKey: section.id)
            precondition(previous == nil, "Saved transcript Section IDs must be unique")
        }
        let segmentTimes = SegmentTime.index(from: originals)
        var layout = CaptionParagraphLayout()
        layout.update(sections: originals, segmentTimes: segmentTimes, config: paragraphConfig)
        paragraphs = layout.paragraphs
        sections = displayed
    }

    func displayedSections(in paragraph: CaptionParagraph) -> [Section] {
        paragraph.sectionIDs.map { sections[$0]! }
    }
}
