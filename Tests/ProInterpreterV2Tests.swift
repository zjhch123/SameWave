import AppKit
import SwiftData
import SwiftUI
import XCTest
@testable import SameWave

private typealias Section = SameWave.Section

@MainActor
final class ProInterpreterV2Tests: XCTestCase {
    // MARK: - Issue #48: Hide Floating Subtitle Window from Screen Sharing

    func testFloatingSubtitlePanelDefaultsHiddenFromScreenSharingAndTogglesLiveWithoutRecreating() {
        let defaults = Phase2Fixture.defaults(self)
        let settings = EngineSettings(defaults: defaults)
        XCTAssertTrue(settings.overlayHideFromScreenSharing)

        let coordinator = CaptureCoordinator(
            speechVocabularySettings: SpeechVocabularySettings(defaults: defaults),
            engineSettings: settings,
            defaults: defaults
        )
        let controller = FloatingSubtitlePanelController(
            coordinator: coordinator,
            settings: settings,
            onShowMainWindow: {}
        )
        controller.show()
        let initialFrame = controller.panelFrame
        XCTAssertEqual(controller.panelSharingType?.rawValue, NSWindow.SharingType.none.rawValue)
        XCTAssertEqual(controller.panelFrameAutosaveName, "SameWaveFloatingSubtitlesFrame")

        // Toggle live to visible in screen shares -> .readOnly while preserving panel frame, autosave name, and visibility.
        settings.overlayHideFromScreenSharing = false
        controller.applyWindowBehavior()
        XCTAssertEqual(controller.panelSharingType?.rawValue, NSWindow.SharingType.readOnly.rawValue)
        XCTAssertEqual(controller.panelFrame, initialFrame)
        XCTAssertEqual(controller.panelFrameAutosaveName, "SameWaveFloatingSubtitlesFrame")
        XCTAssertTrue(controller.isVisible)

        // Toggle back to hidden -> .none in place while preserving panel frame and autosave name.
        settings.overlayHideFromScreenSharing = true
        controller.applyWindowBehavior()
        XCTAssertEqual(controller.panelSharingType?.rawValue, NSWindow.SharingType.none.rawValue)
        XCTAssertEqual(controller.panelFrame, initialFrame)
        XCTAssertEqual(controller.panelFrameAutosaveName, "SameWaveFloatingSubtitlesFrame")

        controller.close()
    }

    // MARK: - Issue #53: CausalSpeechAGC, 20s Soft-Split, Smart Turn v3.2, TitaNet Raw Routing

    func testCausalSpeechAGCLeavesSilenceUntouchedBoostsQuietSpeechAndSoftLimitsPeaks() {
        var agc = CausalSpeechAGC()

        // 1. Quiet noise floor (~0.002 RMS < noiseGate 0.008) stays untouched without amplification.
        let silenceFrame = (0..<512).map { i in Float(sin(Double(i) * 0.1)) * 0.002 }
        let outSilence = agc.processFrame(silenceFrame)
        let silenceRMS = sqrt(outSilence.reduce(0) { $0 + $1 * $1 } / Float(outSilence.count))
        XCTAssertLessThan(silenceRMS, 0.004, "Noise floor must not be boosted into false VAD triggers")

        // 2. Quiet active speech (~0.025 RMS) is boosted smoothly toward -20 dBFS (0.10 RMS).
        let quietSpeech = (0..<512).map { i in Float(sin(Double(i) * 0.08)) * 0.035 }
        var lastRMS: Float = 0
        for _ in 0..<40 {
            let out = agc.processFrame(quietSpeech)
            lastRMS = sqrt(out.reduce(0) { $0 + $1 * $1 } / Float(out.count))
        }
        XCTAssertGreaterThan(lastRMS, 0.055, "Quiet speech should be boosted toward target RMS")
        XCTAssertLessThan(lastRMS, 0.14)

        // 3. Very loud peak (1.2 amplitude) is soft-limited strictly below -1 dBFS ceiling (0.891).
        let loudFrame = [Float](repeating: 1.2, count: 512)
        let outLoud = agc.processFrame(loudFrame)
        let maxAbs = outLoud.map(abs).max() ?? 0
        XCTAssertLessThanOrEqual(maxAbs, 0.892, "Soft peak limiter must clamp peaks below -1 dBFS ceiling")
    }

    func testTwentySecondSoftSplitCarriesPostDipAudioLosslessly() async {
        actor AlwaysSpeakingVAD: VADEngine {
            nonisolated let windowSize = 512
            func processFrame(_ window: [Float]) async -> Bool { true }
        }

        actor RecordingASR: StreamingASRBackend {
            nonisolated let upgradesSegmentOnFinal = true
            private(set) var finalSampleCounts: [Int] = []
            func transcribePreview(samples: [Float]) async -> String { "" }
            func transcribeFinal(samples: [Float], durationSeconds: Double) async -> String {
                finalSampleCounts.append(samples.count)
                return "Segment \(finalSampleCounts.count)."
            }
        }

        let vad = AlwaysSpeakingVAD()
        let asr = RecordingASR()
        var config = VadChunkedConfig()
        config.maxSegmentSeconds = 20.0
        config.minSpeechSeconds = 0.25
        config.prerollSeconds = 0.0
        config.decodeIntervalSeconds = 100.0
        config.agcEnabled = false
        config.smartTurnEnabled = false

        let chunked = VadChunkedASR(vad: vad, recognizer: asr, config: config)

        // Build 22 seconds of continuous speech (688 frames @ 512 samples) with an explicit quiet dip at 18.8s.
        let totalFrames = 688
        let dipFrame = Int((18.8 * 16_000.0 / 512.0).rounded())
        var allSamples: [Float] = []
        allSamples.reserveCapacity(totalFrames * 512)
        for frame in 0..<totalFrames {
            let amp: Float = (abs(frame - dipFrame) <= 2) ? 0.005 : 0.25
            allSamples.append(contentsOf: repeatElement(amp, count: 512))
        }

        let acceptUpdates = await chunked.accept(samples: allSamples)
        let flushUpdates = await chunked.flush()
        let finals = (acceptUpdates + flushUpdates).filter(\.isFinal)

        XCTAssertEqual(finals.count, 2, "22s continuous speech should split cleanly into 2 lossless segments")
        let emittedTotalSamples = finals.compactMap(\.samples).reduce(0) { $0 + $1.count }
        XCTAssertEqual(emittedTotalSamples, totalFrames * 512, "Soft-split must drop ZERO audio samples")
        XCTAssertEqual(finals[0].endSeconds, finals[1].startSeconds, accuracy: 0.001,
                       "Second segment must start seamlessly at the exact soft-split cut point")
    }

    func testSmartTurnImmediateClosureVsMidThoughtPatienceAndDisabledFallback() async {
        actor SequenceVAD: VADEngine {
            nonisolated let windowSize = 512
            private let pattern: [Bool]
            private var idx = 0
            init(_ pattern: [Bool]) { self.pattern = pattern }
            func processFrame(_ window: [Float]) async -> Bool {
                defer { idx += 1 }
                return idx < pattern.count ? pattern[idx] : false
            }
        }

        actor FixedTurnDetector: TurnEndDetector {
            let prob: Float
            private(set) var calls = 0
            init(prob: Float) { self.prob = prob }
            func predictTurnComplete(samples: [Float]) async -> Float {
                calls += 1
                return prob
            }
        }

        actor StubASR: StreamingASRBackend {
            nonisolated let upgradesSegmentOnFinal = false
            func transcribePreview(samples: [Float]) async -> String { "" }
            func transcribeFinal(samples: [Float], durationSeconds: Double) async -> String { "Done." }
        }

        // 20 speech frames (0.64s) + 16 silence frames (0.512s: crosses 0.40s probe, below 1.40s patience).
        let shortPausePattern = Array(repeating: true, count: 20) + Array(repeating: false, count: 16)
        let audioShort = [Float](repeating: 0.1, count: shortPausePattern.count * 512)

        // Case A: Smart Turn prob = 0.85 (>= 0.50) -> closes immediately at 0.40s!
        var cfgA = VadChunkedConfig()
        cfgA.prerollSeconds = 0.0
        cfgA.agcEnabled = false
        cfgA.smartTurnEnabled = true
        cfgA.decodeIntervalSeconds = 100.0
        let highTurn = FixedTurnDetector(prob: 0.85)
        let asrA = VadChunkedASR(vad: SequenceVAD(shortPausePattern), recognizer: StubASR(), turnDetector: highTurn, config: cfgA)
        let updatesA = await asrA.accept(samples: audioShort)
        XCTAssertEqual(updatesA.filter(\.isFinal).count, 1, "Complete turn (>=0.50) must close immediately at 0.40s")
        let highCalls = await highTurn.calls
        XCTAssertEqual(highCalls, 1)

        // Case B: Smart Turn prob = 0.20 (< 0.50) -> holds open across 0.512s pause, then closes at 1.40s patience!
        let lowTurn = FixedTurnDetector(prob: 0.20)
        let asrB = VadChunkedASR(
            vad: SequenceVAD(shortPausePattern + Array(repeating: false, count: 35)),
            recognizer: StubASR(),
            turnDetector: lowTurn,
            config: cfgA
        )
        let beforePatience = await asrB.accept(samples: audioShort)
        XCTAssertTrue(beforePatience.filter(\.isFinal).isEmpty, "Incomplete turn (<0.50) must stay open during hesitation")
        let afterPatience = await asrB.accept(samples: [Float](repeating: 0.0, count: 35 * 512))
        XCTAssertEqual(afterPatience.filter(\.isFinal).count, 1, "Held turn must close once 1.40s patience elapses")

        // Case C: Smart Turn disabled -> ignores detector and falls back cleanly to minSilenceSeconds = 0.65s.
        var cfgC = cfgA
        cfgC.smartTurnEnabled = false
        cfgC.minSilenceSeconds = 0.65
        let unusedTurn = FixedTurnDetector(prob: 0.99)
        let asrC = VadChunkedASR(
            vad: SequenceVAD(shortPausePattern + Array(repeating: false, count: 10)),
            recognizer: StubASR(),
            turnDetector: unusedTurn,
            config: cfgC
        )
        let beforeTimer = await asrC.accept(samples: audioShort)
        XCTAssertTrue(beforeTimer.filter(\.isFinal).isEmpty, "0.512s pause must not close before 0.65s fallback timer")
        let afterTimer = await asrC.accept(samples: [Float](repeating: 0.0, count: 10 * 512))
        XCTAssertEqual(afterTimer.filter(\.isFinal).count, 1)
        let unusedCalls = await unusedTurn.calls
        XCTAssertEqual(unusedCalls, 0)
    }

    func testTitaNetDefaultsAndPreAGCRawAudioRouting() async throws {
        let config = SpeakerTrackerConfig()
        XCTAssertEqual(config.newSpeakerThreshold, 0.38, accuracy: 0.001)
        XCTAssertEqual(config.updateThreshold, 0.55, accuracy: 0.001)
        XCTAssertEqual(config.confirmSeconds, 5.0, accuracy: 0.001)

        actor SimpleVAD: VADEngine {
            nonisolated let windowSize = 512
            private var seen = 0
            func processFrame(_ window: [Float]) async -> Bool {
                seen += 1
                return seen <= 30
            }
        }

        actor CaptureASRAudio: StreamingASRBackend {
            nonisolated let upgradesSegmentOnFinal = true
            private(set) var receivedASRSamples: [Float] = []
            func transcribePreview(samples: [Float]) async -> String { "" }
            func transcribeFinal(samples: [Float], durationSeconds: Double) async -> String {
                receivedASRSamples = samples
                return "Quiet voice."
            }
        }

        let asrBackend = CaptureASRAudio()
        var vadCfg = VadChunkedConfig()
        vadCfg.agcEnabled = true
        vadCfg.smartTurnEnabled = false
        vadCfg.minSilenceSeconds = 0.3
        vadCfg.prerollSeconds = 0.0
        vadCfg.decodeIntervalSeconds = 100.0

        let chunked = VadChunkedASR(vad: SimpleVAD(), recognizer: asrBackend, config: vadCfg)
        // Quiet raw speech amplitude 0.03 (AGC will boost this for ASR, while emitted TitaNet samples stay raw 0.03!).
        let rawAudio = [Float](repeating: 0.03, count: 45 * 512)
        let updates = await chunked.accept(samples: rawAudio)
        let finalUpdate = try XCTUnwrap(updates.first(where: \.isFinal))
        let emittedRaw = try XCTUnwrap(finalUpdate.samples)
        let asrReceived = await asrBackend.receivedASRSamples

        let emittedRMS = sqrt(emittedRaw.reduce(0) { $0 + $1 * $1 } / Float(emittedRaw.count))
        let asrRMS = sqrt(asrReceived.reduce(0) { $0 + $1 * $1 } / Float(asrReceived.count))

        XCTAssertEqual(emittedRMS, 0.03, accuracy: 0.002, "ASRUpdate.samples for TitaNet must preserve pre-AGC raw audio")
        XCTAssertGreaterThan(asrRMS, emittedRMS * 1.4, "ASR backend must receive AGC-boosted speech audio")
    }

