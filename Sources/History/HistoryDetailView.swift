import SwiftData
import SwiftUI

struct HistoryDetailView: View {
    let record: MeetingRecord
    var showRefined: Bool = false
    var paragraphConfig: AcousticParagraphConfig = AcousticParagraphConfig()

    var body: some View {
        let transcript = HistoryTranscript(
            record: record,
            showRefined: showRefined,
            paragraphConfig: paragraphConfig
        )
        HistoryTranscriptView(text: transcript.attributedText(hideSourceEcho: !record.showsSourceEcho))
            .background(CaptionsView.bg)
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
