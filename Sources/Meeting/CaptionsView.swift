import SwiftUI

/// Renders chronological speaker paragraphs with dedicated translation and source blocks.
struct CaptionsView: View {
    let store: CaptionStore
    var isListening = false
    /// A status / error line (permission prompt, model download, capture failure) shown
    /// in the empty state. MeetingStage also keeps it visible above populated captions.
    var statusMessage: String = ""
    /// True in English-only mode (`translateToChinese == false`): renders English directly
    /// as the single 25pt primary text block with no Chinese block or duplicate source echo.
    var hideSourceEcho: Bool = false
    /// True when Live Auto-Refine polished text should be preferred for completed sections.
    var preferRefined: Bool = false

    // Adaptive macOS 26 Light & Dark tokens delegated to SameWaveColors.
    static let bg          = SameWaveColors.canvas
    static let surface     = SameWaveColors.sidebarSurface
    static let fg          = SameWaveColors.primaryText
    static let muted       = SameWaveColors.secondaryText
    static let meta        = SameWaveColors.tertiaryText
    static let borderSoft  = SameWaveColors.borderSubtle
    static let accent      = SameWaveColors.accent
    static let danger      = SameWaveColors.danger

    /// Distinct accessible color for each speaker badge across stage, history, and floating panel.
    static func speakerColor(for speaker: Speaker) -> Color {
        SameWaveColors.speakerColor(for: speaker)
    }

    /// Brighter badge palette for dark translucent floating subtitle surfaces.
    static func overlaySpeakerBadgeColor(for speaker: Speaker) -> Color {
        SameWaveColors.overlaySpeakerBadgeColor(for: speaker)
    }

    /// HH:mm formatter for the per-line spoken time.
    static func timeString(_ date: Date) -> String { DateFormat.clock.string(from: date) }

    @State private var followsLatestCaption = true
    @State private var isUserScrolling = false
    @State private var pendingFollow = true
    @State private var scrollPosition = ScrollPosition(edge: .bottom)

    private struct ScrollMetrics: Equatable {
        let contentHeight: CGFloat
        let viewportHeight: CGFloat
        let visibleBottom: CGFloat
        var isNearBottom: Bool { contentHeight - visibleBottom <= 32 }
    }

    var body: some View {
        // Empty stage → a truly centered placeholder (not pinned inside the scroll
        // view, which the dock's safe-area inset would otherwise push off-center).
        if store.sections.isEmpty {
            emptyState
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Self.bg)
        } else {
            transcriptScroll
        }
    }

    private var transcriptScroll: some View {
        ZStack(alignment: .bottomTrailing) {
            ScrollView(.vertical, showsIndicators: true) {
                LazyVStack(alignment: .leading, spacing: 24) {
                    ForEach(store.paragraphLayout.paragraphs) { paragraph in
                        let sections = paragraph.sectionIDs.compactMap { store.section(id: $0) }
                        if SubtitleParagraphText.hasVisibleContent(
                            sections: sections,
                            showEnglish: true,
                            showChinese: !hideSourceEcho,
                            preferRefined: preferRefined
                        ) {
                            CaptionParagraphRow(speaker: paragraph.speaker,
                                                sections: sections,
                                                hideSourceEcho: hideSourceEcho,
                                                preferRefined: preferRefined)
                        }
                    }
                }
                .frame(maxWidth: 800)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 40)
                .padding(.top, 24)
                .padding(.bottom, 16)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Self.bg)
            .scrollPosition($scrollPosition)
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .onScrollPhaseChange { _, phase in
                isUserScrolling = phase == .tracking || phase == .interacting || phase == .decelerating
                if isUserScrolling { pendingFollow = false }
            }
            .onScrollGeometryChange(for: ScrollMetrics.self) { geometry in
                ScrollMetrics(contentHeight: geometry.contentSize.height,
                              viewportHeight: geometry.containerSize.height,
                              visibleBottom: geometry.visibleRect.maxY)
            } action: { old, new in
                if isUserScrolling {
                    followsLatestCaption = new.isNearBottom
                } else if old.contentHeight != new.contentHeight || old.viewportHeight != new.viewportHeight {
                    if followsLatestCaption {
                        pendingFollow = true
                        scrollPosition.scrollTo(edge: .bottom)
                    }
                } else if pendingFollow {
                    if new.isNearBottom { pendingFollow = false }
                    else { scrollPosition.scrollTo(edge: .bottom) }
                } else {
                    followsLatestCaption = new.isNearBottom
                }
            }

            if !followsLatestCaption && !store.sections.isEmpty {
                Button {
                    followsLatestCaption = true
                    pendingFollow = true
                    scrollPosition.scrollTo(edge: .bottom)
                } label: {
                    Label("Jump to Latest", systemImage: "arrow.down")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Self.fg)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(.regularMaterial, in: Capsule())
                        .overlay(
                            Capsule().strokeBorder(SameWaveColors.borderStrong, lineWidth: 1)
                        )
                        .shadow(color: SameWaveColors.dockShadow, radius: 10, y: 4)
                }
                .buttonStyle(.plain)
                .padding(.trailing, 24)
                .padding(.bottom, 12)
                .transition(.opacity.combined(with: .scale(scale: 0.94)))
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 14) {
            ZStack {
                Circle()
                    .fill(isListening ? Self.accent.opacity(0.11) : SameWaveColors.subtlePillFill)
                    .frame(width: 60, height: 60)
                Image(systemName: isListening ? "waveform" : "captions.bubble")
                    .font(.system(size: 24, weight: .medium))
                    .foregroundStyle(isListening ? Self.accent : Self.meta)
            }
            if isListening {
                Text(statusMessage.isEmpty ? String(localized: "Listening…") : statusMessage)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(Self.muted)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 40)
            } else {
                Text(String(localized: "Click Start below to begin live captions"))
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(Self.muted)
                if !statusMessage.isEmpty {
                    Text(statusMessage)
                        .font(.system(size: 12))
                        .foregroundStyle(Self.meta)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 40)
                }
            }
        }
    }

}

