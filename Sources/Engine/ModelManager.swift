import CFNetwork
import Darwin
import Foundation
import Observation
import os

/// Exact file manifest and expected byte sizes for SameWave v2 local model artifacts across
/// Hugging Face and ModelScope mirrors.
enum ModelManifest {
    static let sileroVADFilename = "silero_vad.onnx"
    static let smartTurnDir = "smart-turn-v3"
    static let titanetFilename = "nemo_en_titanet_small.onnx"
    static let opusMTDir = "opus-mt-en-zh-ct2"

    static let parakeetV3Dir = "parakeet-tdt-0.6b-v3"
    static let qwen3ASR1_7BDir = "Qwen3-ASR-1.7B-8bit"
    static let qwen3ASR0_6BDir = "Qwen3-ASR-0.6B-8bit"

    static let hyMT3_7BFilename = "Hy-MT3-7B-Q4_K_M.gguf"
    static let hyMT3_1_8BFilename = "Hy-MT3-1.8B-Q4_K_M.gguf"

    static let localRefinerQwen35_9BFilename = "Qwen3.5-9B-Q4_K_M.gguf"
    static let localRefinerGemma4_26BFilename = "gemma-4-26B-A4B-it-UD-Q4_K_M.gguf"

    enum MirrorKind: String, Sendable, Equatable {
        case huggingFace
        case modelScope
    }

    struct Mirror: Sendable, Equatable {
        let kind: MirrorKind
        let name: String
    }

    static let huggingFace = Mirror(
        kind: .huggingFace,
        name: "Hugging Face"
    )

    static let modelScope = Mirror(
        kind: .modelScope,
        name: "ModelScope"
    )

    /// 32 MB Smart Turn weights available on both Hugging Face and ModelScope for fast 1 MB speed probing.
    static let probeEntry = FileEntry(
        group: .smartTurn,
        relativePath: "\(smartTurnDir)/model.safetensors",
        hfRepo: "mlx-community/smart-turn-v3",
        msRepo: "mlx-community/smart-turn-v3",
        remotePath: "model.safetensors",
        expectedBytes: 32_010_016
    )

    enum GroupID: String, CaseIterable, Identifiable, Sendable {
        case sileroVAD
        case smartTurn
        case titanet
        case opusMT
        case parakeetV3
        case qwen3ASR1_7B
        case qwen3ASR0_6B
        case hyMT3_7B
        case hyMT3_1_8B
        case localRefinerQwen35_9B
        case localRefinerGemma4_26B

        var id: String { rawValue }

        var localizedTitle: String {
            switch self {
            case .sileroVAD: String(localized: "Voice Activity Detection (Silero VAD)")
            case .smartTurn: String(localized: "Prosodic Turn Detection (Smart Turn v3.2)")
            case .titanet: String(localized: "Speaker Identification (TitaNet-small)")
            case .opusMT: String(localized: "Instant Draft Translation (Opus-MT)")
            case .parakeetV3: String(localized: "Live Preview ASR (Parakeet-TDT v3 MLX)")
            case .qwen3ASR1_7B: String(localized: "Contextual Final ASR (Qwen3-ASR 1.7B)")
            case .qwen3ASR0_6B: String(localized: "Lightweight ASR (Qwen3-ASR 0.6B)")
            case .hyMT3_7B: String(localized: "High-Accuracy Translation (Hy-MT3-7B)")
            case .hyMT3_1_8B: String(localized: "Lightweight Translation (Hy-MT3-1.8B)")
            case .localRefinerQwen35_9B: String(localized: "Local Rolling Refiner (Qwen3.5-9B)")
            case .localRefinerGemma4_26B: String(localized: "Local Rolling Refiner (Gemma-4-26B-A4B)")
            }
        }
    }

    struct FileEntry: Equatable, Sendable, Identifiable {
        var id: String { relativePath }
        let group: GroupID
        let relativePath: String
        let hfRepo: String
        let msRepo: String
        let remotePath: String
        let expectedBytes: Int64

        func downloadURL(for mirror: Mirror) -> String {
            switch mirror.kind {
            case .huggingFace:
                "https://huggingface.co/\(hfRepo)/resolve/main/\(remotePath)"
            case .modelScope:
                "https://modelscope.cn/models/\(msRepo)/resolve/master/\(remotePath)"
            }
        }

        func browseURL(for mirror: Mirror) -> String {
            switch mirror.kind {
            case .huggingFace:
                "https://huggingface.co/\(hfRepo)/tree/main"
            case .modelScope:
                "https://modelscope.cn/models/\(msRepo)/files"
            }
        }
    }

    private static let legacyBundleHF = "funnyQZQ/undertext-models"
    private static let legacyBundleMS = "funnyqzq/undertext-models"

