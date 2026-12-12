import SwiftUI
import XCTest
@testable import SameWave

@MainActor
final class CaptionStoreTests: XCTestCase {
    func testApplyBoardSnapshotUpdatesSectionsChronologicallyAndPreservesNonShrinkingDisplay() {
        let store = CaptionStore()
        let origin = Date(timeIntervalSince1970: 1_000)

        var s0 = SubtitleSentence(
            sid: 0, speaker: .remote(label: "S1"), segmentID: 0,
            startSeconds: 0.0, endSeconds: 2.0, startedAt: origin
        )
        s0.srcCommitted = "We ship Friday."
        s0.zhDraft = "我们周五发货。"

        var s1 = SubtitleSentence(
            sid: 1, speaker: .mine, segmentID: 1,
            startSeconds: 1.0, endSeconds: 2.5, startedAt: origin.addingTimeInterval(1.0)
        )
        s1.srcCommitted = "Sounds good."
        s1.zhCommitted = "听起来"
        s1.zhPending = "不错"

        store.applyBoardSnapshot(SubtitleBoardSnapshot(version: 1, sentences: [s0, s1]))
        XCTAssertEqual(store.boardVersion, 1)
        XCTAssertEqual(store.sections.map(\.id), [0, 1])
        XCTAssertEqual(store.sections.map(\.speaker), [.remote(label: "S1"), .mine])
        // Draft stays visible while zhCommitted is empty.
        XCTAssertEqual(store.sections[0].committedTarget, "")
        XCTAssertEqual(store.sections[0].pendingTarget, "我们周五发货。")
        XCTAssertEqual(store.sections[0].targetText, "我们周五发货。")
        // Once zhCommitted is non-empty, committed + pending appear separately.
        XCTAssertEqual(store.sections[1].committedTarget, "听起来")
        XCTAssertEqual(store.sections[1].pendingTarget, "不错")
        XCTAssertEqual(store.sections[1].targetText, "听起来不错")
        XCTAssertEqual(store.nextSectionID, 2)
    }

    func testRestoreAndClearPreserveOriginalIDsSpeakersAndAcousticOffsets() {
        let store = CaptionStore()
        let now = Date(timeIntervalSince1970: 1_000)
        store.restore(sections: [
            (id: 4, speaker: .remote(label: "S2"), source: "earlier context", target: "上文",
             startedAt: now, segmentID: 0, startOffsetSec: 1.0, endOffsetSec: 2.5,
             refinedSource: nil, refinedTarget: nil),
            (id: 5, speaker: .mine, source: "Missing translation", target: "",
             startedAt: now.addingTimeInterval(3), segmentID: 1, startOffsetSec: 4.0, endOffsetSec: 5.0,
             refinedSource: nil, refinedTarget: nil),
        ])
        XCTAssertEqual(store.sections.map(\.id), [4, 5])
        XCTAssertEqual(store.sections.map(\.speaker), [.remote(label: "S2"), .mine])
        XCTAssertEqual(store.sections.map(\.translationState), [.done, .failed])
        XCTAssertEqual(store.sections.map(\.contentState), [.sealed, .sealed])
        XCTAssertEqual(store.sections[0].startOffsetSec, 1.0)
        XCTAssertEqual(store.sections[0].endOffsetSec, 2.5)
        XCTAssertEqual(store.nextSectionID, 6)

        store.clear()
        XCTAssertTrue(store.sections.isEmpty)
        XCTAssertEqual(store.nextSectionID, 0)
    }

