import AppKit
import SwiftUI

/// Native dark-glass backdrop for the floating subtitle panel and its live preview.
struct FloatingGlassBackdrop: View {
    let opacity: Double
    var cornerRadius: CGFloat = 18
    var isLocked: Bool = false

    private var clampedOpacity: Double { min(1.0, max(0.0, opacity)) }
    private var showsSurface: Bool { clampedOpacity > 0.01 }

    var body: some View {
        ZStack {
            if showsSurface {
                FloatingVisualEffectView()
                    .opacity(min(1.0, clampedOpacity * 1.35))
                    .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))

                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [
                                Color(red: 0.082, green: 0.098, blue: 0.137).opacity(clampedOpacity * 0.94),
                                Color(red: 0.055, green: 0.067, blue: 0.098).opacity(clampedOpacity * 0.98),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )

                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            colors: [
                                Color.white.opacity((isLocked ? 0.14 : 0.26) * min(1.0, clampedOpacity * 1.4)),
                                Color.white.opacity((isLocked ? 0.05 : 0.10) * min(1.0, clampedOpacity * 1.4)),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 1
                    )
            }
        }
    }
}

private struct FloatingVisualEffectView: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .hudWindow
        view.blendingMode = .behindWindow
        view.state = .active
        view.appearance = NSAppearance(named: .darkAqua)
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {
        view.appearance = NSAppearance(named: .darkAqua)
    }
}