    static let allFiles: [FileEntry] = [
        // Core VAD & Smart Turn
        FileEntry(
            group: .sileroVAD,
            relativePath: sileroVADFilename,
            hfRepo: legacyBundleHF,
            msRepo: legacyBundleMS,
            remotePath: sileroVADFilename,
            expectedBytes: 643_854
        ),
        FileEntry(
            group: .smartTurn,
            relativePath: "\(smartTurnDir)/config.json",
            hfRepo: "mlx-community/smart-turn-v3",
            msRepo: "mlx-community/smart-turn-v3",
            remotePath: "config.json",
            expectedBytes: 351
        ),
        probeEntry,

        // Speaker Diarization
        FileEntry(
            group: .titanet,
            relativePath: titanetFilename,
            hfRepo: legacyBundleHF,
            msRepo: legacyBundleMS,
            remotePath: titanetFilename,
            expectedBytes: 40_257_283
        ),

        // Instant Draft Translation (Opus-MT en-zh)
        FileEntry(group: .opusMT, relativePath: "\(opusMTDir)/config.json", hfRepo: legacyBundleHF, msRepo: legacyBundleMS, remotePath: "\(opusMTDir)/config.json", expectedBytes: 215),
        FileEntry(group: .opusMT, relativePath: "\(opusMTDir)/source.spm", hfRepo: legacyBundleHF, msRepo: legacyBundleMS, remotePath: "\(opusMTDir)/source.spm", expectedBytes: 806_435),
        FileEntry(group: .opusMT, relativePath: "\(opusMTDir)/target.spm", hfRepo: legacyBundleHF, msRepo: legacyBundleMS, remotePath: "\(opusMTDir)/target.spm", expectedBytes: 804_600),
        FileEntry(group: .opusMT, relativePath: "\(opusMTDir)/shared_vocabulary.json", hfRepo: legacyBundleHF, msRepo: legacyBundleMS, remotePath: "\(opusMTDir)/shared_vocabulary.json", expectedBytes: 1_303_887),
        FileEntry(group: .opusMT, relativePath: "\(opusMTDir)/model.bin", hfRepo: legacyBundleHF, msRepo: legacyBundleMS, remotePath: "\(opusMTDir)/model.bin", expectedBytes: 155_502_615),

        // Two-Pass ASR: Parakeet-TDT v3 MLX
        FileEntry(
            group: .parakeetV3,
            relativePath: "\(parakeetV3Dir)/config.json",
            hfRepo: "mlx-community/parakeet-tdt-0.6b-v3",
            msRepo: "mlx-community/parakeet-tdt-0.6b-v3",
            remotePath: "config.json",
            expectedBytes: 244_093
        ),
        FileEntry(
            group: .parakeetV3,
            relativePath: "\(parakeetV3Dir)/model.safetensors",
            hfRepo: "mlx-community/parakeet-tdt-0.6b-v3",
            msRepo: "mlx-community/parakeet-tdt-0.6b-v3",
            remotePath: "model.safetensors",
            expectedBytes: 2_508_288_736
        ),

        // Two-Pass ASR: Qwen3-ASR 1.7B 8-bit MLX
        FileEntry(group: .qwen3ASR1_7B, relativePath: "\(qwen3ASR1_7BDir)/config.json", hfRepo: "mlx-community/Qwen3-ASR-1.7B-8bit", msRepo: "mlx-community/Qwen3-ASR-1.7B-8bit", remotePath: "config.json", expectedBytes: 7_188),
        FileEntry(group: .qwen3ASR1_7B, relativePath: "\(qwen3ASR1_7BDir)/generation_config.json", hfRepo: "mlx-community/Qwen3-ASR-1.7B-8bit", msRepo: "mlx-community/Qwen3-ASR-1.7B-8bit", remotePath: "generation_config.json", expectedBytes: 142),
        FileEntry(group: .qwen3ASR1_7B, relativePath: "\(qwen3ASR1_7BDir)/chat_template.json", hfRepo: "mlx-community/Qwen3-ASR-1.7B-8bit", msRepo: "mlx-community/Qwen3-ASR-1.7B-8bit", remotePath: "chat_template.json", expectedBytes: 1_161),
        FileEntry(group: .qwen3ASR1_7B, relativePath: "\(qwen3ASR1_7BDir)/preprocessor_config.json", hfRepo: "mlx-community/Qwen3-ASR-1.7B-8bit", msRepo: "mlx-community/Qwen3-ASR-1.7B-8bit", remotePath: "preprocessor_config.json", expectedBytes: 330),
        FileEntry(group: .qwen3ASR1_7B, relativePath: "\(qwen3ASR1_7BDir)/tokenizer_config.json", hfRepo: "mlx-community/Qwen3-ASR-1.7B-8bit", msRepo: "mlx-community/Qwen3-ASR-1.7B-8bit", remotePath: "tokenizer_config.json", expectedBytes: 12_487),
        FileEntry(group: .qwen3ASR1_7B, relativePath: "\(qwen3ASR1_7BDir)/vocab.json", hfRepo: "mlx-community/Qwen3-ASR-1.7B-8bit", msRepo: "mlx-community/Qwen3-ASR-1.7B-8bit", remotePath: "vocab.json", expectedBytes: 2_776_833),
        FileEntry(group: .qwen3ASR1_7B, relativePath: "\(qwen3ASR1_7BDir)/merges.txt", hfRepo: "mlx-community/Qwen3-ASR-1.7B-8bit", msRepo: "mlx-community/Qwen3-ASR-1.7B-8bit", remotePath: "merges.txt", expectedBytes: 1_671_853),
        FileEntry(group: .qwen3ASR1_7B, relativePath: "\(qwen3ASR1_7BDir)/model.safetensors.index.json", hfRepo: "mlx-community/Qwen3-ASR-1.7B-8bit", msRepo: "mlx-community/Qwen3-ASR-1.7B-8bit", remotePath: "model.safetensors.index.json", expectedBytes: 78_968),
        FileEntry(group: .qwen3ASR1_7B, relativePath: "\(qwen3ASR1_7BDir)/model.safetensors", hfRepo: "mlx-community/Qwen3-ASR-1.7B-8bit", msRepo: "mlx-community/Qwen3-ASR-1.7B-8bit", remotePath: "model.safetensors", expectedBytes: 2_463_307_541),

        // Lightweight ASR: Qwen3-ASR 0.6B 8-bit MLX
        FileEntry(group: .qwen3ASR0_6B, relativePath: "\(qwen3ASR0_6BDir)/config.json", hfRepo: "mlx-community/Qwen3-ASR-0.6B-8bit", msRepo: "mlx-community/Qwen3-ASR-0.6B-8bit", remotePath: "config.json", expectedBytes: 7_187),
        FileEntry(group: .qwen3ASR0_6B, relativePath: "\(qwen3ASR0_6BDir)/generation_config.json", hfRepo: "mlx-community/Qwen3-ASR-0.6B-8bit", msRepo: "mlx-community/Qwen3-ASR-0.6B-8bit", remotePath: "generation_config.json", expectedBytes: 142),
        FileEntry(group: .qwen3ASR0_6B, relativePath: "\(qwen3ASR0_6BDir)/chat_template.json", hfRepo: "mlx-community/Qwen3-ASR-0.6B-8bit", msRepo: "mlx-community/Qwen3-ASR-0.6B-8bit", remotePath: "chat_template.json", expectedBytes: 1_161),
        FileEntry(group: .qwen3ASR0_6B, relativePath: "\(qwen3ASR0_6BDir)/preprocessor_config.json", hfRepo: "mlx-community/Qwen3-ASR-0.6B-8bit", msRepo: "mlx-community/Qwen3-ASR-0.6B-8bit", remotePath: "preprocessor_config.json", expectedBytes: 330),
        FileEntry(group: .qwen3ASR0_6B, relativePath: "\(qwen3ASR0_6BDir)/tokenizer_config.json", hfRepo: "mlx-community/Qwen3-ASR-0.6B-8bit", msRepo: "mlx-community/Qwen3-ASR-0.6B-8bit", remotePath: "tokenizer_config.json", expectedBytes: 12_487),
        FileEntry(group: .qwen3ASR0_6B, relativePath: "\(qwen3ASR0_6BDir)/vocab.json", hfRepo: "mlx-community/Qwen3-ASR-0.6B-8bit", msRepo: "mlx-community/Qwen3-ASR-0.6B-8bit", remotePath: "vocab.json", expectedBytes: 2_776_833),
        FileEntry(group: .qwen3ASR0_6B, relativePath: "\(qwen3ASR0_6BDir)/merges.txt", hfRepo: "mlx-community/Qwen3-ASR-0.6B-8bit", msRepo: "mlx-community/Qwen3-ASR-0.6B-8bit", remotePath: "merges.txt", expectedBytes: 1_671_853),
        FileEntry(group: .qwen3ASR0_6B, relativePath: "\(qwen3ASR0_6BDir)/model.safetensors.index.json", hfRepo: "mlx-community/Qwen3-ASR-0.6B-8bit", msRepo: "mlx-community/Qwen3-ASR-0.6B-8bit", remotePath: "model.safetensors.index.json", expectedBytes: 71_815),
        FileEntry(group: .qwen3ASR0_6B, relativePath: "\(qwen3ASR0_6BDir)/model.safetensors", hfRepo: "mlx-community/Qwen3-ASR-0.6B-8bit", msRepo: "mlx-community/Qwen3-ASR-0.6B-8bit", remotePath: "model.safetensors", expectedBytes: 1_006_229_426),

        // Dedicated Local Translation: Hy-MT3
        FileEntry(
            group: .hyMT3_7B,
            relativePath: hyMT3_7BFilename,
            hfRepo: "tencent/Hy-MT3-7B-GGUF",
            msRepo: "Tencent-Hunyuan/Hy-MT3-7B-GGUF",
            remotePath: hyMT3_7BFilename,
            expectedBytes: 5_145_531_232
        ),
        FileEntry(
            group: .hyMT3_1_8B,
            relativePath: hyMT3_1_8BFilename,
            hfRepo: "tencent/Hy-MT3-1.8B-GGUF",
            msRepo: "Tencent-Hunyuan/Hy-MT3-1.8B-GGUF",
            remotePath: hyMT3_1_8BFilename,
            expectedBytes: 1_348_432_160
        ),

        // Optional Local Rolling Refiner Models
        FileEntry(
            group: .localRefinerQwen35_9B,
            relativePath: localRefinerQwen35_9BFilename,
            hfRepo: "unsloth/Qwen3.5-9B-GGUF",
            msRepo: "unsloth/Qwen3.5-9B-GGUF",
            remotePath: localRefinerQwen35_9BFilename,
            expectedBytes: 5_680_522_464
        ),
        FileEntry(
            group: .localRefinerGemma4_26B,
            relativePath: localRefinerGemma4_26BFilename,
            hfRepo: "unsloth/gemma-4-26B-A4B-it-GGUF",
            msRepo: "unsloth/gemma-4-26B-A4B-it-GGUF",
            remotePath: localRefinerGemma4_26BFilename,
            expectedBytes: 16_947_541_728
        ),
    ]

