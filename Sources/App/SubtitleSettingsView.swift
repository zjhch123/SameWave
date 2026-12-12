import AppKit
import SwiftUI

struct SubtitleSettingsView: View {
    @Bindable var settings: EngineSettings
    var isSessionLocked: Bool = false
    var canShowLiveAutoRefine: Bool = false
    let onToggleTranslateToChinese: (Bool) -> Void
    let onParagraphSettingsChanged: () -> Void
    let onModelRequirementChanged: () -> Void
    var onOverlaySettingsChanged: () -> Void = {}
    var onToggleLiveAutoRefine: (Bool) -> Void = { _ in }

    var body: some View {
        Form {
            SwiftUI.Section("Live Preview") {
                LiveSubtitlePreviewCard(settings: settings)
                    .listRowInsets(EdgeInsets(top: 10, leading: 10, bottom: 10, trailing: 10))
            }

            SwiftUI.Section("Floating Subtitle Appearance") {
                if settings.translateToChinese {
                    Picker("Layout", selection: $settings.overlayLayout) {
                        ForEach(OverlayLayout.allCases) { layout in
                            Text(layout.localizedLabel).tag(layout)
                        }
                    }
                    .pickerStyle(.segmented)
                }

                if settings.translateToChinese {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            Text("Chinese Font Size")
                            Spacer()
                            Text("\(Int(settings.overlayChineseFontSize)) pt")
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                        Slider(value: $settings.overlayChineseFontSize, in: 14...40, step: 1)
                    }
                }

                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text("English Font Size")
                        Spacer()
                        Text("\(Int(settings.overlayEnglishFontSize)) pt")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    Slider(value: $settings.overlayEnglishFontSize, in: 11...32, step: 1)
                }

                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text("Background Opacity")
                        Spacer()
                        Text("\(Int((settings.overlayOpacity * 100).rounded()))%")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    Slider(value: $settings.overlayOpacity, in: 0.0...1.0, step: 0.05)
                        .onChange(of: settings.overlayOpacity) { _, _ in onOverlaySettingsChanged() }
                }

                if settings.translateToChinese {
                    Toggle("Show English", isOn: $settings.overlayShowEnglish)
                        .toggleStyle(.switch)
                }

                Toggle("Show Speaker Labels", isOn: $settings.overlayShowSpeakerLabels)
                    .toggleStyle(.switch)

                Toggle("Show on All Spaces", isOn: $settings.overlayAllSpaces)
                    .toggleStyle(.switch)
                    .onChange(of: settings.overlayAllSpaces) { _, _ in onOverlaySettingsChanged() }

                Toggle(isOn: $settings.overlayHideFromScreenSharing) {
                    Text("Hide from Screen Sharing")
                    Text("Excludes the floating subtitle window from screen shares and screen recordings.")
                }
                .toggleStyle(.switch)
                .onChange(of: settings.overlayHideFromScreenSharing) { _, _ in onOverlaySettingsChanged() }
                .accessibilityIdentifier("settings.hideFromScreenSharing")
            }

            SwiftUI.Section("Translation") {
                Toggle(isOn: Binding(
                    get: { settings.translateToChinese },
                    set: { onToggleTranslateToChinese($0) }
                )) {
                    Text("Translate to Chinese")
                    Text("When off, SameWave shows English subtitles only and does not load Opus-MT or Hy-MT3.")
                }
                .toggleStyle(.switch)
                .disabled(isSessionLocked)

                if settings.translateToChinese {
                    Picker("Sentence-Final Mode", selection: $settings.finalTranslationMode) {
                        ForEach(FinalTranslationMode.allCases) { mode in
                            Text(mode.localizedLabel).tag(mode)
                        }
                    }
                }

                if canShowLiveAutoRefine {
                    Toggle(isOn: Binding(
                        get: { settings.liveRollingRefinementEnabled },
                        set: { onToggleLiveAutoRefine($0) }
                    )) {
                        Text("Live Auto-Refine")
                        Text("Automatically polishes completed paragraphs in the background while keeping originals intact.")
                    }
                    .toggleStyle(.switch)
                    .accessibilityIdentifier("settings.liveAutoRefine")
                }
            }

            SwiftUI.Section("Speaker Labels") {
                Toggle(isOn: $settings.speakerLabelsEnabled) {
                    Text("Identify Remote Speakers")
                    Text("Uses TitaNet on system audio to label remote speakers S1, S2, and so on. Your microphone is always labeled You.")
                }
                .toggleStyle(.switch)
                .onChange(of: settings.speakerLabelsEnabled) { _, _ in onModelRequirementChanged() }

                if settings.speakerLabelsEnabled {
                    Picker("Maximum Speakers", selection: $settings.maxSpeakers) {
                        Text("Unlimited").tag(0)
                        ForEach(2...10, id: \.self) { count in
                            Text("\(count)").tag(count)
                        }
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("New Speaker Threshold")
                            Spacer()
                            Text(String(format: "%.2f", settings.newSpeakerThreshold))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                        Slider(value: $settings.newSpeakerThreshold, in: 0.25...0.75, step: 0.05)
                        Text("Higher values split voices more easily; lower values merge similar voices.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            SwiftUI.Section("Paragraph Grouping") {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Paragraph Pause Threshold")
                        Spacer()
                        Text(String(format: "%.1fs", settings.paragraphPauseSeconds))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    Slider(value: $settings.paragraphPauseSeconds, in: 0.4...3.0, step: 0.1)
                        .onChange(of: settings.paragraphPauseSeconds) { _, _ in onParagraphSettingsChanged() }
                }

                Toggle(isOn: $settings.splitParagraphOnSpeakerChange) {
                    Text("Split on Speaker Change")
                    Text("Start a new paragraph whenever a different speaker takes a turn.")
                }
                .toggleStyle(.switch)
                .onChange(of: settings.splitParagraphOnSpeakerChange) { _, _ in onParagraphSettingsChanged() }
            }

            SwiftUI.Section("Speech Recognition Timing") {
                Toggle(isOn: $settings.smartTurnEnabled) {
                    Text("Prosodic Turn Detection (Smart Turn)")
                    Text("Closes finished sentences quickly (~0.4s) and holds mid-thought pauses up to 1.4s. Falls back to Minimum Silence when off.")
                }
                .toggleStyle(.switch)
                .onChange(of: settings.smartTurnEnabled) { _, _ in onModelRequirementChanged() }
                .accessibilityIdentifier("settings.smartTurn")

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("ASR Refresh Interval")
                        Spacer()
                        Text(String(format: "%.2fs", settings.asrDecodeIntervalSeconds))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    Slider(value: $settings.asrDecodeIntervalSeconds, in: 0.2...1.5, step: 0.05)
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Minimum Silence to Finalize")
                        Spacer()
                        Text(String(format: "%.2fs", settings.asrMinSilenceSeconds))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    Slider(value: $settings.asrMinSilenceSeconds, in: 0.2...1.5, step: 0.1)
                        .disabled(settings.smartTurnEnabled)
                }
            }

            SwiftUI.Section("Diagnostics") {
                Toggle(isOn: $settings.latencyEventLogEnabled) {
                    Text("Write Latency Event Log")
                    Text("Records per-stage ASR, diarization, and translation timing as JSONL for performance diagnostics.")
                }
                .toggleStyle(.switch)

                Button("Reveal Logs Folder") {
                    let dir = EngineSettings.defaultLogsDirectoryURL
                    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                    NSWorkspace.shared.activateFileViewerSelecting([dir])
                }
            }
        }
        .formStyle(.grouped)
    }
}