struct FloatingSubtitleView: View {
    let coordinator: CaptureCoordinator
    @Bindable var settings: EngineSettings
    let onApplyWindowBehavior: () -> Void
    let onLockClickThrough: () -> Void
    let onReturnToMainWindow: () -> Void
    let onClose: () -> Void
    var previewHoverChrome: Bool = false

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
        let preferRefined = coordinator.prefersRefinedInLiveDisplay
        let eligible = coordinator.store.paragraphLayout.paragraphs.compactMap { paragraph -> DisplayParagraph? in
            let sections = paragraph.sectionIDs.compactMap { coordinator.store.section(id: $0) }
            guard !sections.isEmpty else { return nil }
            guard SubtitleParagraphText.hasVisibleContent(
                sections: sections,
                showEnglish: effectiveShowEnglish,
                showChinese: translationEnabled,
                preferRefined: preferRefined
            ) else { return nil }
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

    private var showsChrome: Bool {
        !settings.overlayClickThrough && (previewHoverChrome || isHovering || showingAppearance || !coordinator.isRunning)
    }

    var body: some View {
        ZStack(alignment: .top) {
            FloatingGlassBackdrop(
                opacity: settings.overlayOpacity,
                cornerRadius: 18,
                isLocked: settings.overlayClickThrough
            )

            subtitleContent
                .padding(.horizontal, 22)
                .padding(.top, showsChrome ? 46 : (settings.overlayClickThrough ? 36 : 16))
                .padding(.bottom, 16)

            if settings.overlayClickThrough {
                HStack {
                    if coordinator.isRunning {
                        idleLiveIndicator
                    }
                    Spacer()
                    HStack(spacing: 5) {
                        Image(systemName: "lock.fill")
                            .font(.system(size: 9, weight: .semibold))
                        Text("Locked · ⌘⇧L")
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .foregroundStyle(Color.white.opacity(0.84))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(
                        Capsule()
                            .fill(Color.black.opacity(0.48))
                            .overlay(Capsule().strokeBorder(Color.white.opacity(0.18), lineWidth: 0.75))
                    )
                }
                .padding(.horizontal, 12)
                .padding(.top, 9)
            } else if showsChrome {
                topControlBar
                    .padding(.horizontal, 12)
                    .padding(.top, 10)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            } else if coordinator.isRunning {
                HStack {
                    idleLiveIndicator
                    Spacer()
                }
                .padding(.leading, 10)
                .padding(.top, 10)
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
                                .foregroundStyle(.white)
                                .padding(.horizontal, 11)
                                .padding(.vertical, 6)
                                .background(
                                    Capsule()
                                        .fill(Color(red: 0.14, green: 0.17, blue: 0.24).opacity(0.88))
                                        .overlay(
                                            Capsule().strokeBorder(Color.white.opacity(0.24), lineWidth: 1)
                                        )
                                )
                                .shadow(color: .black.opacity(0.35), radius: 8, y: 3)
                        }
                        .buttonStyle(.plain)
                        .padding(14)
                    }
                }
                .transition(.opacity.combined(with: .scale(scale: 0.94)))
            }
        }
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.16)) {
                isHovering = hovering
            }
        }
        .onChange(of: settings.overlayOpacity) { _, _ in
            onApplyWindowBehavior()
        }
    }

    private var idleLiveIndicator: some View {
        Circle()
            .fill(coordinator.isPaused ? Color(red: 0.980, green: 0.733, blue: 0.282) : Color(red: 0.96, green: 0.32, blue: 0.34))
            .frame(width: 6, height: 6)
            .shadow(color: (coordinator.isPaused ? Color.orange : Color.red).opacity(0.6), radius: 4)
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
                .foregroundStyle(Color.white.opacity(0.78))
                .shadow(color: .black.opacity(0.55), radius: 2, y: 1)
                .multilineTextAlignment(.center)
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 11) {
                    Spacer(minLength: 0)
                    ForEach(Array(paragraphs.enumerated()), id: \.element.id) { index, item in
                        FloatingParagraphRow(
                            speaker: item.paragraph.speaker,
                            sections: item.sections,
                            isPast: index < paragraphs.count - 1,
                            translationEnabled: translationEnabled,
                            showEnglish: effectiveShowEnglish,
                            showSpeakerBadges: settings.overlayShowSpeakerLabels,
                            preferRefined: coordinator.prefersRefinedInLiveDisplay,
                            layout: settings.overlayLayout,
                            chineseFontSize: settings.overlayChineseFontSize,
                            englishFontSize: settings.overlayEnglishFontSize,
                            lowOpacityBackdrop: settings.overlayOpacity < 0.25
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

    private var topControlBar: some View {
        HStack(spacing: 6) {
            // Left: live status + timer or source badge
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    if coordinator.isRunning {
                        idleLiveIndicator
                        TimelineView(.periodic(from: .now, by: 1)) { _ in
                            let seconds = max(0, Int(coordinator.elapsedSeconds))
                            Text(String(format: "%02d:%02d:%02d", seconds / 3_600,
                                        (seconds % 3_600) / 60, seconds % 60))
                                .font(.system(size: 11, weight: .medium, design: .monospaced))
                                .foregroundStyle(Color.white.opacity(0.88))
                        }
                        if coordinator.isPaused {
                            Text("Paused")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(Color(red: 0.980, green: 0.733, blue: 0.282))
                        }
                    } else {
                        Image(systemName: audioSourceSymbol)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Color.white.opacity(0.75))
                        Text(coordinator.audioSource.localizedLabel)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(Color.white.opacity(0.80))
                            .lineLimit(1)
                    }
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(
                    Capsule()
                        .fill(Color.black.opacity(0.42))
                        .overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 0.75))
                )
                .fixedSize()

                idleLiveIndicator
                    .padding(8)
                    .background(Circle().fill(Color.black.opacity(0.42)))
            }

            Spacer(minLength: 8)

            // Right: layout toggle + appearance + lock + session controls
            HStack(spacing: 4) {
                Menu {
                    Picker("Audio Source", selection: Binding(
                        get: { coordinator.audioSource },
                        set: { mode in Task { await coordinator.setAudioSource(mode) } }
                    )) {
                        ForEach(AudioSourceMode.allCases) { mode in
                            Text(mode.localizedLabel).tag(mode)
                        }
                    }
                } label: {
                    Image(systemName: audioSourceSymbol)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(0.90))
                        .frame(width: 24, height: 24)
                        .background(Circle().fill(Color.white.opacity(0.11)))
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .disabled(!coordinator.canSwitchAudioSource)
                .help(String(localized: "Audio Source: \(coordinator.audioSource.localizedLabel)"))
                .accessibilityLabel("Audio Source")
                .accessibilityValue(coordinator.audioSource.localizedLabel)
                .accessibilityIdentifier("floating.audioSource")

                if translationEnabled {
                    layoutTogglePill
                    barDivider
                }

                overlayIconButton("slider.horizontal.3", help: String(localized: "Subtitle Appearance")) {
                    showingAppearance.toggle()
                }
                .accessibilityIdentifier("floating.appearance")
                .popover(isPresented: $showingAppearance, arrowEdge: .bottom) {
                    FloatingAppearancePopover(
                        settings: settings,
                        translationEnabled: translationEnabled,
                        onApplyWindowBehavior: onApplyWindowBehavior
                    )
                }

                overlayIconButton("lock.fill", help: String(localized: "Lock Click-Through (⌘⇧L to Unlock)")) {
                    onLockClickThrough()
                }
                .accessibilityIdentifier("floating.lock")

                barDivider

                if coordinator.audioSource.includesMicrophone {
                    overlayIconButton(
                        coordinator.captionMyMic ? "mic.fill" : "mic.slash.fill",
                        help: coordinator.captionMyMic ? String(localized: "Mute Microphone") : String(localized: "Unmute Microphone"),
                        tint: coordinator.captionMyMic ? Color(red: 0.380, green: 0.714, blue: 1.0) : nil
                    ) {
                        Task { await coordinator.setCaptionMyMic(!coordinator.captionMyMic) }
                    }
                    .disabled(!coordinator.canSwitchAudioSource)
                    .accessibilityIdentifier("floating.microphoneMute")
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
                    .accessibilityIdentifier("floating.pauseResume")

                    overlayIconButton(
                        "stop.fill",
                        help: String(localized: "End Meeting"),
                        tint: Color(red: 1.0, green: 0.42, blue: 0.42)
                    ) {
                        Task { await coordinator.stop() }
                    }
                    .disabled(coordinator.isTransitioning)
                    .accessibilityIdentifier("floating.end")
                } else {
                    overlayIconButton(
                        "play.fill",
                        help: String(localized: "Start Meeting"),
                        prominent: true
                    ) {
                        Task { await coordinator.startGlobal() }
                    }
                    .disabled(coordinator.isTransitioning)
                    .accessibilityIdentifier("floating.start")
                }

                barDivider

                overlayIconButton("macwindow", help: String(localized: "Show Main Window")) {
                    onReturnToMainWindow()
                }
                .accessibilityIdentifier("floating.mainWindow")

                overlayIconButton("xmark", help: String(localized: "Close Floating Subtitles")) {
                    onClose()
                }
                .accessibilityIdentifier("floating.close")
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .background(
                Capsule()
                    .fill(Color.black.opacity(0.48))
                    .overlay(Capsule().strokeBorder(Color.white.opacity(0.16), lineWidth: 0.75))
            )
            .fixedSize(horizontal: true, vertical: false)
        }
    }

    private var audioSourceSymbol: String {
        switch coordinator.audioSource {
        case .system: "speaker.wave.2.fill"
        case .microphone: "mic.fill"
        case .both: "waveform.badge.mic"
        }
    }

    private var layoutTogglePill: some View {
        HStack(spacing: 2) {
            layoutSegmentButton(.stacked, systemName: "rectangle.grid.1x2", help: OverlayLayout.stacked.localizedLabel)
            layoutSegmentButton(.sideBySide, systemName: "rectangle.split.2x1", help: OverlayLayout.sideBySide.localizedLabel)
        }
        .padding(2)
        .background(Capsule().fill(Color.white.opacity(0.10)))
    }

    private func layoutSegmentButton(_ layout: OverlayLayout, systemName: String, help: String) -> some View {
        let active = settings.overlayLayout == layout
        return Button {
            settings.overlayLayout = layout
        } label: {
            Image(systemName: systemName)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(active ? Color.white : Color.white.opacity(0.55))
                .frame(width: 22, height: 20)
                .background(
                    Capsule().fill(active ? Color.white.opacity(0.22) : Color.clear)
                )
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
        .accessibilityIdentifier("floating.layout.\(layout.rawValue)")
    }

    private var barDivider: some View {
        Rectangle()
            .fill(Color.white.opacity(0.16))
            .frame(width: 1, height: 14)
            .padding(.horizontal, 2)
    }

    private func overlayIconButton(
        _ systemName: String,
        help: String,
        prominent: Bool = false,
        tint: Color? = nil,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(prominent ? Color.white : (tint ?? Color.white.opacity(0.90)))
                .frame(width: 24, height: 24)
                .background(
                    Circle().fill(
                        prominent
                            ? Color(red: 0.145, green: 0.529, blue: 0.980)
                            : Color.white.opacity(0.11)
                    )
                )
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
    }
}