    // MARK: - Two-Pass ASR, Hardware Tiering & < 0.8s Echo Guard

    func testASRTierAndTranslationTierMemoryRecommendations() {
        let ram16GB: UInt64 = 16 * 1_073_741_824
        let ram24GB: UInt64 = 24 * 1_073_741_824
        let ram48GB: UInt64 = 48 * 1_073_741_824

        XCTAssertEqual(ASRTier.recommended(physicalMemoryBytes: ram16GB, powerSaving: false), .lightweightSinglePass)
        XCTAssertEqual(ASRTier.recommended(physicalMemoryBytes: ram24GB, powerSaving: false), .twoPassHighAccuracy)
        XCTAssertEqual(ASRTier.recommended(physicalMemoryBytes: ram48GB, powerSaving: false), .twoPassHighAccuracy)
        XCTAssertEqual(ASRTier.recommended(physicalMemoryBytes: ram48GB, powerSaving: true), .lightweightSinglePass)

        XCTAssertEqual(LocalTranslationTier.recommended(physicalMemoryBytes: ram16GB, powerSaving: false), .lightweight1_8B)
        XCTAssertEqual(LocalTranslationTier.recommended(physicalMemoryBytes: ram24GB, powerSaving: false), .highAccuracy7B)
        XCTAssertEqual(LocalTranslationTier.recommended(physicalMemoryBytes: ram48GB, powerSaving: true), .lightweight1_8B)

        // Explicit user overrides always win over Auto recommendation.
        XCTAssertEqual(ASRTier.twoPassHighAccuracy.resolved(physicalMemoryBytes: ram16GB, powerSaving: true), .twoPassHighAccuracy)
        XCTAssertEqual(LocalTranslationTier.highAccuracy7B.resolved(physicalMemoryBytes: ram16GB, powerSaving: true), .highAccuracy7B)
    }

    func testQwen3ASRContextBuilderEnforcesShortSegmentEchoGuardAndCanonicalTerms() {
        let vocab = ["TreeDST", "Store -> 存储层", "BLEU"]
        let rolling = ["Previous finalized sentence about semantic parsing.", "Another earlier sentence."]

        // >= 0.8s segment includes topic, canonical English terms (NOT Chinese target), and rolling prior sentences.
        let longCtx = Qwen3ASRContextBuilder.buildContext(
            topic: "NLP Architecture Sync",
            vocabulary: vocab,
            rollingSentences: rolling,
            segmentDurationSeconds: 1.5
        )
        XCTAssertTrue(longCtx.contains("Meeting topic: NLP Architecture Sync."))
        XCTAssertTrue(longCtx.contains("Key terms: TreeDST, Store, BLEU."))
        XCTAssertFalse(longCtx.contains("存储层"), "English ASR context must pass canonical English terms only")
        XCTAssertTrue(longCtx.contains("Previous context: Previous finalized sentence"))

        // < 0.8s stub MUST omit rolling prior sentences to prevent verbatim context echoes.
        let shortCtx = Qwen3ASRContextBuilder.buildContext(
            topic: "NLP Architecture Sync",
            vocabulary: vocab,
            rollingSentences: rolling,
            segmentDurationSeconds: 0.45
        )
        XCTAssertTrue(shortCtx.contains("Key terms: TreeDST, Store, BLEU."))
        XCTAssertFalse(shortCtx.contains("Previous context:"), "< 0.8s stub must omit rolling prior sentences")
    }

    func testSentenceTrackerAndSchedulerUpgradePass1SentencesWithPass2Final() async {
        var tracker = SentenceTracker(maxWords: 40, startingSID: 0)
        // Pass 1 mid-segment emits sentence 0 ("The outline works.") + open sentence 1 ("And 3D").
        let pass1 = tracker.update(ASRUpdate(
            segmentID: 0,
            committed: "The outline works. And 3D",
            tentative: "helps",
            isFinal: false,
            isUpgradedFinal: false,
            samples: nil,
            startSeconds: 0.0,
            endSeconds: 4.0
        ))
        XCTAssertEqual(pass1.count, 2)
        XCTAssertEqual(pass1[0].sid, 0)
        XCTAssertEqual(pass1[1].sid, 1)

        // Pass 2 contextual final upgrades the entire segment into one clean sentence -> updates sid 0 & retracts sid 1!
        let pass2 = tracker.update(ASRUpdate(
            segmentID: 0,
            committed: "The LM works and TreeDST helps.",
            tentative: "",
            isFinal: true,
            isUpgradedFinal: true,
            samples: [],
            startSeconds: 0.0,
            endSeconds: 4.5
        ))
        XCTAssertEqual(pass2.count, 2)
        if case .final(let sid, let text, _, _, _, let upgraded) = pass2[0] {
            XCTAssertEqual(sid, 0)
            XCTAssertEqual(text, "The LM works and TreeDST helps.")
            XCTAssertTrue(upgraded)
        } else {
            XCTFail("Expected upgraded final for sid 0")
        }
        XCTAssertEqual(pass2[1], .retract(sid: 1, segmentID: 0))

        // TranslationScheduler re-translates sid 0 cleanly with the upgraded Pass-2 English.
        actor MockMT: IncrementalTranslatorProtocol {
            private(set) var translatedInputs: [String] = []
            func translate(_ text: String, context: [TranslationContextPair]) async throws -> String {
                translatedInputs.append(text)
                return "译:\(text)"
            }
            func continueTranslation(source: String, targetPrefix: String, context: [TranslationContextPair], partial: Bool) async throws -> String {
                "部分:\(source)"
            }
        }
        let mt = MockMT()
        let scheduler = TranslationScheduler(draft: nil, llm: mt, publishInterval: .zero)
        for ev in pass1 { await scheduler.handle(ev, defaultSpeaker: .remote) }
        _ = await scheduler.waitUntilIdle(timeout: .seconds(2))
        for ev in pass2 { await scheduler.handle(ev, defaultSpeaker: .remote) }
        _ = await scheduler.waitUntilIdle(timeout: .seconds(2))

        let snap = await scheduler.snapshot()
        XCTAssertEqual(snap.sentences.count, 1)
        XCTAssertEqual(snap.sentences[0].srcCommitted, "The LM works and TreeDST helps.")
        XCTAssertEqual(snap.sentences[0].zhCommitted, "译:The LM works and TreeDST helps.")
    }

    func testVadChunkedASRPass2UpgradedFinalReplacesPass1CommittedWordsCompletely() async throws {
        actor PatternVAD: VADEngine {
            nonisolated let windowSize = 512
            private let pattern: [Bool]
            private var idx = 0
            init(_ pattern: [Bool]) { self.pattern = pattern }
            func processFrame(_ window: [Float]) async -> Bool {
                defer { idx += 1 }
                return idx < pattern.count ? pattern[idx] : false
            }
        }

        actor TwoPassMockASR: StreamingASRBackend {
            nonisolated let upgradesSegmentOnFinal = true
            func transcribePreview(samples: [Float]) async -> String {
                "The outline completely model achieves gain on 3D"
            }
            func transcribeFinal(samples: [Float], durationSeconds: Double) async -> String {
                "The LM complete model achieves gain on TreeDST."
            }
        }

        // 70 speech frames (~2.24s, triggers multiple Pass-1 preview decodes that commit "The outline...") + 15 silence frames.
        let pattern = Array(repeating: true, count: 70) + Array(repeating: false, count: 15)
        var config = VadChunkedConfig()
        config.decodeIntervalSeconds = 0.5
        config.minCommitSeconds = 0.5
        config.minSilenceSeconds = 0.4
        config.prerollSeconds = 0.0
        config.agcEnabled = false
        config.smartTurnEnabled = false

        let chunked = VadChunkedASR(vad: PatternVAD(pattern), recognizer: TwoPassMockASR(), config: config)
        let updates = await chunked.accept(samples: [Float](repeating: 0.1, count: pattern.count * 512))
        let partials = updates.filter { !$0.isFinal }
        XCTAssertTrue(partials.contains { $0.committed.contains("outline") }, "Pass 1 should have committed preview words")

        let finalUpdate = try XCTUnwrap(updates.first(where: \.isFinal))
        XCTAssertTrue(finalUpdate.isUpgradedFinal)
        XCTAssertEqual(
            finalUpdate.committed,
            "The LM complete model achieves gain on TreeDST.",
            "Pass-2 contextual final must completely replace Pass-1 committed words without splicing"
        )
    }

    // MARK: - Issue #52: Hy-MT3 Prompt, Refine vs Continue, Echo Guard, Vocabulary Target Mappings

    func testVocabularyEntryParsesTargetMappingsAndDeduplicatesByCanonicalTerm() {
        let mapped = VocabularyEntry.parse("  Store -> 存储层  ")
        XCTAssertEqual(mapped?.term, "Store")
        XCTAssertEqual(mapped?.preferredTarget, "存储层")
        XCTAssertEqual(mapped?.effectiveTarget, "存储层")

        let arrowMapped = VocabularyEntry.parse("catch-all → 全覆盖式")
        XCTAssertEqual(arrowMapped?.term, "catch-all")
        XCTAssertEqual(arrowMapped?.preferredTarget, "全覆盖式")

        let plain = VocabularyEntry.parse("IAS")
        XCTAssertEqual(plain?.term, "IAS")
        XCTAssertNil(plain?.preferredTarget)
        XCTAssertEqual(plain?.effectiveTarget, "IAS")

        let deduped = SpeechVocabularySettings.normalized(["Store -> 存储层", "store", "IAS"])
        XCTAssertEqual(deduped, ["Store -> 存储层", "IAS"])
    }

    func testUntranslatedEnglishEchoGuardRetriesAndRejectsPersistentEcho() async throws {
        actor EchoBackend: LocalTranslationBackend {
            let replies: [String]
            private(set) var callCount = 0
            private(set) var lastPrompt = ""
            init(_ replies: [String]) { self.replies = replies }
            func chatComplete(messages: [LocalChatMessage], maxTokens: Int, stop: [String]) async throws -> String {
                let idx = min(callCount, replies.count - 1)
                callCount += 1
                lastPrompt = messages.map(\.content).joined(separator: "\n")
                return replies[idx]
            }
            func completeWithPrefix(messages: [LocalChatMessage], targetPrefix: String, maxTokens: Int, stop: [String]) async throws -> String {
                try await chatComplete(messages: messages, maxTokens: maxTokens, stop: stop)
            }
        }

        // First call echoes English verbatim; retry succeeds with Chinese!
        let recovering = EchoBackend([
            "We need to review the release schedule today.",
            "我们今天需要评审发布计划。",
        ])
        let translator = LocalLLMTranslator(backend: recovering, family: .hyMT)
        let recovered = try await translator.translate("We need to review the release schedule today.", context: [])
        XCTAssertEqual(recovered, "我们今天需要评审发布计划。")
        let calls = await recovering.callCount
        XCTAssertEqual(calls, 2)
        let retryPrompt = await recovering.lastPrompt
        XCTAssertTrue(retryPrompt.contains("Must be in Simplified Chinese"))

        // Persistent English echo throws untranslatedEcho instead of entering captions.
        let persistent = EchoBackend([
            "We need to review the release schedule today.",
            "We need to review the release schedule today.",
        ])
        let failingTranslator = LocalLLMTranslator(backend: persistent, family: .hyMT)
        do {
            _ = try await failingTranslator.translate("We need to review the release schedule today.", context: [])
            XCTFail("Persistent English echo must fail")
        } catch let err as LocalTranslatorError {
            guard case .untranslatedEcho = err else {
                XCTFail("Expected untranslatedEcho, got \(err)")
                return
            }
        }
    }

