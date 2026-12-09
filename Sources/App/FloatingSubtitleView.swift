import SwiftUI

struct FloatingSubtitleView: View {
    let coordinator: CaptureCoordinator
    @Bindable var settings: EngineSettings
    let onApplyWindowBehavior: () -> Void
    let onLockClickThrough: () -> Void
    let onReturnToMainWindow: () -> Void
    let onClose: () -> Void

    @State private var isHovering = false
    @State private var showingAppearance = false
    @State private var followsLatest = true
    @State private var isUserScrolling = false
    @State private var scrollPosition = ScrollPosition(edge: .bottom)

    private struct ScrollMetrics: Equatable {
        let contentHeight: CGFloat
        let visibleBottom: CGFloat
        var isNearBottom: Bool { contentHeight - visibleBottom <= 24 }
    }

    private static let retainedParagraphs = 8

    private struct DisplayParagraph: Identifiable {
        let paragraph: CaptionParagraph
        let sections: [Section]
        var id: Int { paragraph.id }
    }

    private var visibleParagraphs: [DisplayParagraph] {
        let eligible = coordinator.store.paragraphLayout.paragraphs.compactMap { paragraph -> DisplayParagraph? in
            let sections = paragraph.sectionIDs.compactMap { coordinator.store.section(id: $0) }
            guard !sections.isEmpty else { return nil }
            let hasEnglish = effectiveShowEnglish && sections.contains { !$0.sourceText.trimmed.isEmpty }
            let hasChinese = translationEnabled && sections.contains {
                !$0.committedTarget.trimmed.isEmpty
                    || !$0.pendingTarget.trimmed.isEmpty
                    || !$0.targetText.trimmed.isEmpty
            }
            guard hasEnglish || hasChinese else { return nil }
            return DisplayParagraph(paragraph: paragraph, sections: sections)
        }
        if eligible.count <= Self.retainedParagraphs { return eligible }
        return Array(eligible.suffix(Self.retainedParagraphs))
    }

    private var translationEnabled: Bool {
        coordinator.translateToChinese
    }

