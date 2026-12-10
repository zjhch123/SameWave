import SwiftUI

struct GeneralSettingsView: View {
    @Bindable var settings: AppLanguageSettings
    @Bindable var aiController: AISettingsController
    @Bindable var engineSettings: EngineSettings
    var isSessionLocked: Bool = false
    let onSelectAudioSource: (AudioSourceMode) -> Void
    let onSelectMicrophoneDevice: (String) -> Void

    @State private var inputDevices: [AudioInputDevice] = []

    var body: some View {
        Form {
            SwiftUI.Section {
                Picker(selection: $settings.language) {
                    Text("Follow System").tag(AppLanguage.system)
                    Text("English").tag(AppLanguage.english)
                    Text("Chinese").tag(AppLanguage.chinese)
                } label: {
                    Text("App Language")
                    Text("Saved automatically. Quit and reopen SameWave to apply language changes.")
                }

                Toggle(isOn: $aiController.isEnabled) {
                    Text("Enable AI Services")
                    Text("Turning off stops AI tasks and keeps your configuration.")
                }
                .toggleStyle(.switch)

                Toggle(isOn: $engineSettings.powerSavingMode) {
                    Text("Power Saving Mode")
                    Text("Uses efficiency cores, adaptive intervals, and compact translation prompts.")
                }
                .toggleStyle(.switch)
            }

            SwiftUI.Section("Audio Capture") {
                Picker("Audio Source", selection: Binding(
                    get: { engineSettings.audioSource },
                    set: { onSelectAudioSource($0) }
                )) {
                    ForEach(AudioSourceMode.allCases) { mode in
                        Text(mode.localizedLabel).tag(mode)
                    }
                }
                .disabled(isSessionLocked)
                .accessibilityIdentifier("settings.audioSource")

                Text("Switch audio sources before or during a meeting, including while paused.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if engineSettings.audioSource.includesMicrophone {
                    HStack {
                        Picker("Microphone Device", selection: Binding(
                            get: { engineSettings.microphoneDeviceUID },
                            set: { onSelectMicrophoneDevice($0) }
                        )) {
                            Text("System Default").tag("")
                            ForEach(inputDevices) { device in
                                Text(device.name).tag(device.uid)
                            }
                            .disabled(isSessionLocked)
                            .accessibilityIdentifier("settings.microphoneDevice")
                        }
                        Button {
                            refreshDevices()
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .help("Refresh Microphones")
                        .accessibilityLabel("Refresh Microphones")
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { refreshDevices() }
    }

    private func refreshDevices() {
        inputDevices = AudioInputDeviceDiscovery.availableInputDevices()
    }
}
