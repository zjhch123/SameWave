import AppKit
import SwiftUI

struct ModelsSettingsView: View {
    @Bindable var settings: EngineSettings
    @Bindable var modelManager: ModelManager
    let llamaServerStatus: LlamaServerStatus
    var isOnlineAIEnabled: Bool = true
    var onSelectLiveRollingRefinerBackend: ((LiveRollingRefinerBackend) -> Void)?

    @State private var showingManualDownload = false

    private var memorySummary: String {
        let gb = Int((Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824.0).rounded())
        let recommended = ASRTier.recommended(powerSaving: settings.powerSavingMode) == .twoPassHighAccuracy
            ? String(localized: "High Accuracy")
            : String(localized: "Lightweight")
        return String(localized: "\(gb) GB unified memory detected · Recommended tier: \(recommended)")
    }

    var body: some View {
        Form {
            SwiftUI.Section("Engine Tiers") {
                Text(memorySummary)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Picker("Speech Recognition", selection: $settings.asrTier) {
                    ForEach(ASRTier.allCases) { tier in
                        Text(tier.localizedLabel).tag(tier)
                    }
                }
                .onChange(of: settings.asrTier) { _, _ in modelManager.refreshStatus() }

                if settings.translateToChinese {
                    Picker("Local Translation", selection: $settings.translationTier) {
                        ForEach(LocalTranslationTier.allCases) { tier in
                            Text(tier.localizedLabel).tag(tier)
                        }
                    }
                    .onChange(of: settings.translationTier) { _, _ in modelManager.refreshStatus() }

                    Toggle(isOn: $settings.draftTranslationEnabled) {
                        Text("Instant Draft Translation (Opus-MT)")
                        Text("Shows fast sub-30 ms CPU drafts while Hy-MT3 prepares the confirmed translation.")
                    }
                    .toggleStyle(.switch)
                    .onChange(of: settings.draftTranslationEnabled) { _, _ in modelManager.refreshStatus() }
                }

                Picker("Live Auto-Refine Backend", selection: Binding(
                    get: { settings.liveRollingRefinerBackend },
                    set: { newBackend in
                        if let onSelectLiveRollingRefinerBackend {
                            onSelectLiveRollingRefinerBackend(newBackend)
                        } else {
                            settings.liveRollingRefinerBackend = newBackend
                            modelManager.refreshStatus()
                        }
                    }
                )) {
                    ForEach(LiveRollingRefinerBackend.allCases) { backend in
                        Text(backend.localizedLabel).tag(backend)
                    }
                }

                if settings.liveRollingRefinerBackend == .onlineAI && !isOnlineAIEnabled {
                    Text("Online AI Services is currently off. Enable AI Services in General settings or choose a local refiner model.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                LabeledContent("llama-server Status") {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(statusColor)
                            .frame(width: 7, height: 7)
                        Text(llamaServerStatus.localizedSummary)
                            .foregroundStyle(statusColor)
                            .lineLimit(1)
                    }
                }
            }

            SwiftUI.Section("Local Models") {
                ForEach(modelManager.groupStatuses) { item in
                    let tone: Color = item.isInstalled ? SameWaveColors.success : (item.isRequired ? SameWaveColors.warning : SameWaveColors.tertiaryText)
                    HStack(spacing: 11) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(tone.opacity(0.13))
                                .frame(width: 28, height: 28)
                            Image(systemName: item.isInstalled ? "checkmark.circle.fill" : "arrow.down.circle.fill")
                                .foregroundStyle(tone)
                                .font(.system(size: 14, weight: .semibold))
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(item.group.localizedTitle)
                                    .font(.system(size: 13, weight: .medium))
                                if !item.isRequired {
                                    Text("Optional")
                                        .font(.system(size: 10, weight: .medium))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 1.5)
                                        .background(Capsule().fill(SameWaveColors.subtlePillFill))
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Text(ByteCountFormatter.string(fromByteCount: item.totalBytes, countStyle: .file))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(item.isInstalled ? String(localized: "Ready") : String(localized: "Missing"))
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(tone)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(tone.opacity(0.12)))
                    }
                    .padding(.vertical, 2)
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
        }
        .formStyle(.grouped)
        .onAppear { modelManager.refreshStatus() }
        .sheet(isPresented: $showingManualDownload) {
            ManualModelDownloadSheet(
                modelsDirectoryURL: settings.modelsDirectoryURL,
                missingFiles: modelManager.groupStatuses.flatMap(\.missingFiles)
            )
        }
    }

    private var statusColor: Color {
        switch llamaServerStatus {
        case .running: SameWaveColors.success
        case .starting: SameWaveColors.warning
        case .failed: SameWaveColors.danger
        case .stopped: SameWaveColors.tertiaryText
        }
    }

    @ViewBuilder
    private var downloadControls: some View {
        let progress = modelManager.downloadProgress
        VStack(alignment: .leading, spacing: 8) {
            switch progress.state {
            case .probing, .downloading:
                ProgressView(value: progress.fractionCompleted)
                    .progressViewStyle(.linear)
                HStack(spacing: 8) {
                    Text(progress.currentFileLabel)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer()
                    if !progress.activeMirrorName.isEmpty {
                        Text(progress.activeMirrorName)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(SameWaveColors.accent)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(SameWaveColors.accent.opacity(0.12)))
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
                        .controlSize(.small)
                }

            case .failed(let message, let showManual):
                Text(message)
                    .font(.caption)
                    .foregroundStyle(SameWaveColors.danger)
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
                            .font(.callout.weight(.medium))
                            .foregroundStyle(SameWaveColors.success)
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

    private struct RepoGroup: Identifiable {
        let hfRepo: String
        let files: [ModelManifest.FileEntry]
        var id: String { hfRepo }
    }

    private var repoGroups: [RepoGroup] {
        var order: [String] = []
        var grouped: [String: [ModelManifest.FileEntry]] = [:]
        for entry in missingFiles {
            if grouped[entry.hfRepo] == nil {
                order.append(entry.hfRepo)
            }
            grouped[entry.hfRepo, default: []].append(entry)
        }
        return order.compactMap { key in
            guard let files = grouped[key], let first = files.first else { return nil }
            return RepoGroup(hfRepo: first.hfRepo, files: files)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Manual Model Download")
                .font(.headline)

            if !repoGroups.isEmpty {
                Text("Download the required files from either mirror and place them in the models folder using the same relative paths.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 10) {
                Spacer()
                Button("Reveal Models Folder") {
                    try? FileManager.default.createDirectory(at: modelsDirectoryURL, withIntermediateDirectories: true)
                    NSWorkspace.shared.activateFileViewerSelecting([modelsDirectoryURL])
                }
            }

            Divider()

            if repoGroups.isEmpty {
                Label("All models are ready", systemImage: "checkmark.circle.fill")
                    .font(.callout)
                    .foregroundStyle(SameWaveColors.success)
                    .padding(.vertical, 12)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(repoGroups) { group in
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(spacing: 8) {
                                    Text(group.hfRepo)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.primary)
                                    Spacer()
                                    if let first = group.files.first,
                                       let hfURL = URL(string: first.browseURL(for: ModelManifest.huggingFace)) {
                                        Link("Open Hugging Face", destination: hfURL)
                                            .font(.caption)
                                    }
                                    if let first = group.files.first,
                                       let msURL = URL(string: first.browseURL(for: ModelManifest.modelScope)) {
                                        Link("Open ModelScope", destination: msURL)
                                            .font(.caption)
                                    }
                                }
                                ForEach(group.files) { entry in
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
                    }
                }
                .frame(maxHeight: 260)
            }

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