struct FloatingAppearancePopover: View {
    @Bindable var settings: EngineSettings
    let translationEnabled: Bool
    let onApplyWindowBehavior: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("Floating Subtitles", systemImage: "captions.bubble.fill")
                    .font(.headline)
                Spacer()
            }

            if translationEnabled {
                Picker("Layout", selection: $settings.overlayLayout) {
                    ForEach(OverlayLayout.allCases) { layout in
                        Text(layout.localizedLabel).tag(layout)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }

            VStack(alignment: .leading, spacing: 10) {
                if translationEnabled {
                    sliderRow(
                        title: String(localized: "Chinese Font Size"),
                        valueText: "\(Int(settings.overlayChineseFontSize)) pt",
                        value: $settings.overlayChineseFontSize,
                        range: 14...40,
                        step: 1
                    )
                }

                sliderRow(
                    title: String(localized: "English Font Size"),
                    valueText: "\(Int(settings.overlayEnglishFontSize)) pt",
                    value: $settings.overlayEnglishFontSize,
                    range: 11...32,
                    step: 1
                )

                sliderRow(
                    title: String(localized: "Background Opacity"),
                    valueText: "\(Int((settings.overlayOpacity * 100).rounded()))%",
                    value: $settings.overlayOpacity,
                    range: 0.0...1.0,
                    step: 0.05
                )
                .onChange(of: settings.overlayOpacity) { _, _ in onApplyWindowBehavior() }
            }

            Divider()

            VStack(alignment: .leading, spacing: 10) {
                if translationEnabled {
                    toggleRow(title: String(localized: "Show English"), isOn: $settings.overlayShowEnglish)
                }

                toggleRow(title: String(localized: "Show Speaker Labels"), isOn: $settings.overlayShowSpeakerLabels)

                toggleRow(title: String(localized: "Show on All Spaces"), isOn: $settings.overlayAllSpaces)
                    .onChange(of: settings.overlayAllSpaces) { _, _ in onApplyWindowBehavior() }

                toggleRow(title: String(localized: "Hide from Screen Sharing"), isOn: $settings.overlayHideFromScreenSharing)
                    .onChange(of: settings.overlayHideFromScreenSharing) { _, _ in onApplyWindowBehavior() }
                    .accessibilityIdentifier("floating.hideFromScreenSharing")
            }
        }
        .padding(16)
        .frame(width: 292)
    }

    private func toggleRow(title: String, isOn: Binding<Bool>) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 12.5, weight: .medium))
            Spacer()
            Toggle(title, isOn: isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
        }
    }

    private func sliderRow(
        title: String,
        valueText: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        step: Double
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                    .font(.system(size: 12, weight: .medium))
                Spacer()
                Text(valueText)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            Slider(value: value, in: range, step: step)
                .controlSize(.small)
        }
    }
}

