import AppKit
import SwiftUI
import Vision
import XCTest
@testable import SameWave

@MainActor
final class CaptionPresentationTests: XCTestCase {
    func testBilingualSlotsRenderEnglishImmediatelyAndShrinkWithoutBlankLineWhenFinalChineseIsShorter() async throws {
        let store = CaptionStore()
        var s0 = Section(id: 0, speaker: .mine)
        s0.startOffsetSec = 0.0
        s0.endOffsetSec = 1.0
        s0.committedSource = ["A stable previous caption."]
        s0.committedTarget = "上一句稳定的字幕。"
        s0.targetText = "上一句稳定的字幕。"
        s0.contentState = .sealed
        s0.translationState = .done
        store.upsert(s0)

        var s1 = Section(id: 1, speaker: .remote(label: "S1"))
        s1.startOffsetSec = 2.0
        s1.endOffsetSec = 4.0
        s1.committedSource = [
            "Please notify everyone on the engineering team before the design review tomorrow afternoon so we can finalize the release checklist."
        ]
        s1.contentState = .open
        s1.translationState = .pending
        store.upsert(s1)

        let size = NSSize(width: 600, height: 500)
        let host = NSHostingView(rootView: CaptionsView(store: store, isListening: true))
        let window = makeWindow(host, size: size)
        defer { window.close() }
        try await settle(host)
        let scroll = try XCTUnwrap(findScroll(in: host))
        let untranslatedHeight = scroll.documentView!.frame.height
        try save(host, name: "caption-untranslated-english-immediate")

        // English renders immediately in the English block before Chinese arrives (never hidden).
        let immediateEnglish = try observation("Please notify everyone", in: host)
        XCTAssertGreaterThan(immediateEnglish.boundingBox.height, 0)
        let freshUntranslatedHeight = try await measureFreshCaptionsHeight(store: store, hideSourceEcho: false, size: size)
        XCTAssertEqual(untranslatedHeight, freshUntranslatedHeight, accuracy: 1)

        // Stage 1: Multi-line Opus-MT draft expands naturally.
        let longDraft = "请务必在明天下午的设计评审会议开始之前通知整个工程团队的所有相关成员，以便我们能够及时敲定最终发布检查清单并同步后续所有里程碑安排。"
        s1.pendingTarget = longDraft
        s1.targetText = longDraft
        s1.translationState = .translating
        store.upsert(s1)
        try await settle(host)
        let draftHeight = scroll.documentView!.frame.height
        try save(host, name: "caption-long-draft")
        XCTAssertGreaterThan(draftHeight, untranslatedHeight + 40)

        // Stage 2: Shorter 1-line Qwen final Chinese must shrink back down with zero blank-line gap.
        let shortFinal = "请在明天评审前通知工程团队。"
        s1.committedTarget = shortFinal
        s1.pendingTarget = ""
        s1.targetText = shortFinal
        s1.contentState = .sealed
        s1.translationState = .done
        store.upsert(s1)
        try await settle(host)
        let finalHeight = scroll.documentView!.frame.height
        try save(host, name: "caption-short-final")

        XCTAssertLessThan(finalHeight, draftHeight - 25,
                          "Final shorter Chinese must shrink paragraph height instead of locking draft height")
        let freshFinalHeight = try await measureFreshCaptionsHeight(store: store, hideSourceEcho: false, size: size)
        XCTAssertEqual(finalHeight, freshFinalHeight, accuracy: 1,
                       "Transitioned paragraph height must match freshly rendered natural height with zero blank line")

        let zhBox = try observation("通知工程团队", in: host, languages: ["zh-Hans", "en-US"]).boundingBox
        let enBox = try observation("Please notify everyone", in: host, languages: ["en-US"]).boundingBox
        XCTAssertGreaterThan(zhBox.minY, enBox.maxY, "Chinese primary line should appear above English source")
        let gapPoints = (zhBox.minY - enBox.maxY) * size.height
        XCTAssertLessThan(gapPoints, 26,
                          "Vertical gap between Chinese and English (\(gapPoints)pt) must not leave a blank line")
    }