    static func files(in group: GroupID) -> [FileEntry] {
        allFiles.filter { $0.group == group }
    }

    static func requiredGroups(
        resolvedASRTier: ASRTier,
        resolvedTranslationTier: LocalTranslationTier,
        translateToChinese: Bool,
        draftTranslationEnabled: Bool,
        speakerLabelsEnabled: Bool,
        liveRollingRefinementEnabled: Bool = false,
        liveRollingRefinerBackend: LiveRollingRefinerBackend = .onlineAI
    ) -> [GroupID] {
        // Smart Turn v3.2 stays in `relevantGroups` (auto-fetched by Download All) rather than
        // blocking meeting start, so LocalSpeechPipeline can fall back cleanly to the 0.65s timer.
        var groups: [GroupID] = [.sileroVAD]
        switch resolvedASRTier {
        case .twoPassHighAccuracy, .auto:
            groups.append(.parakeetV3)
            groups.append(.qwen3ASR1_7B)
        case .lightweightSinglePass:
            groups.append(.qwen3ASR0_6B)
        }
        if speakerLabelsEnabled {
            groups.append(.titanet)
        }
        if translateToChinese {
            if draftTranslationEnabled {
                groups.append(.opusMT)
            }
            switch resolvedTranslationTier {
            case .highAccuracy7B, .auto:
                groups.append(.hyMT3_7B)
            case .lightweight1_8B:
                groups.append(.hyMT3_1_8B)
            }
        }
        if liveRollingRefinementEnabled {
            switch liveRollingRefinerBackend {
            case .onlineAI:
                break
            case .localQwen35_9B:
                groups.append(.localRefinerQwen35_9B)
            case .localGemma4_26B:
                groups.append(.localRefinerGemma4_26B)
            }
        }
        return groups
    }

    /// Relevant groups displayed in Settings › Models for the active configuration.
    static func relevantGroups(
        resolvedASRTier: ASRTier,
        resolvedTranslationTier: LocalTranslationTier,
        translateToChinese: Bool,
        liveRollingRefinerBackend: LiveRollingRefinerBackend
    ) -> [GroupID] {
        var groups: [GroupID] = [.sileroVAD, .smartTurn]
        switch resolvedASRTier {
        case .twoPassHighAccuracy, .auto:
            groups.append(.parakeetV3)
            groups.append(.qwen3ASR1_7B)
        case .lightweightSinglePass:
            groups.append(.qwen3ASR0_6B)
        }
        groups.append(.titanet)
        if translateToChinese {
            groups.append(.opusMT)
            switch resolvedTranslationTier {
            case .highAccuracy7B, .auto:
                groups.append(.hyMT3_7B)
            case .lightweight1_8B:
                groups.append(.hyMT3_1_8B)
            }
        }
        switch liveRollingRefinerBackend {
        case .onlineAI: break
        case .localQwen35_9B: groups.append(.localRefinerQwen35_9B)
        case .localGemma4_26B: groups.append(.localRefinerGemma4_26B)
        }
        return groups
    }
}

