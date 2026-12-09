import CFNetwork
import Darwin
import Foundation
import Observation
import os

/// Exact file manifest and expected byte sizes for local inference model artifacts on Hugging Face and ModelScope.
enum ModelManifest {
    static let qwenFilename = "Qwen3.5-2B-Q4_K_M.gguf"
    static let parakeetDir = "sherpa-onnx-nemo-parakeet-tdt-0.6b-v2-int8"
    static let parakeetTokensRelativePath = "\(parakeetDir)/tokens.txt"
    static let parakeetJoinerRelativePath = "\(parakeetDir)/joiner.int8.onnx"
    static let parakeetDecoderRelativePath = "\(parakeetDir)/decoder.int8.onnx"
    static let parakeetEncoderRelativePath = "\(parakeetDir)/encoder.int8.onnx"
    static let opusMTDir = "opus-mt-en-zh-ct2"
    static let sileroVADFilename = "silero_vad.onnx"
    static let titanetFilename = "nemo_en_titanet_small.onnx"

    struct Mirror: Sendable, Equatable {
        let name: String
        let baseURL: String
        let browseURL: String
    }

    static let huggingFace = Mirror(
        name: "Hugging Face",
        baseURL: "https://huggingface.co/funnyQZQ/undertext-models/resolve/main",
        browseURL: "https://huggingface.co/funnyQZQ/undertext-models/tree/main"
    )

    static let modelScope = Mirror(
        name: "ModelScope",
        baseURL: "https://modelscope.cn/models/funnyqzq/undertext-models/resolve/master",
        browseURL: "https://modelscope.cn/models/funnyqzq/undertext-models/files"
    )

    static let probeRelativePath = parakeetEncoderRelativePath

    enum GroupID: String, CaseIterable, Identifiable, Sendable {
        case parakeet
        case sileroVAD
        case titanet
        case opusMT
        case qwen

        var id: String { rawValue }

        var localizedTitle: String {
            switch self {
            case .parakeet: String(localized: "Speech Recognition (Parakeet-TDT 0.6B)")
            case .sileroVAD: String(localized: "Voice Activity Detection (Silero VAD)")
            case .titanet: String(localized: "Speaker Identification (TitaNet-small)")
            case .opusMT: String(localized: "Instant Draft Translation (Opus-MT)")
            case .qwen: String(localized: "Translation Model (Qwen3.5-2B)")
            }
        }
    }

    struct FileEntry: Equatable, Sendable, Identifiable {
        var id: String { relativePath }
        let group: GroupID
        let relativePath: String
        let expectedBytes: Int64
    }

    static let allFiles: [FileEntry] = [
        FileEntry(group: .sileroVAD, relativePath: sileroVADFilename, expectedBytes: 643_854),
        FileEntry(group: .parakeet, relativePath: parakeetTokensRelativePath, expectedBytes: 9_384),
        FileEntry(group: .parakeet, relativePath: parakeetJoinerRelativePath, expectedBytes: 1_739_080),
        FileEntry(group: .parakeet, relativePath: parakeetDecoderRelativePath, expectedBytes: 7_257_753),
        FileEntry(group: .parakeet, relativePath: parakeetEncoderRelativePath, expectedBytes: 652_184_296),
        FileEntry(group: .titanet, relativePath: titanetFilename, expectedBytes: 40_257_283),
        FileEntry(group: .opusMT, relativePath: "\(opusMTDir)/config.json", expectedBytes: 215),
        FileEntry(group: .opusMT, relativePath: "\(opusMTDir)/source.spm", expectedBytes: 806_435),
        FileEntry(group: .opusMT, relativePath: "\(opusMTDir)/target.spm", expectedBytes: 804_600),
        FileEntry(group: .opusMT, relativePath: "\(opusMTDir)/shared_vocabulary.json", expectedBytes: 1_303_887),
        FileEntry(group: .opusMT, relativePath: "\(opusMTDir)/model.bin", expectedBytes: 155_502_615),
        FileEntry(group: .qwen, relativePath: qwenFilename, expectedBytes: 1_280_835_840),
    ]

    static func files(in group: GroupID) -> [FileEntry] {
        allFiles.filter { $0.group == group }
    }