    func testReadingHistorySurvivesNewCaptionsAndResumesFollowingAtBottom() async throws {
        let store = CaptionStore()
        let historyCount = 36
        for index in 0..<historyCount {
            var s = Section(id: index, speaker: .remote(label: "S1"))
            s.segmentID = index
            s.startOffsetSec = Double(index) * 3.0
            s.endOffsetSec = Double(index) * 3.0 + 1.0
            s.committedSource = ["Historical caption number \(index)."]
            s.contentState = .sealed
            s.translationState = .done
            store.upsert(s)
        }
        let host = NSHostingView(rootView: CaptionsView(store: store, isListening: true, hideSourceEcho: true))
        let window = makeWindow(host, size: NSSize(width: 600, height: 330))
        defer { window.close() }
        try await settle(host)
        let scroll = try XCTUnwrap(findScroll(in: host))
        XCTAssertGreaterThan(scroll.contentView.bounds.minY, 100)
        XCTAssertLessThanOrEqual(scroll.documentView!.frame.height - scroll.contentView.bounds.maxY, 33)
        scroll.contentView.scroll(to: .zero)
        scroll.reflectScrolledClipView(scroll.contentView)
        try await settle(host)
        let readingOffset = scroll.contentView.bounds.minY

        var live = Section(id: historyCount, speaker: .remote(label: "S1"))
        live.segmentID = historyCount
        live.startOffsetSec = Double(historyCount) * 3.0
        live.endOffsetSec = Double(historyCount) * 3.0 + 1.0
        live.interimSource = "A new live caption begins"
        live.contentState = .open
        store.upsert(live)
        try await settle(host)
        XCTAssertEqual(scroll.contentView.bounds.minY, readingOffset, accuracy: 1)
        try save(host, name: "caption-history-reading")

        let bottom = max(0, scroll.documentView!.frame.height - scroll.contentView.bounds.height)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: bottom))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await settle(host)

        live.committedSource = ["A new live caption begins and continues."]
        live.interimSource = ""
        live.contentState = .sealed
        store.upsert(live)

        var next = Section(id: historyCount + 1, speaker: .remote(label: "S1"))
        next.segmentID = historyCount + 1
        next.startOffsetSec = Double(historyCount + 1) * 3.0
        next.endOffsetSec = Double(historyCount + 1) * 3.0 + 1.0
        next.interimSource = "The following sentence remains visible."
        next.contentState = .open
        store.upsert(next)
        try await settle(host)
        XCTAssertLessThanOrEqual(scroll.documentView!.frame.height - scroll.contentView.bounds.maxY, 33)
        try save(host, name: "caption-following")
    }

    func testMultiSentenceParagraphKeepsUntranslatedEnglishOutOfChineseSlotAndShrinksCleanly() async throws {
        let store = CaptionStore()
        var s0 = Section(id: 0, speaker: .remote(label: "S1"))
        s0.segmentID = 0
        s0.startOffsetSec = 0.0
        s0.endOffsetSec = 1.0
        s0.committedSource = ["The earlier sentence stays stable."]
        s0.committedTarget = "第一句保持稳定。"
        s0.targetText = "第一句保持稳定。"
        s0.contentState = .sealed
        s0.translationState = .done
        store.upsert(s0)

        var s1 = Section(id: 1, speaker: .remote(label: "S1"))
        s1.segmentID = 2
        s1.startOffsetSec = 1.5
        s1.endOffsetSec = 3.0
        s1.committedSource = [
            "Please notify everyone on the engineering team before the design review tomorrow afternoon."
        ]
        s1.contentState = .open
        s1.translationState = .pending
        store.upsert(s1)

        XCTAssertEqual(store.paragraphLayout.paragraphs.map(\.sectionIDs), [[0, 1]])
        let size = NSSize(width: 700, height: 420)
        let host = NSHostingView(rootView: CaptionsView(store: store, isListening: true))
        let window = makeWindow(host, size: size)
        defer { window.close() }
        try await settle(host)
        let scroll = try XCTUnwrap(findScroll(in: host))

        // Untranslated English in s1 must appear ONLY in the English block below s0's Chinese, never duplicated into the 25pt Chinese block.
        let zhObs = try observation("第一句保持稳定", in: host, languages: ["zh-Hans", "en-US"])
        let enMatches = try observations(in: host, languages: ["en-US"]).filter {
            $0.topCandidates(1).first?.string.contains("Please notify") == true
        }
        XCTAssertEqual(enMatches.count, 1, "Untranslated English must never be duplicated in the Chinese block")
        XCTAssertGreaterThan(zhObs.boundingBox.minY, enMatches[0].boundingBox.maxY)

        // Long draft then shorter final must shrink back to natural height.
        let longDraft = "请务必在明天下午的设计评审会议开始之前通知整个工程团队的所有相关成员，以便我们能够及时敲定最终发布检查清单并同步后续所有里程碑安排。"
        s1.pendingTarget = longDraft
        s1.targetText = longDraft
        s1.translationState = .translating
        store.upsert(s1)
        try await settle(host)
        let draftHeight = scroll.documentView!.frame.height

        s1.committedTarget = "请通知团队。"
        s1.pendingTarget = ""
        s1.targetText = "请通知团队。"
        s1.contentState = .sealed
        s1.translationState = .done
        store.upsert(s1)
        try await settle(host)
        let finalHeight = scroll.documentView!.frame.height
        try save(host, name: "grouped-caption-promotion")

        XCTAssertLessThan(finalHeight, draftHeight - 25)
        let freshFinalHeight = try await measureFreshCaptionsHeight(store: store, hideSourceEcho: false, size: size)
        XCTAssertEqual(finalHeight, freshFinalHeight, accuracy: 1)
    }

    func testEnglishOnlyModeAndTranslationFailureUseNaturalHeightWithoutBlankLines() async throws {
        // 1. English-only mode renders English in 25pt primary and shrinks cleanly when tentative tail contracts.
        let enStore = CaptionStore()
        var enSection = Section(id: 0, speaker: .remote(label: "S1"))
        enSection.startOffsetSec = 0.0
        enSection.endOffsetSec = 2.0
        enSection.committedSource = ["Short sentence."]
        enSection.interimSource = "This long tentative clause wraps onto several lines before disappearing on finalization to verify natural shrinking."
        enSection.contentState = .open
        enStore.upsert(enSection)

        let size = NSSize(width: 600, height: 400)
        let enHost = NSHostingView(rootView: CaptionsView(store: enStore, isListening: true, hideSourceEcho: true))
        let enWindow = makeWindow(enHost, size: size)
        defer { enWindow.close() }
        try await settle(enHost)
        let enScroll = try XCTUnwrap(findScroll(in: enHost))
        let expandedHeight = enScroll.documentView!.frame.height

        enSection.interimSource = ""
        enSection.contentState = .sealed
        enSection.translationState = .done
        enStore.upsert(enSection)
        try await settle(enHost)
        let contractedHeight = enScroll.documentView!.frame.height
        let freshEnHeight = try await measureFreshCaptionsHeight(store: enStore, hideSourceEcho: true, size: size)
        XCTAssertLessThan(contractedHeight, expandedHeight - 25)
        XCTAssertEqual(contractedHeight, freshEnHeight, accuracy: 1)

        // 2. Bilingual failed translation without target keeps English visible with failure header and no empty Chinese block.
        let failStore = CaptionStore()
        var failedSection = Section(id: 0, speaker: .remote(label: "S1"))
        failedSection.startOffsetSec = 0.0
        failedSection.endOffsetSec = 1.5
        failedSection.committedSource = ["Fallback source sentence remains readable."]
        failedSection.contentState = .sealed
        failedSection.translationState = .failed
        failStore.upsert(failedSection)

        let failHost = NSHostingView(rootView: CaptionsView(store: failStore, isListening: true, hideSourceEcho: false))
        let failWindow = makeWindow(failHost, size: size)
        defer { failWindow.close() }
        try await settle(failHost)
        XCTAssertNotNil(try observation("Fallback source sentence", in: failHost))
        let isChinese = Bundle.main.preferredLocalizations.first == "zh-Hans"
        XCTAssertNotNil(try observation(
            isChinese ? "翻译失败" : "Translation failed",
            in: failHost,
            languages: isChinese ? ["zh-Hans", "en-US"] : ["en-US"]
        ))
    }

    func testFloatingSubtitleShrinksCleanlyAndSkipsEmptyRowWhenEnglishHidden() async throws {
        let defaults = Phase2Fixture.defaults(self)
        let settings = EngineSettings(defaults: defaults)
        settings.translateToChinese = true
        settings.overlayShowEnglish = true
        let coordinator = CaptureCoordinator(
            speechVocabularySettings: SpeechVocabularySettings(defaults: defaults),
            engineSettings: settings,
            defaults: defaults
        )

        var s0 = Section(id: 0, speaker: .remote(label: "S1"))
        s0.startOffsetSec = 0.0
        s0.endOffsetSec = 2.0
        s0.committedSource = ["Please notify the engineering team before tomorrow's review."]
        let longDraft = "请务必在明天下午的设计评审会议开始之前通知整个工程团队的所有相关成员，以便我们能够及时敲定最终发布检查清单并同步后续所有里程碑安排。"
        s0.pendingTarget = longDraft
        s0.targetText = longDraft
        s0.translationState = .translating
        coordinator.store.upsert(s0)

        let size = NSSize(width: 680, height: 280)
        for layout in OverlayLayout.allCases {
            settings.overlayLayout = layout
            s0.committedTarget = ""
            s0.pendingTarget = longDraft
            s0.targetText = longDraft
            s0.contentState = .open
            s0.translationState = .translating
            coordinator.store.upsert(s0)

            let view = FloatingSubtitleView(
                coordinator: coordinator,
                settings: settings,
                onApplyWindowBehavior: {},
                onLockClickThrough: {},
                onReturnToMainWindow: {},
                onClose: {}
            )
            let host = NSHostingView(rootView: view)
            let window = makeWindow(host, size: size)
            defer { window.close() }
            try await settle(host)
            let scroll = try XCTUnwrap(findScroll(in: host))
            let draftHeight = scroll.documentView!.frame.height

            let shortFinal = "请在明天评审前通知团队。"
            s0.committedTarget = shortFinal
            s0.pendingTarget = ""
            s0.targetText = shortFinal
            s0.contentState = .sealed
            s0.translationState = .done
            coordinator.store.upsert(s0)
            try await settle(host)
            let finalHeight = scroll.documentView!.frame.height

            let freshHost = NSHostingView(rootView: FloatingSubtitleView(
                coordinator: coordinator,
                settings: settings,
                onApplyWindowBehavior: {},
                onLockClickThrough: {},
                onReturnToMainWindow: {},
                onClose: {}
            ))
            let freshWindow = makeWindow(freshHost, size: size)
            defer { freshWindow.close() }
            try await settle(freshHost)
            let freshHeight = try XCTUnwrap(findScroll(in: freshHost)).documentView!.frame.height

            XCTAssertLessThan(finalHeight, draftHeight - 15,
                              "FloatingSubtitleView (\(layout)) must shrink naturally when draft settles to shorter final")
            XCTAssertEqual(finalHeight, freshHeight, accuracy: 1,
                           "FloatingSubtitleView (\(layout)) transitioned height must match fresh natural height")
        }

        // When overlayShowEnglish is false and no Chinese exists yet, FloatingSubtitleView must not render an empty speaker-badge row.
        coordinator.store.clear()
        settings.overlayShowEnglish = false
        settings.overlayLayout = .stacked
        var pendingOnly = Section(id: 0, speaker: .remote(label: "S1"))
        pendingOnly.startOffsetSec = 0.0
        pendingOnly.endOffsetSec = 1.0
        pendingOnly.committedSource = ["Waiting for first Chinese tokens."]
        coordinator.store.upsert(pendingOnly)

        let hiddenEnHost = NSHostingView(rootView: FloatingSubtitleView(
            coordinator: coordinator,
            settings: settings,
            onApplyWindowBehavior: {},
            onLockClickThrough: {},
            onReturnToMainWindow: {},
            onClose: {}
        ))
        let hiddenEnWindow = makeWindow(hiddenEnHost, size: size)
        defer { hiddenEnWindow.close() }
        try await settle(hiddenEnHost)
        XCTAssertNil(findScroll(in: hiddenEnHost),
                     "Untranslated English-only paragraph with overlayShowEnglish=false should not mount a blank badge-only row")
    }

    func testReportedHistoryFragmentsFitInOneReadableParagraph() async throws {
        let sources = ["I'd now like", "to", "quote from", "A great liberal.",
                       "Democrats.", "A friend of Ted.", "Vladimir Lenin"]
        let targets = ["现在我想", "来", "引用", "一位伟大的自由派人士。", "民主党人。", "Ted 的一位朋友。", "弗拉基米尔·列宁。"]
        let lines = zip(sources, targets).enumerated().map { index, text in
            TranscriptLine(speaker: .remote, sourceText: text.0, targetText: text.1,
                           spokenAt: Date(timeIntervalSince1970: 24_780 + Double(index)),
                           orderIndex: index, sectionId: index)
        }
        let record = MeetingRecord(startedAt: .now, endedAt: .now, translateToChinese: true,
                                   lineCount: lines.count, status: .ended, lines: lines)
        let host = NSHostingView(rootView: HistoryDetailView(record: record))
        let window = makeWindow(host, size: NSSize(width: 700, height: 330))
        defer { window.close() }
        try await settle(host)
        let scroll = try XCTUnwrap(findScroll(in: host))
        XCTAssertLessThanOrEqual(scroll.documentView!.frame.height, scroll.contentView.bounds.height + 1)
        XCTAssertNotNil(try observation("I'd now like to quote from", in: host))
        XCTAssertNotNil(try observation("Vladimir Lenin", in: host))
        let time = CaptionsView.timeString(lines[0].spokenAt)
        XCTAssertEqual(try observations(in: host).filter { $0.topCandidates(1).first?.string.contains(time) == true }.count, 1)
        try save(host, name: "reported-history-paragraph")
    }

    func testLongHistoryScrollKeepsDocumentHeightAndReadingOffset() async throws {
        let source = "We can review the complete discussion after the meeting ends. "
        let target = "会议结束后，我们可以查看完整的讨论内容，核对原文和译文，并继续阅读下一段。"
        let lines = (0..<48).map { index in
            TranscriptLine(speaker: .remote,
                           sourceText: String(repeating: source, count: 1 + index % 5),
                           targetText: String(repeating: target, count: 1 + index % 7),
                           spokenAt: Date(timeIntervalSince1970: Double(index * 40)),
                           orderIndex: index, sectionId: index,
                           refinedSource: String(repeating: source, count: 1 + index % 3),
                           refinedTarget: String(repeating: target, count: 1 + index % 9))
        }
        let record = MeetingRecord(startedAt: .now, endedAt: .now, translateToChinese: true,
                                   lineCount: lines.count, status: .ended, lines: lines)
        let host = NSHostingView(rootView: HistoryDetailView(record: record))
        let window = makeWindow(host, size: NSSize(width: 620, height: 500))
        defer { window.close() }
        for width in [620.0, 1000.0] {
            window.setContentSize(NSSize(width: width, height: 500))
            for refined in [false, true] {
                host.rootView = HistoryDetailView(record: record, showRefined: refined)
                try await settle(host)
                let scroll = try XCTUnwrap(findScroll(in: host))
                scroll.contentView.scroll(to: .zero)
                scroll.reflectScrolledClipView(scroll.contentView)
                try await settle(host)
                let height = try XCTUnwrap(scroll.documentView).frame.height
                let bottom = height - scroll.contentView.bounds.height
                XCTAssertGreaterThan(bottom, 1000)
                for fraction in [0.1, 0.4, 0.8, 1.0, 0.7, 0.3, 0.0, 1.0, 0.0] {
                    let offset = bottom * fraction
                    scroll.contentView.scroll(to: NSPoint(x: 0, y: offset))
                    scroll.reflectScrolledClipView(scroll.contentView)
                    try await settle(host)
                    XCTAssertEqual(scroll.documentView!.frame.height, height, accuracy: 1,
                                   "Unchanged history reflowed during scrolling (width: \(width), refined: \(refined)).")
                    XCTAssertEqual(scroll.contentView.bounds.minY, offset, accuracy: 1,
                                   "The requested reading position moved after scrolling.")
                }
            }
        }
    }

    private func makeWindow<V: View>(_ host: NSHostingView<V>, size: NSSize) -> NSWindow {
        host.sizingOptions = []
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        return window
    }

    private func settle(_ view: NSView) async throws {
        for _ in 0..<4 {
            await Task.yield()
            view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func findScroll(in view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView { return scroll }
        return view.subviews.lazy.compactMap { self.findScroll(in: $0) }.first
    }

    private func measureFreshCaptionsHeight(store: CaptionStore, hideSourceEcho: Bool, size: NSSize) async throws -> CGFloat {
        let freshHost = NSHostingView(rootView: CaptionsView(store: store, isListening: true, hideSourceEcho: hideSourceEcho))
        let freshWindow = makeWindow(freshHost, size: size)
        defer { freshWindow.close() }
        try await settle(freshHost)
        return try XCTUnwrap(findScroll(in: freshHost)).documentView!.frame.height
    }

    private func observation(
        _ text: String,
        in view: NSView,
        languages: [String] = ["en-US"]
    ) throws -> VNRecognizedTextObservation {
        try XCTUnwrap(observations(in: view, languages: languages).first {
            $0.topCandidates(1).first?.string.contains(text) == true
        })
    }

    private func observations(in view: NSView, languages: [String] = ["en-US"]) throws -> [VNRecognizedTextObservation] {
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = languages
        try VNImageRequestHandler(cgImage: XCTUnwrap(bitmap.cgImage), options: [:]).perform([request])
        return try XCTUnwrap(request.results)
    }

    private func save(_ view: NSView, name: String) throws {
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let directory = root.appending(path: ".build/caption-stability", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: directory.appending(path: "\(name).png"))
    }
}
