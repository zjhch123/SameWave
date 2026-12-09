import Foundation

/// Optional JSONL event logger for end-to-end ASR, diarization, and translation latency profiling.
actor LatencyEventLog {
    private let fileURL: URL
    private let startedAt: ContinuousClock.Instant
    private var handle: FileHandle?

    init(fileURL: URL) throws {
        self.fileURL = fileURL
        self.startedAt = .now
        let fm = FileManager.default
        try fm.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        fm.createFile(atPath: fileURL.path, contents: nil)
        self.handle = try FileHandle(forWritingTo: fileURL)
    }

    func record(_ event: String, payload: [String: String]) {
        guard let handle else { return }
        let elapsed = startedAt.duration(to: .now)
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        var object: [String: Any] = [
            "t": (seconds * 1000.0).rounded() / 1000.0,
            "event": event,
        ]
        for (k, v) in payload { object[k] = v }
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else {
            return
        }
        var line = data
        line.append(0x0A)
        try? handle.write(contentsOf: line)
    }

    func close() {
        try? handle?.close()
        handle = nil
    }
}