    func testEngineSettingsDefaultsFinalModeToRefineAndAllowsContinue() {
        let defaults = Phase2Fixture.defaults(self)
        let settings = EngineSettings(defaults: defaults)
        XCTAssertEqual(settings.finalTranslationMode, .refine)
        XCTAssertEqual(settings.translationSchedulerConfig.finalMode, .refine)

        settings.finalTranslationMode = .continue
        XCTAssertEqual(EngineSettings(defaults: defaults).finalTranslationMode, .continue)
    }

    // MARK: - Issue #54: Live Rolling AI Refinement, Additive Persistence, AI-Off Hiding & Partial Post-Meeting Refine

    func testRollingWindowGrouperTriggersOnSpeakerChangePauseCapAndNeverTouchesOpenLines() {
        func makeSection(_ id: Int, speaker: Speaker, start: Double, end: Double, text: String, sealed: Bool = true) -> Section {
            var s = Section(id: id, speaker: speaker)
            s.segmentID = id
            s.startOffsetSec = start
            s.endOffsetSec = end
            s.committedSource = [text]
            s.committedTarget = "译\(id)"
            s.targetText = "译\(id)"
            s.contentState = sealed ? .sealed : .open
            s.translationState = .done
            return s
        }

        // Speaker change between 0 and 1 completes window [0]; open section 2 is never included.
        let s0 = makeSection(0, speaker: .remote(label: "S1"), start: 0, end: 2, text: "First speaker finishes here.")
        let s1 = makeSection(1, speaker: .remote(label: "S2"), start: 2.2, end: 4, text: "Second speaker starts.")
        let s2 = makeSection(2, speaker: .remote(label: "S2"), start: 4.1, end: 5, text: "Still speaking", sealed: false)
        let windows = RollingWindowGrouper.completedWindows(
            sections: [s0, s1, s2],
            alreadyScheduledSources: [:],
            translateToChinese: true
        )
        XCTAssertEqual(windows.count, 1)
        XCTAssertEqual(windows[0].sections.map(\.id), [0])

        // 5-sentence cap fires cleanly even without speaker change or long pause.
        let five = (0..<5).map { i in
            makeSection(i, speaker: .remote(label: "S1"), start: Double(i) * 2.0, end: Double(i) * 2.0 + 1.5, text: "Sentence \(i).")
        }
        let capWindows = RollingWindowGrouper.completedWindows(
            sections: five,
            alreadyScheduledSources: [:],
            translateToChinese: true
        )
        XCTAssertEqual(capWindows.count, 1)
        XCTAssertEqual(capWindows[0].sections.map(\.id), [0, 1, 2, 3, 4])
    }

    func testLiveRollingRefinerPersistsAdditivelyCancelsOnAIDisableAndPostMeetingRefineSkipsAlreadyRefined() async throws {
        actor MockRollingBackend: RollingRefinementBackend {
            nonisolated var isLocal: Bool { false }
            func refineWindow(system: String, user: String, schema: LLMResponseSchema) async throws -> String {
                """
                {
                  "glossary": [{"term": "Store", "target": "存储层"}],
                  "lines": [
                    {"i": 0, "source": "We updated Store.", "target": "我们更新了存储层。"}
                  ]
                }
                """
            }
        }

        let history = try MeetingHistoryStore(configuration: .init(isStoredInMemoryOnly: true))
        let record = try history.createDraft(translateToChinese: true, insightTemplates: [])
        try history.beginCapture(record, translateToChinese: true)

        var s0 = Section(id: 0, speaker: .remote(label: "S1"))
        s0.segmentID = 0
        s0.startOffsetSec = 0
        s0.endOffsetSec = 2
        s0.committedSource = ["We updated store."]
        s0.committedTarget = "我们更新了商店。"
        s0.targetText = "我们更新了商店。"
        s0.contentState = .sealed
        s0.translationState = .done

        var s1 = Section(id: 1, speaker: .remote(label: "S2"))
        s1.segmentID = 1
        s1.startOffsetSec = 2.5
        s1.endOffsetSec = 4
        s1.committedSource = ["Sounds good to me."]
        s1.committedTarget = "听起来不错。"
        s1.targetText = "听起来不错。"
        s1.contentState = .sealed
        s1.translationState = .done

        let store = CaptionStore()
        store.upsert(s0)
        store.upsert(s1)
        try history.sync(record: record, sections: store.sections, endedAt: .now, status: .recording)

        let refiner = LiveRollingRefiner()
        let appliedExpectation = expectation(description: "rolling window applied")
        refiner.configure(
            backend: MockRollingBackend(),
            translateToChinese: true,
            meetingTopic: "Storage Review",
            vocabulary: ["Store -> 存储层"],
            priorGlossaryJSON: nil
        ) { updates, glossaryJSON in
            let applied = store.applyRefinements(updates)
            try? history.syncAndSaveLiveRollingRefinement(
                sections: store.sections,
                endedAt: .now,
                bySectionID: applied,
                glossaryJSON: glossaryJSON,
                to: record
            )
            appliedExpectation.fulfill()
            return .applied(applied.count)
        }

        refiner.tick(sections: store.sections, segmentTimes: store.segmentTimes)
        await fulfillment(of: [appliedExpectation], timeout: 2.0)

        // Raw originals remain 100% intact while refined fields are attached additively!
        XCTAssertEqual(store.section(id: 0)?.sourceText, "We updated store.")
        XCTAssertEqual(store.section(id: 0)?.targetText, "我们更新了商店。")
        XCTAssertEqual(store.section(id: 0)?.refinedSource, "We updated Store.")
        XCTAssertEqual(store.section(id: 0)?.refinedTarget, "我们更新了存储层。")

        let persistedLines = record.lines.sorted { $0.orderIndex < $1.orderIndex }
        XCTAssertEqual(persistedLines[0].sourceText, "We updated store.")
        XCTAssertEqual(persistedLines[0].refinedTarget, "我们更新了存储层。")
        XCTAssertNil(persistedLines[1].refinedSource, "Line 1 was not in window 0")

        // End meeting and run post-meeting Refine: should skip already-refined line 0 and only send line 1!
        record.userTitle = "Storage Review"
        try history.finish(record, sections: store.sections, endedAt: .now)
        let defaults = Phase2Fixture.defaults(self)
        let aiSettings = AISettings(defaults: defaults, initialAPIKey: "sk-test")
        aiSettings.isEnabled = true

        actor PartialCheckProvider: LLMProvider {
            private(set) var promptsBySchema: [String: String] = [:]
            func complete(system: String, user: String, schema: LLMResponseSchema) async throws -> String {
                promptsBySchema[schema.name] = user
                return """
                {"glossary": [], "lines": [{"i": 1, "source": "Sounds good to me.", "target": "我觉得挺好的。"}]}
                """
            }
        }
        let provider = PartialCheckProvider()
        let controller = MeetingRefinementController(
            meetingID: record.id,
            settings: aiSettings,
            vocabulary: SpeechVocabularySettings(defaults: defaults),
            history: history,
            providerFactory: { provider }
        )
        controller.start(forceAll: false)
        for _ in 0..<40 where controller.isRefining {
            try? await Task.sleep(for: .milliseconds(25))
        }
        let sentPrompt = await provider.promptsBySchema["translated_transcript_batch"] ?? ""
        XCTAssertTrue(sentPrompt.contains("[1]"), "Unrefined tail line 1 must be sent; got: \(sentPrompt)")
        XCTAssertFalse(sentPrompt.contains("[0]"), "Already-refined line 0 must be skipped on initial post-meeting refine")

        // Verify #37 AI-off hiding rule on coordinator.
        let engineSettings = EngineSettings(defaults: defaults)
        let coordinator = CaptureCoordinator(
            speechVocabularySettings: SpeechVocabularySettings(defaults: defaults),
            engineSettings: engineSettings,
            defaults: defaults
        )
        coordinator.aiSettings = aiSettings
        engineSettings.liveRollingRefinerBackend = .onlineAI
        XCTAssertTrue(coordinator.canShowLiveRollingRefinementControls)

        aiSettings.isEnabled = false
        XCTAssertFalse(coordinator.canShowLiveRollingRefinementControls,
                       "Online Live Auto-Refine controls must hide when AI Services is disabled (#37)")

        engineSettings.liveRollingRefinerBackend = .localQwen35_9B
        XCTAssertTrue(coordinator.canShowLiveRollingRefinementControls,
                      "Local offline rolling refiner remains available when AI Services is off")
    }

    // MARK: - Concurrency, Privacy, Acoustic & Persistence Regression Tests

