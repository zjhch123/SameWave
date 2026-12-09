import AppKit
import SwiftUI

struct SubtitleSettingsView: View {
    @Bindable var settings: EngineSettings
    var isSessionLocked: Bool = false
    let onToggleTranslateToChinese: (Bool) -> Void
    let onParagraphSettingsChanged: () -> Void
    let onModelRequirementChanged: () -> Void

    var body: some View {
        Form {
            SwiftUI.Section("Translation") {
                Toggle(isOn: Binding(
                    get: { settings.translateToChinese },
                    set: { onToggleTranslateToChinese($0) }
                )) {
                    Text("Translate to Chinese")
                    Text("When off, SameWave shows English subtitles only and does not load Opus-MT or Qwen.")
                }
                .toggleStyle(.switch)
                .disabled(isSessionLocked)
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
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("ASR Refresh Interval")
                        Spacer()
                        Text(String(format: "%.1fs", settings.asrDecodeIntervalSeconds))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    Slider(value: $settings.asrDecodeIntervalSeconds, in: 0.2...1.5, step: 0.1)
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Minimum Silence to Finalize")
                        Spacer()
                        Text(String(format: "%.1fs", settings.asrMinSilenceSeconds))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    Slider(value: $settings.asrMinSilenceSeconds, in: 0.2...1.5, step: 0.1)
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