    static func requiredGroups(
        translateToChinese: Bool,
        draftTranslationEnabled: Bool,
        speakerLabelsEnabled: Bool
    ) -> [GroupID] {
        var groups: [GroupID] = [.sileroVAD, .parakeet]
        if speakerLabelsEnabled {
            groups.append(.titanet)
        }
        if translateToChinese {
            if draftTranslationEnabled {
                groups.append(.opusMT)
            }
            groups.append(.qwen)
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
    let customFilename: String?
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
/// resumable `.part` downloads, and `bpe.vocab` provisioning.
@MainActor
@Observable
final class ModelManager {
    private let settings: EngineSettings
    private(set) var groupStatuses: [ModelGroupStatus] = []
    private(set) var availableGGUFModels: [String] = [ModelManifest.qwenFilename]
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

    var missingDownloadFiles: [ModelManifest.FileEntry] {
        missingRequiredGroups.flatMap(\.missingFiles)
    }

    var isDownloading: Bool {
        switch downloadProgress.state {
        case .probing, .downloading: true
        default: false
        }
    }

    func refreshStatus() {
        let dir = settings.modelsDirectoryURL
        let fm = FileManager.default
        let requiredSet = Set(ModelManifest.requiredGroups(
            translateToChinese: settings.translateToChinese,
            draftTranslationEnabled: settings.draftTranslationEnabled,
            speakerLabelsEnabled: settings.needsDiarization
        ))

        var statuses: [ModelGroupStatus] = []
        for group in ModelManifest.GroupID.allCases {
            let isRequired = requiredSet.contains(group)
            if group == .qwen && settings.commitModelFilename != ModelManifest.qwenFilename {
                let customURL = dir.appending(path: settings.commitModelFilename)
                let exists = fm.fileExists(atPath: customURL.path)
                let size = (try? fm.attributesOfItem(atPath: customURL.path)[.size] as? Int64) ?? 0
                statuses.append(ModelGroupStatus(
                    group: .qwen,
                    isRequired: isRequired,
                    isInstalled: exists,
                    totalBytes: size,
                    missingFiles: exists ? [] : [
                        ModelManifest.FileEntry(
                            group: .qwen,
                            relativePath: settings.commitModelFilename,
                            expectedBytes: 0
                        ),
                    ],
                    customFilename: settings.commitModelFilename
                ))
                continue
            }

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
                missingFiles: missing,
                customFilename: nil
            ))
        }
        groupStatuses = statuses

        // Ensure `bpe.vocab` is provisioned whenever Parakeet `tokens.txt` is already on disk.
        let tokensURL = dir.appending(path: ModelManifest.parakeetTokensRelativePath)
        if fm.fileExists(atPath: tokensURL.path) {
            _ = try? ParakeetBPEVocabGenerator.ensureBPEVocab(fromTokensURL: tokensURL)
        }

        discoverAvailableGGUFModels(in: dir)
    }

    private func discoverAvailableGGUFModels(in directory: URL) {
        let fm = FileManager.default
        var found: [String] = []
        if let items = try? fm.contentsOfDirectory(atPath: directory.path) {
            found = items
                .filter { $0.lowercased().hasSuffix(".gguf") && !$0.hasSuffix(".part") }
                .sorted()
        }
        if !found.contains(ModelManifest.qwenFilename) {
            found.insert(ModelManifest.qwenFilename, at: 0)
        }
        if !found.contains(settings.commitModelFilename) {
            found.append(settings.commitModelFilename)
        }
        availableGGUFModels = found
    }

    static func isFileValid(atPath path: String, expectedBytes: Int64) -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let size = attrs[.size] as? Int64 else {
            return false
        }
        if expectedBytes > 0 {
            return size == expectedBytes
        }
        return size > 0
    }

    /// Download all missing required models (or all 5 default models when `includeOptional` is true).
    func startDownload(includeOptional: Bool = false) {
        guard !isDownloading else { return }
        refreshStatus()

        let entries: [ModelManifest.FileEntry]
        if includeOptional {
            entries = groupStatuses
                .filter { $0.customFilename == nil }
                .flatMap(\.missingFiles)
        } else {
            entries = missingRequiredGroups
                .filter { $0.customFilename == nil }
                .flatMap(\.missingFiles)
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
                let url = "\(mirror.baseURL)/\(entry.relativePath)"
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

        let tokensURL = modelsDir.appending(path: ModelManifest.parakeetTokensRelativePath)
        if FileManager.default.fileExists(atPath: tokensURL.path) {
            _ = try? ParakeetBPEVocabGenerator.ensureBPEVocab(fromTokensURL: tokensURL)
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
        guard let url = URL(string: "\(mirror.baseURL)/\(ModelManifest.probeRelativePath)") else {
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
