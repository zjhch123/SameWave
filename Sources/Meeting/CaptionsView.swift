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

    // Apple design-system palette (mirrors the reference index.html tokens). Only the
    // tokens actually used across the app are kept.
    static let bg          = Color.white                                    // #ffffff
    static let surface     = Color(red: 0.961, green: 0.961, blue: 0.969)   // #f5f5f7
    static let fg          = Color(red: 0.114, green: 0.114, blue: 0.122)   // #1d1d1f
    static let muted       = Color(red: 0.431, green: 0.431, blue: 0.451)   // #6e6e73
    static let meta        = Color(red: 0.525, green: 0.525, blue: 0.545)   // #86868b
    static let borderSoft  = Color(red: 0.910, green: 0.910, blue: 0.929)   // #e8e8ed
    static let accent      = Color(red: 0.0,   green: 0.443, blue: 0.890)   // #0071e3
    static let danger      = Color(red: 0.863, green: 0.149, blue: 0.149)   // #dc2626

    /// Distinct accessible color for each speaker badge across stage, history, and floating panel.
    static func speakerColor(for speaker: Speaker) -> Color {
        switch speaker {
        case .mine:
            return accent
        case .remote(let label):
            guard let label, !label.isEmpty else { return meta }
            let digits = label.filter(\.isNumber)
            let number = Int(digits) ?? 1
            let palette: [Color] = [
                Color(red: 0.788, green: 0.478, blue: 0.0),    // amber
                Color(red: 0.055, green: 0.514, blue: 0.678),  // teal-blue
                Color(red: 0.212, green: 0.557, blue: 0.251),  // green
                Color(red: 0.745, green: 0.212, blue: 0.447),  // rose
                Color(red: 0.455, green: 0.302, blue: 0.725),  // purple
            ]
            return palette[(max(1, number) - 1) % palette.count]
        }
    }

    /// Brighter badge palette for dark translucent floating subtitle surfaces.
    static func overlaySpeakerBadgeColor(for speaker: Speaker) -> Color {
        switch speaker {
        case .mine:
            return Color(red: 0.349, green: 0.678, blue: 1.0)     // #59ADFF
        case .remote(let label):
            guard let label, !label.isEmpty else {
                return Color(red: 0.682, green: 0.718, blue: 0.769)
            }
            let digits = label.filter(\.isNumber)
            let number = Int(digits) ?? 1
            let palette: [Color] = [
                Color(red: 0.957, green: 0.706, blue: 0.251),  // #F4B440 amber
                Color(red: 0.498, green: 0.784, blue: 0.973),  // #7FC8F8 sky
                Color(red: 0.725, green: 0.886, blue: 0.549),  // #B9E28C green
                Color(red: 0.957, green: 0.624, blue: 0.737),  // #F49FBC pink
                Color(red: 0.765, green: 0.694, blue: 0.882),  // #C3B1E1 lavender
            ]
            return palette[(max(1, number) - 1) % palette.count]
        }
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
        ScrollView(.vertical, showsIndicators: true) {
            LazyVStack(alignment: .leading, spacing: 24) {
                ForEach(store.paragraphLayout.paragraphs) { paragraph in
                    CaptionParagraphRow(speaker: paragraph.speaker,
                                        sections: paragraph.sectionIDs.compactMap { store.section(id: $0) },
                                        hideSourceEcho: hideSourceEcho)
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
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: isListening ? "waveform" : "text.bubble")
                .font(.system(size: 34))
                .foregroundStyle(Self.meta.opacity(0.5))
            if isListening {
                Text(statusMessage.isEmpty ? String(localized: "Listening…") : statusMessage)
                    .font(.system(size: 15))
                    .foregroundStyle(Self.muted)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 40)
            } else {
                Text(String(localized: "Click Start below to begin live captions"))
                    .font(.system(size: 15))
                    .foregroundStyle(Self.muted)
                // Surface setup status / errors (permission, model download, capture
                // failure) so they're visible instead of silently dropped.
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

    private static func hasVisibleTarget(_ section: Section) -> Bool {
        !section.committedTarget.trimmed.isEmpty
            || !section.pendingTarget.trimmed.isEmpty
            || !section.targetText.trimmed.isEmpty
    }

    private var chineseAttributed: AttributedString {
        var result = AttributedString()
        var previous = ""
        for section in sections {
            SubtitleParagraphText.appendChinese(
                section: section,
                stableColor: CaptionsView.fg,
                unstableColor: CaptionsView.muted,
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
                into: &result,
                previous: &previous
            )
        }
        return result
    }

    var body: some View {
        let failed = sections.contains { $0.translationState == .failed }
        let failedWithoutTarget = sections.contains {
            $0.translationState == .failed && !Self.hasVisibleTarget($0)
        }
        let chinese = hideSourceEcho ? AttributedString() : chineseAttributed
        let english = englishAttributed
        let hasChinese = !chinese.characters.isEmpty
        let hasEnglish = !english.characters.isEmpty

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(speaker.displayLabel)
                    .font(.system(size: 13, weight: .semibold))
                    .tracking(0.5)
                    .foregroundStyle(CaptionsView.speakerColor(for: speaker))
                if let first = sections.first {
                    Text(CaptionsView.timeString(first.startedAt))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(CaptionsView.meta.opacity(0.7))
                }
                if failed {
                    Text(
                        failedWithoutTarget
                            ? String(localized: "Translation failed · Showing source text")
                            : String(localized: "Translation failed")
                    )
                    .font(.system(size: 11))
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
