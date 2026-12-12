import AVFoundation
import Foundation
import XCTest
@testable import SameWave

@MainActor
final class RealFiveModelSmokeTests: XCTestCase {
    func testChannelHotSwitchKeepsRealTranslationServerWarm() async throws {
        guard ProcessInfo.processInfo.environment["SAMEWAVE_RUN_REAL_SMOKE"] == "1" else {
            throw XCTSkip("Set SAMEWAVE_RUN_REAL_SMOKE=1 to verify warm models across source switches.")
        }
        let manager = LlamaServerManager()
        let pipeline = LocalSpeechPipeline(
            config: LocalPipelineConfiguration(
                modelsDirectoryURL: EngineSettings.defaultModelsDirectoryURL,
                resolvedASRTier: .lightweightSinglePass,
                resolvedTranslationTier: .lightweight1_8B,
                translateToChinese: true, draftTranslationEnabled: true,
                commitModelFilename: ModelManifest.hyMT3_1_8BFilename,
                smartTurnEnabled: true, needsDiarization: false,
                speakerTrackerConfig: SpeakerTrackerConfig(), initialSpeakerTracker: nil,
                vadChunkedConfig: VadChunkedConfig(),
                translationSchedulerConfig: TranslationSchedulerConfig(),
                powerSavingMode: false, latencyEventLogEnabled: false, vocabulary: [],
                meetingTopic: nil,
                captureClock: MeetingCaptureClock(baseOffsetSeconds: 45),
                initialNextSentenceID: 0, restoredSections: []
            ), llamaManager: manager, onStatus: { _ in }, onBoardPublish: { _ in }
        )
        do {
            try await pipeline.start()
            let startedPort = await manager.currentPort
            let port = try XCTUnwrap(startedPort)
            _ = try await pipeline.openMicrophoneChannel()
            let loaded = try await pipeline.prepareSystemDiarization(enabled: true)
            XCTAssertTrue(loaded)
            _ = try await pipeline.openSystemChannel()
            for _ in 0..<3 {
                await pipeline.closeMicrophoneChannel()
                _ = try await pipeline.openMicrophoneChannel()
                await pipeline.closeSystemChannel()
                _ = try await pipeline.openSystemChannel()
                let activePort = await manager.currentPort
                XCTAssertEqual(activePort, port)
                let healthy = await LlamaServerManager.isHealthy(port: port)
                XCTAssertTrue(healthy)
            }
            await pipeline.updateVocabulary(["SameWave"])
            let result = await pipeline.finishAndStop()
            XCTAssertTrue(result.translationsDone)
            XCTAssertNotNil(result.speakerTracker)
            let stoppedPort = await manager.currentPort
            XCTAssertNil(stoppedPort)
        } catch {
            await pipeline.abort()
            throw error
        }
    }

    struct FragmentReplay {
        let index: Int
        let source: String
        let context: [TranslationContextPair]
    }

    static let fragmentReplays: [FragmentReplay] = [
        .init(index: 58, source: "Um", context: [
            .init(english: "We we have done the code finish before this week, so we s we have some time to do the bug fix, like also the validation here.",
                  chinese: "我们本周之前已经完成了代码，所以我们有时间进行 bug 修复，包括这里的验证。"),
            .init(english: "And uh next uh for the IAS, hi Ala and Alex, can you update the status?",
                  chinese: "嗯，接下来，IAS 方面，嗨，阿拉和亚历克斯，能否更新一下进度？"),
            .init(english: "Uh yeah I can provide an update.", chinese: "嗯，是的，我能够提供更新。")
        ]),
        .init(index: 176, source: "Um", context: [
            .init(english: "So this is solution.", chinese: "所以这就是解决方案。"),
            .init(english: "So, based on in short is after Yamphos PR is in, we will leverage that to also maybe re also require to discuss with store to supporting the IAS scenario.",
                  chinese: "所以，基于在简短的在 Yamphos PR 之后，我们将利用这一点，也许还需要与商店讨论以支持IAS场景。"),
            .init(english: "But the overall solution is at a search for folder above configuration.",
                  chinese: "但整体解决方案是在搜索文件夹上方的配置。")
        ]),
        .init(index: 206, source: "My explain.", context: [
            .init(english: "Then we know that store agreed for this solution.", chinese: "然后我们知道，客户同意了这个解决方案。"),
            .init(english: "Then for IAS we just need to change.", chinese: "然后对于IAS，我们只需要修改。"),
            .init(english: "to support the the you know I that needs to be changed.",
                  chinese: "为了支持那个需要修改的部分，我知道那个需要修改的部分。")
        ]),
        .init(index: 230, source: "Um", context: [
            .init(english: "Or", chinese: "或者"),
            .init(english: "Yeah, so then you are going to", chinese: "是的，那么接下来您就会进入搜索文件夹，对吗？"),
            .init(english: "Oh i see I we compare AM index and then they're giving me the data, and then you are going to double check.",
                  chinese: "哦，我明白了。我们比较 AM 指数，然后他们给我提供数据，接下来您会进行双重检查。")
        ]),
        .init(index: 247, source: "I", context: [
            .init(english: "So that's what I mentioned.", chinese: "所以，这就是我刚才提到的。"),
            .init(english: "So much for the", chinese: "所以，到此为止。"),
            .init(english: "We are well over to", chinese: "我们已经顺利到达")
        ]),
        .init(index: 321, source: "The", context: [
            .init(english: "Folder is the need to be created.", chinese: "文件夹是必须创建的。"),
            .init(english: "In my understanding, it is a later case because.", chinese: "根据我的理解，这是一个后续的情况，因为。"),
            .init(english: "That's a different um", chinese: "那是一种不同的情况，嗯。")
        ])
    ]

