import Darwin
import Foundation
import os

enum LlamaServerStatus: Equatable, Sendable {
    case stopped
    case starting
    case running(port: Int, modelName: String)
    case failed(String)

    var localizedSummary: String {
        switch self {
        case .stopped: String(localized: "Stopped")
        case .starting: String(localized: "Starting…")
        case .running(let port, let model): String(localized: "Running on 127.0.0.1:\(port) (\(model))")
        case .failed(let message): String(localized: "Failed: \(message)")
        }
    }
}

enum LlamaServerError: LocalizedError {
    case binaryNotFound
    case modelNotFound(String)
    case portAllocationFailed
    case startupFailed(String)
    case startupTimedOut(Int, String)

    var errorDescription: String? {
        switch self {
        case .binaryNotFound:
            String(localized: "Bundled llama-server binary could not be found.")
        case .modelNotFound(let path):
            String(localized: "Translation model file is missing: \(path)")
        case .portAllocationFailed:
            String(localized: "Could not allocate a local port for llama-server.")
        case .startupFailed(let detail):
            String(localized: "llama-server exited before becoming ready: \(detail)")
        case .startupTimedOut(let port, let tail):
            String(localized: "llama-server on port \(port) did not become ready in time. \(tail)")
        }
    }
}

/// Manages the lifecycle of the bundled `llama-server` process on `127.0.0.1`.
/// Ensures strict cleanup on pause, stop, or app termination so no orphan process remains.
actor LlamaServerManager {
    struct LaunchConfiguration: Equatable, Sendable {
        let modelURL: URL
        let nGPULayers: Int
        let contextSize: Int
        let threads: Int
        let promptCache: Bool
        let cacheRAMMiB: Int
        let startupTimeoutSeconds: TimeInterval

        init(
            modelURL: URL,
            nGPULayers: Int = 99,
            contextSize: Int = 4096,
            threads: Int = 4,
            promptCache: Bool = true,
            cacheRAMMiB: Int = 2048,
            startupTimeoutSeconds: TimeInterval = 120
        ) {
            self.modelURL = modelURL
            self.nGPULayers = nGPULayers
            self.contextSize = contextSize
            self.threads = threads
            self.promptCache = promptCache
            self.cacheRAMMiB = cacheRAMMiB
            self.startupTimeoutSeconds = startupTimeoutSeconds
        }
    }

    private var process: Process?
    private let activePID = OSAllocatedUnfairLock<pid_t?>(initialState: nil)
    private var activePort: Int?
    private var activeModelURL: URL?
    private var logFileURL: URL?
    private var launchGeneration: UInt64 = 0
    private var status: LlamaServerStatus = .stopped
    private let onStatusChange: (@Sendable (LlamaServerStatus) -> Void)?

    init(onStatusChange: (@Sendable (LlamaServerStatus) -> Void)? = nil) {
        self.onStatusChange = onStatusChange
    }

    var currentStatus: LlamaServerStatus { status }
    var currentPort: Int? { activePort }

    private func setStatus(_ newStatus: LlamaServerStatus) {
        status = newStatus
        onStatusChange?(newStatus)
    }

    /// Locate `llama-server`: bundled `Contents/Helpers/llama/llama-server` first, then
    /// `Contents/MacOS/llama-server`, local repository `Vendor/llama.cpp/llama-server`,
    /// and standard Homebrew locations.
    static func findBinary(bundleURL: URL = Bundle.main.bundleURL) -> URL? {
        let fm = FileManager.default
        var candidates: [URL] = [
            bundleURL.appending(path: "Contents/Helpers/llama/llama-server"),
            bundleURL.appending(path: "Contents/MacOS/llama-server"),
        ]
        if let executableDir = Bundle.main.executableURL?.deletingLastPathComponent() {
            candidates.append(executableDir.appending(path: "llama-server"))
            candidates.append(executableDir.deletingLastPathComponent().appending(path: "Helpers/llama/llama-server"))
        }
        // Development / XCTest fallback relative to cwd.
        candidates.append(URL(fileURLWithPath: fm.currentDirectoryPath).appending(path: "Vendor/llama.cpp/llama-server"))
        candidates.append(URL(fileURLWithPath: "/opt/homebrew/bin/llama-server"))
        candidates.append(URL(fileURLWithPath: "/usr/local/bin/llama-server"))

        return candidates.first { fm.isExecutableFile(atPath: $0.path) }
    }

    /// Compute performance, KV cache, and non-thinking CLI flags supported by this `llama-server` build
    /// based on `--help` output.
    static func lowPowerArguments(
        threads: Int,
        promptCache: Bool,
        cacheRAMMiB: Int = 2048,
        helpText: String
    ) -> [String] {
        var args: [String] = []
        if threads > 0 {
            args.append(contentsOf: ["-t", "\(threads)", "-tb", "\(threads)"])
        }
        if helpText.contains("--poll") {
            args.append(contentsOf: ["--poll", "0"])
        }
        if helpText.contains("--reasoning") {
            args.append(contentsOf: ["--reasoning", "off"])
        }
        if promptCache {
            if helpText.contains("--cache-ram") {
                args.append(contentsOf: ["--cache-ram", "\(max(128, cacheRAMMiB))"])
            }
        } else {
            if helpText.contains("--cache-ram") {
                args.append(contentsOf: ["--cache-ram", "0"])
            }
            if helpText.contains("--ctx-checkpoints") {
                args.append(contentsOf: ["--ctx-checkpoints", "0"])
            }
        }
        return args
    }

    /// Probe `llama-server --help` output once so unsupported optional flags are never passed.
    private static func readHelpText(binaryURL: URL) -> String {
        let proc = Process()
        proc.executableURL = binaryURL
        proc.arguments = ["--help"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        do {
            try proc.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            return String(decoding: data, as: UTF8.self)
        } catch {
            return ""
        }
    }

    /// Allocate an ephemeral free TCP port on `127.0.0.1`.
    static func findFreeLoopbackPort() throws -> Int {
        let sock = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard sock >= 0 else { throw LlamaServerError.portAllocationFailed }
        defer { Darwin.close(sock) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(sock, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else { throw LlamaServerError.portAllocationFailed }

        var boundAddr = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &boundAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.getsockname(sock, sockPtr, &length)
            }
        }
        guard nameResult == 0 else { throw LlamaServerError.portAllocationFailed }
        return Int(UInt16(bigEndian: boundAddr.sin_port))
    }

    /// Start `llama-server` for `config` and wait until `/health` returns HTTP 200.
    /// Returns the loopback port on which the server is listening.
    @discardableResult
    func start(config: LaunchConfiguration) async throws -> Int {
        try Task.checkCancellation()
        if let proc = process, proc.isRunning, let port = activePort,
           activeModelURL == config.modelURL {
            let reuseGeneration = launchGeneration
            let healthy = await Self.isHealthy(port: port)
            try Task.checkCancellation()
            guard launchGeneration == reuseGeneration else {
                throw CancellationError()
            }
            if healthy, self.process === proc {
                setStatus(.running(port: port, modelName: config.modelURL.lastPathComponent))
                return port
            }
        }

        // Claim a monotonic generation BEFORE any await so concurrent start()/stop() cannot interleave.
        launchGeneration &+= 1
        let myGeneration = launchGeneration

        if let priorProc = detachCurrentProcess() {
            await Self.terminateProcess(priorProc)
            guard launchGeneration == myGeneration else {
                throw CancellationError()
            }
            if Task.isCancelled {
                setStatus(.stopped)
                throw CancellationError()
            }
        }

        guard FileManager.default.fileExists(atPath: config.modelURL.path) else {
            let err = LlamaServerError.modelNotFound(config.modelURL.path)
            setStatus(.failed(err.localizedDescription))
            throw err
        }

        guard let binaryURL = Self.findBinary() else {
            let err = LlamaServerError.binaryNotFound
            setStatus(.failed(err.localizedDescription))
            throw err
        }

        let port = try Self.findFreeLoopbackPort()
        setStatus(.starting)

        let helpText = Self.readHelpText(binaryURL: binaryURL)
        var arguments = [
            "-m", config.modelURL.path,
            "--host", "127.0.0.1",
            "--port", "\(port)",
            "-ngl", "\(config.nGPULayers)",
            "-c", "\(config.contextSize)",
            "-np", "1",
        ]
        arguments.append(contentsOf: Self.lowPowerArguments(
            threads: config.threads,
            promptCache: config.promptCache,
            cacheRAMMiB: config.cacheRAMMiB,
            helpText: helpText
        ))

        let logURL = FileManager.default.temporaryDirectory
            .appending(path: "samewave-llama-server-\(port).log")
        FileManager.default.createFile(atPath: logURL.path, contents: nil)
        let logHandle = try FileHandle(forWritingTo: logURL)

        let proc = Process()
        proc.executableURL = binaryURL
        proc.arguments = arguments
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = logHandle
        proc.standardError = logHandle

        do {
            try proc.run()
        } catch {
            try? logHandle.close()
            setStatus(.failed(error.localizedDescription))
            throw LlamaServerError.startupFailed(error.localizedDescription)
        }
        try? logHandle.close()

        self.process = proc
        self.activePID.withLock { $0 = proc.processIdentifier }
        self.activePort = port
        self.activeModelURL = config.modelURL
        self.logFileURL = logURL

        do {
            try await waitUntilHealthy(
                port: port,
                process: proc,
                generation: myGeneration,
                timeoutSeconds: config.startupTimeoutSeconds
            )
            guard launchGeneration == myGeneration else {
                detachIfMatches(proc)
                await Self.terminateProcess(proc)
                throw CancellationError()
            }
            setStatus(.running(port: port, modelName: config.modelURL.lastPathComponent))
            return port
        } catch {
            detachIfMatches(proc)
            await Self.terminateProcess(proc)
            if launchGeneration == myGeneration {
                if error is CancellationError {
                    setStatus(.stopped)
                } else {
                    setStatus(.failed(error.localizedDescription))
                }
            }
            throw error
        }
    }

    private func waitUntilHealthy(
        port: Int,
        process: Process,
        generation: UInt64,
        timeoutSeconds: TimeInterval
    ) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(timeoutSeconds))
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            guard launchGeneration == generation else { throw CancellationError() }
            if await Self.isHealthy(port: port) {
                guard launchGeneration == generation else { throw CancellationError() }
                return
            }
            if !process.isRunning {
                let tail = readLogTail(maxLines: 15)
                throw LlamaServerError.startupFailed(
                    "exit status \(process.terminationStatus)\(tail.isEmpty ? "" : "\n\(tail)")"
                )
            }
            try await Task.sleep(for: .milliseconds(200))
        }
        throw LlamaServerError.startupTimedOut(port, readLogTail(maxLines: 15))
    }

    static func isHealthy(port: Int) async -> Bool {
        guard let url = URL(string: "http://127.0.0.1:\(port)/health") else { return false }
        var request = URLRequest(url: url)
        request.timeoutInterval = 2.0
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            return (response as? HTTPURLResponse)?.statusCode == 200
        } catch {
            return false
        }
    }

    func readLogTail(maxLines: Int = 20) -> String {
        guard let logFileURL,
              let content = try? String(contentsOf: logFileURL, encoding: .utf8) else {
            return ""
        }
        let lines = content.split(whereSeparator: \.isNewline)
        return lines.suffix(maxLines).joined(separator: "\n")
    }

    func stop() async {
        launchGeneration &+= 1
        let stopGeneration = launchGeneration
        guard let proc = detachCurrentProcess() else {
            if status != .stopped { setStatus(.stopped) }
            return
        }
        await Self.terminateProcess(proc)
        if launchGeneration == stopGeneration {
            setStatus(.stopped)
        }
    }

    private func detachCurrentProcess() -> Process? {
        let proc = process
        process = nil
        activePID.withLock { $0 = nil }
        activePort = nil
        activeModelURL = nil
        return proc
    }

    private func detachIfMatches(_ proc: Process) {
        if process === proc {
            _ = detachCurrentProcess()
        }
    }

    private static func terminateProcess(_ proc: Process) async {
        if proc.isRunning {
            proc.terminate()
            let deadline = ContinuousClock.now.advanced(by: .seconds(2))
            while proc.isRunning && ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(50))
            }
            if proc.isRunning {
                kill(proc.processIdentifier, SIGKILL)
            }
            proc.waitUntilExit()
        }
    }

    /// Synchronous termination safe for `applicationWillTerminate` (no actor hop before exit).
    nonisolated func terminateImmediately() {
        let pid = activePID.withLock { current -> pid_t? in
            let value = current
            current = nil
            return value
        }
        if let pid, pid > 0 {
            kill(pid, SIGTERM)
        }
    }
}