struct ModelGroupStatus: Identifiable, Equatable, Sendable {
    var id: ModelManifest.GroupID { group }
    let group: ModelManifest.GroupID
    let isRequired: Bool
    let isInstalled: Bool
    let totalBytes: Int64
    let missingFiles: [ModelManifest.FileEntry]
}

struct ModelDownloadProgress: Equatable, Sendable {
    enum State: Equatable, Sendable {
        case idle
        case probing
        case downloading
        case completed
        case cancelled
        case failed(String, showManualFallback: Bool)
    }

    var state: State = .idle
    var activeMirrorName: String = ""
    var currentFileLabel: String = ""
    var downloadedBytes: Int64 = 0
    var totalBytes: Int64 = 0
    var bytesPerSecond: Double = 0

    var fractionCompleted: Double {
        guard totalBytes > 0 else { return 0 }
        return min(1.0, max(0.0, Double(downloadedBytes) / Double(totalBytes)))
    }
}

/// Manages local model verification, Hugging Face / ModelScope speed probing & failover,
/// and resumable `.part` downloads for SameWave v2 models.
@MainActor
@Observable
final class ModelManager {
    private let settings: EngineSettings
    private(set) var groupStatuses: [ModelGroupStatus] = []
    private(set) var downloadProgress = ModelDownloadProgress()
    private(set) var activeDownloadTask: Task<Void, Never>?
    private var retiringDownloadTask: Task<Void, Never>?
    private var downloadAttemptID: UInt64 = 0
    private let downloader: any ModelFileDownloader

    init(settings: EngineSettings, downloader: (any ModelFileDownloader)? = nil) {
        self.settings = settings
        self.downloader = downloader ?? URLSessionModelDownloader()
        refreshStatus()
    }

    var allRequiredModelsReady: Bool {
        groupStatuses.allSatisfy { !$0.isRequired || $0.isInstalled }
    }

    var missingRequiredGroups: [ModelGroupStatus] {
        groupStatuses.filter { $0.isRequired && !$0.isInstalled }
    }

    var missingRequiredBytes: Int64 {
        missingRequiredGroups.flatMap(\.missingFiles).reduce(0) { $0 + $1.expectedBytes }
    }

    var isDownloading: Bool {
        switch downloadProgress.state {
        case .probing, .downloading: true
        default: false
        }
    }

    func refreshStatus() {
        let dir = settings.modelsDirectoryURL
        let resolvedASR = settings.resolvedASRTier
        let resolvedMT = settings.resolvedTranslationTier
        let requiredSet = Set(ModelManifest.requiredGroups(
            resolvedASRTier: resolvedASR,
            resolvedTranslationTier: resolvedMT,
            translateToChinese: settings.translateToChinese,
            draftTranslationEnabled: settings.draftTranslationEnabled,
            speakerLabelsEnabled: settings.needsDiarization,
            liveRollingRefinementEnabled: settings.liveRollingRefinementEnabled,
            liveRollingRefinerBackend: settings.liveRollingRefinerBackend
        ))
        let displayGroups = ModelManifest.relevantGroups(
            resolvedASRTier: resolvedASR,
            resolvedTranslationTier: resolvedMT,
            translateToChinese: settings.translateToChinese,
            liveRollingRefinerBackend: settings.liveRollingRefinerBackend
        )

        var statuses: [ModelGroupStatus] = []
        for group in displayGroups {
            let isRequired = requiredSet.contains(group)
            let entries = ModelManifest.files(in: group)
            var missing: [ModelManifest.FileEntry] = []
            for entry in entries {
                let path = dir.appending(path: entry.relativePath).path
                if !Self.isFileValid(atPath: path, expectedBytes: entry.expectedBytes) {
                    missing.append(entry)
                }
            }
            statuses.append(ModelGroupStatus(
                group: group,
                isRequired: isRequired,
                isInstalled: missing.isEmpty,
                totalBytes: entries.reduce(0) { $0 + $1.expectedBytes },
                missingFiles: missing
            ))
        }
        groupStatuses = statuses
    }