    func testChangingParagraphConfigRecomputesLayoutImmediately() {
        let store = CaptionStore()
        var s0 = Section(id: 0, speaker: .remote(label: "S1"))
        s0.segmentID = 0
        s0.startOffsetSec = 0.0
        s0.endOffsetSec = 1.0
        s0.committedSource = ["First."]

        var s1 = Section(id: 1, speaker: .remote(label: "S1"))
        s1.segmentID = 2
        s1.startOffsetSec = 2.0
        s1.endOffsetSec = 3.0
        s1.committedSource = ["Second."]

        store.upsert(s0)
        store.upsert(s1)
        // Default pauseSeconds = 1.2s -> gap 1.0s stays one paragraph.
        XCTAssertEqual(store.paragraphLayout.paragraphs.map(\.sectionIDs), [[0, 1]])

        store.paragraphConfig = AcousticParagraphConfig(pauseSeconds: 0.8, splitOnSpeaker: true)
        XCTAssertEqual(store.paragraphLayout.paragraphs.map(\.sectionIDs), [[0], [1]])
    }

    func testRestoreEnglishOnlyMeetingMarksEmptyTargetsDoneNotFailed() {
        let store = CaptionStore()
        let now = Date(timeIntervalSince1970: 2_000)
        store.restore(
            sections: [
                (id: 0, speaker: .remote(label: "S1"), source: "English only caption.", target: "",
                 startedAt: now, segmentID: 0, startOffsetSec: 0.0, endOffsetSec: 2.0,
                 refinedSource: nil, refinedTarget: nil),
                (id: 1, speaker: .mine, source: "My response.", target: "",
                 startedAt: now.addingTimeInterval(2.5), segmentID: 1, startOffsetSec: 2.5, endOffsetSec: 4.0,
                 refinedSource: nil, refinedTarget: nil),
            ],
            translateToChinese: false
        )
        XCTAssertEqual(store.sections.map(\.translationState), [.done, .done])
    }

    func testSubtitleParagraphTextConcatenatesChineseWithoutIntraSentenceSpace() {
        var s0 = Section(id: 0, speaker: .remote(label: "S1"))
        s0.committedTarget = "我们验证了 XP"
        s0.pendingTarget = "ay"

        var s1 = Section(id: 1, speaker: .remote(label: "S1"))
        s1.committedTarget = "20"
        s1.pendingTarget = "26"

        var result = AttributedString()
        var previous = ""
        SubtitleParagraphText.appendChinese(
            section: s0,
            stableColor: .primary,
            unstableColor: .secondary,
            into: &result,
            previous: &previous
        )
        XCTAssertEqual(String(result.characters), "我们验证了 XPay")

        SubtitleParagraphText.appendChinese(
            section: s1,
            stableColor: .primary,
            unstableColor: .secondary,
            into: &result,
            previous: &previous
        )
        XCTAssertEqual(String(result.characters), "我们验证了 XPay 2026")
    }

    func testTranscriptTextSanitizesNewlinesAndIgnoresWhitespaceOnlyTargets() {
        XCTAssertEqual(TranscriptText.singleLine("  你好\r\n世界  "), "你好世界")
        XCTAssertEqual(TranscriptText.singleLine("  Hello\nworld  "), "Hello world")
        XCTAssertEqual(TranscriptText.singleLine("   \r\n  "), "")
        XCTAssertEqual(TranscriptText.stripNewlines("我们用了 "), "我们用了 ")
        XCTAssertEqual(TranscriptText.stripNewlines("你好\r\n世界"), "你好世界")

        var blankTarget = Section(id: 0, speaker: .remote(label: "S1"))
        blankTarget.committedTarget = "   \n "
        blankTarget.pendingTarget = "\r\n"
        var result = AttributedString()
        var previous = ""
        SubtitleParagraphText.appendChinese(
            section: blankTarget,
            stableColor: .primary,
            unstableColor: .secondary,
            into: &result,
            previous: &previous
        )
        XCTAssertTrue(result.characters.isEmpty)

        var newlineTarget = Section(id: 1, speaker: .remote(label: "S1"))
        newlineTarget.committedTarget = "第一行\r\n"
        newlineTarget.pendingTarget = "第二行\n"
        SubtitleParagraphText.appendChinese(
            section: newlineTarget,
            stableColor: .primary,
            unstableColor: .secondary,
            into: &result,
            previous: &previous
        )
        XCTAssertEqual(String(result.characters), "第一行第二行")
    }
}