    private var effectiveShowEnglish: Bool {
        !translationEnabled || settings.overlayShowEnglish
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color(red: 0.078, green: 0.102, blue: 0.149).opacity(settings.overlayOpacity))
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .stroke(Color.white.opacity(settings.overlayClickThrough ? 0.08 : 0.16), lineWidth: 1)
                )

            subtitleContent
                .padding(.horizontal, 20)
                .padding(.top, 14)
                .padding(.bottom, 14)

            if settings.overlayClickThrough {
                Text("Locked · Unlock in menu bar or ⌘⇧L")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.55))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
            } else if isHovering || showingAppearance || !coordinator.isRunning {
                controlBar
                    .padding(10)
                    .transition(.opacity)
            }

            if !followsLatest && !visibleParagraphs.isEmpty && !settings.overlayClickThrough {
                VStack {
                    Spacer()
                    HStack {
                        Spacer()
                        Button {
                            followsLatest = true
                            scrollPosition.scrollTo(edge: .bottom)
                        } label: {
                            Label("Latest", systemImage: "arrow.down")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(Color(red: 0.078, green: 0.102, blue: 0.149))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(Capsule().fill(Color(red: 0.957, green: 0.706, blue: 0.251)))
                        }
                        .buttonStyle(.plain)
                        .padding(12)
                    }
                }
            }
        }
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.15)) {
                isHovering = hovering
            }
        }
    }

    @ViewBuilder
    private var subtitleContent: some View {
        let paragraphs = visibleParagraphs
        if paragraphs.isEmpty {
            VStack(spacing: 6) {
                Spacer(minLength: 0)
                Text(
                    coordinator.isRunning
                        ? (coordinator.statusMessage.isEmpty ? String(localized: "Listening…") : coordinator.statusMessage)
                        : String(localized: "Start a meeting to see live subtitles. Drag anywhere to move.")
                )
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(Color.white.opacity(0.75))
                .multilineTextAlignment(.center)
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 10) {
                    Spacer(minLength: 0)
                    ForEach(Array(paragraphs.enumerated()), id: \.element.id) { index, item in
                        FloatingParagraphRow(
                            speaker: item.paragraph.speaker,
                            sections: item.sections,
                            isPast: index < paragraphs.count - 1,
                            translationEnabled: translationEnabled,
                            showEnglish: effectiveShowEnglish,
                            showSpeakerBadges: settings.speakerLabelsEnabled || item.paragraph.speaker.isMine,
                            layout: settings.overlayLayout,
                            chineseFontSize: settings.overlayChineseFontSize,
                            englishFontSize: settings.overlayEnglishFontSize
                        )
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollPosition($scrollPosition)
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .onScrollPhaseChange { _, phase in
                isUserScrolling = phase == .tracking || phase == .interacting || phase == .decelerating
            }
            .onScrollGeometryChange(for: ScrollMetrics.self) { geo in
                ScrollMetrics(
                    contentHeight: geo.contentSize.height,
                    visibleBottom: geo.visibleRect.maxY
                )
            } action: { old, new in
                if isUserScrolling {
                    followsLatest = new.isNearBottom
                } else if old.contentHeight != new.contentHeight && followsLatest {
                    scrollPosition.scrollTo(edge: .bottom)
                }
            }
        }
    }

    private var controlBar: some View {
        HStack(spacing: 6) {
            if coordinator.audioSource.includesMicrophone {
                overlayIconButton(
                    coordinator.captionMyMic ? "mic.fill" : "mic.slash.fill",
                    help: coordinator.captionMyMic ? String(localized: "Mute Microphone") : String(localized: "Unmute Microphone"),
                    highlighted: coordinator.captionMyMic
                ) {
                    Task { await coordinator.setCaptionMyMic(!coordinator.captionMyMic) }
                }
                .disabled(coordinator.isTransitioning)
            }

            if coordinator.isRunning {
                overlayIconButton(
                    coordinator.isPaused ? "play.fill" : "pause.fill",
                    help: coordinator.isPaused ? String(localized: "Resume") : String(localized: "Pause")
                ) {
                    Task {
                        if coordinator.isPaused { await coordinator.resume() }
                        else { await coordinator.pause() }
                    }
                }
                .disabled(!coordinator.sessionState.acceptsCaptureControls)

                overlayIconButton("stop.fill", help: String(localized: "End Meeting")) {
                    Task { await coordinator.stop() }
                }
                .disabled(coordinator.isTransitioning)
            } else {
                overlayIconButton("play.fill", help: String(localized: "Start Meeting"), highlighted: true) {
                    Task { await coordinator.startGlobal() }
                }
                .disabled(coordinator.isTransitioning)
            }

            overlayIconButton("textformat.size", help: String(localized: "Subtitle Appearance")) {
                showingAppearance.toggle()
            }
            .popover(isPresented: $showingAppearance, arrowEdge: .bottom) {
                appearancePopover
            }

            overlayIconButton("lock.fill", help: String(localized: "Lock Click-Through (⌘⇧L to Unlock)")) {
                onLockClickThrough()
            }

            overlayIconButton("macwindow", help: String(localized: "Show Main Window")) {
                onReturnToMainWindow()
            }

            overlayIconButton("xmark", help: String(localized: "Close Floating Subtitles")) {
                onClose()
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(Capsule().fill(Color.black.opacity(0.45)))
    }

    private func overlayIconButton(
        _ systemName: String,
        help: String,
        highlighted: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(highlighted ? Color(red: 0.078, green: 0.102, blue: 0.149) : Color.white)
                .frame(width: 26, height: 26)
                .background(
                    Circle().fill(
                        highlighted
                            ? Color(red: 0.957, green: 0.706, blue: 0.251)
                            : Color.white.opacity(0.14)
                    )
                )
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
    }

    private var appearancePopover: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Floating Subtitles")
                .font(.headline)

            Picker("Layout", selection: $settings.overlayLayout) {
                ForEach(OverlayLayout.allCases) { layout in
                    Text(layout.localizedLabel).tag(layout)
                }
            }
            .pickerStyle(.segmented)

            Toggle("Show English", isOn: $settings.overlayShowEnglish)
                .disabled(!translationEnabled)

            Toggle("Show on All Spaces", isOn: $settings.overlayAllSpaces)
                .onChange(of: settings.overlayAllSpaces) { _, _ in onApplyWindowBehavior() }

            if translationEnabled {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Chinese Font Size")
                        Spacer()
                        Text("\(Int(settings.overlayChineseFontSize)) pt").monospacedDigit()
                    }
                    Slider(value: $settings.overlayChineseFontSize, in: 14...40, step: 1)
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("English Font Size")
                    Spacer()
                    Text("\(Int(settings.overlayEnglishFontSize)) pt").monospacedDigit()
                }
                Slider(value: $settings.overlayEnglishFontSize, in: 11...32, step: 1)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Background Opacity")
                    Spacer()
                    Text("\(Int((settings.overlayOpacity * 100).rounded()))%").monospacedDigit()
                }
                Slider(value: $settings.overlayOpacity, in: 0.25...0.95, step: 0.05)
            }
        }
        .padding(16)
        .frame(width: 280)
    }
}

