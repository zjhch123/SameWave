import AVFoundation
import Foundation
import XCTest
@testable import SameWave

@MainActor
final class RealFiveModelSmokeTests: XCTestCase {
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
        let vad = try SileroVADEngine(modelURL: vadURL, threshold: 0.5, minSilenceSeconds: 0.4)
        let parakeet = try ParakeetRecognizer(files: parakeetFiles, hotwords: vocabulary, hotwordsScore: 2.0, numThreads: 2)
        let titanet = try TitaNetEmbedder(modelURL: titanetURL, numThreads: 2)
        let opus = try OpusMTTranslator(modelDirectoryURL: opusDir, targetToken: ">>cmn_Hans<<", beamSize: 1, numThreads: 2)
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