    /// Placing `.environment(floatingSubtitles)` outside `.modifier(SettingsSheet())` delivers the
    /// live `FloatingSubtitlePanelController` into `SettingsView`, so toggling Hide from Screen
    /// Sharing in Settings › Subtitles updates the live panel immediately.
    func testSettingsSheetModifierDeliversFloatingSubtitlePanelControllerToSubtitleSettings() async throws {
        let defaults = Phase2Fixture.defaults(self)
        let settings = EngineSettings(defaults: defaults)
        let vocab = SpeechVocabularySettings(defaults: defaults)
        let aiSettings = AISettings(defaults: defaults)
        let coordinator = CaptureCoordinator(
            speechVocabularySettings: vocab,
            engineSettings: settings,
            defaults: defaults
        )
        let floating = FloatingSubtitlePanelController(
            coordinator: coordinator,
            settings: settings,
            onShowMainWindow: {}
        )
        floating.show()
        defer { floating.close() }
        XCTAssertEqual(floating.panelSharingType?.rawValue, NSWindow.SharingType.none.rawValue)

        let vocabEditor = VocabularyEditorStore(
            scope: .personal,
            aiSettings: aiSettings,
            readPhrases: { vocab.phrases },
            replacePhrases: { vocab.save($0) }
        )
        let navigation = SettingsNavigation(
            aiSettings: aiSettings,
            defaultInsights: DefaultInsightSettings(defaults: defaults),
            vocabularyEditor: vocabEditor,
            languageSettings: AppLanguageSettings(),
            engineSettings: settings,
            modelManager: coordinator.modelManager,
            coordinator: coordinator
        )
        navigation.selectedTab = .subtitles

        // Exact `SameWaveApp.swift` modifier ordering: `.environment(floating)` OUTSIDE `.modifier(SettingsSheet())`.
        let root = Color.clear
            .frame(width: 480, height: 320)
            .modifier(SettingsSheet())
            .environment(floating)
            .environment(navigation)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 320),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = NSHostingController(rootView: root)
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.close() }

        navigation.openSettings()
        try await Phase2Fixture.waitUntil { window.attachedSheet != nil }
        let sheet = try XCTUnwrap(window.attachedSheet)
        sheet.displayIfNeeded()
        sheet.contentView?.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(100))

        // Flipping `overlayHideFromScreenSharing` while the real SettingsSheet (Subtitles tab) is mounted
        // fires `SubtitleSettingsView`'s `.onChange` -> `SettingsView`'s `floatingSubtitles?.applyWindowBehavior()`.
        // If `SettingsSheet` failed to inherit `FloatingSubtitlePanelController`, `floatingSubtitles` would be
        // `nil` and `floating.panelSharingType` would stay stuck at `.none`.
        settings.overlayHideFromScreenSharing = false

        try await Phase2Fixture.waitUntil {
            floating.panelSharingType?.rawValue == NSWindow.SharingType.readOnly.rawValue
        }
        XCTAssertEqual(floating.panelSharingType?.rawValue, NSWindow.SharingType.readOnly.rawValue,
                       "Real SettingsSheet must deliver FloatingSubtitlePanelController so toggling updates the live panel")
    }

    /// Starting `.onlineAI`, switching preference to `.localQwen35_9B`, then disabling AI Services
    /// must cancel the active online refiner and issue 0 further cloud calls.
    func testDisablingAIServicesCancelsRunningOnlineRefinerEvenAfterPreferenceSwitchedToLocal() async throws {
        actor CountingProvider: LLMProvider {
            private(set) var calls = 0
            func complete(system: String, user: String, schema: LLMResponseSchema) async throws -> String {
                calls += 1
                return #"{"glossary":[],"lines":[{"i":0,"source":"Hello.","target":"你好。"}]}"#
            }
        }

        let defaults = Phase2Fixture.defaults(self)
        let engineSettings = EngineSettings(defaults: defaults)
        let aiSettings = AISettings(defaults: defaults, initialAPIKey: "sk-test")
        aiSettings.isEnabled = true

        let coordinator = CaptureCoordinator(
            speechVocabularySettings: SpeechVocabularySettings(defaults: defaults),
            engineSettings: engineSettings,
            defaults: defaults
        )
        coordinator.aiSettings = aiSettings

        let provider = CountingProvider()
        let onlineBackend = OnlineRollingRefinementBackend(
            provider: provider,
            isAIEnabled: { @MainActor [weak aiSettings] in aiSettings?.isEnabled == true }
        )

        // Start running with online backend active.
        engineSettings.liveRollingRefinerBackend = .onlineAI
        coordinator.liveRollingRefiner.configure(
            backend: onlineBackend,
            translateToChinese: true,
            meetingTopic: nil,
            vocabulary: [],
            priorGlossaryJSON: nil
        ) { _, _ in .applied(0) }
        XCTAssertEqual(coordinator.liveRollingRefiner.activeBackendIsLocal, false)

        // User changes preference to local without restarting, then disables AI Services.
        engineSettings.liveRollingRefinerBackend = .localQwen35_9B
        aiSettings.isEnabled = false
        coordinator.cancelAIWork()

        XCTAssertNil(coordinator.liveRollingRefiner.activeBackendIsLocal,
                     "cancelAIWork must cancel an actively running online refiner regardless of updated preference")

        // Even a direct call into OnlineRollingRefinementBackend after AI-off must abort with 0 provider calls.
        do {
            _ = try await onlineBackend.refineWindow(
                system: "sys",
                user: "usr",
                schema: LiveRollingPromptBuilder.responseSchema(translateToChinese: true)
            )
            XCTFail("OnlineRollingRefinementBackend must reject calls when AI Services is disabled")
        } catch is CancellationError {
            // Expected privacy guard.
        }
        let totalCalls = await provider.calls
        XCTAssertEqual(totalCalls, 0, "Zero online LLM requests may be sent after AI Services is turned off")
    }

    /// Superseded rolling backend setup tasks must exit without cancelling or stopping the newer backend.
    func testSupersededRollingBackendSetupDoesNotCancelNewerBackend() async throws {
        actor SuspendedStarter {
            private var enteredCont: CheckedContinuation<Void, Never>?
            private var releaseCont: CheckedContinuation<Int, Error>?
            private var hasEntered = false

            func start(_ config: LlamaServerManager.LaunchConfiguration) async throws -> Int {
                hasEntered = true
                enteredCont?.resume()
                enteredCont = nil
                return try await withCheckedThrowingContinuation { cont in
                    releaseCont = cont
                }
            }

            func waitUntilEntered() async {
                if hasEntered { return }
                await withCheckedContinuation { cont in
                    enteredCont = cont
                }
            }

            func resume(with port: Int) {
                releaseCont?.resume(returning: port)
                releaseCont = nil
            }
        }

        let defaults = Phase2Fixture.defaults(self)
        let engineSettings = EngineSettings(defaults: defaults)
        engineSettings.liveRollingRefinementEnabled = true
        engineSettings.liveRollingRefinerBackend = .localQwen35_9B

        let aiSettings = AISettings(defaults: defaults, initialAPIKey: "sk-test")
        aiSettings.isEnabled = true

        let coordinator = CaptureCoordinator(
            speechVocabularySettings: SpeechVocabularySettings(defaults: defaults),
            engineSettings: engineSettings,
            defaults: defaults
        )
        coordinator.aiSettings = aiSettings

        let starter = SuspendedStarter()
        coordinator.setRollingServerStarterForTesting { config in
            try await starter.start(config)
        }

        // 1. Begin local rolling setup #1 and wait until it suspends inside server startup.
        coordinator.launchRollingSetupForTesting(recordingSession: true)
        await starter.waitUntilEntered()

        // 2. While local setup #1 is suspended, switch backend to online AI and wait until setup #2 activates.
        await coordinator.setLiveRollingRefinerBackend(.onlineAI)
        try await Phase2Fixture.waitUntil {
            coordinator.liveRollingRefiner.activeBackendIsLocal == false
        }

        // 3. Resume suspended local setup #1; it MUST see the stale generation and leave setup #2 intact!
        await starter.resume(with: 18089)
        try await Task.sleep(for: .milliseconds(60))

        XCTAssertEqual(coordinator.liveRollingRefiner.activeBackendIsLocal, false,
                       "Resumed stale local rolling setup must NOT cancel the newer online refiner")
        XCTAssertEqual(coordinator.rollingLlamaServerStatus, .stopped)
    }

    /// Concurrent `start -> stop` and overlapping `start -> start` on `LlamaServerManager` never
    /// overwrite newer state or leave orphaned processes, and coordinator termination stops both servers.
    func testLlamaServerManagerGenerationGuardAndTerminationTeardown() async throws {
        let tempModelA = FileManager.default.temporaryDirectory
            .appending(path: "corruptA-\(UUID().uuidString).gguf")
        let tempModelB = FileManager.default.temporaryDirectory
            .appending(path: "corruptB-\(UUID().uuidString).gguf")
        try Data("not-a-gguf-a".utf8).write(to: tempModelA)
        try Data("not-a-gguf-b".utf8).write(to: tempModelB)
        defer {
            try? FileManager.default.removeItem(at: tempModelA)
            try? FileManager.default.removeItem(at: tempModelB)
        }

        let startedExpectation = expectation(description: "entered starting state")
        let enteredStarting = StatusGate()
        let manager = LlamaServerManager { status in
            if status == .starting {
                Task {
                    if await enteredStarting.trip() {
                        await MainActor.run { startedExpectation.fulfill() }
                    }
                }
            }
        }

        if LlamaServerManager.findBinary() != nil {
            let startTask = Task {
                try? await manager.start(config: .init(modelURL: tempModelA, startupTimeoutSeconds: 5))
            }
            await fulfillment(of: [startedExpectation], timeout: 3.0)
            await manager.stop()
            _ = await startTask.value
            let currentStatus = await manager.currentStatus
            XCTAssertEqual(currentStatus, .stopped,
                           "Stale start() failure after stop() must never overwrite .stopped with .failed")

            // Concurrent start(A) followed immediately by start(B) + stop() must settle cleanly at .stopped with 0 orphans.
            let tA = Task { try? await manager.start(config: .init(modelURL: tempModelA, startupTimeoutSeconds: 3)) }
            let tB = Task { try? await manager.start(config: .init(modelURL: tempModelB, startupTimeoutSeconds: 3)) }
            try await Task.sleep(for: .milliseconds(40))
            await manager.stop()
            _ = await tA.value
            _ = await tB.value
            let finalStatus = await manager.currentStatus
            XCTAssertEqual(finalStatus, .stopped)
            let activePort = await manager.currentPort
            XCTAssertNil(activePort)
        } else {
            startedExpectation.fulfill()
            await manager.stop()
            let currentStatus = await manager.currentStatus
            XCTAssertEqual(currentStatus, .stopped)
        }

        // Cancelled-before-entry start() must throw CancellationError immediately without marking `.failed`.
        let cancelledManager = LlamaServerManager()
        let preCancelledTask = Task { () async -> Error? in
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                _ = try await cancelledManager.start(config: .init(modelURL: tempModelA, startupTimeoutSeconds: 1))
                return nil
            } catch {
                return error
            }
        }
        let cancelledError = await preCancelledTask.value
        XCTAssertTrue(cancelledError is CancellationError, "Pre-cancelled start() must throw CancellationError")
        let cancelledStatus = await cancelledManager.currentStatus
        XCTAssertEqual(cancelledStatus, .stopped, "Pre-cancelled start() must leave status at .stopped, not .failed")

        // Coordinator termination from `.idle` and `.paused` returns cleanly with no servers running.
        let defaults = Phase2Fixture.defaults(self)
        let coordinator = CaptureCoordinator(
            speechVocabularySettings: SpeechVocabularySettings(defaults: defaults),
            engineSettings: EngineSettings(defaults: defaults),
            defaults: defaults
        )
        XCTAssertFalse(coordinator.hasRunningLocalServers)
        let saved = await coordinator.prepareForTermination(timeout: .seconds(1))
        XCTAssertTrue(saved)
        XCTAssertFalse(coordinator.hasRunningLocalServers)
    }

    /// Pass-1 sentences inside a still-open VAD segment are held back from rolling refinement,
    /// and a Pass-2 sourceText rewrite drops any stale Pass-1 refinement on `CaptionStore`.
    func testPass1RefinementCannotMaskPass2Upgrade() {
        // 1. RollingWindowGrouper holds back sealed sentence 0 while sentence 1 in the SAME segment is open.
        var s0 = Section(id: 0, speaker: .remote(label: "S1"))
        s0.segmentID = 42
        s0.startOffsetSec = 0.0
        s0.endOffsetSec = 2.0
        s0.committedSource = ["Pass one pie torch."]
        s0.committedTarget = "派火炬。"
        s0.targetText = "派火炬。"
        s0.contentState = .sealed
        s0.translationState = .done

        var s1 = Section(id: 1, speaker: .remote(label: "S1"))
        s1.segmentID = 42
        s1.startOffsetSec = 2.0
        s1.endOffsetSec = 3.5
        s1.committedSource = ["Still speaking in segment 42"]
        s1.contentState = .open
        s1.translationState = .translating

        let held = RollingWindowGrouper.completedWindows(
            sections: [s0, s1],
            alreadyScheduledSources: [:],
            translateToChinese: true,
            currentTimeSeconds: 10.0
        )
        XCTAssertTrue(held.isEmpty, "Sealed Pass-1 sentence in an open VAD segment must wait for Pass-2")

        // 2. CaptionStore rejects stale Pass-1 refinement after Pass-2 rewrites sourceText,
        // and drops previously attached Pass-1 refinement when a Pass-2 board snapshot arrives.
        let store = CaptionStore()
        var pass1Sentence = SubtitleSentence(
            sid: 0, speaker: .remote(label: "S1"), segmentID: 42,
            startSeconds: 0.0, endSeconds: 2.0, startedAt: .now
        )
        pass1Sentence.srcCommitted = "Pass one pie torch."
        pass1Sentence.zhCommitted = "派火炬。"
        pass1Sentence.isFinal = true
        pass1Sentence.translated = true
        store.applyBoardSnapshot(SubtitleBoardSnapshot(version: 1, sentences: [pass1Sentence], segmentTimes: [:]))

        let applied = store.applyRefinements([
            0: SectionRefinementUpdate(
                originalSource: "Pass one pie torch.",
                refinedSource: "Pass one PyTorch.",
                refinedTarget: "第一遍 PyTorch。"
            )
        ])
        XCTAssertEqual(applied.count, 1)
        XCTAssertEqual(store.section(id: 0)?.refinedTarget, "第一遍 PyTorch。")

        // Pass-2 snapshot arrives with corrected English & new live Chinese -> stale Pass-1 refinement MUST drop!
        var pass2Sentence = pass1Sentence
        pass2Sentence.srcCommitted = "Pass two PyTorch benchmark."
        pass2Sentence.zhCommitted = "第二遍 PyTorch 基准测试。"
        store.applyBoardSnapshot(SubtitleBoardSnapshot(version: 2, sentences: [pass2Sentence], segmentTimes: [:]))
        XCTAssertNil(store.section(id: 0)?.refinedSource, "Pass-2 rewrite must clear stale Pass-1 refinedSource")
        XCTAssertNil(store.section(id: 0)?.refinedTarget, "Pass-2 rewrite must clear stale Pass-1 refinedTarget")

        // Late-arriving Pass-1 refinement update with stale originalSource is ignored!
        let rejected = store.applyRefinements([
            0: SectionRefinementUpdate(
                originalSource: "Pass one pie torch.",
                refinedSource: "Stale Pass-1.",
                refinedTarget: "陈旧译文。"
            )
        ])
        XCTAssertTrue(rejected.isEmpty, "Late Pass-1 refinement must not overwrite Pass-2 section")
        XCTAssertNil(store.section(id: 0)?.refinedTarget)
    }

    /// `syncAndSaveLiveRollingRefinement` rolls back cleanly with zero detached ghost lines so subsequent
    /// normal syncs persist properly, failed saves leave live `CaptionStore` unmutated & retryable,
    /// and rejected Pass-1 windows never pollute `runningGlossary`.
    func testSyncAndSaveLiveRollingRefinementRollsBackWithoutGhostLinesAndProtectsGlossary() async throws {
        struct SimulatedSaveError: Error {}
        let history = try MeetingHistoryStore(configuration: .init(isStoredInMemoryOnly: true))
        let record = try history.createDraft(translateToChinese: true, insightTemplates: [])
        try history.beginCapture(record, translateToChinese: true)

        var s0 = Section(id: 0, speaker: .remote(label: "S1"))
        s0.segmentID = 0
        s0.startOffsetSec = 0.0
        s0.endOffsetSec = 1.5
        s0.committedSource = ["Hello world."]
        s0.committedTarget = "你好世界。"
        s0.targetText = "你好世界。"
        s0.contentState = .sealed
        s0.translationState = .done

        XCTAssertThrowsError(
            try history.syncAndSaveLiveRollingRefinement(
                sections: [s0],
                endedAt: .now,
                bySectionID: [0: (source: "Hello, world.", target: "你好，世界。")],
                glossaryJSON: #"[{"term":"Hello","target":"你好"}]"#,
                to: record,
                persist: { _ in throw SimulatedSaveError() }
            )
        )
        XCTAssertNil(record.refinedAt, "Failed single transaction must roll back refinedAt")
        XCTAssertNil(record.glossaryJSON, "Failed single transaction must roll back glossaryJSON")
        XCTAssertTrue(record.lines.isEmpty, "Failed transaction must detach newly inserted lines (no ghost lines)")

        // A subsequent normal sync MUST persist the line cleanly into a fresh fetch.
        try history.sync(record: record, sections: [s0], endedAt: .now, status: .recording)
        let fresh = try XCTUnwrap(try history.record(id: record.id))
        XCTAssertEqual(fresh.lines.count, 1)
        XCTAssertEqual(fresh.lines.first?.sourceText, "Hello world.")

        // Verify LiveRollingRefiner glossary isolation & persistence-failure retry semantics.
        actor GlossaryBackend: RollingRefinementBackend {
            nonisolated var isLocal: Bool { false }
            private(set) var calls = 0
            func refineWindow(system: String, user: String, schema: LLMResponseSchema) async throws -> String {
                calls += 1
                return #"{"glossary":[{"term":"StaleTerm","target":"旧术语"}],"lines":[{"i":0,"source":"Hello, world.","target":"你好，世界。"},{"i":1,"source":"Second sentence.","target":"第二句。"}]}"#
            }
        }

        let backend = GlossaryBackend()
        let refiner = LiveRollingRefiner()
        let store = CaptionStore()
        store.upsert(s0)

        // 1. Persistence failure leaves store unmutated, glossary untouched, and stays scheduled so
        // 4s autosave ticks do NOT infinitely re-invoke a paid cloud LLM on persistent write errors.
        let firstAttempt = expectation(description: "first rolling attempt")
        let secondAttempt = expectation(description: "rejected window attempt")
        var attemptCount = 0

        refiner.configure(
            backend: backend,
            translateToChinese: true,
            meetingTopic: nil,
            vocabulary: [],
            priorGlossaryJSON: nil
        ) { _, _ in
            attemptCount += 1
            if attemptCount == 1 {
                firstAttempt.fulfill()
                return .persistenceFailed
            } else if attemptCount == 2 {
                secondAttempt.fulfill()
                return .applied(0)
            }
            return .applied(0)
        }

        refiner.tick(sections: store.sections, segmentTimes: store.segmentTimes, currentTimeSeconds: 5.0)
        await fulfillment(of: [firstAttempt], timeout: 2.0)
        XCTAssertNil(store.section(id: 0)?.refinedSource, "Failed persistence must leave store.sections unmutated")
        XCTAssertTrue(refiner.currentRunningGlossary.isEmpty, "Failed persistence must not mutate runningGlossary")

        // Repeated autosave ticks on the same sourceText must NOT re-invoke the backend.
        refiner.tick(sections: store.sections, segmentTimes: store.segmentTimes, currentTimeSeconds: 9.0)
        refiner.tick(sections: store.sections, segmentTimes: store.segmentTimes, currentTimeSeconds: 13.0)
        try await Task.sleep(for: .milliseconds(40))
        let callsAfterPersistentFailure = await backend.calls
        XCTAssertEqual(callsAfterPersistentFailure, 1,
                       "Persistent save failure must not trigger repeated LLM calls on every 4s autosave tick")

        // 2. A distinct window rejected by Pass-2 freshness (.applied(0)) also must NOT pollute runningGlossary!
        var s1 = Section(id: 1, speaker: .remote(label: "S2"))
        s1.segmentID = 1
        s1.startOffsetSec = 2.0
        s1.endOffsetSec = 3.5
        s1.committedSource = ["Second sentence."]
        s1.committedTarget = "第二句。"
        s1.targetText = "第二句。"
        s1.contentState = .sealed
        s1.translationState = .done
        store.upsert(s1)
        refiner.tick(sections: store.sections, segmentTimes: store.segmentTimes, currentTimeSeconds: 10.0)
        await fulfillment(of: [secondAttempt], timeout: 2.0)
        let totalCalls = await backend.calls
        XCTAssertEqual(totalCalls, 2)
        XCTAssertTrue(refiner.currentRunningGlossary.isEmpty,
                      "Rejected window (.applied(0)) must NEVER pollute runningGlossary")
    }

    /// Hitting the 20s soft-split cap during a Smart Turn pause hold must emit no phantom silence
    /// segment and must not duplicate already-finalized tail frames into a subsequent utterance.
    func testTwentySecondSoftSplitDuringSmartTurnPauseHoldEmitsNoPhantomSilenceSegment() async {
        // 610 speech frames (~19.52s) + 30 silence frames (~0.96s) crossing 20s cap during Smart Turn hold,
        // followed by a brief 12-frame follow-up speech burst to verify zero duplicated boundary frames.
        let speechFrames = 610
        let silenceFrames = 30
        let followUpSpeechFrames = 12
        let pattern = Array(repeating: true, count: speechFrames)
            + Array(repeating: false, count: silenceFrames)
            + Array(repeating: true, count: followUpSpeechFrames)

        actor PatternVAD: VADEngine {
            nonisolated let windowSize = 512
            private let pattern: [Bool]
            private var idx = 0
            init(_ pattern: [Bool]) { self.pattern = pattern }
            func processFrame(_ window: [Float]) async -> Bool {
                defer { idx += 1 }
                return idx < pattern.count ? pattern[idx] : false
            }
        }
        actor HoldTurnDetector: TurnEndDetector {
            func predictTurnComplete(samples: [Float]) async -> Float { 0.1 }
        }
        actor CountASR: StreamingASRBackend {
            nonisolated let upgradesSegmentOnFinal = true
            private(set) var finalCalls = 0
            func transcribePreview(samples: [Float]) async -> String { "" }
            func transcribeFinal(samples: [Float], durationSeconds: Double) async -> String {
                finalCalls += 1
                return "Completed turn \(finalCalls)."
            }
        }

        var config = VadChunkedConfig()
        config.maxSegmentSeconds = 20.0
        config.minSpeechSeconds = 0.25
        config.prerollSeconds = 0.40
        config.tailKeepSeconds = 0.15
        config.decodeIntervalSeconds = 100.0
        config.agcEnabled = false
        config.smartTurnEnabled = true
        config.smartTurnPauseProbeSeconds = 0.40
        config.smartTurnPatienceSeconds = 1.40

        let asr = CountASR()
        let chunked = VadChunkedASR(
            vad: PatternVAD(pattern),
            recognizer: asr,
            turnDetector: HoldTurnDetector(),
            config: config
        )

        // Tag each frame with a unique monotonic float marker so any duplicated frame across segments is detected.
        var samples: [Float] = []
        samples.reserveCapacity(pattern.count * 512)
        for frameIdx in pattern.indices {
            let marker = Float(frameIdx + 1) / 1000.0
            samples.append(contentsOf: repeatElement(marker, count: 512))
        }
        let updates = await chunked.accept(samples: samples)
        let flushed = await chunked.flush()
        let finals = (updates + flushed).filter(\.isFinal)

        XCTAssertEqual(finals.count, 2,
                       "Should emit exactly 2 real speech segments (the soft-split utterance and the follow-up burst), zero phantom silence segments")
        let firstFrames = Set(stride(from: 0, to: finals[0].samples?.count ?? 0, by: 512).map { finals[0].samples![$0] })
        let secondFrames = Set(stride(from: 0, to: finals[1].samples?.count ?? 0, by: 512).map { finals[1].samples![$0] })
        XCTAssertTrue(firstFrames.isDisjoint(with: secondFrames),
                      "Boundary frames finalized in segment 1 must never be duplicated into segment 2's preroll")
    }

    /// Per-frame capture timestamps preserve true wall timeline across a simulated 3-second dropped-frame gap.
    func testVadChunkedASRPerFrameTimestampsSurviveDroppedFrameGap() async {
        actor PatternVAD: VADEngine {
            nonisolated let windowSize = 512
            private let pattern: [Bool]
            private var idx = 0
            init(_ pattern: [Bool]) { self.pattern = pattern }
            func processFrame(_ window: [Float]) async -> Bool {
                defer { idx += 1 }
                return idx < pattern.count ? pattern[idx] : false
            }
        }
        actor EchoASR: StreamingASRBackend {
            nonisolated let upgradesSegmentOnFinal = true
            func transcribePreview(samples: [Float]) async -> String { "" }
            func transcribeFinal(samples: [Float], durationSeconds: Double) async -> String { "Spoken across gap." }
        }

        // Chunk 1: 20 frames (0.64s) of speech at t = 0.00..0.64s.
        // Simulated 3.0s dropped-frame gap!
        // Chunk 2: 20 frames (0.64s) of speech at t = 3.64..4.28s, followed by 25 frames of silence.
        let pattern = Array(repeating: true, count: 40) + Array(repeating: false, count: 25)
        var config = VadChunkedConfig()
        config.minSpeechSeconds = 0.25
        config.minSilenceSeconds = 0.65
        config.prerollSeconds = 0.0
        config.decodeIntervalSeconds = 100.0
        config.agcEnabled = false
        config.smartTurnEnabled = false

        let chunked = VadChunkedASR(vad: PatternVAD(pattern), recognizer: EchoASR(), config: config)
        let chunk1 = [Float](repeating: 0.2, count: 20 * 512)
        let chunk2 = [Float](repeating: 0.2, count: 20 * 512) + [Float](repeating: 0.0, count: 25 * 512)

        let u1 = await chunked.accept(samples: chunk1, chunkEndSeconds: 0.64)
        let u2 = await chunked.accept(samples: chunk2, chunkEndSeconds: 5.08)
        let finals = (u1 + u2).filter(\.isFinal)

        XCTAssertEqual(finals.count, 1)
        XCTAssertEqual(finals[0].startSeconds, 0.0, accuracy: 0.05)
        XCTAssertEqual(finals[0].endSeconds, 4.28, accuracy: 0.08,
                       "endSeconds must reflect true capture timestamp after 3s drop, not buffered frame count (~1.28s)")

        // Sub-window (<512 samples) leftover flush after a dropped-frame gap preserves real chunkEndSeconds.
        let tinyPattern = Array(repeating: true, count: 10)
        let tinyChunked = VadChunkedASR(vad: PatternVAD(tinyPattern), recognizer: EchoASR(), config: config)
        let tiny1 = await tinyChunked.accept(samples: [Float](repeating: 0.2, count: 9 * 512), chunkEndSeconds: 0.288)
        let tiny2 = await tinyChunked.accept(samples: [Float](repeating: 0.2, count: 256), chunkEndSeconds: 3.50)
        let tinyFlush = await tinyChunked.flush()
        let tinyFinals = (tiny1 + tiny2 + tinyFlush).filter(\.isFinal)
        XCTAssertEqual(tinyFinals.count, 1)
        XCTAssertEqual(tinyFinals[0].endSeconds, 3.50, accuracy: 0.05,
                       "Sub-window flush must preserve captured leftoverEndSeconds after dropped frames")
    }

    /// In `Continue` mode, non-destructive Pass-2 suffix completion preserves committed Chinese prefix,
    /// destructive Pass-2 prefix correction forces a clean refine, Pass-2 updates authoritative timestamps
    /// and `startedAt`, and echo retries fire even when `targetPrefix` is non-empty.
    func testPass2UpgradeInContinueModeAndNonEmptyPrefixEchoRetry() async throws {
        actor RecordingMT: IncrementalTranslatorProtocol {
            private(set) var translateCalls: [String] = []
            private(set) var continueCalls: [(source: String, prefix: String, partial: Bool)] = []
            func translate(_ text: String, context: [TranslationContextPair]) async throws -> String {
                translateCalls.append(text)
                return "精准译文:\(text)"
            }
            func continueTranslation(source: String, targetPrefix: String, context: [TranslationContextPair], partial: Bool) async throws -> String {
                continueCalls.append((source, targetPrefix, partial))
                return partial ? "我们已经批准" : "\(targetPrefix)今天的发布。"
            }
        }

        let mt = RecordingMT()
        let scheduler = TranslationScheduler(
            draft: nil,
            llm: mt,
            config: TranslationSchedulerConfig(commitMinNewWords: 2, finalMode: .continue),
            publishInterval: .zero
        )
        let wallAnchor = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = MeetingCaptureClock(baseOffsetSeconds: 0, wallAnchor: wallAnchor)

        // 1. Destructive Pass-2 correction over an `.open` Pass-1 preview forces clean refine & updates startedAt.
        await scheduler.handle(
            .progress(sid: 0, committed: "I used pie torch", tentative: "", segmentID: 0, startSeconds: 0.0, endSeconds: 2.0),
            defaultSpeaker: .remote,
            captureClock: clock
        )
        _ = await scheduler.waitUntilIdle(timeout: .seconds(2))

        await scheduler.handle(
            .final(sid: 0, text: "I used PyTorch.", segmentID: 0, startSeconds: 1.25, endSeconds: 3.10, isUpgradedFinal: true),
            defaultSpeaker: .remote,
            captureClock: clock
        )
        _ = await scheduler.waitUntilIdle(timeout: .seconds(2))

        let snap = await scheduler.snapshot()
        XCTAssertEqual(snap.sentences.count, 1)
        XCTAssertEqual(snap.sentences[0].startSeconds, 1.25, accuracy: 0.001,
                       "Upgraded Pass-2 final must adopt authoritative startSeconds")
        XCTAssertEqual(snap.sentences[0].endSeconds, 3.10, accuracy: 0.001)
        XCTAssertEqual(snap.sentences[0].startedAt.timeIntervalSince1970,
                       wallAnchor.addingTimeInterval(1.25).timeIntervalSince1970, accuracy: 0.01,
                       "Upgraded Pass-2 final must also sync startedAt with authoritative startSeconds")
        XCTAssertEqual(snap.sentences[0].zhCommitted, "精准译文:I used PyTorch.",
                       "Destructive Pass-2 rewrite from .open preview in Continue mode must force clean refine")

        // 2. Non-destructive Pass-2 suffix completion in Continue mode preserves committed Chinese prefix!
        await scheduler.handle(
            .progress(sid: 1, committed: "We approved the release", tentative: "", segmentID: 1, startSeconds: 4.0, endSeconds: 5.5),
            defaultSpeaker: .remote,
            captureClock: clock
        )
        _ = await scheduler.waitUntilIdle(timeout: .seconds(2))
        await scheduler.handle(
            .progress(sid: 1, committed: "We approved the release for Friday", tentative: "", segmentID: 1, startSeconds: 4.0, endSeconds: 6.0),
            defaultSpeaker: .remote,
            captureClock: clock
        )
        _ = await scheduler.waitUntilIdle(timeout: .seconds(2))

        let translateCountBefore = await mt.translateCalls.count
        await scheduler.handle(
            .final(sid: 1, text: "We approved the release for Friday morning.", segmentID: 1, startSeconds: 4.0, endSeconds: 6.2, isUpgradedFinal: true),
            defaultSpeaker: .remote,
            captureClock: clock
        )
        _ = await scheduler.waitUntilIdle(timeout: .seconds(2))

        let translateCountAfter = await mt.translateCalls.count
        let snap2 = await scheduler.snapshot()
        XCTAssertEqual(translateCountAfter, translateCountBefore,
                       "Non-destructive Pass-2 suffix completion must stay in Continue mode without forcing refine")
        XCTAssertTrue(snap2.sentences[1].zhCommitted.hasPrefix("我们已经批准"),
                      "Continue mode must preserve committed Chinese prefix: \(snap2.sentences[1].zhCommitted)")

        // 2b. Contraction polarity flips ("can" -> "can't" with straight or curly apostrophe) MUST force refine!
        for (idx, upgradedText) in [(2, "I think we can't ship"), (3, "I think we can\u{2019}t ship")] {
            await scheduler.handle(
                .progress(sid: idx, committed: "I think we can", tentative: "", segmentID: idx, startSeconds: Double(idx * 3), endSeconds: Double(idx * 3 + 1)),
                defaultSpeaker: .remote,
                captureClock: clock
            )
            _ = await scheduler.waitUntilIdle(timeout: .seconds(2))
            let beforeRefine = await mt.translateCalls.count
            await scheduler.handle(
                .final(sid: idx, text: upgradedText, segmentID: idx, startSeconds: Double(idx * 3), endSeconds: Double(idx * 3 + 2), isUpgradedFinal: true),
                defaultSpeaker: .remote,
                captureClock: clock
            )
            _ = await scheduler.waitUntilIdle(timeout: .seconds(2))
            let afterRefine = await mt.translateCalls.count
            XCTAssertEqual(afterRefine, beforeRefine + 1,
                           "Contraction rewrite '\(upgradedText)' must force clean refine instead of locking affirmative prefix")
        }

        // 3. Non-empty-prefix echo guard test on LocalLLMTranslator.
        actor PrefixEchoBackend: LocalTranslationBackend {
            private(set) var chatCalls = 0
            func chatComplete(messages: [LocalChatMessage], maxTokens: Int, stop: [String]) async throws -> String {
                chatCalls += 1
                return "请打开这个新的项目设置。"
            }
            func completeWithPrefix(messages: [LocalChatMessage], targetPrefix: String, maxTokens: Int, stop: [String]) async throws -> String {
                " open the new project settings."
            }
        }
        let backend = PrefixEchoBackend()
        let translator = LocalLLMTranslator(backend: backend, family: .hyMT)
        let fixed = try await translator.continueTranslation(
            source: "Please open the new project settings.",
            targetPrefix: "Please",
            context: [],
            partial: false
        )
        XCTAssertEqual(fixed, "请打开这个新的项目设置。")
        let retries = await backend.chatCalls
        XCTAssertEqual(retries, 1, "Untranslated English echo with non-empty prefix must retry with empty prefix")
    }

    /// Post-meeting refinement honors meeting-over-global vocabulary precedence, and both single-line
    /// and multi-line manual vocabulary input reject arrow entries missing a source term.
    func testPostMeetingVocabularyPrecedenceAndArrowValidation() async throws {
        XCTAssertFalse(VocabularyGenerator.isValidPhrase("-> 存储层"))
        XCTAssertFalse(VocabularyGenerator.isValidPhrase("→ 存储层"))
        XCTAssertFalse(VocabularyGenerator.isValidPhrase("   ->   "))
        XCTAssertTrue(VocabularyGenerator.isValidPhrase("Store -> 存储层"))
        XCTAssertTrue(VocabularyGenerator.isValidPhrase("Store"))

        // Multi-line batch paste containing an invalid arrow line must block saving instead of silently dropping it.
        let batchDefaults = Phase2Fixture.defaults(self)
        let batchVocab = SpeechVocabularySettings(defaults: batchDefaults)
        batchVocab.save(["Initial"])
        let editor = VocabularyEditorStore(aiSettings: AISettings(defaults: batchDefaults), settings: batchVocab)
        editor.manualText = "Store\n-> 存储层"
        XCTAssertTrue(editor.hasInvalidManualInput, "Batch input with missing-source arrow line must flag invalid")
        editor.addTerms()
        XCTAssertEqual(batchVocab.phrases, ["Initial"], "Invalid batch input must block addTerms() instead of saving partial valid lines")

        let history = try MeetingHistoryStore(configuration: .init(isStoredInMemoryOnly: true))
        let record = try history.createDraft(translateToChinese: true, insightTemplates: [])
        try history.beginCapture(record, translateToChinese: true)
        try history.replaceVocabulary(["Store -> 存储层"], in: record)

        var s0 = Section(id: 0, speaker: .remote(label: "S1"))
        s0.committedSource = ["Check Store."]
        s0.committedTarget = "检查商店。"
        s0.targetText = "检查商店。"
        s0.contentState = .sealed
        s0.translationState = .done
        try history.finish(record, sections: [s0], endedAt: .now)

        let defaults = Phase2Fixture.defaults(self)
        let globalVocab = SpeechVocabularySettings(defaults: defaults)
        globalVocab.save(["Store -> 商店", "XPay"])
        let aiSettings = AISettings(defaults: defaults, initialAPIKey: "sk-test")
        aiSettings.isEnabled = true

        actor CapturingProvider: LLMProvider {
            private(set) var systemPromptsBySchema: [String: String] = [:]
            func complete(system: String, user: String, schema: LLMResponseSchema) async throws -> String {
                systemPromptsBySchema[schema.name] = system
                return #"{"glossary":[],"lines":[{"i":0,"source":"Check Store.","target":"检查存储层。"}]}"#
            }
        }
        let provider = CapturingProvider()
        let controller = MeetingRefinementController(
            meetingID: record.id,
            settings: aiSettings,
            vocabulary: globalVocab,
            history: history,
            providerFactory: { provider }
        )
        controller.start(forceAll: true)
        for _ in 0..<40 where controller.isRefining {
            try? await Task.sleep(for: .milliseconds(25))
        }
        let sysPrompt = await provider.systemPromptsBySchema["translated_transcript_batch"] ?? ""
        XCTAssertTrue(sysPrompt.contains("Store -> 存储层"), "Meeting vocabulary must override global mapping: \(sysPrompt)")
        XCTAssertFalse(sysPrompt.contains("Store -> 商店"), "Overridden global mapping must not leak: \(sysPrompt)")
        XCTAssertTrue(sysPrompt.contains("XPay"), "Non-overridden global vocabulary must still be included")
    }

    /// Chronological rolling grouper splits at already-refined rows with strictly prior context,
    /// holds trailing idle paragraphs until `>= 2.5s` silence, flushes promptly on speaker change into an
    /// open tail, and `SubtitleParagraphText` hides cleared fillers and reveals recovered failed translations.
    func testRollingChronologicalOrderTrailingSilenceAndRefinedVisibility() {
        func makeSec(_ id: Int, speaker: Speaker = .remote(label: "S1"), start: Double, end: Double, text: String, refined: Bool = false) -> Section {
            var s = Section(id: id, speaker: speaker)
            s.segmentID = id
            s.startOffsetSec = start
            s.endOffsetSec = end
            s.committedSource = [text]
            s.committedTarget = "译\(id)"
            s.targetText = "译\(id)"
            s.contentState = .sealed
            s.translationState = .done
            if refined {
                s.refinedSource = "精\(text)"
                s.refinedTarget = "精译\(id)"
            }
            return s
        }

        // Line 0 (refined), Line 1 (pending), Line 2 (refined/future!), Line 3 (pending).
        let sections = [
            makeSec(0, start: 0, end: 1, text: "Zero.", refined: true),
            makeSec(1, start: 1.2, end: 2.0, text: "One."),
            makeSec(2, start: 2.2, end: 3.0, text: "Two.", refined: true),
            makeSec(3, start: 3.2, end: 4.0, text: "Three."),
        ]
        // At t = 5.5s (1.5s silence < 2.5s), enclosed pending gap [1] completes while trailing [3] waits.
        let earlyWindows = RollingWindowGrouper.completedWindows(
            sections: sections,
            alreadyScheduledSources: [:],
            translateToChinese: true,
            currentTimeSeconds: 5.5
        )
        XCTAssertEqual(earlyWindows.map { $0.sections.map(\.id) }, [[1]],
                       "Trailing 1-sentence tail must not flush prematurely at 1.5s (< 2.5s)")

        // At t = 6.6s (2.6s silence >= 2.5s after Line 3), both pending gaps [1] and [3] complete with strictly prior context!
        let windows = RollingWindowGrouper.completedWindows(
            sections: sections,
            alreadyScheduledSources: [:],
            translateToChinese: true,
            currentTimeSeconds: 6.6
        )
        XCTAssertEqual(windows.count, 2)
        XCTAssertEqual(windows[0].sections.map(\.id), [1])
        XCTAssertEqual(windows[0].precedingContext.map(\.english), ["精Zero."],
                       "Window [1] preceding context must NEVER include future refined line 2")
        XCTAssertEqual(windows[1].sections.map(\.id), [3])
        XCTAssertEqual(windows[1].precedingContext.map(\.english), ["One.", "精Two."])

        // Speaker change into an open tail flushes Speaker 1's sealed turn immediately!
        let s1Done = makeSec(20, speaker: .remote(label: "S1"), start: 0, end: 1.5, text: "Speaker one finishes.")
        var s2Open = Section(id: 21, speaker: .remote(label: "S2"))
        s2Open.segmentID = 21
        s2Open.startOffsetSec = 1.6
        s2Open.endOffsetSec = 2.0
        s2Open.committedSource = ["Speaker two starts"]
        s2Open.contentState = .open
        let turnWindows = RollingWindowGrouper.completedWindows(
            sections: [s1Done, s2Open],
            alreadyScheduledSources: [:],
            translateToChinese: true
        )
        XCTAssertEqual(turnWindows.map { $0.sections.map(\.id) }, [[20]],
                       "Sealed turn should flush promptly when a different speaker begins an open utterance")

        // Visibility: filler intentionally cleared to ("", "") is hidden when preferRefined == true, visible when false.
        var filler = makeSec(10, start: 0, end: 0.5, text: "Um.")
        filler.refinedSource = ""
        filler.refinedTarget = ""
        XCTAssertFalse(SubtitleParagraphText.hasVisibleContent(sections: [filler], showEnglish: true, showChinese: true, preferRefined: true))
        XCTAssertTrue(SubtitleParagraphText.hasVisibleContent(sections: [filler], showEnglish: true, showChinese: true, preferRefined: false))

        // Visibility: failed live translation recovered via refinedTarget is visible in Chinese-only overlay!
        var recovered = Section(id: 11, speaker: .remote(label: "S1"))
        recovered.committedSource = ["Ship it now."]
        recovered.contentState = .sealed
        recovered.translationState = .failed
        recovered.refinedSource = "Ship it now."
        recovered.refinedTarget = "现在就发布。"
        XCTAssertFalse(SubtitleParagraphText.hasVisibleContent(sections: [recovered], showEnglish: false, showChinese: true, preferRefined: false))
        XCTAssertTrue(SubtitleParagraphText.hasVisibleContent(sections: [recovered], showEnglish: false, showChinese: true, preferRefined: true))
        XCTAssertFalse(CaptionParagraphRow.isUnrecoveredFailure(recovered, preferRefined: true))

        // Unrecovered failure badge rules: non-empty refinedSource + empty refinedTarget stays failed;
        // cleared filler ("", "") clears failure state.
        var emptyTargetFailed = Section(id: 12, speaker: .remote(label: "S1"))
        emptyTargetFailed.committedSource = ["We ship Friday."]
        emptyTargetFailed.contentState = .sealed
        emptyTargetFailed.translationState = .failed
        emptyTargetFailed.refinedSource = "We ship Friday."
        emptyTargetFailed.refinedTarget = ""
        XCTAssertTrue(CaptionParagraphRow.isUnrecoveredFailure(emptyTargetFailed, preferRefined: true),
                      "Non-empty refinedSource with empty refinedTarget must still surface translation failure")

        var clearedFillerFailed = Section(id: 13, speaker: .remote(label: "S1"))
        clearedFillerFailed.committedSource = ["Um."]
        clearedFillerFailed.contentState = .sealed
        clearedFillerFailed.translationState = .failed
        clearedFillerFailed.refinedSource = ""
        clearedFillerFailed.refinedTarget = ""
        XCTAssertFalse(CaptionParagraphRow.isUnrecoveredFailure(clearedFillerFailed, preferRefined: true),
                       "Intentionally cleared filler ('', '') should clear the failure badge")
    }

    /// Model file validation resolves regular symlinks while rejecting directories and broken links,
    /// Smart Turn stays optional in `requiredGroups`, echo exemption requires both source & target match,
    /// and huge vocabularies respect `maxInlineVocabularyChars`.
    func testSymlinkValidationSmartTurnOptionalityEchoExemptionAndVocabularyBudgetGuard() throws {
        // 1. ModelManager.isFileValid resolves symlinks to regular files and rejects directories / broken links.
        let tempDir = FileManager.default.temporaryDirectory.appending(path: "SameWaveSymlink-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let targetFile = tempDir.appending(path: "blob.bin")
        let payload = Data(repeating: 0x42, count: 128)
        try payload.write(to: targetFile)
        let linkFile = tempDir.appending(path: "model.bin")
        try FileManager.default.createSymbolicLink(at: linkFile, withDestinationURL: targetFile)
        XCTAssertTrue(ModelManager.isFileValid(atPath: linkFile.path, expectedBytes: 128),
                      "Symlinked regular model files must validate against target file size")

        let subDir = tempDir.appending(path: "subdir")
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
        XCTAssertFalse(ModelManager.isFileValid(atPath: subDir.path, expectedBytes: 0),
                       "Directories must never pass ModelManager.isFileValid")

        let brokenLink = tempDir.appending(path: "broken.bin")
        try FileManager.default.createSymbolicLink(at: brokenLink, withDestinationURL: tempDir.appending(path: "nonexistent.bin"))
        XCTAssertFalse(ModelManager.isFileValid(atPath: brokenLink.path, expectedBytes: 0),
                       "Broken symlinks must never pass ModelManager.isFileValid")

        // 2. Smart Turn is optional in requiredGroups while remaining present in relevantGroups (Download All).
        let required = ModelManifest.requiredGroups(
            resolvedASRTier: .twoPassHighAccuracy,
            resolvedTranslationTier: .highAccuracy7B,
            translateToChinese: true,
            draftTranslationEnabled: true,
            speakerLabelsEnabled: true
        )
        let relevant = ModelManifest.relevantGroups(
            resolvedASRTier: .twoPassHighAccuracy,
            resolvedTranslationTier: .highAccuracy7B,
            translateToChinese: true,
            liveRollingRefinerBackend: .onlineAI
        )
        XCTAssertFalse(required.contains(.smartTurn), "Missing Smart Turn must not block meeting start")
        XCTAssertTrue(relevant.contains(.smartTurn), "Download All / Models view must still include Smart Turn")

        // 3. Echo exemption requires BOTH source and output to match a configured verbatim glossary entry.
        let entries = SpeechVocabularySettings.entries(from: ["Azure DevOps Server Express", "Copilot"])
        XCTAssertFalse(
            SpokenFragment.isUntranslatedEcho(
                source: "Azure DevOps Server Express.",
                output: "Azure DevOps Server Express.",
                vocabulary: entries
            )
        )
        XCTAssertTrue(
            SpokenFragment.isUntranslatedEcho(
                source: "Please check the deployment schedule.",
                output: "Copilot",
                vocabulary: entries
            ),
            "Outputting a short glossary term for an unrelated 4+ word English sentence must still trigger echo retry"
        )
        XCTAssertTrue(
            SpokenFragment.isUntranslatedEcho(
                source: "Please check the deployment schedule.",
                output: "Please check the deployment schedule.",
                vocabulary: entries
            )
        )

        // 4. Huge vocabulary (> 2400 chars) falls back to sentence-matched terms capped within budget.
        let hugeVocab = SpeechVocabularySettings.entries(from: (0..<120).map { i in
            "CustomEnterpriseServiceTerm\(i) -> 企业自定义服务术语\(i)"
        })
        let msgs = LocalLLMTranslator.buildMessages(
            family: .hyMT,
            source: "We deployed CustomEnterpriseServiceTerm42 to production.",
            context: [],
            vocabulary: hugeVocab,
            meetingTopic: nil,
            partial: false
        )
        let prompt = msgs[0].content
        XCTAssertTrue(prompt.contains("CustomEnterpriseServiceTerm42"), "Matched term must still be injected")
        XCTAssertFalse(prompt.contains("CustomEnterpriseServiceTerm0"), "Unmatched terms must be trimmed when over budget")
        XCTAssertLessThan(prompt.count, LocalLLMTranslator.maxInlineVocabularyChars)
    }

    /// Exercises every cross-file `MLXAudioRuntime` actor dispatch entry (`MLXSmartTurnDetector`
    /// and `MLXStreamingASRBackend`) on an unloaded runtime so Swift incremental vtable drift is
    /// caught immediately without requiring local model weights.
    func testMLXAudioRuntimeCrossFileAdaptersDispatchCleanlyWhenUnloaded() async {
        let runtime = MLXAudioRuntime()
        let detector = MLXSmartTurnDetector(runtime: runtime)
        let backend = MLXStreamingASRBackend(runtime: runtime, upgradesSegmentOnFinal: true)

        let turnProb = await detector.predictTurnComplete(samples: [])
        XCTAssertEqual(turnProb, 1.0, accuracy: 0.0001)

        let preview = await backend.transcribePreview(samples: [])
        XCTAssertEqual(preview, "")

        let finalText = await backend.transcribeFinal(samples: [], durationSeconds: 0)
        XCTAssertEqual(finalText, "")

        let hasSmartTurn = await runtime.hasSmartTurn
        XCTAssertFalse(hasSmartTurn)
    }

    // MARK: - Thermal & Power Efficiency: Refine Single-Pass LLM & Adaptive Preview Cadence

    func testRefineModeWithDraftSkipsMidSentenceLLMAndPreservesContinueAndNoDraftPaths() async {
        actor CountingDraft: DraftTranslatorProtocol {
            private(set) var calls: [String] = []
            func translate(_ text: String) async throws -> String {
                calls.append(text)
                return "草稿:\(text)"
            }
        }

        actor CountingLLM: IncrementalTranslatorProtocol {
            struct Call: Equatable, Sendable {
                let source: String
                let prefix: String
                let partial: Bool
                let isFullTranslate: Bool
            }
            private(set) var calls: [Call] = []
            func translate(_ text: String, context: [TranslationContextPair]) async throws -> String {
                calls.append(Call(source: text, prefix: "", partial: false, isFullTranslate: true))
                return "精译:\(text)"
            }
            func continueTranslation(
                source: String,
                targetPrefix: String,
                context: [TranslationContextPair],
                partial: Bool
            ) async throws -> String {
                calls.append(Call(source: source, prefix: targetPrefix, partial: partial, isFullTranslate: false))
                if !partial {
                    return targetPrefix.isEmpty ? "续译:\(source)" : "\(targetPrefix)完成。"
                }
                return source.contains("Friday") ? "我们周五发布新版本" : "我们周五"
            }
        }

        // 1. `.refine` + `draftTranslator != nil` -> 0 mid-sentence LLM calls, live draft shown, 1 final LLM call!
        let draft1 = CountingDraft()
        let llm1 = CountingLLM()
        let refineWithDraft = TranslationScheduler(
            draft: draft1,
            llm: llm1,
            config: TranslationSchedulerConfig(commitMinNewWords: 2, commitOnClause: true, finalMode: .refine),
            translateEnabled: true,
            publishInterval: .zero
        )
        await refineWithDraft.handle(
            .progress(sid: 0, committed: "We ship on", tentative: "Friday", segmentID: 0, startSeconds: 0, endSeconds: 1.5),
            defaultSpeaker: .remote(label: "S1")
        )
        _ = await refineWithDraft.waitUntilIdle(timeout: .seconds(2))
        await refineWithDraft.handle(
            .progress(sid: 0, committed: "We ship on Friday, please", tentative: "review", segmentID: 0, startSeconds: 0, endSeconds: 3.0),
            defaultSpeaker: .remote(label: "S1")
        )
        _ = await refineWithDraft.waitUntilIdle(timeout: .seconds(2))

        let midLLM1 = await llm1.calls
        let midDraft1 = await draft1.calls
        let midSnap1 = await refineWithDraft.snapshot()
        XCTAssertTrue(midLLM1.isEmpty, ".refine with active draftTranslator must make 0 mid-sentence LLM calls")
        XCTAssertEqual(midDraft1.count, 2, "Opus-MT draft should update live during progress")
        XCTAssertEqual(midSnap1.sentences[0].zhDraft, "草稿:We ship on Friday, please review")
        XCTAssertEqual(midSnap1.sentences[0].chineseParts().unstable, "草稿:We ship on Friday, please review")

        await refineWithDraft.handle(
            .final(sid: 0, text: "We ship on Friday, please review.", segmentID: 0, startSeconds: 0, endSeconds: 4.0, isUpgradedFinal: true),
            defaultSpeaker: .remote(label: "S1")
        )
        _ = await refineWithDraft.waitUntilIdle(timeout: .seconds(2))
        // Identical Pass-2 repeat for the same already-translated text must not invoke LLM a second time.
        await refineWithDraft.handle(
            .final(sid: 0, text: "We ship on Friday, please review.", segmentID: 0, startSeconds: 0, endSeconds: 4.0, isUpgradedFinal: true),
            defaultSpeaker: .remote(label: "S1")
        )
        _ = await refineWithDraft.waitUntilIdle(timeout: .seconds(2))

        let finalLLM1 = await llm1.calls
        let finalSnap1 = await refineWithDraft.snapshot()
        XCTAssertEqual(finalLLM1.count, 1, ".refine with draft must make exactly 1 final LLM call")
        XCTAssertTrue(finalLLM1[0].isFullTranslate)
        XCTAssertEqual(finalSnap1.sentences[0].zhCommitted, "精译:We ship on Friday, please review.")
        XCTAssertTrue(finalSnap1.sentences[0].translated)

        // 2. `.refine` + `draftTranslator == nil` -> still runs mid-sentence LLM commits!
        let llm2 = CountingLLM()
        let refineWithoutDraft = TranslationScheduler(
            draft: nil,
            llm: llm2,
            config: TranslationSchedulerConfig(commitMinNewWords: 2, commitOnClause: true, finalMode: .refine),
            translateEnabled: true,
            publishInterval: .zero
        )
        await refineWithoutDraft.handle(
            .progress(sid: 0, committed: "We ship on", tentative: "", segmentID: 0, startSeconds: 0, endSeconds: 1.5),
            defaultSpeaker: .remote(label: "S1")
        )
        _ = await refineWithoutDraft.waitUntilIdle(timeout: .seconds(2))
        await refineWithoutDraft.handle(
            .progress(sid: 0, committed: "We ship on Friday,", tentative: "", segmentID: 0, startSeconds: 0, endSeconds: 2.5),
            defaultSpeaker: .remote(label: "S1")
        )
        _ = await refineWithoutDraft.waitUntilIdle(timeout: .seconds(2))

        let midLLM2 = await llm2.calls
        let midSnap2 = await refineWithoutDraft.snapshot()
        XCTAssertEqual(midLLM2.count, 2, ".refine without draftTranslator must still run mid-sentence LLM commits")
        XCTAssertTrue(midLLM2.allSatisfy(\.partial))
        XCTAssertEqual(midSnap2.sentences[0].zhCommitted, "我们周五")

        await refineWithoutDraft.handle(
            .final(sid: 0, text: "We ship on Friday.", segmentID: 0, startSeconds: 0, endSeconds: 3.0),
            defaultSpeaker: .remote(label: "S1")
        )
        _ = await refineWithoutDraft.waitUntilIdle(timeout: .seconds(2))
        let finalLLM2 = await llm2.calls
        XCTAssertEqual(finalLLM2.count, 3)
        XCTAssertTrue(finalLLM2.last?.isFullTranslate == true)

        // 3. `.continue` + `draftTranslator != nil` -> still runs mid-sentence LLM commits and preserves locked prefix!
        let draft3 = CountingDraft()
        let llm3 = CountingLLM()
        let continueWithDraft = TranslationScheduler(
            draft: draft3,
            llm: llm3,
            config: TranslationSchedulerConfig(commitMinNewWords: 2, commitOnClause: true, commitAgreementN: 2, finalMode: .continue),
            translateEnabled: true,
            publishInterval: .zero
        )
        await continueWithDraft.handle(
            .progress(sid: 0, committed: "We ship on", tentative: "", segmentID: 0, startSeconds: 0, endSeconds: 1.5),
            defaultSpeaker: .remote(label: "S1")
        )
        _ = await continueWithDraft.waitUntilIdle(timeout: .seconds(2))
        await continueWithDraft.handle(
            .progress(sid: 0, committed: "We ship on Friday,", tentative: "", segmentID: 0, startSeconds: 0, endSeconds: 2.5),
            defaultSpeaker: .remote(label: "S1")
        )
        _ = await continueWithDraft.waitUntilIdle(timeout: .seconds(2))

        let midLLM3 = await llm3.calls
        let midSnap3 = await continueWithDraft.snapshot()
        XCTAssertEqual(midLLM3.count, 2, ".continue with draftTranslator must still run mid-sentence LLM commits")
        XCTAssertEqual(midSnap3.sentences[0].zhCommitted, "我们周五")

        await continueWithDraft.handle(
            .final(sid: 0, text: "We ship on Friday, everyone.", segmentID: 0, startSeconds: 0, endSeconds: 3.5),
            defaultSpeaker: .remote(label: "S1")
        )
        _ = await continueWithDraft.waitUntilIdle(timeout: .seconds(2))
        let finalLLM3 = await llm3.calls
        let finalSnap3 = await continueWithDraft.snapshot()
        XCTAssertEqual(finalLLM3.last?.partial, false)
        XCTAssertEqual(finalLLM3.last?.prefix, "我们周五", ".continue final must preserve locked prefix")
        XCTAssertEqual(finalSnap3.sentences[0].zhCommitted, "我们周五完成。")
    }

    func testAdaptivePreviewCadenceDefaultsAndReducesLongUtteranceDecodes() async {
        // Verify production defaults for VadChunkedConfig & EngineSettings (Normal vs Power Saving).
        let defaultCfg = VadChunkedConfig()
        XCTAssertEqual(defaultCfg.decodeIntervalSeconds, 0.75, accuracy: 0.001)
        XCTAssertTrue(defaultCfg.adaptiveInterval)
        XCTAssertEqual(defaultCfg.adaptiveIntervalDivisor, 6)

        let defaults = Phase2Fixture.defaults(self)
        let settings = EngineSettings(defaults: defaults)
        XCTAssertEqual(settings.asrDecodeIntervalSeconds, 0.75, accuracy: 0.001)
        let normalVad = settings.vadChunkedConfig
        XCTAssertEqual(normalVad.decodeIntervalSeconds, 0.75, accuracy: 0.001)
        XCTAssertTrue(normalVad.adaptiveInterval)
        XCTAssertEqual(normalVad.adaptiveIntervalDivisor, 6)

        settings.powerSavingMode = true
        let powerVad = settings.vadChunkedConfig
        XCTAssertEqual(powerVad.decodeIntervalSeconds, 1.5, accuracy: 0.001)
        XCTAssertTrue(powerVad.adaptiveInterval)
        XCTAssertEqual(powerVad.adaptiveIntervalDivisor, 5)

        // Compare preview decode count across a 15-second continuous utterance:
        // Fixed 0.5s (~29 decodes) vs Default adaptive 0.75s / (len/6) (<= 14 decodes, >50% reduction)
        // vs Power Saving adaptive 1.5s / (len/5) (<= 9 decodes).
        actor AlwaysSpeakingVAD: VADEngine {
            nonisolated let windowSize = 512
            func processFrame(_ window: [Float]) async -> Bool { true }
        }
        actor PreviewCounterASR: StreamingASRBackend {
            nonisolated let upgradesSegmentOnFinal = true
            private(set) var previewSampleCounts: [Int] = []
            func transcribePreview(samples: [Float]) async -> String {
                previewSampleCounts.append(samples.count)
                return "Continuous speech preview words"
            }
            func transcribeFinal(samples: [Float], durationSeconds: Double) async -> String {
                "Continuous speech final."
            }
        }

        let fifteenSeconds = [Float](repeating: 0.15, count: 15 * 16_000)

        var fixedCfg = VadChunkedConfig()
        fixedCfg.decodeIntervalSeconds = 0.5
        fixedCfg.adaptiveInterval = false
        fixedCfg.agcEnabled = false
        fixedCfg.smartTurnEnabled = false
        fixedCfg.prerollSeconds = 0.0
        let fixedASR = PreviewCounterASR()
        let fixedChunked = VadChunkedASR(vad: AlwaysSpeakingVAD(), recognizer: fixedASR, config: fixedCfg)
        _ = await fixedChunked.accept(samples: fifteenSeconds)
        let fixedCounts = await fixedASR.previewSampleCounts

        var adaptiveCfg = VadChunkedConfig()
        adaptiveCfg.agcEnabled = false
        adaptiveCfg.smartTurnEnabled = false
        adaptiveCfg.prerollSeconds = 0.0
        let adaptiveASR = PreviewCounterASR()
        let adaptiveChunked = VadChunkedASR(vad: AlwaysSpeakingVAD(), recognizer: adaptiveASR, config: adaptiveCfg)
        _ = await adaptiveChunked.accept(samples: fifteenSeconds)
        let adaptiveCounts = await adaptiveASR.previewSampleCounts

        var powerCfg = powerVad
        powerCfg.agcEnabled = false
        powerCfg.smartTurnEnabled = false
        powerCfg.prerollSeconds = 0.0
        let powerASR = PreviewCounterASR()
        let powerChunked = VadChunkedASR(vad: AlwaysSpeakingVAD(), recognizer: powerASR, config: powerCfg)
        _ = await powerChunked.accept(samples: fifteenSeconds)
        let powerCounts = await powerASR.previewSampleCounts

        XCTAssertGreaterThanOrEqual(fixedCounts.count, 25)
        XCTAssertLessThanOrEqual(adaptiveCounts.count, 14,
                                 "Default adaptive 0.75s / (len/6) should sharply reduce 15s preview decodes (got \(adaptiveCounts.count))")
        XCTAssertLessThan(Double(adaptiveCounts.reduce(0, +)), Double(fixedCounts.reduce(0, +)) * 0.45,
                          "Adaptive cadence should cut total 15s audio-sample decode work by >55%")
        XCTAssertLessThanOrEqual(adaptiveCounts.first ?? Int.max, 18_000,
                                 "First preview must remain snappy (~0.75s-1.0s after onset)")
        XCTAssertLessThan(powerCounts.count, adaptiveCounts.count,
                          "Power Saving 1.5s / (len/5) must decode even less frequently than Normal mode")
    }
}

private actor StatusGate {
    private var tripped = false
    func trip() -> Bool {
        guard !tripped else { return false }
        tripped = true
        return true
    }
}