struct FloatingParagraphRow: View {
    let speaker: Speaker
    let sections: [Section]
    let isPast: Bool
    let translationEnabled: Bool
    let showEnglish: Bool
    let showSpeakerBadges: Bool
    let layout: OverlayLayout
    let chineseFontSize: Double
    let englishFontSize: Double

    private var englishAttributed: AttributedString {
        var result = AttributedString()
        var previous = ""
        let committedColor = translationEnabled
            ? Color(red: 0.682, green: 0.718, blue: 0.769)
            : Color(red: 0.961, green: 0.969, blue: 0.980)
        for section in sections {
            SubtitleParagraphText.appendEnglish(
                section: section,
                committedColor: committedColor,
                tentativeColor: committedColor.opacity(0.55),
                into: &result,
                previous: &previous
            )
        }
        return result
    }

    private var chineseAttributed: AttributedString {
        var result = AttributedString()
        var previous = ""
        let stableColor = Color(red: 0.961, green: 0.969, blue: 0.980)
        for section in sections {
            SubtitleParagraphText.appendChinese(
                section: section,
                stableColor: stableColor,
                unstableColor: stableColor.opacity(0.52),
                into: &result,
                previous: &previous
            )
        }
        return result
    }

    private var hasChinese: Bool {
        translationEnabled && !chineseAttributed.characters.isEmpty
    }

    private var hasEnglish: Bool {
        showEnglish && !englishAttributed.characters.isEmpty
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            if showSpeakerBadges {
                Text(speaker.displayLabel)
                    .font(.system(size: max(10, (translationEnabled ? chineseFontSize : englishFontSize) * 0.5), weight: .bold))
                    .foregroundStyle(Color(red: 0.078, green: 0.102, blue: 0.149))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(CaptionsView.overlaySpeakerBadgeColor(for: speaker))
                    )
                    .padding(.top, 3)
            }

            if layout == .sideBySide && translationEnabled && showEnglish {
                HStack(alignment: .top, spacing: 18) {
                    Group {
                        if hasEnglish {
                            englishTextView
                        } else {
                            Color.clear.frame(height: 0)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    Group {
                        if hasChinese {
                            chineseTextView
                        } else {
                            Color.clear.frame(height: 0)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                VStack(alignment: .leading, spacing: 3) {
                    if hasEnglish {
                        englishTextView
                    }
                    if hasChinese {
                        chineseTextView
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .opacity(isPast ? 0.62 : 1.0)
        .transaction { $0.animation = nil }
    }

    private var englishTextView: some View {
        Text(englishAttributed)
            .font(.system(
                size: englishFontSize,
                weight: translationEnabled ? .medium : .semibold
            ))
            .lineSpacing(3)
            .shadow(color: .black.opacity(translationEnabled ? 0.25 : 0.45), radius: 1.5, y: 1)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var chineseTextView: some View {
        Text(chineseAttributed)
            .font(.system(size: chineseFontSize, weight: .semibold))
            .lineSpacing(4)
            .shadow(color: .black.opacity(0.45), radius: 2, y: 1)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}