/// Interactive preview that mirrors `FloatingSubtitleView` live as appearance controls change.
private struct LiveSubtitlePreviewCard: View {
    let settings: EngineSettings

    private var sampleParagraphs: [(speaker: Speaker, sections: [Section], isPast: Bool)] {
        var s1 = Section(id: 0, speaker: .remote(label: "S1"))
        s1.committedSource = ["We verified the XPay rollout and Wallet metrics."]
        // Sample Simplified Chinese preview text (encoded as scalar escapes to keep source ASCII-clean).
        s1.committedTarget = "\u{6211}\u{4EEC}\u{5DF2}\u{9A8C}\u{8BC1} XPay \u{53D1}\u{5E03}\u{8BA1}\u{5212}\u{548C} Wallet \u{6307}\u{6807}\u{3002}"
        s1.targetText = s1.committedTarget
        s1.contentState = .sealed
        s1.translationState = .done

        var s2 = Section(id: 1, speaker: .mine)
        s2.committedSource = ["Sounds great, let's check Scorecard"]
        s2.interimSource = "before Friday."
        s2.committedTarget = "\u{592A}\u{597D}\u{4E86}\u{FF0C}\u{6211}\u{4EEC}\u{63A5}\u{4E0B}\u{6765}\u{67E5}\u{770B} Scorecard"
        s2.pendingTarget = "\u{FF0C}\u{5728}\u{5468}\u{4E94}\u{4E4B}\u{524D}\u{3002}"
        s2.targetText = s2.committedTarget + s2.pendingTarget
        s2.contentState = .open
        s2.translationState = .translating

        return [
            (.remote(label: "S1"), [s1], true),
            (.mine, [s2], false),
        ]
    }

    var body: some View {
        let previewScale: Double = 0.78
        let showEnglish = !settings.translateToChinese || settings.overlayShowEnglish
        ZStack {
            // Subtle wallpaper backdrop so opacity adjustments (0%–100%) are immediately visible.
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [
                            Color(red: 0.20, green: 0.34, blue: 0.56),
                            Color(red: 0.31, green: 0.25, blue: 0.46),
                            Color(red: 0.16, green: 0.38, blue: 0.44),
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )

            ZStack {
                FloatingGlassBackdrop(
                    opacity: settings.overlayOpacity,
                    cornerRadius: 12,
                    isLocked: false
                )
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(sampleParagraphs.enumerated()), id: \.offset) { _, item in
                        FloatingParagraphRow(
                            speaker: item.speaker,
                            sections: item.sections,
                            isPast: item.isPast,
                            translationEnabled: settings.translateToChinese,
                            showEnglish: showEnglish,
                            showSpeakerBadges: settings.overlayShowSpeakerLabels,
                            layout: settings.overlayLayout,
                            chineseFontSize: max(12, settings.overlayChineseFontSize * previewScale),
                            englishFontSize: max(10, settings.overlayEnglishFontSize * previewScale),
                            lowOpacityBackdrop: settings.overlayOpacity < 0.25
                        )
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
            }
            .padding(10)
        }
        .frame(maxWidth: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(SameWaveColors.borderSubtle, lineWidth: 1)
        )
    }
}
