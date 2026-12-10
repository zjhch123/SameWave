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
                translateToChinese: true, draftTranslationEnabled: true,
                commitModelFilename: ModelManifest.qwenFilename, needsDiarization: false,
                speakerTrackerConfig: SpeakerTrackerConfig(), initialSpeakerTracker: nil,
                vadChunkedConfig: VadChunkedConfig(), vadMinSilenceSeconds: 0.65,
                translationSchedulerConfig: TranslationSchedulerConfig(),
                powerSavingMode: false, latencyEventLogEnabled: false, vocabulary: [],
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

    func testRealQwenShortFragmentContextReplayAndASCIISpacing() async throws {
        guard ProcessInfo.processInfo.environment["SAMEWAVE_RUN_REAL_SMOKE"] == "1" else {
            throw XCTSkip("Set SAMEWAVE_RUN_REAL_SMOKE=1 to replay the real short-fragment audit.")
        }
        let models = EngineSettings.defaultModelsDirectoryURL
        let manager = LlamaServerManager()
        let port = try await manager.start(config: .init(
            modelURL: models.appending(path: ModelManifest.qwenFilename), nGPULayers: 99,
            contextSize: 4096, threads: 2, promptCache: false, startupTimeoutSeconds: 120
        ))
        defer { Task { await manager.stop() } }
        let backend = LlamaCompletionClient(port: port)
        let vocabulary = SpeechVocabularySettings.normalized(SpeechVocabularySettings.defaultPhrases + ["Xinyi", "CT"])
        let translator = QwenIncrementalTranslator(backend: backend, vocabulary: vocabulary)
        var baselineRepeats = 0
        for replay in Self.fragmentReplays {
            let raw = try await backend.complete(
                prompt: translator.buildPrompt(source: replay.source, context: replay.context, partial: false),
                maxTokens: 160, stop: ChatPromptTemplate.chatML.stopTokens
            )
            let baseline = QwenIncrementalTranslator.cleanContinuation(targetPrefix: "", generated: raw)
            if SpokenFragment.repeatsContext(baseline, context: replay.context) { baselineRepeats += 1 }
            let fixed = try await translator.translate(replay.source, context: replay.context)
            print("FRAGMENT [\(replay.index)] \(replay.source) | baseline: \(baseline) | guarded: \(fixed)")
            XCTAssertFalse(SpokenFragment.repeatsContext(fixed, context: replay.context), fixed)
            XCTAssertFalse(fixed.isEmpty)
            XCTAssertLessThanOrEqual(fixed.count, max(4, SpokenFragment.wordCount(replay.source) * 6), fixed)
            if replay.source == "I" { XCTAssertTrue(fixed.contains("我"), fixed) }
            if replay.source == "Um" { XCTAssertEqual(fixed, "呃") }
        }
        print("FRAGMENT REPLAY: baseline context repeats \(baselineRepeats)/6; guarded 0/6")
        let opus = try OpusMTTranslator(modelDirectoryURL: models.appending(path: ModelManifest.opusMTDir),
                                        vocabulary: vocabulary)
        for source in ["Uh Xinyi Jessica Zhang", "CT ODB"] {
            let draft = try await opus.translate(source)
            let final = try await translator.translate(source, context: [])
            print("ASCII SPACING: \(source) | Opus-MT: \(draft) | Qwen3.5-2B: \(final)")
            let expected = source == "CT ODB" ? "CT ODB" : "Xinyi Jessica Zhang"
            XCTAssertTrue(draft.contains(expected), draft)
            XCTAssertTrue(final.contains(expected), final)
        }
        await manager.stop()
    }

    func testEndToEndRealFiveModelPipeline() async throws {
        guard ProcessInfo.processInfo.environment["SAMEWAVE_RUN_REAL_SMOKE"] == "1" else {
            throw XCTSkip("Set SAMEWAVE_RUN_REAL_SMOKE=1 to run the real 5-model local audio smoke test.")
        }

        let modelsDir = EngineSettings.defaultModelsDirectoryURL
        let vadURL = modelsDir.appending(path: ModelManifest.sileroVADFilename)
        let parakeetFiles = ParakeetRecognizer.ModelFiles(
            encoder: modelsDir.appending(path: ModelManifest.parakeetEncoderRelativePath),
            decoder: modelsDir.appending(path: ModelManifest.parakeetDecoderRelativePath),
            joiner: modelsDir.appending(path: ModelManifest.parakeetJoinerRelativePath),
            tokens: modelsDir.appending(path: ModelManifest.parakeetTokensRelativePath)
        )
        let titanetURL = modelsDir.appending(path: ModelManifest.titanetFilename)
        let opusDir = modelsDir.appending(path: ModelManifest.opusMTDir)
        let qwenURL = modelsDir.appending(path: ModelManifest.qwenFilename)

        for url in [vadURL, parakeetFiles.encoder, parakeetFiles.decoder, parakeetFiles.joiner,
                    parakeetFiles.tokens, titanetURL, opusDir.appending(path: "model.bin"), qwenURL] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "Missing model file: \(url.path)")
        }

        // Synthesize a clean multi-sentence English speech WAV using macOS `say` + `afconvert` -> 16 kHz mono Float32.
        let tempDir = FileManager.default.temporaryDirectory.appending(path: "SameWaveRealSmoke-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let aiffURL = tempDir.appending(path: "speech.aiff")
        let wavURL = tempDir.appending(path: "speech_16k.wav")
        let spokenScript =
            "Welcome everyone to the SameWave release review. " +
            "We verified the Kusto metrics and the XPay rollout schedule for Friday morning. " +
            "Please share your feedback with the team before lunch."

        try runProcess("/usr/bin/say", arguments: ["-v", "Samantha", "-r", "175", "-o", aiffURL.path, spokenScript])
        try runProcess("/usr/bin/afconvert", arguments: [
            "-f", "WAVE", "-d", "LEF32@16000", "-c", "1", aiffURL.path, wavURL.path
        ])
        let audioSamples = try loadMonoFloatSamples(url: wavURL)
        XCTAssertGreaterThan(audioSamples.count, 16_000 * 5, "Expected at least 5 seconds of speech audio")

        // Pad with 0.5s leading silence and 1.0s trailing silence so Silero VAD cleanly opens and closes the segment.
        let paddedAudio = [Float](repeating: 0, count: 8_000) + audioSamples + [Float](repeating: 0, count: 16_000)

        let vocabulary = ["SameWave", "Kusto", "XPay", "M365 Copilot"]
        let clock = ContinuousClock()

        // 1. Load Silero VAD + Parakeet-TDT (with hotwords + generated bpe.vocab) + TitaNet + Opus-MT
        let loadStart = clock.now
        let vad = try SileroVADEngine(modelURL: vadURL, threshold: 0.5)
        XCTAssertEqual(vad.minSilenceSeconds, 0.65)
        let parakeet = try ParakeetRecognizer(files: parakeetFiles, hotwords: vocabulary, hotwordsScore: 2.0, numThreads: 2)
        let titanet = try TitaNetEmbedder(modelURL: titanetURL, numThreads: 2)
        let opus = try OpusMTTranslator(modelDirectoryURL: opusDir, targetToken: ">>cmn_Hans<<", beamSize: 1, numThreads: 2, vocabulary: vocabulary)
        let cpuLoadMs = loadStart.duration(to: clock.now).ms

        // 2. Start bundled llama-server with Qwen3.5-2B-Q4_K_M.gguf
        let llamaStart = clock.now
        let llamaManager = LlamaServerManager()
        let port = try await llamaManager.start(config: .init(
            modelURL: qwenURL,
            nGPULayers: 99,
            contextSize: 4096,
            threads: 2,
            promptCache: false,
            startupTimeoutSeconds: 120
        ))
        defer {
            Task { await llamaManager.stop() }
        }
        let llamaLoadMs = llamaStart.duration(to: clock.now).ms

        let qwenClient = LlamaCompletionClient(port: port, cachePrompt: false)
        let qwen = QwenIncrementalTranslator(backend: qwenClient, compact: false, vocabulary: vocabulary)

        // 3. Run real Silero VAD + Parakeet-TDT chunked ASR
        let asrStart = clock.now
        let chunkedASR = VadChunkedASR(
            vad: vad,
            recognizer: parakeet,
            config: VadChunkedConfig(
                decodeIntervalSeconds: 0.5,
                maxSegmentSeconds: 20.0,
                agreementN: 2,
                prerollSeconds: 0.4,
                minCommitSeconds: 1.0,
                adaptiveInterval: false
            )
        )

        var allUpdates: [ASRUpdate] = []
        let chunkSize = 1_600 // 100 ms chunks
        var offset = 0
        while offset < paddedAudio.count {
            let end = min(paddedAudio.count, offset + chunkSize)
            let chunk = Array(paddedAudio[offset..<end])
            let updates = await chunkedASR.accept(samples: chunk)
            allUpdates.append(contentsOf: updates)
            offset = end
        }
        let flushUpdates = await chunkedASR.flush()
        allUpdates.append(contentsOf: flushUpdates)
        let asrTotalMs = asrStart.duration(to: clock.now).ms

        let finals = allUpdates.filter(\.isFinal)
        XCTAssertFalse(finals.isEmpty, "Silero VAD + Parakeet must emit at least one final segment")
        let recognizedEnglish = finals.map(\.committed).joined(separator: " ").trimmed
        XCTAssertFalse(recognizedEnglish.isEmpty)
        XCTAssertTrue(recognizedEnglish.lowercased().contains("release") || recognizedEnglish.lowercased().contains("review"),
                      "Unexpected ASR text: \(recognizedEnglish)")

        // 4. Run real TitaNet speaker diarization on the captured speech segment
        let diarizeStart = clock.now
        var trackerConfig = SpeakerTrackerConfig()
        trackerConfig.confirmSeconds = 3.0
        let diarizer = SpeakerDiarizer(embedder: titanet, config: trackerConfig)
        let allSpeechSamples = finals.compactMap(\.samples).flatMap { $0 }
        let embedding = await titanet.embed(samples: allSpeechSamples)
        XCTAssertGreaterThan(embedding.count, 64, "TitaNet embedding dimension should be > 64")
        let diarizeUpdates = await diarizer.labelSegment(segmentID: 0, samples: allSpeechSamples)
        let speakerLabel = diarizeUpdates.first?.spans.first?.label ?? "unconfirmed"
        let diarizeMs = diarizeStart.duration(to: clock.now).ms
        XCTAssertEqual(speakerLabel, "S1", "Expected TitaNet to confirm speaker S1")

        // 5. Run real Opus-MT CPU INT8 draft translation
        let draftStart = clock.now
        let draftChinese = try await opus.translate(recognizedEnglish)
        let draftMs = draftStart.duration(to: clock.now).ms
        XCTAssertFalse(draftChinese.isEmpty, "Opus-MT draft translation must be non-empty")
        XCTAssertTrue(TranscriptText.containsChinese(draftChinese), "Opus-MT output should contain Chinese: \(draftChinese)")

        // 6. Run real Qwen3.5-2B incremental commit (Assistant Prefill) + final translation + vocabulary preservation (default & Power Saving)
        let qwenStart = clock.now
        let partialChinese = try await qwen.continueTranslation(
            source: "Welcome everyone to the SameWave release review.",
            targetPrefix: "",
            context: [],
            partial: true
        )
        let prefixSeed = String(partialChinese.prefix(min(4, partialChinese.count)))
        let finalChinese = try await qwen.continueTranslation(
            source: recognizedEnglish,
            targetPrefix: prefixSeed,
            context: [],
            partial: false
        )
        let qwenMs = qwenStart.duration(to: clock.now).ms
        XCTAssertTrue(finalChinese.hasPrefix(prefixSeed), "Assistant Prefill must lock committed Chinese prefix")
        XCTAssertTrue(TranscriptText.containsChinese(finalChinese), "Qwen output should contain Chinese: \(finalChinese)")

        // Verify live vocabulary update works in BOTH default and Power Saving (compact) Qwen modes,
        // and everyday English without matching vocabulary translates naturally without false rewrites.
        qwen.updateVocabulary(["Wallet", "Scorecard", "bootstrap", "Bestla", "XPay"])
        let vocabDefaultZH = try await qwen.translate("We will check Wallet and Scorecard before bootstrap.", context: [])
        XCTAssertTrue(vocabDefaultZH.contains("Wallet"), "Default Qwen should preserve Wallet: \(vocabDefaultZH)")
        XCTAssertTrue(vocabDefaultZH.contains("Scorecard"), "Default Qwen should preserve Scorecard: \(vocabDefaultZH)")
        let xpayDefaultZH = try await qwen.translate("Please scan Bestla and X Pay before Friday.", context: [])
        XCTAssertTrue(xpayDefaultZH.contains("Bestla"), "Default Qwen should preserve Bestla: \(xpayDefaultZH)")
        XCTAssertTrue(xpayDefaultZH.contains("XPay"), "Default Qwen should normalize X Pay -> XPay: \(xpayDefaultZH)")

        let compactQwen = QwenIncrementalTranslator(
            backend: qwenClient,
            compact: true,
            vocabulary: ["Wallet", "Scorecard", "bootstrap", "Bestla", "XPay"]
        )
        let vocabCompactZH = try await compactQwen.translate("We will check Wallet and Scorecard before bootstrap.", context: [])
        XCTAssertTrue(vocabCompactZH.contains("Wallet"), "Power Saving Qwen should preserve Wallet: \(vocabCompactZH)")
        XCTAssertTrue(vocabCompactZH.contains("Scorecard"), "Power Saving Qwen should preserve Scorecard: \(vocabCompactZH)")

        qwen.updateVocabulary(SpeechVocabularySettings.defaultPhrases)
        let everydayEN = "Two weeks ago we ran extra tests to add a central service layer; I saw the team said ask us to pilot it."
        let everydayZH = try await qwen.translate(everydayEN, context: [])
        XCTAssertTrue(TranscriptText.containsChinese(everydayZH), "Everyday sentence must translate naturally: \(everydayZH)")
        for forbidden in ["AAD", "ADO", "RAI", "SAW", "CELA", "MSAI", "Kusto", "Entra", "Copilot"] {
            XCTAssertFalse(everydayZH.contains(forbidden), "Everyday translation must not inject \(forbidden): \(everydayZH)")
        }

        await llamaManager.stop()

        // 7. Verify Parakeet-TDT preserves sentence punctuation with empty hotwords AND dynamically added hotwords.
        let dynamicParakeet = try ParakeetRecognizer(files: parakeetFiles, hotwords: [], numThreads: 2)
        let emptyHotwordsText = await dynamicParakeet.transcribe(samples: audioSamples)
        await dynamicParakeet.updateHotwords(vocabulary)
        let hotwordText = await dynamicParakeet.transcribe(samples: audioSamples)
        let punctuationSet = CharacterSet(charactersIn: ".?!,")
        XCTAssertNotNil(emptyHotwordsText.rangeOfCharacter(from: punctuationSet), "Empty-hotword output should contain punctuation: \(emptyHotwordsText)")
        XCTAssertNotNil(hotwordText.rangeOfCharacter(from: punctuationSet), "Dynamic-hotword output should preserve punctuation: \(hotwordText)")
        XCTAssertTrue(hotwordText.contains("SameWave"), "Dynamically added hotwords after empty start must boost SameWave: \(hotwordText)")

        let report = """
        === REAL 5-MODEL SMOKE TEST REPORT ===
        Audio duration: \(String(format: "%.2fs", Double(audioSamples.count) / 16_000.0))
        Model load (VAD+Parakeet+TitaNet+Opus-MT): \(String(format: "%.0f ms", cpuLoadMs))
        llama-server + Qwen3.5-2B load: \(String(format: "%.0f ms", llamaLoadMs))
        ASR (Silero VAD + Parakeet-TDT w/ hotwords) total: \(String(format: "%.0f ms", asrTotalMs)) (\(allUpdates.count) updates, \(finals.count) final)
        Recognized EN: \(recognizedEnglish)
        Punctuation parity check — empty hotwords: \(emptyHotwordsText)
        Punctuation parity check — dynamic hotwords: \(hotwordText)
        TitaNet embedding dim: \(embedding.count), speaker label: \(speakerLabel), time: \(String(format: "%.0f ms", diarizeMs))
        Opus-MT draft ZH (\(String(format: "%.0f ms", draftMs))): \(draftChinese)
        Qwen3.5-2B partial prefix: \(prefixSeed)
        Qwen3.5-2B final ZH (\(String(format: "%.0f ms", qwenMs))): \(finalChinese)
        Qwen3.5-2B vocab (default): \(vocabDefaultZH)
        Qwen3.5-2B vocab (X Pay -> XPay): \(xpayDefaultZH)
        Qwen3.5-2B vocab (Power Saving): \(vocabCompactZH)
        Qwen3.5-2B everyday EN (defaultPhrases active): \(everydayZH)
        ======================================
        """
        print(report)
    }

    func testEmpiricalVocabularyAudit() async throws {
        guard ProcessInfo.processInfo.environment["SAMEWAVE_RUN_VOCAB_AUDIT"] == "1" else {
            throw XCTSkip("Set SAMEWAVE_RUN_VOCAB_AUDIT=1 to run the empirical vocabulary audit.")
        }

        let modelsDir = EngineSettings.defaultModelsDirectoryURL
        let parakeetFiles = ParakeetRecognizer.ModelFiles(
            encoder: modelsDir.appending(path: ModelManifest.parakeetEncoderRelativePath),
            decoder: modelsDir.appending(path: ModelManifest.parakeetDecoderRelativePath),
            joiner: modelsDir.appending(path: ModelManifest.parakeetJoinerRelativePath),
            tokens: modelsDir.appending(path: ModelManifest.parakeetTokensRelativePath)
        )
        let opusDir = modelsDir.appending(path: ModelManifest.opusMTDir)
        let qwenURL = modelsDir.appending(path: ModelManifest.qwenFilename)

        let fullVocab = SpeechVocabularySettings.normalized(
            SpeechVocabularySettings.defaultPhrases + ["IAS", "SameWave"]
        )

        // --- 1. Parakeet-TDT Hotwords OFF vs ON ---
        let tempDir = FileManager.default.temporaryDirectory.appending(path: "SameWaveVocabAudit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let asrScripts: [(label: String, text: String)] = [
            ("Bestla+IAS+XPay", "We reviewed Bestla and IAS integration with XPay yesterday."),
            ("Wallet+Scorecard+bootstrap", "Please check the Wallet and Scorecard before running bootstrap."),
            ("FileItem+M365+OCM", "The FileItem sync for M365 Copilot and OneCopilotMobile is ready."),
            ("Yujie+Kusto+Entra", "Yujie Liu queried Kusto and verified Entra permissions."),
        ]

        let parakeetOff = try ParakeetRecognizer(files: parakeetFiles, hotwords: [], hotwordsScore: 2.5, numThreads: 2)
        let parakeetOn = try ParakeetRecognizer(files: parakeetFiles, hotwords: fullVocab, hotwordsScore: 2.5, numThreads: 2)

        print("=== AUDIT 1: PARAKEET HOTWORDS (OFF vs ON @ 2.5, 43 terms) ===")
        for (idx, item) in asrScripts.enumerated() {
            let aiff = tempDir.appending(path: "s\(idx).aiff")
            let wav = tempDir.appending(path: "s\(idx).wav")
            try runProcess("/usr/bin/say", arguments: ["-v", "Samantha", "-r", "165", "-o", aiff.path, item.text])
            try runProcess("/usr/bin/afconvert", arguments: ["-f", "WAVE", "-d", "LEF32@16000", "-c", "1", aiff.path, wav.path])
            let samples = try loadMonoFloatSamples(url: wav)
            let offText = await parakeetOff.transcribe(samples: samples)
            let onText = await parakeetOn.transcribe(samples: samples)
            print("[\(item.label)]")
            print("  SCRIPT: \(item.text)")
            print("  OFF   : \(offText)")
            print("  ON    : \(onText)")
            if item.label == "Bestla+IAS+XPay" {
                XCTAssertTrue(onText.contains("Bestla"), "Expected Bestla boosted: \(onText)")
                XCTAssertTrue(onText.contains("XPay"), "Expected XPay boosted: \(onText)")
            } else if item.label == "Wallet+Scorecard+bootstrap" {
                XCTAssertTrue(onText.contains("Wallet"), "Expected Wallet boosted: \(onText)")
                XCTAssertTrue(onText.contains("Scorecard"), "Expected Scorecard boosted: \(onText)")
            } else if item.label == "FileItem+M365+OCM" {
                XCTAssertTrue(onText.contains("FileItem"), "Expected FileItem boosted: \(onText)")
                XCTAssertTrue(onText.contains("M365 Copilot"), "Expected M365 Copilot boosted: \(onText)")
            } else if item.label == "Yujie+Kusto+Entra" {
                XCTAssertTrue(onText.contains("Yujie Liu"), "Expected Yujie Liu boosted: \(onText)")
                XCTAssertTrue(onText.contains("Kusto"), "Expected Kusto boosted: \(onText)")
                XCTAssertTrue(onText.contains("Entra"), "Expected Entra boosted: \(onText)")
            }
        }

        // Verify everyday English ASR is completely uncorrupted with all 43 hotwords active.
        let evAiff = tempDir.appending(path: "ev.aiff")
        let evWav = tempDir.appending(path: "ev.wav")
        let evScript = "Two weeks ago we ran extra tests to add a central service layer; I saw the team said ask us to pilot it."
        try runProcess("/usr/bin/say", arguments: ["-v", "Samantha", "-r", "165", "-o", evAiff.path, evScript])
        try runProcess("/usr/bin/afconvert", arguments: ["-f", "WAVE", "-d", "LEF32@16000", "-c", "1", evAiff.path, evWav.path])
        let evSamples = try loadMonoFloatSamples(url: evWav)
        let evOff = await parakeetOff.transcribe(samples: evSamples)
        let evOn = await parakeetOn.transcribe(samples: evSamples)
        XCTAssertEqual(evOn, evOff, "Hotwords must not bias everyday English ASR")

        // --- 2. Opus-MT Draft (with live vocabulary protection) & 3. Qwen3.5-2B Matrix ---
        let opus = try OpusMTTranslator(
            modelDirectoryURL: opusDir,
            targetToken: ">>cmn_Hans<<",
            beamSize: 1,
            numThreads: 2,
            vocabulary: fullVocab
        )
        let llamaManager = LlamaServerManager()
        let port = try await llamaManager.start(config: .init(
            modelURL: qwenURL, nGPULayers: 99, contextSize: 4096, threads: 2, promptCache: false, startupTimeoutSeconds: 120
        ))
        defer { Task { await llamaManager.stop() } }

        let client = LlamaCompletionClient(port: port, cachePrompt: false)
        let qwenDefault = QwenIncrementalTranslator(backend: client, compact: false, vocabulary: fullVocab)
        let qwenCompact = QwenIncrementalTranslator(backend: client, compact: true, vocabulary: fullVocab)

        struct Case {
            let id: String
            let source: String
            let prefixSource: String?
            let expected: [String]
        }

        let matrix: [Case] = [
            Case(id: "01_Wallet_Scorecard", source: "Before we ship, please verify the Wallet balance and check the Scorecard metrics.", prefixSource: "Before we ship, please verify", expected: ["Wallet", "Scorecard"]),
            Case(id: "02_bootstrap", source: "The onboarding flow fails during bootstrap when the cache is cold.", prefixSource: "The onboarding flow fails", expected: ["bootstrap"]),
            Case(id: "03_Bestla_IAS", source: "We migrated Bestla to use IAS tokens instead of legacy credentials.", prefixSource: "We migrated", expected: ["Bestla", "IAS"]),
            Case(id: "04_FileItem_M365", source: "Every FileItem attachment should render cleanly inside M365 Copilot.", prefixSource: "Every", expected: ["FileItem", "M365 Copilot"]),
            Case(id: "05_XPay_Kusto", source: "Our team checked XPay checkout errors in Kusto this morning.", prefixSource: "Our team checked", expected: ["XPay", "Kusto"]),
            Case(id: "06_Entra_Yujie", source: "Yujie Liu will confirm the Entra policy change with security.", prefixSource: "Yujie Liu will confirm", expected: ["Yujie Liu", "Entra"]),
            Case(id: "07_OCM_OneCopilot", source: "We enabled the new flag in OneCopilotMobile for the OCM pilot.", prefixSource: "We enabled the new flag", expected: ["OneCopilotMobile", "OCM"]),
            Case(id: "08_Plurals_Inflections", source: "The team updated all Scorecards, FileItems, and Wallets while bootstrapping the cluster.", prefixSource: "The team updated", expected: ["Scorecard", "FileItem", "Wallet", "bootstrap"]),
            Case(id: "09_Possessive", source: "Check Copilot's response and Wallet's status before release.", prefixSource: "Check", expected: ["Copilot", "Wallet"]),
            Case(id: "10_CasingDrift_Acronyms", source: "We checked Ias logs and Xpay alerts in kusto with bestla and m365 copilot.", prefixSource: "We checked", expected: ["IAS", "XPay", "Kusto", "Bestla", "M365 Copilot"]),
            Case(id: "11_ShortWallet", source: "Open Wallet and check Scorecard now.", prefixSource: nil, expected: ["Wallet", "Scorecard"]),
            Case(id: "12_LowercaseBootstrap", source: "We need to bootstrap the new service using Entra and Kusto.", prefixSource: "We need to", expected: ["bootstrap", "Entra", "Kusto"]),
            Case(id: "13_LowercaseWallet", source: "Please check the wallet and scorecard before running bootstrap.", prefixSource: "Please check", expected: ["Wallet", "Scorecard", "bootstrap"]),
            Case(id: "14_SplitHyphen", source: "Please scan Bestla and X-Pay for File Items before Friday.", prefixSource: "Please scan", expected: ["Bestla", "XPay", "FileItem"]),
        ]

        print("=== AUDIT 2 & 3 (AFTER FIX): OPUS-MT vs QWEN (DEFAULT / COMPACT / CONTINUATION) ===")
        var defHits = 0, defTotal = 0
        var cmpHits = 0, cmpTotal = 0
        var contHits = 0, contTotal = 0
        var opusHits = 0, opusTotal = 0

        for c in matrix {
            let mappings = QwenIncrementalTranslator.relevantGlossaryMappings(for: c.source, vocabulary: fullVocab)
            let opusOut = try await opus.translate(c.source)
            let defOut = try await qwenDefault.translate(c.source, context: [])
            let cmpOut = try await qwenCompact.translate(c.source, context: [])
            var contOut = ""
            var usedPrefix = ""
            if let ps = c.prefixSource {
                let firstHalf = try await qwenDefault.continueTranslation(source: ps, targetPrefix: "", context: [], partial: true)
                usedPrefix = firstHalf.trimmingCharacters(in: CharacterSet(charactersIn: "。，！？.,!? "))
                contOut = try await qwenDefault.continueTranslation(source: c.source, targetPrefix: usedPrefix, context: [], partial: false)
                XCTAssertTrue(contOut.hasPrefix(usedPrefix), "Assistant Prefill must lock prefix '\(usedPrefix)': \(contOut)")
            }

            let opusMiss = c.expected.filter { !opusOut.contains($0) }
            let defMiss = c.expected.filter { !defOut.contains($0) }
            let cmpMiss = c.expected.filter { !cmpOut.contains($0) }
            let contMiss = c.prefixSource != nil ? c.expected.filter { !contOut.contains($0) } : []

            opusTotal += c.expected.count; opusHits += c.expected.count - opusMiss.count
            defTotal += c.expected.count; defHits += c.expected.count - defMiss.count
            cmpTotal += c.expected.count; cmpHits += c.expected.count - cmpMiss.count
            if c.prefixSource != nil {
                contTotal += c.expected.count; contHits += c.expected.count - contMiss.count
            }

            print("[\(c.id)] mappings=\(mappings)")
            print("  OPUS (miss \(opusMiss)): \(opusOut)")
            print("  DEF  (miss \(defMiss)): \(defOut)")
            print("  CMP  (miss \(cmpMiss)): \(cmpOut)")
            if c.prefixSource != nil {
                print("  CONT [pfx='\(usedPrefix)'] (miss \(contMiss)): \(contOut)")
            }
            XCTAssertFalse(opusOut.contains("QX0"), "Opus-MT must never leak placeholder tokens: \(opusOut)")
            XCTAssertFalse(defOut.contains("\u{300C}"), "Qwen output must not leak glossary brackets: \(defOut)")
        }

        // Negative regression: everyday English translates naturally with zero false term injections.
        let everydayZH = try await qwenDefault.translate(evScript, context: [])
        XCTAssertTrue(TranscriptText.containsChinese(everydayZH))
        for forbidden in ["AAD", "ADO", "RAI", "SAW", "CELA", "MSAI", "Kusto", "Entra", "Copilot", "IAS"] {
            XCTAssertFalse(everydayZH.contains(forbidden), "Everyday translation injected \(forbidden): \(everydayZH)")
        }

        print("SUMMARY (AFTER): OPUS=\(opusHits)/\(opusTotal) DEF=\(defHits)/\(defTotal) CMP=\(cmpHits)/\(cmpTotal) CONT=\(contHits)/\(contTotal)")
        print("EVERYDAY ZH: \(everydayZH)")
        XCTAssertEqual(defHits, defTotal, "Expected 100% verbatim preservation in Default Qwen mode")
        XCTAssertEqual(cmpHits, cmpTotal, "Expected 100% verbatim preservation in Power Saving Qwen mode")
        XCTAssertEqual(contHits, contTotal, "Expected 100% verbatim preservation in Continuation Qwen mode")
        XCTAssertGreaterThanOrEqual(opusHits, opusTotal - 2, "Expected near-100% preservation in Opus-MT draft mode")
        await llamaManager.stop()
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

private extension Duration {
    var ms: Double {
        Double(components.seconds) * 1_000.0 + Double(components.attoseconds) / 1e15
    }
}