struct FloatingParagraphRow: View {
    let speaker: Speaker
    let sections: [Section]
    let isPast: Bool
    let translationEnabled: Bool
    let showEnglish: Bool
    let showSpeakerBadges: Bool
    var preferRefined: Bool = false
    let layout: OverlayLayout
    let chineseFontSize: Double
    let englishFontSize: Double
    var lowOpacityBackdrop: Bool = false

    private var englishAttributed: AttributedString {
        var result = AttributedString()
        var previous = ""
        let committedColor = translationEnabled
            ? Color(red: 0.780, green: 0.816, blue: 0.867)
            : Color(red: 0.976, green: 0.980, blue: 0.992)
        for section in sections {
            SubtitleParagraphText.appendEnglish(
                section: section,
                committedColor: committedColor,
                tentativeColor: committedColor.opacity(0.55),
                preferRefined: preferRefined,
                into: &result,
                previous: &previous
            )
        }
        return result
    }

    private var chineseAttributed: AttributedString {
        var result = AttributedString()
        var previous = ""
        let stableColor = Color(red: 0.980, green: 0.984, blue: 0.996)
        for section in sections {
            SubtitleParagraphText.appendChinese(
                section: section,
                stableColor: stableColor,
                unstableColor: stableColor.opacity(0.54),
                preferRefined: preferRefined,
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
                speakerPill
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
        .opacity(isPast ? 0.64 : 1.0)
        .transaction { $0.animation = nil }
    }

    private var speakerPill: some View {
        let tone = SameWaveColors.overlaySpeakerBadgeColor(for: speaker)
        let fontSize = max(10, min(13, (translationEnabled ? chineseFontSize : englishFontSize) * 0.48))
        return Text(speaker.displayLabel)
            .font(.system(size: fontSize, weight: .bold))
            .foregroundStyle(tone)
            .frame(minWidth: 34)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(tone.opacity(lowOpacityBackdrop ? 0.28 : 0.18))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(tone.opacity(0.45), lineWidth: 0.75)
                    )
            )
            .shadow(color: .black.opacity(lowOpacityBackdrop ? 0.65 : 0.2), radius: lowOpacityBackdrop ? 3 : 1, y: 1)
    }

    private var englishTextView: some View {
        Text(englishAttributed)
            .font(.system(
                size: englishFontSize,
                weight: translationEnabled ? .medium : .semibold
            ))
            .lineSpacing(3)
            .shadow(color: .black.opacity(lowOpacityBackdrop ? 0.85 : (translationEnabled ? 0.35 : 0.55)),
                    radius: lowOpacityBackdrop ? 3 : 1.5, y: 1)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var chineseTextView: some View {
        Text(chineseAttributed)
            .font(.system(size: chineseFontSize, weight: .semibold))
            .lineSpacing(4)
            .shadow(color: .black.opacity(lowOpacityBackdrop ? 0.90 : 0.55),
                    radius: lowOpacityBackdrop ? 4 : 2, y: 1)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

