import AppKit
import SwiftUI

struct HistoryTranscriptView: NSViewRepresentable {
    let text: NSAttributedString
    var activeMatchRange: NSRange? = nil
    var searchScrollToken: Int = 0

    func makeNSView(context: Context) -> HistoryTextScrollView {
        let view = HistoryTextScrollView()
        view.setText(text)
        if let activeMatchRange {
            view.scrollToRange(activeMatchRange, token: searchScrollToken)
        }
        return view
    }

    func updateNSView(_ view: HistoryTextScrollView, context: Context) {
        view.setText(text)
        if let activeMatchRange {
            view.scrollToRange(activeMatchRange, token: searchScrollToken)
        }
    }
}

final class HistoryTextScrollView: NSScrollView {
    let transcriptTextView: NSTextView
    private let storage = NSTextStorage()
    private let textLayout = NSLayoutManager()
    private let container = NSTextContainer(containerSize: .zero)
    private var textChanged = true
    private var measuredWidth: CGFloat = -1
    private var textHeight: CGFloat = 0
    private var lastInputText: NSAttributedString?
    private var lastScrolledRange: NSRange?
    private var lastScrollToken: Int = -1
    private var pendingScrollRange: NSRange?

    init() {
        storage.addLayoutManager(textLayout)
        textLayout.addTextContainer(container)
        textLayout.allowsNonContiguousLayout = false
        container.widthTracksTextView = false
        container.heightTracksTextView = false
        container.lineFragmentPadding = 0
        transcriptTextView = NSTextView(frame: .zero, textContainer: container)
        super.init(frame: .zero)
        automaticallyAdjustsContentInsets = false
        contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)
        borderType = .noBorder
        hasVerticalScroller = true
        autohidesScrollers = true
        backgroundColor = SameWaveColors.canvasNS
        transcriptTextView.isEditable = false
        transcriptTextView.isSelectable = true
        transcriptTextView.isRichText = true
        transcriptTextView.isHorizontallyResizable = false
        transcriptTextView.isVerticallyResizable = false
        transcriptTextView.drawsBackground = false
        transcriptTextView.usesFontPanel = false
        transcriptTextView.allowsUndo = false
        documentView = transcriptTextView
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        backgroundColor = SameWaveColors.canvasNS
        transcriptTextView.needsDisplay = true
    }

    required init?(coder: NSCoder) {
        fatalError("HistoryTextScrollView requires programmatic initialization")
    }

    func setText(_ text: NSAttributedString) {
        if let lastInputText, lastInputText.isEqual(to: text) {
            return
        }
        guard !storage.isEqual(to: text) else {
            lastInputText = text.copy() as? NSAttributedString
            return
        }
        let plainTextChanged = storage.string != text.string
        lastInputText = text.copy() as? NSAttributedString
        storage.setAttributedString(text)
        textChanged = true
        if plainTextChanged {
            lastScrolledRange = nil
            contentView.scroll(to: .zero)
            reflectScrolledClipView(contentView)
        }
        needsLayout = true
    }

    func scrollToRange(_ range: NSRange, token: Int) {
        guard NSMaxRange(range) <= storage.length else { return }
        guard range != lastScrolledRange || token != lastScrollToken else { return }
        lastScrolledRange = range
        lastScrollToken = token
        pendingScrollRange = range
        if !textChanged && measuredWidth > 0 {
            performPendingScroll()
        } else {
            needsLayout = true
        }
    }

    private func performPendingScroll() {
        guard let range = pendingScrollRange, NSMaxRange(range) <= storage.length else {
            pendingScrollRange = nil
            return
        }
        pendingScrollRange = nil
        let glyphRange = textLayout.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        var rect = textLayout.boundingRect(forGlyphRange: glyphRange, in: container)
        rect.origin.x += transcriptTextView.textContainerOrigin.x
        rect.origin.y += transcriptTextView.textContainerOrigin.y
        let viewport = contentSize
        let targetY = max(0, min(rect.midY - viewport.height * 0.35, max(0, transcriptTextView.frame.height - viewport.height)))
        contentView.scroll(to: NSPoint(x: 0, y: targetY))
        reflectScrolledClipView(contentView)
    }

    private static let verticalInset: CGFloat = 36
    // Reserve space past the last transcript line so it always scrolls cleanly above EndedMeetingDock.
    private static let dockBottomClearance: CGFloat = 96

    override func layout() {
        super.layout()
        let viewport = contentSize
        guard viewport.width > 0 else { return }
        let origin = contentView.bounds.origin
        if textChanged || measuredWidth != viewport.width {
            let inset = max(40, (viewport.width - 800) / 2)
            transcriptTextView.textContainerInset = NSSize(width: inset, height: Self.verticalInset)
            container.containerSize = NSSize(width: max(1, viewport.width - inset * 2),
                                             height: .greatestFiniteMagnitude)
            textLayout.ensureLayout(for: container)
            textHeight = ceil(textLayout.usedRect(for: container).height)
            measuredWidth = viewport.width
            textChanged = false
        }
        let contentHeight = textHeight + Self.verticalInset + Self.dockBottomClearance
        let size = NSSize(width: viewport.width, height: max(viewport.height, contentHeight))
        if transcriptTextView.frame.size != size {
            transcriptTextView.setFrameSize(size)
            contentView.scroll(to: NSPoint(x: 0, y: min(origin.y, max(0, size.height - viewport.height))))
            reflectScrolledClipView(contentView)
        }
        if pendingScrollRange != nil {
            performPendingScroll()
        }
    }
}