    nonisolated static func isFileValid(atPath path: String, expectedBytes: Int64) -> Bool {
        let resolvedPath = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: resolvedPath),
              (attrs[.type] as? FileAttributeType) == .typeRegular,
              let size = attrs[.size] as? Int64 else {
            return false
        }
        if expectedBytes > 0 {
            return size == expectedBytes
        }
        return size > 0
    }

    /// Download all missing required models (or all currently displayed models when `includeOptional` is true).
    func startDownload(includeOptional: Bool = false) {
        guard !isDownloading else { return }
        refreshStatus()

        let entries: [ModelManifest.FileEntry]
        if includeOptional {
            entries = groupStatuses.flatMap(\.missingFiles)
        } else {
            entries = missingRequiredGroups.flatMap(\.missingFiles)
        }

        guard !entries.isEmpty else {
            downloadProgress = ModelDownloadProgress(state: .completed)
            refreshStatus()
            return
        }

        let modelsDir = settings.modelsDirectoryURL
        let totalBytes = entries.reduce(Int64(0)) { $0 + $1.expectedBytes }
        downloadAttemptID &+= 1
        let attempt = downloadAttemptID
        let priorTask = retiringDownloadTask
        retiringDownloadTask = nil

        downloadProgress = ModelDownloadProgress(
            state: .probing,
            currentFileLabel: String(localized: "Testing mirror speeds…"),
            downloadedBytes: 0,
            totalBytes: totalBytes
        )

        activeDownloadTask = Task { [weak self] in
            if let priorTask {
                await priorTask.value
            }
            guard let self, self.downloadAttemptID == attempt, !Task.isCancelled else { return }
            await self.runDownload(
                attempt: attempt,
                entries: entries,
                modelsDir: modelsDir,
                totalBytes: totalBytes
            )
        }
    }

    func cancelDownload() {
        downloadAttemptID &+= 1
        let task = activeDownloadTask
        activeDownloadTask = nil
        if let task {
            task.cancel()
            retiringDownloadTask = task
        }
        downloadProgress.state = .cancelled
        downloadProgress.bytesPerSecond = 0
        refreshStatus()
    }

    private func runDownload(
        attempt: UInt64,
        entries: [ModelManifest.FileEntry],
        modelsDir: URL,
        totalBytes: Int64
    ) async {
        defer {
            if downloadAttemptID == attempt {
                activeDownloadTask = nil
                refreshStatus()
            }
        }

        do {
            try FileManager.default.createDirectory(at: modelsDir, withIntermediateDirectories: true)
        } catch {
            if downloadAttemptID == attempt {
                downloadProgress.state = .failed(error.localizedDescription, showManualFallback: false)
            }
            return
        }

        let mirrors = await downloader.probeFastestMirrors()
        guard downloadAttemptID == attempt, !Task.isCancelled else {
            if downloadAttemptID == attempt { downloadProgress.state = .cancelled }
            return
        }

        var orderedMirrors = mirrors
        var finishedBytes: Int64 = 0
        var sessionFetchedBytes: Int64 = 0
        let startedAt = ContinuousClock.now

        downloadProgress.state = .downloading

        for entry in entries {
            guard downloadAttemptID == attempt, !Task.isCancelled else {
                if downloadAttemptID == attempt { downloadProgress.state = .cancelled }
                return
            }
            let destURL = modelsDir.appending(path: entry.relativePath)
            let partURL = URL(fileURLWithPath: destURL.path + ".part")
            do {
                try FileManager.default.createDirectory(
                    at: destURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
            } catch {
                if downloadAttemptID == attempt {
                    downloadProgress.state = .failed(error.localizedDescription, showManualFallback: false)
                }
                return
            }

            downloadProgress.currentFileLabel = entry.group.localizedTitle
            var downloadedOK = false
            var failureReasons: [String] = []

            for (mirrorIdx, mirror) in orderedMirrors.enumerated() {
                guard downloadAttemptID == attempt, !Task.isCancelled else {
                    if downloadAttemptID == attempt { downloadProgress.state = .cancelled }
                    return
                }
                downloadProgress.activeMirrorName = mirror.name
                let url = entry.downloadURL(for: mirror)
                let beforeBytes = Self.fileSize(at: partURL)
                let finishedSnapshot = finishedBytes
                let sessionSnapshot = sessionFetchedBytes

                let outcome = await downloader.downloadFile(
                    from: url,
                    toPartURL: partURL,
                    expectedBytes: entry.expectedBytes
                ) { [weak self] currentPartBytes in
                    Task { @MainActor [weak self] in
                        guard let self, self.downloadAttemptID == attempt else { return }
                        let clamped = min(currentPartBytes, entry.expectedBytes)
                        let delta = max(Int64(0), currentPartBytes - beforeBytes)
                        let elapsed = startedAt.duration(to: .now)
                        let secs = max(0.5, Double(elapsed.components.seconds)
                            + Double(elapsed.components.attoseconds) / 1e18)
                        self.downloadProgress.downloadedBytes = finishedSnapshot + clamped
                        self.downloadProgress.bytesPerSecond = Double(sessionSnapshot + delta) / secs
                    }
                }

                let afterBytes = Self.fileSize(at: partURL)
                sessionFetchedBytes += max(Int64(0), afterBytes - beforeBytes)

                guard downloadAttemptID == attempt, !Task.isCancelled else {
                    if downloadAttemptID == attempt { downloadProgress.state = .cancelled }
                    return
                }

                if outcome.success && Self.fileSize(at: partURL) == entry.expectedBytes {
                    do {
                        if FileManager.default.fileExists(atPath: destURL.path) {
                            try FileManager.default.removeItem(at: destURL)
                        }
                        try FileManager.default.moveItem(at: partURL, to: destURL)
                        if mirrorIdx != 0 {
                            orderedMirrors.swapAt(0, mirrorIdx)
                        }
                        downloadedOK = true
                        break
                    } catch {
                        downloadProgress.state = .failed(error.localizedDescription, showManualFallback: false)
                        return
                    }
                } else {
                    if Self.fileSize(at: partURL) > entry.expectedBytes {
                        try? FileManager.default.removeItem(at: partURL)
                    }
                    failureReasons.append("\(mirror.name): \(outcome.errorDescription)")
                }
            }

            if !downloadedOK {
                if downloadAttemptID == attempt {
                    let message = String(
                        localized: "Could not download \(entry.relativePath). \(failureReasons.joined(separator: " | "))"
                    )
                    downloadProgress.state = .failed(message, showManualFallback: true)
                    downloadProgress.bytesPerSecond = 0
                }
                return
            }

            finishedBytes += entry.expectedBytes
            downloadProgress.downloadedBytes = finishedBytes
        }

        guard downloadAttemptID == attempt else { return }
        downloadProgress.downloadedBytes = totalBytes
        downloadProgress.bytesPerSecond = 0
        downloadProgress.state = .completed
    }

    private static func fileSize(at url: URL) -> Int64 {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
    }
}

struct ModelDownloadOutcome: Sendable {
    let success: Bool
    let errorDescription: String
}

protocol ModelFileDownloader: Sendable {
    func probeFastestMirrors() async -> [ModelManifest.Mirror]
    func downloadFile(
        from url: String,
        toPartURL partURL: URL,
        expectedBytes: Int64,
        onProgress: @escaping @Sendable (Int64) -> Void
    ) async -> ModelDownloadOutcome
}

/// Native `URLSession` chunked downloader that respects explicit environment proxies first
/// (including HTTP, HTTPS, and SOCKS4/SOCKS5) and otherwise inherits macOS System Settings proxy
/// configuration, with byte-range `.part` resume, `Content-Range` verification, hard probe
/// deadline, stall failover, and structured Swift `Task` cancellation.
struct URLSessionModelDownloader: ModelFileDownloader {
    private static let maxAttempts = 3
    private static let defaultStallBytesPerSecond: Double = 20_000
    private static let defaultStallWindowSeconds: TimeInterval = 30
    private static let defaultProbeDeadlineSeconds: TimeInterval = 10
    private static let probeByteTarget: Int64 = 1_048_576
    private static let probeMinBytes: Int64 = 64_000

    private let baseConfiguration: URLSessionConfiguration
    private let stallBytesPerSecond: Double
    private let stallWindowSeconds: TimeInterval
    private let probeDeadlineSeconds: TimeInterval

