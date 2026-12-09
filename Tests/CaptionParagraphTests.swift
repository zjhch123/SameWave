import XCTest
@testable import SameWave

@MainActor
final class CaptionParagraphTests: XCTestCase {
    func testReportedHistoryFragmentsRenderTogetherAndRefinementPreservesGroups() {
        let fragments = ["I'd now like", "to", "quote from", "A great liberal.",
                         "Democrats.", "A friend of Ted.", "Vladimir Lenin"]
        let lines = fragments.enumerated().map { index, text in
            TranscriptLine(speaker: .remote(label: "S1"), sourceText: text, targetText: "",
                           spokenAt: Date(timeIntervalSince1970: Double(index)),
                           orderIndex: index, sectionId: index,
                           startOffsetSec: Double(index) * 0.8,
                           endOffsetSec: Double(index) * 0.8 + 0.5,
                           refinedSource: text + String(repeating: " refined", count: 40))
        }
        let record = MeetingRecord(startedAt: .now, endedAt: .now, translateToChinese: true,
                                   lineCount: lines.count, status: .ended, lines: lines)
        let original = HistoryTranscript(record: record)
        let refined = HistoryTranscript(record: record, showRefined: true)
        XCTAssertEqual(original.paragraphs.map(\.sectionIDs), [Array(0..<7)])
        XCTAssertEqual(original.paragraphs, refined.paragraphs)
        XCTAssertEqual(TranscriptText.join(original.displayedSections(in: original.paragraphs[0]).map(\.sourceText)),
                       fragments.joined(separator: " "))
        XCTAssertTrue(refined.displayedSections(in: refined.paragraphs[0])[0].sourceText.contains("refined"))
        XCTAssertEqual(record.lines.map(\.sourceText), fragments)
        XCTAssertEqual(record.lineCount, 7)
    }

    func testAcousticPauseThresholdAndSpeakerChangesSplitParagraphs() {
        let sections = [
            section(0, source: "First sentence.", speaker: .remote(label: "S1"), segmentID: 0, start: 0.0, end: 1.5),
            section(1, source: "Quick follow up.", speaker: .remote(label: "S1"), segmentID: 2, start: 2.0, end: 3.0), // gap 0.5s < 1.2s -> same
            section(2, source: "After a long pause.", speaker: .remote(label: "S1"), segmentID: 4, start: 4.5, end: 6.0), // gap 1.5s >= 1.2s -> split
            section(3, source: "My reply.", speaker: .mine, segmentID: 1, start: 6.1, end: 7.0), // physical channel change -> split
            section(4, source: "Second remote speaker.", speaker: .remote(label: "S2"), segmentID: 6, start: 7.2, end: 8.5), // channel change -> split
            section(5, source: "First remote speaker returns.", speaker: .remote(label: "S1"), segmentID: 8, start: 8.8, end: 9.5), // S2 -> S1 -> split
        ]
        var layout = CaptionParagraphLayout()
        layout.update(sections: sections, config: AcousticParagraphConfig(pauseSeconds: 1.2, splitOnSpeaker: true))
        XCTAssertEqual(layout.paragraphs.map(\.sectionIDs), [[0, 1], [2], [3], [4], [5]])
        XCTAssertEqual(
            layout.paragraphs.map(\.speaker),
            [.remote(label: "S1"), .remote(label: "S1"), .mine, .remote(label: "S2"), .remote(label: "S1")]
        )

        // Disabling splitOnSpeaker merges remote S2 + S1 with short pause while keeping physical You channel distinct.
        layout.update(sections: sections, config: AcousticParagraphConfig(pauseSeconds: 1.2, splitOnSpeaker: false))
        XCTAssertEqual(layout.paragraphs.map(\.sectionIDs), [[0, 1], [2], [3], [4, 5]])
    }

    func testUnassignedShortRemoteSpeechAfterS2NeverSplitsIntoSpeakerParagraph() {
        // Unassigned remote speech (label == nil) following a confirmed speaker must remain in the same paragraph.
        let sections = [
            section(0, source: "I see, so you mean that we will scan", speaker: .remote(label: "S2"), segmentID: 0, start: 0.0, end: 2.4),
            section(1, source: "I see.", speaker: .remote(label: nil), segmentID: 2, start: 2.7, end: 3.1),
            section(2, source: "So once we scan the repo.", speaker: .remote(label: "S2"), segmentID: 4, start: 3.5, end: 5.0),
        ]
        var layout = CaptionParagraphLayout()
        layout.update(sections: sections, config: AcousticParagraphConfig(pauseSeconds: 1.2, splitOnSpeaker: true))
        XCTAssertEqual(layout.paragraphs.count, 1)
        XCTAssertEqual(layout.paragraphs[0].speaker, .remote(label: "S2"))
        XCTAssertEqual(layout.paragraphs[0].sectionIDs, [0, 1, 2])
    }