    /// Silent live smoke test verifying the Lightweight tier (`Qwen3-ASR 0.6B` + `Hy-MT3-1.8B` + Smart Turn v3.2 + AGC + TitaNet)
    /// AND local rolling refinement (`Qwen3.5-9B` or `Gemma-4-26B-A4B`) end to end in pure Swift 6!
    func testEndToEndLightweightAndLocalRollingRefinerSmoke() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["SAMEWAVE_RUN_REAL_SMOKE"] == "1" else {
            throw XCTSkip("Set SAMEWAVE_RUN_REAL_SMOKE=1 to run the silent v2 real-model tier smoke test.")
        }

        let modelsDir = EngineSettings.defaultModelsDirectoryURL
        let vadURL = modelsDir.appending(path: ModelManifest.sileroVADFilename)
        let smartTurnDir = modelsDir.appending(path: ModelManifest.smartTurnDir)
        let qwen06BDir = modelsDir.appending(path: ModelManifest.qwen3ASR0_6BDir)
        let titanetURL = modelsDir.appending(path: ModelManifest.titanetFilename)
        let opusDir = modelsDir.appending(path: ModelManifest.opusMTDir)
        let hyMT18BURL = modelsDir.appending(path: ModelManifest.hyMT3_1_8BFilename)
        let rollingFilename = env["SAMEWAVE_SMOKE_ROLLING_MODEL"] ?? ModelManifest.localRefinerQwen35_9BFilename
        let rollingURL = modelsDir.appending(path: rollingFilename)