struct CaptionParagraphRow: View {
    let speaker: Speaker
    let sections: [Section]
    let hideSourceEcho: Bool
    var preferRefined: Bool = false

    static func isUnrecoveredFailure(_ section: Section, preferRefined: Bool) -> Bool {
        guard section.translationState == .failed else { return false }
        if preferRefined, section.contentState == .sealed, let refinedTarget = section.refinedTarget {
            let hasTarget = !TranscriptText.singleLine(refinedTarget).isEmpty
            let clearedFiller = TranscriptText.singleLine(section.refinedSource ?? "").isEmpty
            if hasTarget || clearedFiller {
                return false
            }
        }
        return true
    }

    private var chineseAttributed: AttributedString {
        var result = AttributedString()
        var previous = ""
        for section in sections {
            SubtitleParagraphText.appendChinese(
                section: section,
                stableColor: CaptionsView.fg,
                unstableColor: CaptionsView.muted,
                preferRefined: preferRefined,
                into: &result,
                previous: &previous
            )
        }
        return result
    }

    private var englishAttributed: AttributedString {
        var result = AttributedString()
        var previous = ""
        let committedColor = hideSourceEcho ? CaptionsView.fg : CaptionsView.muted
        let tentativeColor = hideSourceEcho ? CaptionsView.muted : CaptionsView.meta.opacity(0.75)
        for section in sections {
            SubtitleParagraphText.appendEnglish(
                section: section,
                committedColor: committedColor,
                tentativeColor: tentativeColor,
                preferRefined: preferRefined,
                into: &result,
                previous: &previous
            )
        }
        return result
    }

    var body: some View {
        let failed = sections.contains { Self.isUnrecoveredFailure($0, preferRefined: preferRefined) }
        let failedWithoutTarget = sections.contains {
            Self.isUnrecoveredFailure($0, preferRefined: preferRefined)
                && !SubtitleParagraphText.hasVisibleChinese(section: $0, preferRefined: preferRefined)
        }
        let chinese = hideSourceEcho ? AttributedString() : chineseAttributed
        let english = englishAttributed
        let hasChinese = !chinese.characters.isEmpty
        let hasEnglish = !english.characters.isEmpty

        if hasChinese || hasEnglish || failed {
        let tone = CaptionsView.speakerColor(for: speaker)
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(speaker.displayLabel)
                    .font(.system(size: 11.5, weight: .semibold))
                    .tracking(0.3)
                    .foregroundStyle(tone)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(tone.opacity(0.12))
                    )
                if let first = sections.first {
                    Text(CaptionsView.timeString(first.startedAt))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(CaptionsView.meta)
                }
                if failed {
                    Text(
                        failedWithoutTarget
                            ? String(localized: "Translation failed · Showing source text")
                            : String(localized: "Translation failed")
                    )
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(CaptionsView.danger)
                }
            }

            if hideSourceEcho {
                if hasEnglish {
                    Text(english)
                        .font(.system(size: 25, weight: .medium))
                        .tracking(-0.2)
                        .lineSpacing(4)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                if hasChinese {
                    Text(chinese)
                        .font(.system(size: 25, weight: .medium))
                        .tracking(-0.2)
                        .lineSpacing(4)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                if hasEnglish {
                    Text(english)
                        .font(.system(size: 14))
                        .lineSpacing(2)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .transaction { $0.animation = nil }
        }
    }
}