    init(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        protocolClasses: [AnyClass]? = nil,
        stallBytesPerSecond: Double = URLSessionModelDownloader.defaultStallBytesPerSecond,
        stallWindowSeconds: TimeInterval = URLSessionModelDownloader.defaultStallWindowSeconds,
        probeDeadlineSeconds: TimeInterval = URLSessionModelDownloader.defaultProbeDeadlineSeconds
    ) {
        let config = Self.sessionConfiguration(environment: environment)
        if let protocolClasses {
            config.protocolClasses = protocolClasses
        }
        self.baseConfiguration = config
        self.stallBytesPerSecond = stallBytesPerSecond
        self.stallWindowSeconds = stallWindowSeconds
        self.probeDeadlineSeconds = probeDeadlineSeconds
    }

    /// Build a `URLSessionConfiguration` using explicit env proxy vars when non-empty
    /// (`HTTPS_PROXY` / `HTTP_PROXY` / `ALL_PROXY`), otherwise leaving `connectionProxyDictionary = nil`
    /// so macOS CFNetwork automatically uses System Settings proxies (HTTP, HTTPS, SOCKS, PAC).
    static func sessionConfiguration(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = defaultStallWindowSeconds
        config.timeoutIntervalForResource = 60 * 60
        config.waitsForConnectivity = false
        if let proxyDict = environmentProxyDictionary(from: environment) {
            config.connectionProxyDictionary = proxyDict
        }
        return config
    }

    static func environmentProxyDictionary(from env: [String: String]) -> [AnyHashable: Any]? {
        let httpsEndpoint = firstNonEmpty(["HTTPS_PROXY", "https_proxy", "ALL_PROXY", "all_proxy"], in: env)
            .flatMap(parseProxyEndpoint)
        let httpEndpoint = firstNonEmpty(["HTTP_PROXY", "http_proxy", "ALL_PROXY", "all_proxy"], in: env)
            .flatMap(parseProxyEndpoint)

        var dict: [AnyHashable: Any] = [:]
        if let https = httpsEndpoint {
            if https.isSocks {
                dict[kCFNetworkProxiesSOCKSEnable as String] = 1
                dict[kCFNetworkProxiesSOCKSProxy as String] = https.host
                dict[kCFNetworkProxiesSOCKSPort as String] = https.port
            } else {
                dict[kCFNetworkProxiesHTTPSEnable as String] = 1
                dict[kCFNetworkProxiesHTTPSProxy as String] = https.host
                dict[kCFNetworkProxiesHTTPSPort as String] = https.port
            }
        }
        if let http = httpEndpoint {
            if http.isSocks {
                if dict[kCFNetworkProxiesSOCKSEnable as String] == nil {
                    dict[kCFNetworkProxiesSOCKSEnable as String] = 1
                    dict[kCFNetworkProxiesSOCKSProxy as String] = http.host
                    dict[kCFNetworkProxiesSOCKSPort as String] = http.port
                }
            } else {
                dict[kCFNetworkProxiesHTTPEnable as String] = 1
                dict[kCFNetworkProxiesHTTPProxy as String] = http.host
                dict[kCFNetworkProxiesHTTPPort as String] = http.port
            }
        }
        return dict.isEmpty ? nil : dict
    }

    private struct ProxyEndpoint {
        let host: String
        let port: Int
        let isSocks: Bool
    }