    func testRemoteParagraphStartingUnassignedAdoptsLaterConfirmedSpeakerLabel() {
        let sections = [
            section(0, source: "Opening remark.", speaker: .remote(label: nil), segmentID: 0, start: 0.0, end: 1.0),
            section(1, source: "Continuing the same thought.", speaker: .remote(label: "S2"), segmentID: 2, start: 1.4, end: 3.0),
        ]
        var layout = CaptionParagraphLayout()
        layout.update(sections: sections, config: AcousticParagraphConfig(pauseSeconds: 1.2, splitOnSpeaker: true))
        XCTAssertEqual(layout.paragraphs.count, 1)
        XCTAssertEqual(layout.paragraphs[0].speaker, .remote(label: "S2"))
        XCTAssertEqual(layout.paragraphs[0].sectionIDs, [0, 1])
    }

    func testLongSameSpeakerSpeechOver360CharsWithoutLongPauseStaysOneParagraph() {
        let longText = String(repeating: "This is a continuous remote meeting explanation without long pauses. ", count: 8)
        XCTAssertGreaterThan(longText.count, 400)
        let sections = [
            section(0, source: longText, speaker: .remote(label: "S1"), segmentID: 0, start: 0.0, end: 12.0),
            section(1, source: longText, speaker: .remote(label: "S1"), segmentID: 2, start: 12.5, end: 24.0),
        ]
        var layout = CaptionParagraphLayout()
        layout.update(sections: sections, config: AcousticParagraphConfig(pauseSeconds: 1.2, splitOnSpeaker: true))
        XCTAssertEqual(layout.paragraphs.count, 1)
        XCTAssertEqual(layout.paragraphs[0].sectionIDs, [0, 1])
    }

    func testSegmentTimesPreventSpuriousSplitWhenEarlySentenceClosedBeforeSegmentEnded() {
        // Sentence 0 closed mid-segment 0 at t=11.0s, while segment 0 ran until t=13.0s;
        // segment 2 started at t=13.5s (actual silence gap = 0.5s < 1.2s).
        let sections = [
            section(0, source: "First sentence of segment zero.", speaker: .remote(label: "S1"), segmentID: 0, start: 10.0, end: 11.0),
            section(1, source: "Segment two follows right away.", speaker: .remote(label: "S1"), segmentID: 2, start: 13.5, end: 15.0),
        ]
        let times: [Int: SegmentTime] = [
            0: SegmentTime(startSeconds: 10.0, endSeconds: 13.0),
            2: SegmentTime(startSeconds: 13.5, endSeconds: 15.0),
        ]
        var layout = CaptionParagraphLayout()
        layout.update(sections: sections, segmentTimes: times, config: AcousticParagraphConfig(pauseSeconds: 1.2, splitOnSpeaker: true))
        XCTAssertEqual(layout.paragraphs.count, 1)
        XCTAssertEqual(layout.paragraphs[0].sectionIDs, [0, 1])

        // If segment 2 actually starts after >= 1.2s silence, it DOES split.
        let wideGapTimes: [Int: SegmentTime] = [
            0: SegmentTime(startSeconds: 10.0, endSeconds: 13.0),
            2: SegmentTime(startSeconds: 14.3, endSeconds: 15.8),
        ]
        layout.update(sections: sections, segmentTimes: wideGapTimes, config: AcousticParagraphConfig(pauseSeconds: 1.2, splitOnSpeaker: true))
        XCTAssertEqual(layout.paragraphs.map(\.sectionIDs), [[0], [1]])
    }

    func testEnglishChineseAndPunctuationJoinWithoutInventingWords() {
        XCTAssertEqual(TranscriptText.join(["I'd now like", "to", "quote from"]), "I'd now like to quote from")
        XCTAssertEqual(TranscriptText.join(["现在我想", "来", "引用", "一位伟大的自由派人士。"]),
                       "现在我想来引用一位伟大的自由派人士。")
        XCTAssertEqual(TranscriptText.join(["We agree.", "Please continue."]), "We agree. Please continue.")
        XCTAssertEqual(TranscriptText.join(["Hello", ", everyone."]), "Hello, everyone.")
        XCTAssertEqual(TranscriptText.join(["", "  ", "你好。", "请继续。"]), "你好。请继续。")
        XCTAssertEqual(TranscriptText.join(["检查 SwiftUI", "然后发布。"]), "检查 SwiftUI然后发布。")
    }

    func testSameSegmentSentencesNeverSplitByPause() {
        let sections = [
            section(0, source: "Sentence one.", speaker: .remote(label: "S1"), segmentID: 0, start: 0.0, end: 4.0),
            section(1, source: "Sentence two.", speaker: .remote(label: "S1"), segmentID: 0, start: 0.0, end: 4.0),
        ]
        var layout = CaptionParagraphLayout()
        layout.update(sections: sections, config: AcousticParagraphConfig(pauseSeconds: 0.5, splitOnSpeaker: true))
        XCTAssertEqual(layout.paragraphs.map(\.sectionIDs), [[0, 1]])
    }

    private func section(
        _ id: Int,
        source: String,
        speaker: Speaker = .remote,
        segmentID: Int? = nil,
        start: Double? = nil,
        end: Double? = nil
    ) -> Section {
        var section = Section(id: id, speaker: speaker)
        section.segmentID = segmentID
        section.startOffsetSec = start
        section.endOffsetSec = end
        section.committedSource = [source]
        section.startedAt = Date(timeIntervalSince1970: start ?? Double(id))
        return section
    }
}