        for url in [vadURL, smartTurnDir.appending(path: "model.safetensors"),
                    qwen06BDir.appending(path: "model.safetensors"), titanetURL,
                    opusDir.appending(path: "model.bin"), hyMT18BURL, rollingURL] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "Missing model file: \(url.path)")
        }

        // Synthesize silent WAV strictly to file (-o), ZERO speaker playback.
        let tempDir = FileManager.default.temporaryDirectory.appending(path: "SameWaveV2Smoke-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let aiffURL = tempDir.appending(path: "speech.aiff")
        let wavURL = tempDir.appending(path: "speech_16k.wav")
        let spokenScript =
            "Welcome everyone to the SameWave release review. " +
            "We verified the Store cache and the XPay rollout schedule for Friday morning."
        try runProcess("/usr/bin/say", arguments: ["-v", "Samantha", "-r", "175", "-o", aiffURL.path, spokenScript])
        try runProcess("/usr/bin/afconvert", arguments: [
            "-f", "WAVE", "-d", "LEF32@16000", "-c", "1", aiffURL.path, wavURL.path
        ])
        let audioSamples = try loadMonoFloatSamples(url: wavURL)
        let paddedAudio = [Float](repeating: 0, count: 8_000) + audioSamples + [Float](repeating: 0, count: 16_000)
        let vocabulary = ["SameWave", "Store -> 存储层", "XPay"]

        // 1. Lightweight MLX ASR + Smart Turn v3.2 + Silero VAD + AGC + TitaNet
        let runtime = MLXAudioRuntime()
        try await runtime.load(.init(
            resolvedTier: .lightweightSinglePass,
            parakeetDirectoryURL: nil,
            qwenASRDirectoryURL: qwen06BDir,
            smartTurnDirectoryURL: smartTurnDir,
            vocabulary: vocabulary,
            meetingTopic: "SameWave Release Review",
            powerSaving: false
        ))
        let vad = try SileroVADEngine(modelURL: vadURL, threshold: 0.5)
        let chunked = VadChunkedASR(
            vad: vad,
            recognizer: MLXStreamingASRBackend(runtime: runtime, upgradesSegmentOnFinal: true),
            turnDetector: MLXSmartTurnDetector(runtime: runtime),
            config: VadChunkedConfig()
        )
        var updates: [ASRUpdate] = []
        var offset = 0
        while offset < paddedAudio.count {
            let end = min(paddedAudio.count, offset + 1_600)
            updates.append(contentsOf: await chunked.accept(samples: Array(paddedAudio[offset..<end])))
            offset = end
        }
        updates.append(contentsOf: await chunked.flush())
        await runtime.unload()

        let finals = updates.filter(\.isFinal)
        XCTAssertFalse(finals.isEmpty, "Lightweight ASR must emit at least one final segment")
        let recognizedEN = finals.map(\.committed).joined(separator: " ").trimmed
        XCTAssertTrue(recognizedEN.localizedCaseInsensitiveContains("SameWave") || recognizedEN.localizedCaseInsensitiveContains("release"),
                      "Unexpected lightweight ASR text: \(recognizedEN)")

        // Verify pre-AGC raw samples work cleanly with TitaNet.
        let titanet = try TitaNetEmbedder(modelURL: titanetURL, numThreads: 2)
        let rawSamples = finals.compactMap(\.samples).flatMap { $0 }
        let emb = await titanet.embed(samples: rawSamples)
        XCTAssertGreaterThan(emb.count, 64)

        // 2. Opus-MT draft + Hy-MT3-1.8B cached Refine honoring `Store -> 存储层`
        let opus = try OpusMTTranslator(modelDirectoryURL: opusDir, vocabulary: vocabulary)
        let draftZH = try await opus.translate(recognizedEN)
        XCTAssertTrue(TranscriptText.containsChinese(draftZH), draftZH)

        let mtManager = LlamaServerManager()
        defer { mtManager.terminateImmediately() }
        let mtPort = try await mtManager.start(config: .init(
            modelURL: hyMT18BURL, nGPULayers: 99, contextSize: 4096, threads: 4,
            promptCache: true, cacheRAMMiB: 2048, startupTimeoutSeconds: 120
        ))
        let mtClient = LlamaTranslationClient(port: mtPort, cachePrompt: true)
        let mtTranslator = LocalLLMTranslator(backend: mtClient, family: .hyMT, vocabulary: vocabulary)
        let hyMTZH = try await mtTranslator.translate(recognizedEN, context: [])
        XCTAssertTrue(TranscriptText.containsChinese(hyMTZH), hyMTZH)
        XCTAssertTrue(hyMTZH.contains("存储层"), "Expected `Store -> 存储层` target mapping in Hy-MT3 output: \(hyMTZH)")
        XCTAssertTrue(hyMTZH.contains("XPay"), "Expected verbatim XPay in Hy-MT3 output: \(hyMTZH)")
        await mtManager.stop()

        // 3. Local Rolling Refiner (`Qwen3.5-9B` or `Gemma-4-26B-A4B`) strict JSON Schema verification
        let rollingManager = LlamaServerManager()
        defer { rollingManager.terminateImmediately() }
        let rollingPort = try await rollingManager.start(config: .init(
            modelURL: rollingURL, nGPULayers: 99, contextSize: 8192, threads: 4,
            promptCache: true, cacheRAMMiB: 2048, startupTimeoutSeconds: 180
        ))
        let rollingBackend = LocalLlamaRollingRefinementBackend(
            port: rollingPort,
            family: LocalLLMFamily.detect(fromModelFilename: rollingFilename)
        )
        var sec0 = Section(id: 0, speaker: .remote(label: "S1"))
        sec0.committedSource = [recognizedEN]
        sec0.committedTarget = hyMTZH
        sec0.targetText = hyMTZH
        sec0.contentState = .sealed
        sec0.translationState = .done
        let window = RollingRefinementWindow(sections: [sec0], precedingContext: [])
        let sys = LiveRollingPromptBuilder.systemPrompt(
            meetingTopic: "SameWave Release Review",
            vocabulary: vocabulary,
            translateToChinese: true
        )
        let usr = LiveRollingPromptBuilder.userPrompt(window: window, runningGlossary: [], translateToChinese: true)
        let rawJSON = try await rollingBackend.refineWindow(
            system: sys,
            user: usr,
            schema: LiveRollingPromptBuilder.responseSchema(translateToChinese: true)
        )
        let parsed = try XCTUnwrap(LiveRollingPromptBuilder.parseResponse(
            raw: rawJSON,
            expectedSectionIDs: [0],
            translateToChinese: true
        ))
        let refined = try XCTUnwrap(parsed.linesBySectionID[0])
        XCTAssertTrue(TranscriptText.containsChinese(refined.target ?? ""), "Rolling refiner must produce Chinese: \(refined)")
        await rollingManager.stop()

        print("""
        === SILENT V2 SMOKE REPORT (Lightweight + Local Rolling Refiner \(rollingFilename)) ===
        Lightweight Qwen3-ASR 0.6B EN: \(recognizedEN)
        Opus-MT draft ZH:              \(draftZH)
        Hy-MT3-1.8B ZH:                \(hyMTZH)
        Rolling Refiner EN:            \(refined.source)
        Rolling Refiner ZH:            \(refined.target ?? "")
        ====================================================================
        """)
    }

    private func runProcess(_ path: String, arguments: [String]) throws {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = arguments
        try proc.run()
        proc.waitUntilExit()
        XCTAssertEqual(proc.terminationStatus, 0, "\(path) exited with \(proc.terminationStatus)")
    }

    private func loadMonoFloatSamples(url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let count = AVAudioFrameCount(file.length)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: count) else {
            return []
        }
        try file.read(into: buffer)
        guard let ptr = buffer.floatChannelData?[0] else { return [] }
        return Array(UnsafeBufferPointer(start: ptr, count: Int(buffer.frameLength)))
    }
}