    private static func firstNonEmpty(_ keys: [String], in env: [String: String]) -> String? {
        for key in keys {
            if let value = env[key]?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
                return value
            }
        }
        return nil
    }

    private static func parseProxyEndpoint(_ raw: String) -> ProxyEndpoint? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let normalized = trimmed.contains("://") ? trimmed : "http://\(trimmed)"
        guard let components = URLComponents(string: normalized),
              let host = components.host, !host.isEmpty else {
            return nil
        }
        let scheme = components.scheme?.lowercased() ?? "http"
        let isSocks = scheme == "socks" || scheme == "socks4" || scheme == "socks5" || scheme == "socks5h"
        let defaultPort = isSocks ? 1080 : (scheme == "https" ? 443 : 80)
        return ProxyEndpoint(host: host, port: components.port ?? defaultPort, isSocks: isSocks)
    }

    func probeFastestMirrors() async -> [ModelManifest.Mirror] {
        let hf = ModelManifest.huggingFace
        let ms = ModelManifest.modelScope
        async let hfSpeed = probeSpeed(mirror: hf)
        async let msSpeed = probeSpeed(mirror: ms)
        let (a, b) = await (hfSpeed, msSpeed)
        return b > a ? [ms, hf] : [hf, ms]
    }

    func probeSpeed(mirror: ModelManifest.Mirror) async -> Double {
        guard let url = URL(string: ModelManifest.probeEntry.downloadURL(for: mirror)) else {
            return 0.0
        }
        var request = URLRequest(url: url)
        request.setValue("bytes=0-\(Self.probeByteTarget - 1)", forHTTPHeaderField: "Range")
        request.timeoutInterval = probeDeadlineSeconds

        let started = ContinuousClock.now
        let taskBox = OSAllocatedUnfairLock<(task: URLSessionDataTask?, cancelled: Bool)>(
            initialState: (nil, false)
        )
        let delegate = ProbeStreamDelegate(byteTarget: Self.probeByteTarget)
        let session = URLSession(configuration: baseConfiguration, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        let deadlineTask = Task {
            try? await Task.sleep(for: .seconds(probeDeadlineSeconds))
            guard !Task.isCancelled else { return }
            delegate.markDeadlineElapsed()
            let task = taskBox.withLock { $0.task }
            task?.cancel()
        }
        defer { deadlineTask.cancel() }

        let received = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Int64, Never>) in
                delegate.setCompletion { bytes in
                    continuation.resume(returning: bytes)
                }
                let task = session.dataTask(with: request)
                let alreadyCancelled = taskBox.withLock { state -> Bool in
                    state.task = task
                    return state.cancelled
                }
                if alreadyCancelled {
                    task.cancel()
                }
                task.resume()
            }
        } onCancel: {
            let task = taskBox.withLock { state -> URLSessionDataTask? in
                state.cancelled = true
                return state.task
            }
            task?.cancel()
        }

        guard !Task.isCancelled, received >= Self.probeMinBytes else { return 0.0 }
        let elapsed = started.duration(to: .now)
        let secs = max(0.05, Double(elapsed.components.seconds)
            + Double(elapsed.components.attoseconds) / 1e18)
        return Double(received) / secs
    }

    func downloadFile(
        from urlString: String,
        toPartURL partURL: URL,
        expectedBytes: Int64,
        onProgress: @escaping @Sendable (Int64) -> Void
    ) async -> ModelDownloadOutcome {
        guard let url = URL(string: urlString) else {
            return ModelDownloadOutcome(success: false, errorDescription: "Invalid URL")
        }

        var lastError = "Download failed"
        for attempt in 1...Self.maxAttempts {
            if Task.isCancelled {
                return ModelDownloadOutcome(success: false, errorDescription: "Cancelled")
            }

            var existingBytes = (try? FileManager.default.attributesOfItem(atPath: partURL.path)[.size] as? Int64) ?? 0
            if expectedBytes > 0 && existingBytes == expectedBytes {
                onProgress(existingBytes)
                return ModelDownloadOutcome(success: true, errorDescription: "")
            }
            if expectedBytes > 0 && existingBytes > expectedBytes {
                try? FileManager.default.removeItem(at: partURL)
                existingBytes = 0
            }

            var request = URLRequest(url: url)
            request.timeoutInterval = stallWindowSeconds
            if existingBytes > 0 {
                request.setValue("bytes=\(existingBytes)-", forHTTPHeaderField: "Range")
            }

            let transfer = await performChunkedTransfer(
                request: request,
                partURL: partURL,
                existingBytes: existingBytes,
                onProgress: onProgress
            )

            switch transfer {
            case .completed(let totalWritten):
                if expectedBytes <= 0 || totalWritten == expectedBytes {
                    return ModelDownloadOutcome(success: true, errorDescription: "")
                }
                lastError = "Incomplete transfer (\(totalWritten)/\(expectedBytes) bytes)"
            case .restartFromZero(let reason):
                try? FileManager.default.removeItem(at: partURL)
                lastError = reason
            case .stalled:
                // Fail over immediately to the other mirror on sustained stall (< 20 KB/s for 30 s).
                return ModelDownloadOutcome(
                    success: false,
                    errorDescription: "Stalled below \(Int(stallBytesPerSecond)) B/s for \(Int(stallWindowSeconds))s"
                )
            case .cancelled:
                return ModelDownloadOutcome(success: false, errorDescription: "Cancelled")
            case .failed(let reason):
                lastError = reason
            }

            if attempt < Self.maxAttempts {
                try? await Task.sleep(for: .milliseconds(300 * attempt))
            }
        }
        return ModelDownloadOutcome(success: false, errorDescription: lastError)
    }

    private enum TransferResult: Sendable {
        case completed(Int64)
        case restartFromZero(String)
        case stalled
        case cancelled
        case failed(String)
    }

    private struct TransferMonitor: Sendable {
        var bytesReceived: Int64 = 0
        var stalled = false
    }

    private func performChunkedTransfer(
        request: URLRequest,
        partURL: URL,
        existingBytes: Int64,
        onProgress: @escaping @Sendable (Int64) -> Void
    ) async -> TransferResult {
        let taskBox = OSAllocatedUnfairLock<(task: URLSessionDataTask?, cancelled: Bool)>(
            initialState: (nil, false)
        )
        let monitor = OSAllocatedUnfairLock<TransferMonitor>(initialState: TransferMonitor())

        let delegate = FileStreamDelegate(
            partURL: partURL,
            existingBytes: existingBytes,
            monitor: monitor,
            onProgress: onProgress
        )
        let session = URLSession(configuration: baseConfiguration, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        let minRate = stallBytesPerSecond
        let windowSec = stallWindowSeconds
        let tickInterval = Duration.milliseconds(min(1_000, max(50, Int((windowSec * 250).rounded()))))
        let watchdog = Task {
            var checkpointTime = ContinuousClock.now
            var checkpointBytes: Int64 = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: tickInterval)
                if Task.isCancelled { break }
                let received = monitor.withLock { $0.bytesReceived }
                let now = ContinuousClock.now
                let elapsed = checkpointTime.duration(to: now)
                let secs = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
                guard secs > 0 else { continue }
                let rate = Double(received - checkpointBytes) / secs
                if rate >= minRate {
                    checkpointTime = now
                    checkpointBytes = received
                } else if secs >= windowSec {
                    monitor.withLock { $0.stalled = true }
                    let task = taskBox.withLock { $0.task }
                    task?.cancel()
                    break
                }
            }
        }
        defer { watchdog.cancel() }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<TransferResult, Never>) in
                delegate.setCompletion { result in
                    continuation.resume(returning: result)
                }
                let task = session.dataTask(with: request)
                let alreadyCancelled = taskBox.withLock { state -> Bool in
                    state.task = task
                    return state.cancelled
                }
                if alreadyCancelled {
                    task.cancel()
                }
                task.resume()
            }
        } onCancel: {
            let task = taskBox.withLock { state -> URLSessionDataTask? in
                state.cancelled = true
                return state.task
            }
            task?.cancel()
        }
    }

    private final class ProbeStreamDelegate: NSObject, URLSessionDataDelegate {
        private struct State: Sendable {
            var received: Int64 = 0
            var statusOK = false
            var reachedTarget = false
            var deadlineElapsed = false
            var onComplete: (@Sendable (Int64) -> Void)?
        }

        private let byteTarget: Int64
        private let state = OSAllocatedUnfairLock(initialState: State())

        init(byteTarget: Int64) {
            self.byteTarget = byteTarget
        }

        func setCompletion(_ handler: @escaping @Sendable (Int64) -> Void) {
            state.withLock { $0.onComplete = handler }
        }

        func markDeadlineElapsed() {
            state.withLock { $0.deadlineElapsed = true }
        }

        func urlSession(
            _ session: URLSession,
            dataTask: URLSessionDataTask,
            didReceive response: URLResponse,
            completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
        ) {
            if let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
                state.withLock { $0.statusOK = true }
                completionHandler(.allow)
            } else {
                completionHandler(.cancel)
            }
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            let shouldCancel = state.withLock { s -> Bool in
                guard s.statusOK else { return false }
                s.received += Int64(data.count)
                if s.received >= byteTarget {
                    s.reachedTarget = true
                    return true
                }
                return false
            }
            if shouldCancel {
                dataTask.cancel()
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            let (finish, result) = state.withLock { s -> ((@Sendable (Int64) -> Void)?, Int64) in
                let cb = s.onComplete
                s.onComplete = nil
                guard s.statusOK else { return (cb, 0) }
                if let error {
                    let nsError = error as NSError
                    let isCancelled = nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled
                    guard isCancelled && (s.reachedTarget || s.deadlineElapsed) else {
                        return (cb, 0)
                    }
                }
                return (cb, s.received)
            }
            finish?(result)
        }
    }

    private final class FileStreamDelegate: NSObject, URLSessionDataDelegate {
        private struct State: Sendable {
            var fd: Int32 = -1
            var written: Int64 = 0
            var lastReportAt: ContinuousClock.Instant = .now
            var rejectedOutcome: TransferResult?
            var onComplete: (@Sendable (TransferResult) -> Void)?
        }

        private let partURL: URL
        private let existingBytes: Int64
        private let monitor: OSAllocatedUnfairLock<TransferMonitor>
        private let onProgress: @Sendable (Int64) -> Void
        private let state = OSAllocatedUnfairLock(initialState: State())

        init(
            partURL: URL,
            existingBytes: Int64,
            monitor: OSAllocatedUnfairLock<TransferMonitor>,
            onProgress: @escaping @Sendable (Int64) -> Void
        ) {
            self.partURL = partURL
            self.existingBytes = existingBytes
            self.monitor = monitor
            self.onProgress = onProgress
        }

        func setCompletion(_ handler: @escaping @Sendable (TransferResult) -> Void) {
            state.withLock { $0.onComplete = handler }
        }

        func urlSession(
            _ session: URLSession,
            dataTask: URLSessionDataTask,
            didReceive response: URLResponse,
            completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
        ) {
            guard let http = response as? HTTPURLResponse else {
                state.withLock { $0.rejectedOutcome = .failed("Invalid server response") }
                completionHandler(.cancel)
                return
            }

            if http.statusCode == 416 {
                state.withLock { $0.rejectedOutcome = .restartFromZero("HTTP 416 Range Not Satisfiable") }
                completionHandler(.cancel)
                return
            }

            let resuming: Bool
            if http.statusCode == 206 {
                let contentRange = http.value(forHTTPHeaderField: "Content-Range")?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard contentRange.hasPrefix("bytes \(existingBytes)-") else {
                    state.withLock { $0.rejectedOutcome = .restartFromZero("Mismatched Content-Range: \(contentRange)") }
                    completionHandler(.cancel)
                    return
                }
                resuming = existingBytes > 0
            } else if http.statusCode == 200 {
                resuming = false
            } else {
                state.withLock { $0.rejectedOutcome = .failed("HTTP \(http.statusCode)") }
                completionHandler(.cancel)
                return
            }

            let flags: Int32 = resuming ? (O_WRONLY | O_APPEND) : (O_WRONLY | O_CREAT | O_TRUNC)
            let openedFD = partURL.path.withCString { Darwin.open($0, flags, mode_t(0o644)) }
            guard openedFD >= 0 else {
                let message = String(cString: Darwin.strerror(errno))
                state.withLock {
                    $0.rejectedOutcome = resuming
                        ? .restartFromZero("Resume target unavailable: \(message)")
                        : .failed(message)
                }
                completionHandler(.cancel)
                return
            }
            let initialWritten: Int64 = resuming ? existingBytes : 0
            state.withLock { s in
                s.fd = openedFD
                s.written = initialWritten
                s.lastReportAt = .now
            }
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            let (fd, rejected) = state.withLock { ($0.fd, $0.rejectedOutcome != nil) }
            guard !rejected, fd >= 0 else { return }

            let writeError: String? = data.withUnsafeBytes { rawBuffer -> String? in
                guard let base = rawBuffer.baseAddress else { return nil }
                var offset = 0
                while offset < rawBuffer.count {
                    let n = Darwin.write(fd, base.advanced(by: offset), rawBuffer.count - offset)
                    if n < 0 {
                        if errno == EINTR { continue }
                        return String(cString: Darwin.strerror(errno))
                    }
                    offset += n
                }
                return nil
            }

            if let writeError {
                state.withLock { $0.rejectedOutcome = .failed(writeError) }
                dataTask.cancel()
                return
            }

            let count = Int64(data.count)
            monitor.withLock { $0.bytesReceived += count }
            let reportValue: Int64? = state.withLock { s in
                s.written += count
                let now = ContinuousClock.now
                if s.lastReportAt.duration(to: now) >= .milliseconds(200) {
                    s.lastReportAt = now
                    return s.written
                }
                return nil
            }
            if let reportValue {
                onProgress(reportValue)
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            let snapshot = state.withLock { s -> (fd: Int32, written: Int64, rejected: TransferResult?, finish: (@Sendable (TransferResult) -> Void)?) in
                let current = (s.fd, s.written, s.rejectedOutcome, s.onComplete)
                s.fd = -1
                s.onComplete = nil
                return current
            }
            var ioError: String?
            if snapshot.fd >= 0 {
                if Darwin.fsync(snapshot.fd) != 0 {
                    ioError = String(cString: Darwin.strerror(errno))
                }
                if Darwin.close(snapshot.fd) != 0 && ioError == nil {
                    ioError = String(cString: Darwin.strerror(errno))
                }
            }

            if let rejected = snapshot.rejected {
                snapshot.finish?(rejected)
                return
            }
            if monitor.withLock({ $0.stalled }) {
                snapshot.finish?(.stalled)
                return
            }
            if let error {
                let nsError = error as NSError
                if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorTimedOut {
                    snapshot.finish?(.stalled)
                } else if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
                    snapshot.finish?(.cancelled)
                } else {
                    snapshot.finish?(.failed(error.localizedDescription))
                }
                return
            }
            if let ioError {
                snapshot.finish?(.restartFromZero("Disk flush failed: \(ioError)"))
                return
            }
            onProgress(snapshot.written)
            snapshot.finish?(.completed(snapshot.written))
        }
    }
}
