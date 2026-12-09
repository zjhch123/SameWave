import AppKit
import SwiftUI

struct ModelsSettingsView: View {
    @Bindable var settings: EngineSettings
    @Bindable var modelManager: ModelManager
    let llamaServerStatus: LlamaServerStatus

    @State private var showingManualDownload = false

    var body: some View {
        Form {
            SwiftUI.Section("Local Models") {
                ForEach(modelManager.groupStatuses) { item in
                    HStack(spacing: 10) {
                        Image(systemName: item.isInstalled ? "checkmark.circle.fill" : "arrow.down.circle")
                            .foregroundStyle(item.isInstalled ? Color.green : (item.isRequired ? Color.orange : Color.secondary))
                            .font(.system(size: 16))
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(item.group.localizedTitle)
                                    .font(.body)
                                if !item.isRequired {
                                    Text("Optional")
                                        .font(.caption2)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 1)
                                        .background(Capsule().fill(Color.secondary.opacity(0.14)))
                                        .foregroundStyle(.secondary)
                                }
                            }
                            if let custom = item.customFilename {
                                Text(custom)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            } else {
                                Text(ByteCountFormatter.string(fromByteCount: item.totalBytes, countStyle: .file))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        Text(item.isInstalled ? String(localized: "Ready") : String(localized: "Missing"))
                            .font(.caption)
                            .foregroundStyle(item.isInstalled ? Color.secondary : Color.orange)
                    }
                }

                downloadControls
            }

            SwiftUI.Section("Models Folder") {
                VStack(alignment: .leading, spacing: 8) {
                    Text(settings.modelsDirectoryURL.path)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .lineLimit(2)
                    HStack(spacing: 8) {
                        Button("Choose Folder…") { chooseModelsFolder() }
                        Button("Reveal in Finder") {
                            let dir = settings.modelsDirectoryURL
                            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                            NSWorkspace.shared.activateFileViewerSelecting([dir])
                        }
                        Button("Recheck") { modelManager.refreshStatus() }
                    }
                }
            }

            SwiftUI.Section("Translation Engine") {
                Toggle(isOn: $settings.draftTranslationEnabled) {
                    Text("Instant Draft Translation (Opus-MT)")
                    Text("Shows fast CPU drafts while Qwen prepares the confirmed translation.")
                }
                .toggleStyle(.switch)
                .onChange(of: settings.draftTranslationEnabled) { _, _ in modelManager.refreshStatus() }

                Picker("Commit Model", selection: $settings.commitModelFilename) {
                    ForEach(modelManager.availableGGUFModels, id: \.self) { filename in
                        Text(filename).tag(filename)
                    }
                }
                .onChange(of: settings.commitModelFilename) { _, _ in modelManager.refreshStatus() }

                Picker("Final Sentence Mode", selection: $settings.finalTranslationMode) {
                    ForEach(FinalTranslationMode.allCases) { mode in
                        Text(mode.localizedLabel).tag(mode)
                    }
                }

                LabeledContent("llama-server Status") {
                    Text(llamaServerStatus.localizedSummary)
                        .foregroundStyle(statusColor)
                        .lineLimit(1)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { modelManager.refreshStatus() }
        .sheet(isPresented: $showingManualDownload) {
            ManualModelDownloadSheet(
                modelsDirectoryURL: settings.modelsDirectoryURL,
                missingFiles: modelManager.missingDownloadFiles
            )
        }
    }

    private var statusColor: Color {
        switch llamaServerStatus {
        case .running: .green
        case .starting: .orange
        case .failed: .red
        case .stopped: .secondary
        }
    }

    @ViewBuilder
    private var downloadControls: some View {
        let progress = modelManager.downloadProgress
        VStack(alignment: .leading, spacing: 8) {
            switch progress.state {
            case .probing, .downloading:
                ProgressView(value: progress.fractionCompleted)
                HStack {
                    Text(progress.currentFileLabel)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    if !progress.activeMirrorName.isEmpty {
                        Text(progress.activeMirrorName)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if progress.bytesPerSecond > 0 {
                        Text(speedText(progress.bytesPerSecond))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                HStack {
                    Text("\(ByteCountFormatter.string(fromByteCount: progress.downloadedBytes, countStyle: .file)) / \(ByteCountFormatter.string(fromByteCount: progress.totalBytes, countStyle: .file))")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Cancel") { modelManager.cancelDownload() }
                }

            case .failed(let message, let showManual):
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.red)
                HStack(spacing: 8) {
                    Button("Retry Download") { modelManager.startDownload() }
                        .buttonStyle(.borderedProminent)
                    if showManual {
                        Button("Manual Download…") { showingManualDownload = true }
                    }
                }

            case .idle, .completed, .cancelled:
                HStack(spacing: 8) {
                    if !modelManager.allRequiredModelsReady {
                        let size = ByteCountFormatter.string(
                            fromByteCount: modelManager.missingRequiredBytes,
                            countStyle: .file
                        )
                        Button(String(localized: "Download Missing Models (\(size))")) {
                            modelManager.startDownload()
                        }
                        .buttonStyle(.borderedProminent)
                    } else if modelManager.groupStatuses.contains(where: { !$0.isInstalled }) {
                        Button("Download Optional Models") {
                            modelManager.startDownload(includeOptional: true)
                        }
                    } else {
                        Label("All models are ready", systemImage: "checkmark.seal.fill")
                            .font(.callout)
                            .foregroundStyle(.green)
                    }
                    Spacer()
                    Button("Manual Download…") { showingManualDownload = true }
                }
            }
        }
        .padding(.vertical, 4)
    }

    private func speedText(_ bytesPerSecond: Double) -> String {
        let formatted = ByteCountFormatter.string(fromByteCount: Int64(bytesPerSecond), countStyle: .file)
        return "\(formatted)/s"
    }

    private func chooseModelsFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = settings.modelsDirectoryURL
        panel.prompt = String(localized: "Select")
        if panel.runModal() == .OK, let url = panel.url {
            settings.modelsDirectoryPath = url.path
            modelManager.refreshStatus()
        }
    }
}

private struct ManualModelDownloadSheet: View {
    let modelsDirectoryURL: URL
    let missingFiles: [ModelManifest.FileEntry]
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Manual Model Download")
                .font(.headline)

            Text("Download the required files from either mirror and place them in the models folder using the same relative paths.")
                .font(.callout)
                .foregroundStyle(.secondary)

            HStack(spacing: 10) {
                if let hfURL = URL(string: ModelManifest.huggingFace.browseURL) {
                    Link("Open Hugging Face", destination: hfURL)
                        .buttonStyle(.borderedProminent)
                }
                if let msURL = URL(string: ModelManifest.modelScope.browseURL) {
                    Link("Open ModelScope", destination: msURL)
                        .buttonStyle(.bordered)
                }
                Spacer()
                Button("Reveal Models Folder") {
                    try? FileManager.default.createDirectory(at: modelsDirectoryURL, withIntermediateDirectories: true)
                    NSWorkspace.shared.activateFileViewerSelecting([modelsDirectoryURL])
                }
            }

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    let displayList = missingFiles.isEmpty ? ModelManifest.allFiles : missingFiles
                    ForEach(displayList) { entry in
                        HStack {
                            Text(entry.relativePath)
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                            Spacer()
                            if entry.expectedBytes > 0 {
                                Text(ByteCountFormatter.string(fromByteCount: entry.expectedBytes, countStyle: .file))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            .frame(maxHeight: 240)

            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 540)
    }
}
