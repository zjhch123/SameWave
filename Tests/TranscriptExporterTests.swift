import XCTest
@testable import SameWave

@MainActor
final class TranscriptExporterTests: XCTestCase {
    func testExportsEnglishTemplatesForTranslatedAndEnglishOnlyModesWithSpeakerLabels() throws {
        for translateToChinese in [true, false] {
            let sourceText = "Let's review the plan."
            let targetText = translateToChinese ? "我们来讨论计划。" : ""
            let store = CaptionStore()
            var sec = Section(id: 0, speaker: .remote(label: "S1"))
            sec.committedSource = [sourceText]
            sec.committedTarget = targetText
            sec.targetText = targetText
            sec.contentState = .sealed
            sec.translationState = .done
            store.upsert(sec)

            let markdown = TranscriptExporter.markdown(store: store, showsSourceEcho: translateToChinese)

            XCTAssertTrue(markdown.hasPrefix("# Meeting Transcript\n"))
            XCTAssertTrue(markdown.contains("Generated locally by SameWave · Sections: 1"))
            let expectedHead = translateToChinese ? targetText : sourceText
            XCTAssertTrue(markdown.contains("**1. S1:** \(expectedHead)"))
            XCTAssertEqual(markdown.contains("> \(sourceText)"), translateToChinese)
        }
    }

    func testHistoryExportUsesEnglishInsightLabelsAndKeepsRefinedContent() throws {
        let now = Date()
        let line = TranscriptLine(speaker: .mine, sourceText: "Original speech", targetText: "原始译文",
                                  spokenAt: now, orderIndex: 0, sectionId: 0,
                                  refinedSource: "Cleaned speech", refinedTarget: "修订后的译文")
        let record = MeetingRecord(startedAt: now, endedAt: now.addingTimeInterval(65),
                                   translateToChinese: true, lineCount: 1, status: .ended,
                                   refinedAt: now, lines: [line])
        let insight = InsightResult(conclusion: "Delivery", points: [], summary: Phase2Fixture.summary)
        let input = InsightInput(meetingID: record.id, configuration: .summary, kind: .summary,
                                 requestedAt: now, elapsedSeconds: 65,
                                 sources: InsightSource.capture(record.lines), vocabulary: [],
                                 additionalInstructions: [], providerModel: "Test", contextTokenBudget: 32_768)
        record.insightSnapshots = [try InsightSnapshot(InsightSnapshotValue(
            id: UUID(), input: input, completedAt: now, result: insight))]

        let markdown = TranscriptExporter.markdown(record: record)

        XCTAssertTrue(markdown.contains("## AI Insight History"))
        XCTAssertTrue(markdown.contains("Meeting Insights"))
        XCTAssertTrue(markdown.contains("1m 5s · AI-refined"))
        XCTAssertTrue(markdown.contains("Me:** 修订后的译文"))
        XCTAssertTrue(markdown.contains("> Cleaned speech"))
        for part in Phase2Fixture.summary.parts {
            XCTAssertTrue(markdown.contains("#### \(part.title)"))
            for item in part.items { XCTAssertTrue(markdown.contains("- \(item)")) }
        }
        XCTAssertFalse(markdown.contains("Original speech"))
        XCTAssertEqual(line.sourceText, "Original speech")
    }

    func testExportKeepsEnglishDateAndDuration() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = DateFormat.dayTime.timeZone
        let date = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 7, day: 7,
                                                                    hour: 18, minute: 27)))
        let record = MeetingRecord(startedAt: date, endedAt: date.addingTimeInterval(65),
                                   translateToChinese: false, lineCount: 2, status: .ended)

        XCTAssertTrue(TranscriptExporter.markdown(record: record).contains("Jul 7, 2026 at 18:27"))
        XCTAssertEqual(record.metaText, "2 sections · 1m 5s")
        record.lineCount = 1
        XCTAssertEqual(record.metaText, "1 section · 1m 5s")
        record.endedAt = date.addingTimeInterval(5)
        XCTAssertEqual(record.durationText, "5s")
    }
}