extension HistoryTranscript {
    @MainActor
    func attributedText(hideSourceEcho: Bool) -> NSAttributedString {
        let result = NSMutableAttributedString(string: "")
        let foreground = SameWaveColors.primaryTextNS
        let muted = SameWaveColors.secondaryTextNS
        let meta = SameWaveColors.tertiaryTextNS
        let headerStyle = paragraphStyle(lineSpacing: 0, after: 6)
        let primaryStyle = paragraphStyle(lineSpacing: 4, after: 6)
        let primaryEndStyle = paragraphStyle(lineSpacing: 4, after: 24)
        let primaryLastStyle = paragraphStyle(lineSpacing: 4, after: 0)
        let sourceStyle = paragraphStyle(lineSpacing: 2, after: 24)
        let sourceLastStyle = paragraphStyle(lineSpacing: 2, after: 0)
        for (index, paragraph) in paragraphs.enumerated() {
            let sections = displayedSections(in: paragraph)
            let first = sections[0]
            let last = index == paragraphs.count - 1
            let source = TranscriptText.join(sections.map(\.sourceText))
            let primary = TranscriptText.join(sections.map { section in
                let target = section.targetText.trimmed
                return hideSourceEcho || target.isEmpty ? section.sourceText : target
            })
            let showsSource = !hideSourceEcho && !source.isEmpty && source != primary
            let speaker = paragraph.speaker.displayLabel
            let speakerTone = SameWaveColors.speakerNSColor(for: paragraph.speaker)
            result.append(NSAttributedString(string: speaker + "  ", attributes: [
                .font: NSFont.systemFont(ofSize: 12.5, weight: .semibold), .kern: 0.4,
                .foregroundColor: speakerTone,
                .paragraphStyle: headerStyle
            ]))
            result.append(NSAttributedString(string: CaptionsView.timeString(first.startedAt) + "\n", attributes: [
                .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular),
                .foregroundColor: meta, .paragraphStyle: headerStyle
            ]))
            result.append(NSAttributedString(string: primary + (showsSource || !last ? "\n" : ""), attributes: [
                .font: NSFont.systemFont(ofSize: 25, weight: .medium), .kern: -0.2,
                .foregroundColor: foreground,
                .paragraphStyle: showsSource ? primaryStyle : (last ? primaryLastStyle : primaryEndStyle)
            ]))
            if showsSource {
                result.append(NSAttributedString(string: source + (last ? "" : "\n"), attributes: [
                    .font: NSFont.systemFont(ofSize: 14), .foregroundColor: muted,
                    .paragraphStyle: last ? sourceLastStyle : sourceStyle
                ]))
            }
        }
        return result
    }

    private func paragraphStyle(lineSpacing: CGFloat, after spacing: CGFloat) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = lineSpacing
        style.paragraphSpacing = spacing
        return style
    }
}
