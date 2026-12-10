import AppKit
import CFNetwork
import os
import SwiftData
import SwiftUI
import XCTest
@testable import SameWave

private final class MockDownloadURLProtocol: URLProtocol {
    struct MockResponse: Sendable {
        let statusCode: Int
        let headers: [String: String]
        let chunks: [Data]
        let delayPerChunkSeconds: TimeInterval
        let terminalError: URLError.Code?

        init(
            statusCode: Int,
            headers: [String: String] = [:],
            chunks: [Data] = [],
            delayPerChunkSeconds: TimeInterval = 0,
            terminalError: URLError.Code? = nil
        ) {
            self.statusCode = statusCode
            self.headers = headers
            self.chunks = chunks
            self.delayPerChunkSeconds = delayPerChunkSeconds
            self.terminalError = terminalError
        }
    }

    private static let handlerLock = OSAllocatedUnfairLock<(@Sendable (URLRequest) -> MockResponse)?>(initialState: nil)

    static func setHandler(_ handler: (@Sendable (URLRequest) -> MockResponse)?) {
        handlerLock.withLock { $0 = handler }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    private var pendingChunks: [Data] = []
    private var chunkDelaySeconds: TimeInterval = 0
    private var terminalError: URLError.Code?
    private var isStopped = false

    override func startLoading() {
        guard let handler = Self.handlerLock.withLock({ $0 }),
              let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let spec = handler(request)
        if spec.statusCode == 0, let errorCode = spec.terminalError {
            client?.urlProtocol(self, didFailWithError: URLError(errorCode))
            return
        }
        let response = HTTPURLResponse(
            url: url,
            statusCode: spec.statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: spec.headers
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if spec.delayPerChunkSeconds <= 0 {
            for chunk in spec.chunks {
                client?.urlProtocol(self, didLoad: chunk)
            }
            if let errorCode = spec.terminalError {
                client?.urlProtocol(self, didFailWithError: URLError(errorCode))
            } else {
                client?.urlProtocolDidFinishLoading(self)
            }
        } else {
            pendingChunks = spec.chunks
            chunkDelaySeconds = spec.delayPerChunkSeconds
            terminalError = spec.terminalError
            perform(#selector(deliverNextChunk), with: nil, afterDelay: chunkDelaySeconds)
        }
    }

    @objc private func deliverNextChunk() {
        guard !isStopped else { return }
        if !pendingChunks.isEmpty {
            let chunk = pendingChunks.removeFirst()
            client?.urlProtocol(self, didLoad: chunk)
            if !pendingChunks.isEmpty {
                perform(#selector(deliverNextChunk), with: nil, afterDelay: chunkDelaySeconds)
                return
            }
        }
        if let errorCode = terminalError {
            client?.urlProtocol(self, didFailWithError: URLError(errorCode))
        } else {
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {
        isStopped = true
        pendingChunks.removeAll()
        NSObject.cancelPreviousPerformRequests(withTarget: self)
    }
}

// MARK: - Deterministic Fakes

@MainActor
private final class SwitchSystemCapture: SystemAudioCapturing {
    var isRunning = false
    var failsToStart = false
    func start() async throws {
        if failsToStart { throw URLError(.noPermissionsToReadFile) }
        isRunning = true
    }
    func stop() async { isRunning = false }
}

@MainActor
private final class SwitchMicrophoneCapture: MicrophoneCapturing {
    var onAudio: (@Sendable ([Float], Double) -> Void)?
    var onError: (@Sendable (Error) -> Void)?
    var isRunning = false
    var failsToStart = false
    var startGate: (() async -> Void)?
    func start(deviceUID: String) async throws {
        await startGate?()
        if failsToStart { throw URLError(.noPermissionsToReadFile) }
        isRunning = true
    }
    func stop() { isRunning = false }
    func switchDevice(uid: String) throws {}
}

@MainActor
private final class SourceSwitchGate {
    private var entered = false
    private var enteredContinuation: CheckedContinuation<Void, Never>?
    private var releaseContinuation: CheckedContinuation<Void, Never>?
    func enter() async {
        entered = true
        enteredContinuation?.resume()
        enteredContinuation = nil
        await withCheckedContinuation { releaseContinuation = $0 }
    }
    func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { enteredContinuation = $0 }
    }
    func release() {
        releaseContinuation?.resume()
        releaseContinuation = nil
    }
}

private actor FakeVADEngine: VADEngine {
    nonisolated let windowSize: Int
    nonisolated let minSilenceSeconds: Double
    private var speakingWindows: [Bool]
    private var cursor = 0
    private var activeSpeech: [Float] = []
    private var completedSegments: [[Float]] = []
    private var wasSpeaking = false

    init(windowSize: Int = 512, minSilenceSeconds: Double = 0.4, speakingWindows: [Bool]) {
        self.windowSize = windowSize
        self.minSilenceSeconds = minSilenceSeconds
        self.speakingWindows = speakingWindows
    }

    func acceptWaveform(_ window: [Float]) async {
        let speaking = cursor < speakingWindows.count ? speakingWindows[cursor] : false
        cursor += 1
        if speaking {
            activeSpeech.append(contentsOf: window)
            wasSpeaking = true
        } else if wasSpeaking {
            completedSegments.append(activeSpeech)
            activeSpeech.removeAll()
            wasSpeaking = false
        }
    }

    func isSpeech() async -> Bool { wasSpeaking }

    func popSegments() async -> [[Float]] {
        let out = completedSegments
        completedSegments.removeAll()
        return out
    }

    func flush() async {
        if wasSpeaking && !activeSpeech.isEmpty {
            completedSegments.append(activeSpeech)
            activeSpeech.removeAll()
            wasSpeaking = false
        }
    }

    func reset() async {
        activeSpeech.removeAll()
        completedSegments.removeAll()
        wasSpeaking = false
    }
}

private actor ScriptedRecognizer: OfflineASRRecognizer {
    private let outputs: [String]
    private var index = 0
    private(set) var callCount = 0

    init(outputs: [String]) {
        self.outputs = outputs
    }

    func transcribe(samples: [Float]) async -> String {
        callCount += 1
        guard !outputs.isEmpty else { return "" }
        let value = outputs[min(index, outputs.count - 1)]
        index += 1
        return value
    }
}

private actor FakeEmbedder: SpeakerEmbedderProtocol {
    private let provider: @Sendable ([Float]) -> [Float]

    init(_ provider: @escaping @Sendable ([Float]) -> [Float]) {
        self.provider = provider
    }

    func embed(samples: [Float]) async -> [Float] {
        provider(samples)
    }
}

private actor FakeDraftTranslator: DraftTranslatorProtocol {
    private(set) var calls: [String] = []
    private let map: @Sendable (String) -> String

    init(_ map: @escaping @Sendable (String) -> String) {
        self.map = map
    }

    func translate(_ text: String) async throws -> String {
        calls.append(text)
        return map(text)
    }
}

private actor FakeIncrementalTranslator: IncrementalTranslatorProtocol {
    struct Call: Equatable, Sendable {
        let source: String
        let prefix: String
        let partial: Bool
        let contextCount: Int
    }

    private(set) var calls: [Call] = []
    private let handler: @Sendable (String, String, [TranslationContextPair], Bool) -> String

    init(_ handler: @escaping @Sendable (String, String, [TranslationContextPair], Bool) -> String) {
        self.handler = handler
    }

    func translate(_ text: String, context: [TranslationContextPair]) async throws -> String {
        calls.append(Call(source: text, prefix: "", partial: false, contextCount: context.count))
        return handler(text, "", context, false)
    }

    func continueTranslation(
        source: String,
        targetPrefix: String,
        context: [TranslationContextPair],
        partial: Bool
    ) async throws -> String {
        calls.append(Call(source: source, prefix: targetPrefix, partial: partial, contextCount: context.count))
        return handler(source, targetPrefix, context, partial)
    }
}

private actor CapturingCompletionBackend: CompletionBackendProtocol {
    let replies: [String]
    private(set) var lastPrompt = ""
    private(set) var lastStop: [String] = []
    private(set) var tokenLimits: [Int] = []

    init(reply: String) {
        self.replies = [reply]
    }

    init(replies: [String]) {
        self.replies = replies
    }

    func complete(prompt: String, maxTokens: Int, stop: [String]) async throws -> String {
        lastPrompt = prompt
        lastStop = stop
        let reply = replies[min(tokenLimits.count, replies.count - 1)]
        tokenLimits.append(maxTokens)
        return reply
    }
}

// MARK: - Tests

@MainActor
final class FiveModelPipelineTests: XCTestCase {
    func testSilenceDefaultDoesNotPersistUntilChangedAndKeepsUserOverride() {
        let defaults = Phase2Fixture.defaults(self)
        let key = "engine.asrMinSilenceSeconds"
        let settings = EngineSettings(defaults: defaults)
        XCTAssertEqual(settings.asrMinSilenceSeconds, 0.65)
        XCTAssertEqual(VadChunkedConfig.defaultMinSilenceSeconds, 0.65)
        XCTAssertNil(defaults.object(forKey: key))
        settings.asrMinSilenceSeconds = 0.4
        XCTAssertEqual(EngineSettings(defaults: defaults).asrMinSilenceSeconds, 0.4)
    }

    func testPureFillersBypassQwenAndShortFragmentsSuppressContextAndLimitTokens() async throws {
        let context = [TranslationContextPair(
            english: "We will use the solution after the review.",
            chinese: "所以这就是解决方案。之后我们将利用这一点来完成整个流程。"
        )]
        let backend = CapturingCompletionBackend(reply: "我")
        let translator = QwenIncrementalTranslator(backend: backend)
        for filler in ["Um", "Uh", "Uh-huh.", "Hmm", "Hm", "Mhm", "Mm", "Mm-hmm.", "Ah", "Er", "Erm", "Oh", "So uh", "Um so", "Uh yeah"] {
            let result = try await translator.translate(filler, context: context)
            XCTAssertLessThanOrEqual(result.count, 1)
            XCTAssertTrue(TranscriptText.containsChinese(result))
        }
        let fillerLimits = await backend.tokenLimits
        XCTAssertTrue(fillerLimits.isEmpty, "Pure fillers must not touch the model")
        for fragment in ["I", "The", "A", "And", "But", "Or", "So", "We", "Then", "Like", "It", "To", "Of", "My explain.", "Ship now", "Don't overcomplicate", "state-of-the-art"] {
            _ = try await translator.translate(fragment, context: context)
            let prompt = await backend.lastPrompt
            let limits = await backend.tokenLimits
            XCTAssertFalse(prompt.contains("Previous context"), fragment)
            XCTAssertFalse(prompt.contains(context[0].chinese), fragment)
            XCTAssertLessThanOrEqual(try XCTUnwrap(limits.last), 20, fragment)
        }
        let continued = try await translator.continueTranslation(
            source: "Um", targetPrefix: "已确认", context: context, partial: false
        )
        XCTAssertEqual(continued, "已确认")
    }

    func testShortContextEchoRetriesWithoutContextAndRejectsRepeatedEcho() async throws {
        let previous = "这是之前已经翻译过的完整中文句子。"
        let context = [TranslationContextPair(english: "The complete previous sentence.", chinese: previous)]
        let backend = CapturingCompletionBackend(replies: [previous, "请解释一下"])
        let translator = QwenIncrementalTranslator(backend: backend)
        let result = try await translator.translate("Please explain this.", context: context)
        XCTAssertEqual(result, "请解释一下")
        let retryPrompt = await backend.lastPrompt
        let limits = await backend.tokenLimits
        XCTAssertFalse(retryPrompt.contains("Previous context"))
        XCTAssertEqual(limits, [160, 30])
        let failing = QwenIncrementalTranslator(backend: CapturingCompletionBackend(reply: previous))
        do {
            _ = try await failing.translate("I", context: context)
            XCTFail("Repeated hallucinations must fail instead of entering captions")
        } catch {
            XCTAssertTrue(error is QwenTranslatorError)
        }
    }

    func testExactMeetingFragmentContextsNeverReachShortSourceCompletion() async throws {
        for replay in RealFiveModelSmokeTests.fragmentReplays {
            let backend = CapturingCompletionBackend(reply: "我")
            let translator = QwenIncrementalTranslator(backend: backend)
            let output = try await translator.translate(replay.source, context: replay.context)
            let prompt = await backend.lastPrompt
            let limits = await backend.tokenLimits
            XCTAssertFalse(prompt.contains("Previous context"), "Audit index \(replay.index)")
            XCTAssertFalse(SpokenFragment.repeatsContext(output, context: replay.context))
            XCTAssertLessThanOrEqual(output.count, 2)
            if replay.source == "Um" {
                XCTAssertTrue(limits.isEmpty)
            } else {
                XCTAssertLessThanOrEqual(try XCTUnwrap(limits.last), 20)
            }
        }
    }

    func testProtectedASCIIBoundariesKeepSpacesWithoutSplittingWordsOrLockedPrefix() throws {
        XCTAssertEqual(
            QwenIncrementalTranslator.cleanContinuation(
                targetPrefix: "", generated: "Uh「Xinyi」「Jessica Zhang」", stripGlossaryBrackets: true
            ), "Uh Xinyi Jessica Zhang"
        )
        for generated in ["「CT」「ODB」", "[CT][ODB]"] {
            XCTAssertEqual(QwenIncrementalTranslator.cleanContinuation(
                targetPrefix: "", generated: generated, stripGlossaryBrackets: true
            ), "CT ODB")
        }
        XCTAssertEqual(QwenIncrementalTranslator.cleanContinuation(
            targetPrefix: "File", generated: "Item「CT」「ODB」", stripGlossaryBrackets: true
        ), "FileItem CT ODB")
        let names = try XCTUnwrap(OpusMTTranslator.maskGlossaryTerms(
            in: "Uh Xinyi Jessica Zhang", normalizedVocabulary: ["Xinyi", "Jessica Zhang"]
        ))
        XCTAssertEqual(OpusMTTranslator.restoreGlossaryTerms(
            in: "UhQX0QX1", placeholders: names.placeholders
        ), "Uh Xinyi Jessica Zhang")
        XCTAssertEqual(OpusMTTranslator.restoreGlossaryTerms(
            in: "QX0QX1", placeholders: [(token: "QX0", term: "CT"), (token: "QX1", term: "ODB")]
        ), "CT ODB")
        XCTAssertEqual(OpusMTTranslator.restoreGlossaryTerms(
            in: "检查QX0。", placeholders: [(token: "QX0", term: "FileItem")]
        ), "检查FileItem。")
    }

    func testSchedulerExcludesRestoredAndNewFillersFromContextAndSuppressesShortContext() async {
        let llm = FakeIncrementalTranslator { _, _, _, _ in "新的有效译文。" }
        let scheduler = TranslationScheduler(draft: nil, llm: llm, publishInterval: .zero)
        var good = Section(id: 0, speaker: .remote)
        good.committedSource = ["This is substantive prior speech."]
        good.targetText = "之前的有效语音。"
        good.translationState = .done
        var filler = Section(id: 1, speaker: .remote)
        filler.committedSource = ["Um"]
        filler.targetText = "以前的错误重复内容。"
        filler.translationState = .done
        await scheduler.seedRestored([good, filler])
        await scheduler.handle(
            .final(sid: 2, text: "Uh", segmentID: 2, startSeconds: 2, endSeconds: 3), defaultSpeaker: .remote
        )
        _ = await scheduler.waitUntilIdle(timeout: .seconds(2))
        let fillerCalls = await llm.calls
        XCTAssertTrue(fillerCalls.isEmpty)
        let snapshot = await scheduler.snapshot()
        XCTAssertEqual(snapshot.sentences.first { $0.sid == 2 }?.zhCommitted, "呃")
        await scheduler.handle(
            .final(sid: 3, text: "Please explain the complete solution.", segmentID: 3, startSeconds: 3, endSeconds: 4),
            defaultSpeaker: .remote
        )
        _ = await scheduler.waitUntilIdle(timeout: .seconds(2))
        let longCalls = await llm.calls
        XCTAssertEqual(longCalls.last?.contextCount, 1)
        await scheduler.handle(
            .final(sid: 4, text: "My explain.", segmentID: 4, startSeconds: 4, endSeconds: 5), defaultSpeaker: .remote
        )
        _ = await scheduler.waitUntilIdle(timeout: .seconds(2))
        let shortCalls = await llm.calls
        XCTAssertEqual(shortCalls.last?.contextCount, 0)
    }

    // MARK: - LocalAgreement & HypothesisStabilizer

    func testLocalAgreementIsAppendOnlyAndNeverRevokes() {
        var la = LocalAgreement<Character, Character>(agreementN: 2)
        XCTAssertEqual(la.update(Array("我们周五")), [])
        XCTAssertEqual(la.update(Array("我们周五发布")), Array("我们周五"))
        XCTAssertEqual(String(la.committed), "我们周五")
        // Diverging earlier characters cannot revoke committed prefix.
        XCTAssertEqual(la.update(Array("他们周一发布")), [])
        XCTAssertEqual(String(la.committed), "我们周五")
        XCTAssertEqual(la.update(Array("我们周五发布新版本")), [])
        XCTAssertEqual(la.update(Array("我们周五发布新版本。")), Array("发布新版本"))
        XCTAssertEqual(String(la.committed), "我们周五发布新版本")
    }

    func testHypothesisStabilizerHoldsBackTrailingWordAndHandlesRevisions() {
        var stabilizer = HypothesisStabilizer(agreementN: 2)
        // Before minCommitSeconds, allowCommit == false keeps everything tentative.
        let early = stabilizer.update("Hello Phoebe.", allowCommit: false)
        XCTAssertEqual(early?.committed, "")
        XCTAssertEqual(early?.tentative, "Hello Phoebe.")

        // Once allowed, agreed prefix commits EXCEPT the trailing final word ("Phoebe.").
        let second = stabilizer.update("Hello Phoebe.", allowCommit: true)
        XCTAssertEqual(second?.committed, "Hello")
        XCTAssertEqual(second?.tentative, "Phoebe.")

        // When next words arrive, "Phoebe" commits cleanly WITHOUT the premature period from earlier.
        let third = stabilizer.update("Hello Phoebe how are", allowCommit: true)
        XCTAssertEqual(third?.committed, "Hello Phoebe")
        XCTAssertEqual(third?.tentative, "how are")
        let fourth = stabilizer.update("Hello Phoebe how are you", allowCommit: true)
        XCTAssertEqual(fourth?.committed, "Hello Phoebe how are")
        XCTAssertEqual(fourth?.tentative, "you")

        // Finalize retains committed prefix and appends aligned tail.
        let final = stabilizer.finalize("Hello Phoebe, how are you doing?")
        XCTAssertTrue(final.hasPrefix("Hello Phoebe how"))
        XCTAssertTrue(final.contains("doing?"))
    }

    func testAudioResamplerConverts48kHzTo16kHzContinuously() {
        var resampler = AudioResampler()
        let chunkA = [Float](repeating: 0.5, count: 4800) // 100 ms @ 48 kHz -> ~1600 samples @ 16 kHz
        let chunkB = [Float](repeating: -0.25, count: 4800)
        let outA = resampler.resample(chunkA, from: 48_000)
        let outB = resampler.resample(chunkB, from: 48_000)
        XCTAssertEqual(outA.count + outB.count, 3200, accuracy: 2)
        XCTAssertEqual(outA.first ?? 0, 0.5, accuracy: 0.01)
        XCTAssertEqual(outB.last ?? 0, -0.25, accuracy: 0.01)
    }

    // MARK: - VadChunkedASR

    func testVadChunkedASREmitsPartialsAndFinalWithExactSilenceAdjustedTimestamps() async {
        // 4 silence windows + 40 speech windows (~1.28s) + 1 silence window
        let pattern = Array(repeating: false, count: 4)
            + Array(repeating: true, count: 40)
            + [false]
        let vad = FakeVADEngine(windowSize: 512, minSilenceSeconds: 0.4, speakingWindows: pattern)
        let recognizer = ScriptedRecognizer(outputs: [
            "Welcome everyone",
            "Welcome everyone to",
            "Welcome everyone to the review.",
        ])
        let config = VadChunkedConfig(
            decodeIntervalSeconds: 0.5,
            maxSegmentSeconds: 20.0,
            agreementN: 2,
            prerollSeconds: 0.4,
            minCommitSeconds: 1.0,
            adaptiveInterval: false
        )
        let asr = VadChunkedASR(
            vad: vad,
            recognizer: recognizer,
            config: config,
            clockOriginOffsetSeconds: 10.0
        )

        let totalSamples = [Float](repeating: 0.1, count: pattern.count * 512)
        let updates = await asr.accept(samples: totalSamples)
        XCTAssertFalse(updates.isEmpty)
        let finalUpdate = updates.last
        XCTAssertEqual(finalUpdate?.isFinal, true)
        XCTAssertEqual(finalUpdate?.segmentID, 0)
        XCTAssertEqual(finalUpdate?.committed, "Welcome everyone to the review.")
        // Speech started at window 4 -> 4 * 512 / 16000 = 0.128s + 10.0s origin = 10.128s.
        XCTAssertEqual(finalUpdate?.startSeconds ?? 0, 10.128, accuracy: 0.01)
        // Processed 45 * 512 / 16000 = 1.44s + 10.0s - 0.4s silence = 11.04s.
        XCTAssertEqual(finalUpdate?.endSeconds ?? 0, 11.04, accuracy: 0.01)
    }

    // MARK: - SentenceTracker

    func testSentenceTrackerClosesOnPunctuationAndMaxWordsClauseBoundary() {
        let allocator = SentenceIDAllocator(startingAt: 10)
        var tracker = SentenceTracker(maxWords: 6, allocator: allocator)

        // Period on trailing committed word waits until another committed word follows (not final yet).
        let e1 = tracker.update(ASRUpdate(
            segmentID: 0, committed: "Hello world.", tentative: "Next",
            isFinal: false, samples: nil, startSeconds: 0, endSeconds: 1
        ))
        XCTAssertEqual(e1.count, 1)
        if case .progress(let sid, let c, let t, _, _, _) = e1[0] {
            XCTAssertEqual(sid, 10)
            XCTAssertEqual(c, "Hello world.")
            XCTAssertEqual(t, "Next")
        } else {
            XCTFail("Expected progress event")
        }

        // Next committed word arrives -> sentence 10 closes, sentence 11 opens.
        let e2 = tracker.update(ASRUpdate(
            segmentID: 0, committed: "Hello world. Next", tentative: "topic",
            isFinal: false, samples: nil, startSeconds: 0, endSeconds: 2
        ))
        XCTAssertEqual(e2.count, 2)
        if case .final(let sid, let text, _, _, _) = e2[0] {
            XCTAssertEqual(sid, 10)
            XCTAssertEqual(text, "Hello world.")
        } else {
            XCTFail("Expected final for sid 10")
        }
        if case .progress(let sid, let c, _, _, _, _) = e2[1] {
            XCTAssertEqual(sid, 11)
            XCTAssertEqual(c, "Next")
        } else {
            XCTFail("Expected progress for sid 11")
        }

        // Exceeding maxWords=6 cuts cleanly at comma boundary.
        let e3 = tracker.update(ASRUpdate(
            segmentID: 1,
            committed: "One two three, four five six seven",
            tentative: "",
            isFinal: true,
            samples: nil,
            startSeconds: 3,
            endSeconds: 5
        ))
        XCTAssertEqual(e3.count, 2)
        if case .final(_, let firstText, _, _, _) = e3[0],
           case .final(_, let secondText, _, _, _) = e3[1] {
            XCTAssertEqual(firstText, "One two three,")
            XCTAssertEqual(secondText, "four five six seven")
        } else {
            XCTFail("Expected clean clause split at maxWords")
        }
    }

    // MARK: - SpeakerTracker & SpeakerDiarizer

    func testSpeakerTrackerConfirmsSpeakersAndRespectsMaxSpeakers() {
        var config = SpeakerTrackerConfig()
        config.confirmSeconds = 4.0
        config.maxSpeakers = 2
        var tracker = SpeakerTracker(config: config)

        let voiceA: [Float] = [1, 0, 0, 0]
        let voiceB: [Float] = [0, 1, 0, 0]
        let voiceC: [Float] = [0, 0, 1, 0]

        // First 2.5s of voice A creates candidate (unconfirmed < 4.0s).
        let a1 = tracker.assign(embedding: voiceA, durationSeconds: 2.5)
        XCTAssertNil(a1.label)
        XCTAssertTrue(a1.isNew)

        // Second 2.5s confirms S1.
        let a2 = tracker.assign(embedding: voiceA, durationSeconds: 2.5)
        XCTAssertEqual(a2.label, "S1")
        XCTAssertEqual(tracker.takeConfirmed(), [0])

        // 4.5s of voice B confirms S2 immediately.
        let b1 = tracker.assign(embedding: voiceB, durationSeconds: 4.5)
        XCTAssertEqual(b1.label, "S2")

        // Cap of maxSpeakers = 2 prevents creating S3.
        let c1 = tracker.assign(embedding: voiceC, durationSeconds: 4.5)
        XCTAssertFalse(c1.isNew)
        XCTAssertEqual(tracker.confirmedCount, 2)
    }

    func testSpeakerDiarizerDetectsMidSegmentVoiceTurn() async {
        // First half positive samples -> voice A; second half negative samples -> voice B.
        let embedder = FakeEmbedder { samples in
            let mean = samples.reduce(0, +) / Float(max(1, samples.count))
            return mean >= 0 ? [1, 0, 0, 0] : [0, 1, 0, 0]
        }
        var config = SpeakerTrackerConfig()
        config.confirmSeconds = 2.0
        let diarizer = SpeakerDiarizer(embedder: embedder, config: config)

        let segSamples = [Float](repeating: 0.5, count: 48_000) + [Float](repeating: -0.5, count: 48_000)
        let updates = await diarizer.labelSegment(segmentID: 0, samples: segSamples)
        XCTAssertEqual(updates.count, 1)
        XCTAssertEqual(updates[0].spans.count, 2)
        XCTAssertEqual(updates[0].spans[0].label, "S1")
        XCTAssertEqual(updates[0].spans[1].label, "S2")
    }

    // MARK: - 3-Stage TranslationScheduler & Non-Shrinking Rule

    func testSubtitleSentenceChinesePartsEnforcesNonShrinkingRule() {
        var sentence = SubtitleSentence(
            sid: 0, speaker: .remote, segmentID: 0,
            startSeconds: 0, endSeconds: 1, startedAt: .now
        )
        // Draft shown when zhCommitted is empty.
        sentence.zhDraft = "这是草稿译文"
        sentence.zhPending = "这是"
        XCTAssertEqual(sentence.chineseParts().stable, "")
        XCTAssertEqual(sentence.chineseParts().unstable, "这是草稿译文")

        // Once zhCommitted becomes non-empty, draft is hidden and zhCommitted + zhPending are shown.
        sentence.zhCommitted = "这是确认的"
        sentence.zhPending = "译文"
        XCTAssertEqual(sentence.chineseParts().stable, "这是确认的")
        XCTAssertEqual(sentence.chineseParts().unstable, "译文")

        // Final translation displays only stable zhCommitted.
        sentence.translated = true
        sentence.zhCommitted = "这是最终译文。"
        XCTAssertEqual(sentence.chineseParts().stable, "这是最终译文。")
        XCTAssertEqual(sentence.chineseParts().unstable, "")
    }

    func testTranslationSchedulerThreeStagesAndSkipHiddenDrafts() async {
        let draft = FakeDraftTranslator { src in "草稿:\(src)" }
        let llm = FakeIncrementalTranslator { src, prefix, _, partial in
            if !partial {
                return prefix.isEmpty ? "最终:\(src)" : "\(prefix)完成。"
            }
            if src.contains("Friday") {
                return "我们周五发布新版本"
            }
            return "我们周五"
        }

        let scheduler = TranslationScheduler(
            draft: draft,
            llm: llm,
            config: TranslationSchedulerConfig(
                commitMinNewWords: 3,
                commitOnClause: true,
                commitAgreementN: 2,
                finalMode: .continue,
                contextSentences: 3,
                skipHiddenDrafts: true
            ),
            translateEnabled: true,
            publishInterval: .zero
        )

        // Progress 1: 2 words -> triggers draft only (< 3 words).
        await scheduler.handle(
            .progress(sid: 0, committed: "We ship", tentative: "soon", segmentID: 0, startSeconds: 0, endSeconds: 1),
            defaultSpeaker: .remote(label: "S1")
        )
        _ = await scheduler.waitUntilIdle(timeout: .seconds(2))
        var snap = await scheduler.snapshot()
        XCTAssertEqual(snap.sentences[0].zhDraft, "草稿:We ship soon")

        // Progress 2 (3 words) + Progress 3 (comma clause boundary) -> 2 LLM calls agree on "我们周五" -> commits!
        await scheduler.handle(
            .progress(sid: 0, committed: "We ship on", tentative: "", segmentID: 0, startSeconds: 0, endSeconds: 1.5),
            defaultSpeaker: .remote(label: "S1")
        )
        _ = await scheduler.waitUntilIdle(timeout: .seconds(2))

        await scheduler.handle(
            .progress(sid: 0, committed: "We ship on Friday,", tentative: "everyone", segmentID: 0, startSeconds: 0, endSeconds: 2.0),
            defaultSpeaker: .remote(label: "S1")
        )
        _ = await scheduler.waitUntilIdle(timeout: .seconds(2))
        snap = await scheduler.snapshot()
        XCTAssertEqual(snap.sentences[0].zhCommitted, "我们周五")
        let draftCallsBeforeSkip = await draft.calls.count

        // Further progress after zhCommitted is non-empty skips Opus-MT drafts!
        await scheduler.handle(
            .progress(sid: 0, committed: "We ship on Friday, please", tentative: "check", segmentID: 0, startSeconds: 0, endSeconds: 2.5),
            defaultSpeaker: .remote(label: "S1")
        )
        _ = await scheduler.waitUntilIdle(timeout: .seconds(2))
        let draftCallsAfterSkip = await draft.calls.count
        XCTAssertEqual(draftCallsAfterSkip, draftCallsBeforeSkip)

        // Final event locks prefix and completes the sentence.
        await scheduler.handle(
            .final(sid: 0, text: "We ship on Friday, please check.", segmentID: 0, startSeconds: 0, endSeconds: 3.0),
            defaultSpeaker: .remote(label: "S1")
        )
        _ = await scheduler.waitUntilIdle(timeout: .seconds(2))
        snap = await scheduler.snapshot()
        XCTAssertEqual(snap.sentences[0].translated, true)
        XCTAssertEqual(snap.sentences[0].zhCommitted, "我们周五完成。")

        let llmCalls = await llm.calls
        XCTAssertEqual(llmCalls.last?.prefix, "我们周五")
        XCTAssertEqual(llmCalls.last?.partial, false)
    }

    func testEnglishOnlyModeSkipsAllTranslators() async {
        let draft = FakeDraftTranslator { _ in "unexpected" }
        let llm = FakeIncrementalTranslator { _, _, _, _ in "unexpected" }
        let scheduler = TranslationScheduler(
            draft: draft,
            llm: llm,
            translateEnabled: false,
            publishInterval: .zero
        )
        await scheduler.handle(
            .final(sid: 0, text: "English only caption.", segmentID: 0, startSeconds: 0, endSeconds: 1),
            defaultSpeaker: .mine
        )
        _ = await scheduler.waitUntilIdle(timeout: .seconds(2))
        let snap = await scheduler.snapshot()
        XCTAssertEqual(snap.sentences[0].translated, true)
        XCTAssertEqual(snap.sentences[0].zhCommitted, "")
        let draftCount = await draft.calls.count
        let llmCount = await llm.calls.count
        XCTAssertEqual(draftCount, 0)
        XCTAssertEqual(llmCount, 0)
    }

    func testRetroactiveMidSegmentSpeakerSpansAndUnassignedContinuationReGroupCleanly() async {
        let scheduler = TranslationScheduler(
            draft: nil,
            llm: nil,
            translateEnabled: false,
            publishInterval: .zero
        )
        let store = CaptionStore()
        let clock = MeetingCaptureClock(wallAnchor: Date(timeIntervalSince1970: 2_000))

        // Segment 0 has two sentences initially unassigned (nil).
        await scheduler.setSegmentTime(segmentID: 0, startSeconds: 0.0, endSeconds: 4.0)
        await scheduler.handle(
            .final(sid: 0, text: "First speaker introduces the plan.", segmentID: 0, startSeconds: 0.0, endSeconds: 2.0),
            defaultSpeaker: .remote,
            captureClock: clock
        )
        await scheduler.handle(
            .final(sid: 1, text: "Second speaker takes over mid-segment.", segmentID: 0, startSeconds: 0.0, endSeconds: 4.0),
            defaultSpeaker: .remote,
            captureClock: clock
        )

        // Segment 2 arrives immediately (< 1.2s) and is initially unassigned (nil).
        await scheduler.setSegmentTime(segmentID: 2, startSeconds: 4.4, endSeconds: 5.0)
        await scheduler.handle(
            .final(sid: 2, text: "I see.", segmentID: 2, startSeconds: 4.4, endSeconds: 5.0),
            defaultSpeaker: .remote,
            captureClock: clock
        )

        store.applyBoardSnapshot(await scheduler.snapshot())
        XCTAssertEqual(store.paragraphLayout.paragraphs.map(\.sectionIDs), [[0, 1, 2]])

        // TitaNet finalizes segment 0 with two mid-segment spans: first half S1, second half S2.
        await scheduler.setSegmentSpeakers(segmentID: 0, spans: [
            SpeakerSpan(start: 0.0, end: 0.48, id: 0, label: "S1", similarity: 0.9, isNew: true),
            SpeakerSpan(start: 0.48, end: 1.0, id: 1, label: "S2", similarity: 0.9, isNew: true),
        ])
        store.applyBoardSnapshot(await scheduler.snapshot())

        // Segment 0 splits into [S1] (sid 0) and [S2] (sid 1), AND short unassigned "I see." (sid 2) stays inside [S2]!
        XCTAssertEqual(store.paragraphLayout.paragraphs.map(\.sectionIDs), [[0], [1, 2]])
        XCTAssertEqual(store.paragraphLayout.paragraphs.map(\.speaker), [.remote(label: "S1"), .remote(label: "S2")])

        // When segment 2 is later labeled S2 (or stays nil), it remains one [S2] paragraph.
        await scheduler.setSegmentSpeakers(segmentID: 2, spans: [
            SpeakerSpan(start: 0.0, end: 1.0, id: 1, label: "S2", similarity: 0.85, isNew: false),
        ])
        store.applyBoardSnapshot(await scheduler.snapshot())
        XCTAssertEqual(store.paragraphLayout.paragraphs.map(\.sectionIDs), [[0], [1, 2]])
        XCTAssertEqual(store.paragraphLayout.paragraphs.map(\.speaker), [.remote(label: "S1"), .remote(label: "S2")])
    }

    // MARK: - Vocabulary Hotwords & Qwen Glossary Prompt Injection

    func testParakeetBPEVocabGenerationAndHotwordSanitization() {
        let sampleTokens = """
        <unk> 0
        ▁t 1
        ▁the 5
        <blk> 1024
        """
        let vocab = ParakeetBPEVocabGenerator.buildVocabContent(fromTokensContent: sampleTokens)
        XCTAssertTrue(vocab.contains("<unk> 0"))
        XCTAssertTrue(vocab.contains("▁t -1"))
        XCTAssertTrue(vocab.contains("▁the -5"))
        XCTAssertFalse(vocab.contains("<blk>"))

        let hotwords = ParakeetBPEVocabGenerator.formatHotwords([
            "M365 Copilot",
            "CI/CD",
            ":2.0 XPay",
            "m365 copilot", // duplicate ignored
            "   ",
        ])
        XCTAssertEqual(hotwords, "M365 Copilot\nCI CD\n2.0 XPay")
    }

    func testQwenPromptIncludesChatMLPreambleAssistantPrefillAndGlossary() async throws {
        let backend = CapturingCompletionBackend(reply: "正在测试 SameWave 和 Wallet。\nignored")
        let translator = QwenIncrementalTranslator(
            backend: backend,
            compact: false,
            vocabulary: ["SameWave", "Wallet", "Bestla", "UnusedTerm"]
        )
        let result = try await translator.continueTranslation(
            source: "We are testing SameWave, Bestla, and Wallet.",
            targetPrefix: "我们",
            context: [TranslationContextPair(english: "Hello.", chinese: "你好。")],
            partial: true
        )
        let capturedPrompt = await backend.lastPrompt
        let capturedStop = await backend.lastStop
        XCTAssertTrue(capturedPrompt.contains("<|im_start|>system\n"))
        XCTAssertTrue(capturedPrompt.contains("\u{300C}SameWave\u{300D}"))
        XCTAssertTrue(capturedPrompt.contains("\u{300C}Bestla\u{300D}"))
        XCTAssertTrue(capturedPrompt.contains("\u{300C}Wallet\u{300D}"))
        XCTAssertTrue(capturedPrompt.contains("IMPORTANT: Keep these exact English terms untranslated verbatim"))
        XCTAssertTrue(capturedPrompt.contains("SameWave, Bestla, Wallet"))
        XCTAssertFalse(capturedPrompt.contains("UnusedTerm"))
        XCTAssertTrue(capturedPrompt.contains("<think>\n\n</think>\n\n我们"))
        XCTAssertTrue(capturedStop.contains("\n"))
        XCTAssertEqual(result, "我们正在测试 SameWave 和 Wallet。")

        // Dynamic vocabulary updates take effect immediately in both default and Power Saving modes.
        translator.updateVocabulary(["Scorecard", "XPay"])
        _ = try await translator.translate("Check the Scorecard on X Pay.", context: [])
        let updatedPrompt = await backend.lastPrompt
        XCTAssertTrue(updatedPrompt.contains("\u{300C}Scorecard\u{300D}"))
        XCTAssertTrue(updatedPrompt.contains("\u{300C}XPay\u{300D}"))
        XCTAssertTrue(updatedPrompt.contains("Scorecard, XPay"))

        let compactTranslator = QwenIncrementalTranslator(
            backend: backend,
            compact: true,
            vocabulary: ["Scorecard", "XPay"]
        )
        _ = try await compactTranslator.translate("Check Scorecard on X Pay.", context: [])
        let compactPrompt = await backend.lastPrompt
        XCTAssertTrue(compactPrompt.contains("\u{300C}Scorecard\u{300D}"))
        XCTAssertTrue(compactPrompt.contains("\u{300C}XPay\u{300D}"))
        XCTAssertTrue(compactPrompt.contains("IMPORTANT: Keep these exact English terms untranslated verbatim"))

        // Bracket stripping removes echoed glossary brackets while keeping non-empty targetPrefix immutable.
        XCTAssertEqual(
            QwenIncrementalTranslator.cleanContinuation(
                targetPrefix: "我们",
                generated: "检查\u{300C}Wallet\u{300D}和\u{300C}Scorecard\u{300D}。",
                stripGlossaryBrackets: true
            ),
            "我们检查Wallet和Scorecard。"
        )

        // Empty prefix strips leading labels, outer quotes, and CRLF / LF / Unicode line breaks.
        XCTAssertEqual(
            QwenIncrementalTranslator.cleanContinuation(targetPrefix: "", generated: "  ZH: \"你好世界\"\nextra"),
            "你好世界"
        )
        XCTAssertEqual(
            QwenIncrementalTranslator.cleanContinuation(targetPrefix: "", generated: "\r\n你好世界\r\nextra"),
            "你好世界"
        )
        XCTAssertEqual(
            QwenIncrementalTranslator.cleanContinuation(targetPrefix: "你好", generated: "世界\r\nextra"),
            "你好世界"
        )
        XCTAssertEqual(
            QwenIncrementalTranslator.cleanContinuation(targetPrefix: "你好", generated: "\r\n世界"),
            "你好"
        )
    }

    func testGlossaryMatchingRejectsEverydayEnglishAndMatchesExactTermsAndNGrams() async {
        let everyday = "Two weeks ago we ran extra tests to add a central service layer; I saw the team said ask us to pilot it."
        XCTAssertEqual(
            QwenIncrementalTranslator.relevantGlossaryMappings(
                for: everyday,
                vocabulary: SpeechVocabularySettings.defaultPhrases
            ),
            [],
            "Everyday English words must never trigger acronym or proper-noun glossary matches"
        )

        // Substring and near-neighbor words must never match.
        XCTAssertEqual(
            QwenIncrementalTranslator.relevantGlossaryMappings(
                for: "The taxpayer enabled SSE support.",
                vocabulary: SpeechVocabularySettings.defaultPhrases
            ),
            ["SSE -> SSE"]
        )

        // Exact case-sensitive short acronyms, multi-word phrases (longest span wins), and adjacent word n-grams match cleanly.
        let positive = QwenIncrementalTranslator.relevantGlossaryMappings(
            for: "Check SAW, SSE, Bestla, M365 Copilot, Copilot's reply, and X Pay today.",
            vocabulary: SpeechVocabularySettings.defaultPhrases
        )
        XCTAssertEqual(
            Set(positive),
            Set([
                "SAW -> SAW",
                "SSE -> SSE",
                "Bestla -> Bestla",
                "M365 Copilot -> M365 Copilot",
                "Copilot -> Copilot",
                "X Pay -> XPay",
            ])
        )

        // Inflections, plurals, possessives, hyphenated joins, and ASR casing drift on acronyms match cleanly.
        let inflected = QwenIncrementalTranslator.relevantGlossaryMappings(
            for: "Updated Scorecards, FileItems, Wallets, and File Items while bootstrapping Ias, I.A.S., X-Pay, 1js, and m365 copilot.",
            vocabulary: SpeechVocabularySettings.defaultPhrases + ["IAS"]
        )
        XCTAssertEqual(
            Set(inflected),
            Set([
                "Scorecards -> Scorecard",
                "FileItems -> FileItem",
                "Wallets -> Wallet",
                "File Items -> FileItem",
                "bootstrapping -> bootstrap",
                "Ias -> IAS",
                "I.A.S. -> IAS",
                "X-Pay -> XPay",
                "1js -> 1JS",
                "m365 copilot -> M365 Copilot",
            ])
        )

        // Common short English words in Title-case or lowercase must NEVER match short all-caps acronyms.
        let safeAcronyms = QwenIncrementalTranslator.relevantGlossaryMappings(
            for: "Saw the team make much Ado about Add and Pr yesterday.",
            vocabulary: SpeechVocabularySettings.defaultPhrases + ["ADD"]
        )
        XCTAssertEqual(safeAcronyms, [])

        // Opus-MT draft masking & restoration preserves exact terms and rejects dropped placeholders cleanly.
        let masked = try! XCTUnwrap(OpusMTTranslator.maskGlossaryTerms(
            in: "Please verify Wallet and Scorecard before bootstrapping.",
            normalizedVocabulary: SpeechVocabularySettings.normalized(["Wallet", "Scorecard", "bootstrap"])
        ))
        XCTAssertEqual(masked.maskedText, "Please verify QX0 and QX1 before QX2.")
        XCTAssertEqual(
            OpusMTTranslator.restoreGlossaryTerms(
                in: "请先确认 QX0 和 QX1，然后再进行 QX2。",
                placeholders: masked.placeholders
            ),
            "请先确认 Wallet 和 Scorecard，然后再进行 bootstrap。"
        )
        XCTAssertNil(
            OpusMTTranslator.restoreGlossaryTerms(
                in: "请先确认 QX0 和 QX1。",
                placeholders: masked.placeholders
            ),
            "Dropped placeholder must return nil so OpusMTTranslator falls back cleanly without leaking QX tokens"
        )

        // Calling updateVocabulary on LocalSpeechPipeline before/during startup retains the latest terms.
        let dir = FileManager.default.temporaryDirectory.appending(path: "PipelineVocab-\(UUID().uuidString)")
        let pipeline = LocalSpeechPipeline(
            config: LocalPipelineConfiguration(
                modelsDirectoryURL: dir,
                translateToChinese: false,
                draftTranslationEnabled: false,
                commitModelFilename: ModelManifest.qwenFilename,
                needsDiarization: false,
                speakerTrackerConfig: SpeakerTrackerConfig(),
                initialSpeakerTracker: nil,
                vadChunkedConfig: VadChunkedConfig(),
                vadMinSilenceSeconds: 0.4,
                translationSchedulerConfig: TranslationSchedulerConfig(),
                powerSavingMode: false,
                latencyEventLogEnabled: false,
                vocabulary: ["InitialTerm"],
                captureClock: MeetingCaptureClock(),
                initialNextSentenceID: 0,
                restoredSections: []
            ),
            llamaManager: LlamaServerManager(),
            onStatus: { _ in },
            onBoardPublish: { _ in }
        )
        await pipeline.updateVocabulary(["UpdatedDuringStart", "Bestla"])
        let active = await pipeline.activeVocabulary
        XCTAssertEqual(active, ["UpdatedDuringStart", "Bestla"])
    }

    func testPersonalVocabularySaveNotifiesListener() {
        let defaults = Phase2Fixture.defaults(self)
        let settings = SpeechVocabularySettings(defaults: defaults)
        var notified: [String] = []
        settings.onChange = { notified = $0 }
        settings.save(["Bestla", "IAS"])
        XCTAssertEqual(notified, ["Bestla", "IAS"])
    }

    // MARK: - Lifecycle, Timing, Diarization, and Download Invariants

    func testWaitUntilIdleRespectsDeadlineWithHungTranslator() async {
        actor HungLLM: IncrementalTranslatorProtocol {
            func translate(_ text: String, context: [TranslationContextPair]) async throws -> String {
                try await Task.sleep(for: .seconds(60))
                return "never"
            }
            func continueTranslation(source: String, targetPrefix: String, context: [TranslationContextPair], partial: Bool) async throws -> String {
                try await Task.sleep(for: .seconds(60))
                return "never"
            }
        }

        let scheduler = TranslationScheduler(
            draft: nil,
            llm: HungLLM(),
            translateEnabled: true,
            publishInterval: .zero
        )
        await scheduler.handle(
            .final(sid: 0, text: "Hung sentence.", segmentID: 0, startSeconds: 0.0, endSeconds: 1.0),
            defaultSpeaker: .remote
        )
        let start = ContinuousClock.now
        let drained = await scheduler.waitUntilIdle(timeout: .milliseconds(150))
        let elapsed = start.duration(to: .now)
        await scheduler.finalizeIncompleteAfterTimeout()

        XCTAssertFalse(drained, "waitUntilIdle must return false when translator hangs past deadline")
        XCTAssertLessThan(elapsed, .seconds(2), "waitUntilIdle must not block waiting for hung HTTP call")
        let snap = await scheduler.snapshot()
        XCTAssertEqual(snap.sentences[0].toSection().translationState, .failed,
                       "Timeout finalization must mark incomplete sealed rows .failed rather than stuck .pending/.translating")
    }

    func testSeedRestoredPreservesFailedPartialAndTimeoutBlocksLateWrites() async {
        actor DelayedFinalLLM: IncrementalTranslatorProtocol {
            private(set) var receivedContext: [TranslationContextPair] = []
            func translate(_ text: String, context: [TranslationContextPair]) async throws -> String {
                receivedContext = context
                try await Task.sleep(for: .milliseconds(250))
                return "迟到的译文"
            }
            func continueTranslation(source: String, targetPrefix: String, context: [TranslationContextPair], partial: Bool) async throws -> String {
                receivedContext = context
                if partial { return "已显示的部分" }
                try await Task.sleep(for: .milliseconds(250))
                return targetPrefix + "迟到的结尾"
            }
        }

        let llm = DelayedFinalLLM()
        let scheduler = TranslationScheduler(
            draft: nil,
            llm: llm,
            config: TranslationSchedulerConfig(commitMinNewWords: 2, commitOnClause: false, commitAgreementN: 1),
            translateEnabled: true,
            publishInterval: .zero
        )

        var failedPartial = Section(id: 0, speaker: .remote(label: "S1"))
        failedPartial.segmentID = 0
        failedPartial.startOffsetSec = 0.0
        failedPartial.endOffsetSec = 1.0
        failedPartial.committedSource = ["Earlier failed partial."]
        failedPartial.committedTarget = "部分译文"
        failedPartial.targetText = "部分译文"
        failedPartial.contentState = .sealed
        failedPartial.translationState = .failed

        var goodSection = Section(id: 1, speaker: .remote(label: "S1"))
        goodSection.segmentID = 2
        goodSection.startOffsetSec = 2.5
        goodSection.endOffsetSec = 4.0
        goodSection.committedSource = ["Confirmed previous line."]
        goodSection.committedTarget = "已确认的上一句。"
        goodSection.targetText = "已确认的上一句。"
        goodSection.contentState = .sealed
        goodSection.translationState = .done

        await scheduler.seedRestored([failedPartial, goodSection])
        let restoredSnap = await scheduler.snapshot()
        XCTAssertEqual(restoredSnap.sentences[0].toSection().translationState, .failed,
                       "Restoring a .failed partial translation must preserve .failed state")
        XCTAssertEqual(restoredSnap.sentences[0].toSection().targetText, "部分译文")
        XCTAssertEqual(restoredSnap.sentences[1].toSection().translationState, .done)

        // Commit visible Chinese on sid 2, then finalize with a slow LLM that times out.
        await scheduler.handle(
            .progress(sid: 2, committed: "New live sentence", tentative: "", segmentID: 4, startSeconds: 6.0, endSeconds: 7.0),
            defaultSpeaker: .remote(label: "S1")
        )
        _ = await scheduler.waitUntilIdle(timeout: .seconds(2))

        // Verify failedPartial was excluded from contextHistory (only goodSection included).
        let ctx = await llm.receivedContext
        XCTAssertEqual(ctx, [TranslationContextPair(english: "Confirmed previous line.", chinese: "已确认的上一句。")])

        await scheduler.handle(
            .final(sid: 2, text: "New live sentence done.", segmentID: 4, startSeconds: 6.0, endSeconds: 8.0),
            defaultSpeaker: .remote(label: "S1")
        )
        let drained = await scheduler.waitUntilIdle(timeout: .milliseconds(50))
        XCTAssertFalse(drained)
        await scheduler.finalizeIncompleteAfterTimeout()

        // Wait past the delayed LLM completion time to confirm late writes are blocked.
        try? await Task.sleep(for: .milliseconds(320))
        let finalSnap = await scheduler.snapshot()
        let sid2 = try! XCTUnwrap(finalSnap.sentences.first { $0.sid == 2 })
        XCTAssertEqual(sid2.toSection().translationState, .failed)
        XCTAssertEqual(sid2.toSection().targetText, "已显示的部分",
                       "Timeout finalization must preserve visible Chinese and block late writes")
    }

    func testMultiSentenceSegmentSilenceAdjustedEndTimeMatchesLiveRestoredAndHistory() async throws {
        // Segment 0 has 2 sentences: sentence 0 closed at 10.3s during tail silence, then VAD
        // finalized segment 0 down to 10.0s. Segment 2 starts at 11.25s (true gap 1.25s >= 1.2s).
        let scheduler = TranslationScheduler(draft: nil, llm: nil, translateEnabled: false, publishInterval: .zero)
        let clock = MeetingCaptureClock(wallAnchor: Date(timeIntervalSince1970: 8_000))

        await scheduler.setSegmentTime(segmentID: 0, startSeconds: 8.0, endSeconds: 10.3)
        await scheduler.handle(
            .final(sid: 0, text: "First sentence in segment zero.", segmentID: 0, startSeconds: 8.0, endSeconds: 10.3),
            defaultSpeaker: .remote(label: "S1"),
            captureClock: clock
        )
        await scheduler.setSegmentTime(segmentID: 0, startSeconds: 8.0, endSeconds: 10.0)
        await scheduler.handle(
            .final(sid: 1, text: "Second sentence closes segment zero.", segmentID: 0, startSeconds: 9.0, endSeconds: 10.0),
            defaultSpeaker: .remote(label: "S1"),
            captureClock: clock
        )
        await scheduler.setSegmentTime(segmentID: 2, startSeconds: 11.25, endSeconds: 13.0)
        await scheduler.handle(
            .final(sid: 2, text: "Segment two after 1.25s pause.", segmentID: 2, startSeconds: 11.25, endSeconds: 13.0),
            defaultSpeaker: .remote(label: "S1"),
            captureClock: clock
        )

        // 1. Live CaptionStore splits into [[0, 1], [2]] and clamps sentence 0's endOffsetSec to 10.0.
        let liveStore = CaptionStore()
        liveStore.applyBoardSnapshot(await scheduler.snapshot())
        XCTAssertEqual(liveStore.sections[0].endOffsetSec, 10.0)
        XCTAssertEqual(liveStore.sections[1].endOffsetSec, 10.0)
        XCTAssertEqual(liveStore.paragraphLayout.paragraphs.map(\.sectionIDs), [[0, 1], [2]])

        // Verify startOffsetSec is also clamped <= endOffsetSec when VAD final end precedes sentence startSeconds.
        let tailSentence = SubtitleSentence(
            sid: 99, speaker: .remote(label: "S1"), segmentID: 0,
            startSeconds: 10.2, endSeconds: 10.3, startedAt: .now
        )
        let clampedSection = tailSentence.toSection(
            segmentTimes: [0: SegmentTime(startSeconds: 8.0, endSeconds: 10.0)],
            isLastInSegment: false
        )
        XCTAssertEqual(clampedSection.startOffsetSec, 10.0)
        XCTAssertEqual(clampedSection.endOffsetSec, 10.0)

        // 2. Restored CaptionStore + HistoryTranscript both reproduce the exact 1.25s gap split.
        let history = try MeetingHistoryStore(configuration: .init(isStoredInMemoryOnly: true))
        let record = try history.createDraft(translateToChinese: false, insightTemplates: [])
        try history.finish(record, sections: liveStore.sections, endedAt: .now)

        let historyTranscript = HistoryTranscript(record: record)
        XCTAssertEqual(historyTranscript.paragraphs.map(\.sectionIDs), [[0, 1], [2]])

        let restoredStore = CaptionStore()
        let lines = record.lines.sorted { $0.orderIndex < $1.orderIndex }
        restoredStore.restore(
            sections: lines.map {
                (id: $0.sectionId, speaker: $0.speakerIdentity, source: $0.sourceText, target: $0.targetText,
                 startedAt: $0.spokenAt, segmentID: $0.segmentId, startOffsetSec: $0.startOffsetSec, endOffsetSec: $0.endOffsetSec)
            },
            translateToChinese: false
        )
        XCTAssertEqual(restoredStore.paragraphLayout.paragraphs.map(\.sectionIDs), [[0, 1], [2]])
    }

    func testEmptyFinalASRRetractsTentativeRowAndBlocksInFlightRevival() async {
        actor DelayedDraft: DraftTranslatorProtocol {
            func translate(_ text: String) async throws -> String {
                try await Task.sleep(for: .milliseconds(120))
                return "呃"
            }
        }

        var tracker = SentenceTracker(maxWords: 40)
        let scheduler = TranslationScheduler(
            draft: DelayedDraft(),
            llm: nil,
            translateEnabled: true,
            publishInterval: .zero
        )
        let clock = MeetingCaptureClock(wallAnchor: Date(timeIntervalSince1970: 3_000))

        let pEvents = tracker.update(ASRUpdate(
            segmentID: 0, committed: "", tentative: "Uh", isFinal: false, samples: nil,
            startSeconds: 0.0, endSeconds: 0.5
        ))
        for e in pEvents { await scheduler.handle(e, defaultSpeaker: .remote, captureClock: clock) }
        let before = await scheduler.snapshot()
        XCTAssertEqual(before.sentences.count, 1)

        // Empty final emits .retract and removes sid 0.
        let fEvents = tracker.update(ASRUpdate(
            segmentID: 0, committed: "", tentative: "", isFinal: true, samples: [],
            startSeconds: 0.0, endSeconds: 0.6
        ))
        XCTAssertEqual(fEvents, [.retract(sid: 0, segmentID: 0)])
        for e in fEvents { await scheduler.handle(e, defaultSpeaker: .remote, captureClock: clock) }

        // Next real segment arrives; wait past delayed draft to ensure sid 0 cannot be revived.
        let nextEvents = tracker.update(ASRUpdate(
            segmentID: 2, committed: "Real sentence.", tentative: "", isFinal: true, samples: [],
            startSeconds: 1.0, endSeconds: 2.0
        ))
        for e in nextEvents { await scheduler.handle(e, defaultSpeaker: .remote, captureClock: clock) }
        try? await Task.sleep(for: .milliseconds(180))

        let after = await scheduler.snapshot()
        XCTAssertEqual(after.sentences.map(\.sid), [1])
        XCTAssertEqual(after.sentences.map(\.sourceText), ["Real sentence."])
    }

    func testVadFinalSilenceSubtractionSplits1250msPauseIntoTwoParagraphs() async {
        // Scripted VAD with minSilenceSeconds = 0.4s:
        // Speech 0..1.0s, trailing silence 1.0..1.4s (closes seg 0 at end = 1.4 - 0.4 = 1.0s),
        // silence continues until 2.25s (true silence gap = 1.25s >= 1.2s), then seg 1 speech 2.25..3.25s.
        actor ScriptedPauseVAD: VADEngine {
            nonisolated let windowSize: Int = 512
            nonisolated let minSilenceSeconds: Double = 0.4
            private var windowsSeen = 0
            private var speechActive = false
            private var pendingSegments: [[Float]] = []

            func acceptWaveform(_ window: [Float]) async {
                windowsSeen += 1
                // 32 ms per 512-sample window at 16 kHz:
                // - windows 1..32 (0..1.024s): speech
                // - windows 33..44 (1.024..1.408s): trailing 0.384s silence; window 44 closes seg 0 (end = 1.408 - 0.4 = 1.008s)
                // - windows 45..70 (1.408..2.240s): silence (total silence 1.008 -> 2.272 = 1.264s >= 1.2s!)
                // - windows 71..102 (2.272..3.264s): seg 1 speech; window 115 closes seg 1
                if windowsSeen <= 43 {
                    speechActive = true
                } else if windowsSeen == 44 {
                    speechActive = false
                    pendingSegments.append([Float](repeating: 0.1, count: 16_000))
                } else if windowsSeen <= 70 {
                    speechActive = false
                } else if windowsSeen <= 114 {
                    speechActive = true
                } else if windowsSeen == 115 {
                    speechActive = false
                    pendingSegments.append([Float](repeating: 0.1, count: 16_000))
                }
            }
            func isSpeech() async -> Bool { speechActive }
            func popSegments() async -> [[Float]] {
                let out = pendingSegments
                pendingSegments.removeAll()
                return out
            }
            func flush() async {}
            func reset() async { speechActive = false }
        }
        actor ScriptedASR: OfflineASRRecognizer {
            private var calls = 0
            func transcribe(samples: [Float]) async -> String {
                calls += 1
                return calls <= 3 ? "First remote remark." : "Second remote remark."
            }
        }

        let vad = ScriptedPauseVAD()
        let asr = VadChunkedASR(
            vad: vad,
            recognizer: ScriptedASR(),
            config: VadChunkedConfig(decodeIntervalSeconds: 0.4, maxSegmentSeconds: 20, agreementN: 1, prerollSeconds: 0.0, minCommitSeconds: 0.2)
        )
        var tracker = SentenceTracker(maxWords: 40)
        let scheduler = TranslationScheduler(draft: nil, llm: nil, translateEnabled: false, publishInterval: .zero)
        let clock = MeetingCaptureClock(wallAnchor: Date(timeIntervalSince1970: 4_000))

        // Feed 4.0 seconds of audio in 512-sample windows so interim decode runs during trailing silence.
        for _ in 0..<125 {
            let updates = await asr.accept(samples: [Float](repeating: 0.05, count: 512))
            for u in updates {
                await scheduler.setSegmentTime(segmentID: u.segmentID, startSeconds: u.startSeconds, endSeconds: u.endSeconds)
                for ev in tracker.update(u) {
                    await scheduler.handle(ev, defaultSpeaker: .remote(label: "S1"), captureClock: clock)
                }
            }
        }

        let store = CaptionStore()
        store.applyBoardSnapshot(await scheduler.snapshot())
        XCTAssertEqual(store.sections.count, 2)
        XCTAssertEqual(store.paragraphLayout.paragraphs.map(\.sectionIDs), [[0], [1]],
                       "1.25s true pause after subtracting 0.4s VAD minSilence must split into 2 paragraphs")
    }

    func testMultipleSentencesInOneSegmentKeepInterleavedChronologicalOrder() async {
        let allocator = SentenceIDAllocator(startingAt: 0)
        var remoteTracker = SentenceTracker(maxWords: 40, allocator: allocator)
        var micTracker = SentenceTracker(maxWords: 40, allocator: allocator)
        let scheduler = TranslationScheduler(draft: nil, llm: nil, translateEnabled: false, publishInterval: .zero)
        let clock = MeetingCaptureClock(wallAnchor: Date(timeIntervalSince1970: 5_000))

        // Remote seg 0 starts at t=0.0, closes sentence 0 at t=3.0.
        let r1 = remoteTracker.update(ASRUpdate(
            segmentID: 0, committed: "First remote sentence. Second", tentative: "", isFinal: false,
            samples: nil, startSeconds: 0.0, endSeconds: 3.0
        ))
        await scheduler.setSegmentTime(segmentID: 0, startSeconds: 0.0, endSeconds: 3.0)
        for ev in r1 { await scheduler.handle(ev, defaultSpeaker: .remote(label: "S1"), captureClock: clock) }

        // Mic seg 1 happens at t=4.0..5.0.
        let m1 = micTracker.update(ASRUpdate(
            segmentID: 1, committed: "My quick reply.", tentative: "", isFinal: true,
            samples: nil, startSeconds: 4.0, endSeconds: 5.0
        ))
        await scheduler.setSegmentTime(segmentID: 1, startSeconds: 4.0, endSeconds: 5.0)
        for ev in m1 { await scheduler.handle(ev, defaultSpeaker: .mine, captureClock: clock) }

        // Remote seg 0 finishes sentence 1 and emits a third sentence at t=6.5.
        let r2 = remoteTracker.update(ASRUpdate(
            segmentID: 0, committed: "First remote sentence. Second sentence done. Third sentence at six.",
            tentative: "", isFinal: true, samples: nil, startSeconds: 0.0, endSeconds: 6.5
        ))
        await scheduler.setSegmentTime(segmentID: 0, startSeconds: 0.0, endSeconds: 6.5)
        for ev in r2 { await scheduler.handle(ev, defaultSpeaker: .remote(label: "S1"), captureClock: clock) }

        let snap = await scheduler.snapshot()
        XCTAssertEqual(
            snap.sentences.map(\.sourceText),
            ["First remote sentence.", "Second sentence done.", "My quick reply.", "Third sentence at six."]
        )
    }

    func testFinalTranslationFailurePreservesVisibleChineseAndMarksFailed() async {
        actor FailingFinalLLM: IncrementalTranslatorProtocol {
            private var callCount = 0
            func translate(_ text: String, context: [TranslationContextPair]) async throws -> String {
                throw LLMError.invalidRequest("boom")
            }
            func continueTranslation(source: String, targetPrefix: String, context: [TranslationContextPair], partial: Bool) async throws -> String {
                callCount += 1
                if !partial { throw LLMError.invalidRequest("final boom") }
                // First call returns pending only; second call confirms committed prefix + new pending tail.
                return callCount == 1 ? "我们正在检查版本" : "我们正在检查版本进度"
            }
        }

        // Path A: sentence has zhCommitted + zhPending when final fails.
        let schedulerA = TranslationScheduler(
            draft: nil,
            llm: FailingFinalLLM(),
            config: TranslationSchedulerConfig(commitMinNewWords: 2, commitOnClause: false, commitAgreementN: 2),
            translateEnabled: true,
            publishInterval: .zero
        )
        await schedulerA.handle(.progress(sid: 0, committed: "We are", tentative: "", segmentID: 0, startSeconds: 0, endSeconds: 1),
                                defaultSpeaker: .remote)
        _ = await schedulerA.waitUntilIdle(timeout: .seconds(2))
        await schedulerA.handle(.progress(sid: 0, committed: "We are checking release", tentative: "", segmentID: 0, startSeconds: 0, endSeconds: 2),
                                defaultSpeaker: .remote)
        _ = await schedulerA.waitUntilIdle(timeout: .seconds(2))
        await schedulerA.handle(.final(sid: 0, text: "We are checking release progress.", segmentID: 0, startSeconds: 0, endSeconds: 3),
                                defaultSpeaker: .remote)
        _ = await schedulerA.waitUntilIdle(timeout: .seconds(2))

        let snapA = await schedulerA.snapshot()
        let secA = snapA.sentences[0].toSection()
        XCTAssertEqual(secA.translationState, .failed, "Failed final must report .failed (not false .done or stuck .translating)")
        XCTAssertEqual(secA.committedTarget + secA.pendingTarget, "我们正在检查版本进度", "Must never shrink visible zhCommitted + zhPending")

        // Path B: no draft, ONLY zhPending when final fails (1 commit call so LA-2 committed is still empty).
        let schedulerB = TranslationScheduler(
            draft: nil,
            llm: FailingFinalLLM(),
            config: TranslationSchedulerConfig(commitMinNewWords: 2, commitOnClause: false, commitAgreementN: 2),
            translateEnabled: true,
            publishInterval: .zero
        )
        await schedulerB.handle(.progress(sid: 0, committed: "We are", tentative: "", segmentID: 0, startSeconds: 0, endSeconds: 1),
                                defaultSpeaker: .remote)
        _ = await schedulerB.waitUntilIdle(timeout: .seconds(2))
        await schedulerB.handle(.final(sid: 0, text: "We are checking.", segmentID: 0, startSeconds: 0, endSeconds: 2),
                                defaultSpeaker: .remote)
        _ = await schedulerB.waitUntilIdle(timeout: .seconds(2))

        let snapB = await schedulerB.snapshot()
        let secB = snapB.sentences[0].toSection()
        XCTAssertEqual(secB.translationState, .failed, "No-draft zhPending-only failure must NOT stick on .translating")
        XCTAssertEqual(secB.targetText, "我们正在检查版本", "Must preserve visible zhPending text")
    }

    func testOver30SentenceSlowLLMBacklogPreservesLockedCommittedPrefix() async {
        // Gate the LLM queue deterministically so >35 later sentences enter while sid 0's final is blocked.
        actor GatedBacklogLLM: IncrementalTranslatorProtocol {
            private(set) var finalPrefixForSid0: String?
            private var sid0Calls = 0
            private var gateContinuation: CheckedContinuation<Void, Never>?
            private var enteredGateContinuation: CheckedContinuation<Void, Never>?
            private var gateEntered = false

            func waitForBlockerToStart() async {
                if gateEntered { return }
                await withCheckedContinuation { enteredGateContinuation = $0 }
            }

            func releaseBlocker() {
                gateContinuation?.resume()
                gateContinuation = nil
            }

            func translate(_ text: String, context: [TranslationContextPair]) async throws -> String { "译文" }
            func continueTranslation(source: String, targetPrefix: String, context: [TranslationContextPair], partial: Bool) async throws -> String {
                if source == "Blocker sentence." {
                    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                        gateContinuation = cont
                        gateEntered = true
                        enteredGateContinuation?.resume()
                        enteredGateContinuation = nil
                    }
                    return "阻塞完成"
                }
                if source.hasPrefix("Sentence zero") {
                    if partial {
                        sid0Calls += 1
                        return sid0Calls == 1 ? "零号句子开头" : "零号句子开头继续"
                    } else {
                        finalPrefixForSid0 = targetPrefix
                        return targetPrefix + "完成。"
                    }
                }
                return targetPrefix + "译文"
            }
        }

        let llm = GatedBacklogLLM()
        let scheduler = TranslationScheduler(
            draft: nil,
            llm: llm,
            config: TranslationSchedulerConfig(commitMinNewWords: 2, commitOnClause: false, commitAgreementN: 2, finalMode: .continue),
            translateEnabled: true,
            publishInterval: .zero
        )

        // Lock zhCommitted on sid 0 via two commit passes.
        await scheduler.handle(.progress(sid: 0, committed: "Sentence zero", tentative: "", segmentID: 0, startSeconds: 0, endSeconds: 1),
                               defaultSpeaker: .remote)
        _ = await scheduler.waitUntilIdle(timeout: .seconds(2))
        await scheduler.handle(.progress(sid: 0, committed: "Sentence zero keeps going", tentative: "", segmentID: 0, startSeconds: 0, endSeconds: 2),
                               defaultSpeaker: .remote)
        _ = await scheduler.waitUntilIdle(timeout: .seconds(2))

        // Block the single-lane LLM queue with sid 1 while enqueuing sid 0's final and 36 more sentences.
        await scheduler.handle(.final(sid: 1, text: "Blocker sentence.", segmentID: 2, startSeconds: 2.5, endSeconds: 3.0),
                               defaultSpeaker: .remote)
        await llm.waitForBlockerToStart()

        await scheduler.handle(.final(sid: 0, text: "Sentence zero keeps going cleanly.", segmentID: 0, startSeconds: 0, endSeconds: 3),
                               defaultSpeaker: .remote)
        for sid in 2...37 {
            await scheduler.handle(.final(sid: sid, text: "Later sentence \(sid).", segmentID: sid * 2, startSeconds: Double(sid) * 2, endSeconds: Double(sid) * 2 + 1),
                                   defaultSpeaker: .remote)
        }
        await llm.releaseBlocker()
        _ = await scheduler.waitUntilIdle(timeout: .seconds(5))

        let prefixUsed = await llm.finalPrefixForSid0
        XCTAssertEqual(prefixUsed, "零号句子开头", "Locked zhCommitted prefix for sid 0 must never be pruned by >30-SID backlog")
    }

    func testSpeakerTrackerEnforcesMaxSpeakersCapAcrossInterleavedUnconfirmedCandidates() {
        var config = SpeakerTrackerConfig()
        config.maxSpeakers = 2
        config.confirmSeconds = 5.0
        var tracker = SpeakerTracker(config: config)

        let voiceA: [Float] = [1, 0, 0, 0]
        let voiceB: [Float] = [0, 1, 0, 0]
        let voiceC: [Float] = [0, 0, 1, 0]

        // Create 3 unconfirmed candidates while confirmedCount == 0.
        XCTAssertNil(tracker.assign(embedding: voiceA, durationSeconds: 2.5).label)
        XCTAssertNil(tracker.assign(embedding: voiceB, durationSeconds: 2.5).label)
        XCTAssertNil(tracker.assign(embedding: voiceC, durationSeconds: 2.5).label)

        // Confirm A (S1) and B (S2).
        XCTAssertEqual(tracker.assign(embedding: voiceA, durationSeconds: 3.0).label, "S1")
        XCTAssertEqual(tracker.assign(embedding: voiceB, durationSeconds: 3.0).label, "S2")
        XCTAssertEqual(tracker.confirmedCount, 2)

        // C speaks again past confirmSeconds — MUST NOT confirm as S3 when maxSpeakers == 2!
        let cResult = tracker.assign(embedding: voiceC, durationSeconds: 3.0)
        XCTAssertNil(cResult.label)
        XCTAssertEqual(tracker.confirmedCount, 2)
    }

    func testPauseResumePreservesVoiceprintsEvenWhenSpeakerLabelsTemporarilyDisabled() async {
        // 1. Normal Pause -> Resume keeps voiceprints even when turn order swaps (S1, S2 -> Resume -> S2, S1).
        var config = SpeakerTrackerConfig()
        config.confirmSeconds = 4.0
        var prePauseTracker = SpeakerTracker(config: config)
        let voice1: [Float] = [1, 0, 0, 0]
        let voice2: [Float] = [0, 1, 0, 0]

        XCTAssertEqual(prePauseTracker.assign(embedding: voice1, durationSeconds: 4.5).label, "S1")
        XCTAssertEqual(prePauseTracker.assign(embedding: voice2, durationSeconds: 4.5).label, "S2")

        // Temporarily toggling Identify Remote Speakers OFF produces nil tracker on pause; coordinator retains S1/S2.
        let defaults = Phase2Fixture.defaults(self)
        let coordinator = CaptureCoordinator(
            speechVocabularySettings: SpeechVocabularySettings(defaults: defaults),
            defaults: defaults
        )
        coordinator.applyFinishedSpeakerTracker(prePauseTracker, preserve: true)
        XCTAssertEqual(coordinator.meetingSpeakerTracker?.confirmedCount, 2)
        coordinator.applyFinishedSpeakerTracker(nil, preserve: true)
        XCTAssertEqual(coordinator.meetingSpeakerTracker?.confirmedCount, 2,
                       "Temporarily disabling diarization on a pause/resume leg must not erase learned voiceprints")
        var resumedTracker = try! XCTUnwrap(coordinator.meetingSpeakerTracker).updatingConfig(config)
        XCTAssertEqual(resumedTracker.assign(embedding: voice2, durationSeconds: 2.5).label, "S2")
        XCTAssertEqual(resumedTracker.assign(embedding: voice1, durationSeconds: 2.5).label, "S1")

        // Ending the meeting clears voiceprints.
        coordinator.applyFinishedSpeakerTracker(nil, preserve: false)
        XCTAssertNil(coordinator.meetingSpeakerTracker)

        // 2. Restored sealed sections are immutable to post-resume setSegmentSpeakers even if segment IDs matched.
        let scheduler = TranslationScheduler(draft: nil, llm: nil, translateEnabled: false, publishInterval: .zero)
        var oldSection = Section(id: 0, speaker: .remote(label: "S1"))
        oldSection.segmentID = 0
        oldSection.startOffsetSec = 0.0
        oldSection.endOffsetSec = 2.0
        oldSection.committedSource = ["Before pause."]
        oldSection.contentState = .sealed
        await scheduler.seedRestored([oldSection])
        await scheduler.setSegmentSpeakers(segmentID: 0, spans: [
            SpeakerSpan(start: 0, end: 1, id: 1, label: "S2", similarity: 0.9, isNew: false),
        ])
        let snap = await scheduler.snapshot()
        XCTAssertEqual(snap.sentences[0].speaker, .remote(label: "S1"), "Pre-pause rows must never be overwritten")

        // 3. Cold disk reload without voiceprints starts numbering above prior S2 (mints S3, never aliases S1).
        var s2Section = Section(id: 1, speaker: .remote(label: "S2"))
        s2Section.committedSource = ["Second speaker."]
        let priorMax = SpeakerTracker.highestRemoteSpeakerNumber(in: [oldSection, s2Section])
        XCTAssertEqual(priorMax, 2)
        var coldReloadTracker = SpeakerTracker(config: config, startingSpeakerNumber: priorMax)
        XCTAssertEqual(coldReloadTracker.assign(embedding: [0, 0, 1, 0], durationSeconds: 4.5).label, "S3")
    }

    func testTerminationHandlingRepeatQuitConcurrentStoppingAndSaveFailure() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "TermTest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: dir)
        }

        // 1. Repeated quit during active termination keeps returning .terminateLater (never .terminateNow).
        let delegate = AppDelegate(defaults: Phase2Fixture.defaults(self))
        let history = try MeetingHistoryStore(configuration: .init(isStoredInMemoryOnly: true))
        delegate.coordinator.history = history
        let pausedRecord = try history.createDraft(translateToChinese: false, insightTemplates: [])
        try history.beginCapture(pausedRecord, translateToChinese: false)
        try history.setStatus(pausedRecord, .paused)
        await delegate.coordinator.loadSession(pausedRecord)
        XCTAssertTrue(delegate.coordinator.isRunning)

        var replyResult: Bool?
        let firstReply = delegate.handleTerminationRequest { replyResult = $0 }
        let repeatReply = delegate.handleTerminationRequest { _ in }
        XCTAssertEqual(firstReply, .terminateLater)
        XCTAssertEqual(repeatReply, .terminateLater, "Repeated Quit during in-flight termination must NOT return .terminateNow")
        for _ in 0..<50 where replyResult == nil {
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(replyResult, true)

        // 2. prepareForTermination() called concurrently during .stopping awaits teardown cleanly.
        let pausedRecord2 = try history.createDraft(translateToChinese: false, insightTemplates: [])
        try history.beginCapture(pausedRecord2, translateToChinese: false)
        try history.setStatus(pausedRecord2, .paused)
        await delegate.coordinator.loadSession(pausedRecord2)
        async let stopTask: Void = delegate.coordinator.stop()
        let termSaved = await delegate.coordinator.prepareForTermination()
        await stopTask
        XCTAssertTrue(termSaved)
        XCTAssertEqual(pausedRecord2.meetingStatus, .ended)

        // 3. Save failure causes prepareForTermination() to return false and handleTerminationRequest to reply false.
        let storeURL = dir.appending(path: "ReadOnlyHistory.store")
        let writableHistory = try MeetingHistoryStore(configuration: ModelConfiguration(url: storeURL))
        let roRecord = try writableHistory.createDraft(translateToChinese: false, insightTemplates: [])
        try writableHistory.beginCapture(roRecord, translateToChinese: false)
        try writableHistory.setStatus(roRecord, .paused)

        let readOnlyHistory = try MeetingHistoryStore(
            configuration: ModelConfiguration(url: storeURL, allowsSave: false)
        )
        let fetched = try XCTUnwrap(try readOnlyHistory.record(id: roRecord.id))
        let failingDelegate = AppDelegate(defaults: Phase2Fixture.defaults(self))
        failingDelegate.coordinator.history = nil
        await failingDelegate.coordinator.loadSession(fetched)
        XCTAssertTrue(failingDelegate.coordinator.isRunning)
        failingDelegate.coordinator.history = readOnlyHistory
        var s0 = Section(id: 0, speaker: .mine)
        s0.committedSource = ["Unsaved final line."]
        s0.contentState = .sealed
        failingDelegate.coordinator.store.upsert(s0)

        var failedReply: Bool?
        let roReply = failingDelegate.handleTerminationRequest { failedReply = $0 }
        XCTAssertEqual(roReply, .terminateLater)
        for _ in 0..<50 where failedReply == nil {
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(failedReply, false, "Save failure during quit must reply false so last lines are not lost")
        // Verify isTerminating was reset so a subsequent retry can run.
        var retryReply: Bool?
        let secondAttempt = failingDelegate.handleTerminationRequest { retryReply = $0 }
        XCTAssertEqual(secondAttempt, .terminateLater)
        for _ in 0..<50 where retryReply == nil {
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(retryReply, false)
    }

    func testSharedCaptureClockStampsDelayedAndDroppedChunksConsistently() {
        let baseWall = Date(timeIntervalSince1970: 10_000)
        let anchor = ContinuousClock.now
        let clock = MeetingCaptureClock(baseOffsetSeconds: 12.0, monotonicAnchor: anchor, wallAnchor: baseWall)
        let laterInstant = anchor.advanced(by: .seconds(5))
        XCTAssertEqual(clock.nowSeconds(at: laterInstant), 17.0, accuracy: 0.01)
        XCTAssertEqual(clock.wallDate(forMeetingSeconds: 17.0).timeIntervalSince(baseWall), 5.0, accuracy: 0.01)
    }

    func testChannelCloseFlushesTailAndReopenSharesClockAndMonotonicSegmentIDs() async throws {
        let scheduler = TranslationScheduler(draft: nil, llm: nil, translateEnabled: false)
        let segments = SentenceIDAllocator(startingAt: 50)
        let sentences = SentenceIDAllocator()
        let recognizer = ScriptedRecognizer(outputs: ["Preserve every spoken tail word."])
        let clock = MeetingCaptureClock(baseOffsetSeconds: 80)
        for (index, speaker) in [Speaker.remote, .mine, .remote, .mine].enumerated() {
            let processor = AudioChannelProcessor(
                defaultSpeaker: speaker, captureClock: clock,
                vad: FakeVADEngine(speakingWindows: Array(repeating: true, count: 40)),
                recognizer: recognizer, vadConfig: VadChunkedConfig(),
                segmentIDAllocator: segments, idAllocator: sentences, scheduler: scheduler,
                diarizer: nil, eventLog: nil
            )
            let end = 85.0 + Double(index) * 5
            await processor.process(
                rawSamples: Array(repeating: 0.1, count: 40 * 512),
                inputSampleRate: 16_000, chunkEndSeconds: end
            )
            await processor.flush()
            let snapshot = await scheduler.snapshot()
            let sentence = try XCTUnwrap(snapshot.sentences.last)
            XCTAssertEqual(sentence.sourceText, "Preserve every spoken tail word.")
            XCTAssertEqual(sentence.segmentID, 50 + index)
            XCTAssertEqual(sentence.startSeconds, end - 1.28, accuracy: 0.001)
            XCTAssertEqual(sentence.endSeconds, end, accuracy: 0.001)
        }
        await scheduler.stop()
    }

    private func sourceSwitchCoordinator(
        source: AudioSourceMode = .system,
        models: URL = EngineSettings.defaultModelsDirectoryURL,
        speakerLabels: Bool = false,
        system: SwitchSystemCapture,
        microphone: SwitchMicrophoneCapture
    ) throws -> CaptureCoordinator {
        guard FileManager.default.fileExists(atPath: models.appending(path: ModelManifest.parakeetEncoderRelativePath).path) else {
            throw XCTSkip("Local Parakeet/Silero models are required for capture-boundary integration tests.")
        }
        let defaults = Phase2Fixture.defaults(self)
        let settings = EngineSettings(defaults: defaults)
        settings.translateToChinese = false
        settings.audioSource = source
        settings.speakerLabelsEnabled = speakerLabels
        settings.modelsDirectoryPath = models.path
        let coordinator = CaptureCoordinator(
            speechVocabularySettings: SpeechVocabularySettings(defaults: defaults),
            engineSettings: settings, defaults: defaults,
            makeSystemCapture: { _, _ in system },
            makeMicrophoneCapture: { microphone }
        )
        coordinator.history = try Phase2Fixture.history()
        return coordinator
    }

    func testRecordingSourceSwitchMatrixAndMutePolicy() async throws {
        let system = SwitchSystemCapture()
        let microphone = SwitchMicrophoneCapture()
        let coordinator = try sourceSwitchCoordinator(system: system, microphone: microphone)
        await coordinator.startGlobal()
        XCTAssertEqual(coordinator.sessionState, .recording, coordinator.statusMessage)
        let meetingID = coordinator.activeRecordID
        for mode in [AudioSourceMode.both, .system, .microphone, .system, .both, .microphone, .both] {
            await coordinator.setAudioSource(mode)
            XCTAssertEqual(coordinator.audioSource, mode)
            XCTAssertEqual(system.isRunning, mode.includesSystemAudio)
            XCTAssertEqual(microphone.isRunning, mode.includesMicrophone)
            XCTAssertEqual(coordinator.captionMyMic, mode.includesMicrophone)
            XCTAssertEqual(coordinator.sessionState, .recording)
            XCTAssertEqual(coordinator.activeRecordID, meetingID)
        }
        await coordinator.setCaptionMyMic(false)
        await coordinator.setAudioSource(.microphone)
        XCTAssertFalse(microphone.isRunning)
        XCTAssertFalse(coordinator.captionMyMic)
        XCTAssertEqual(coordinator.statusMessage, String(localized: "Microphone muted"))
        await coordinator.setAudioSource(.both)
        XCTAssertFalse(microphone.isRunning, "Both/Microphone transitions preserve explicit mute")
        await coordinator.pause()
        await coordinator.setAudioSource(.system)
        await coordinator.setAudioSource(.microphone)
        XCTAssertTrue(coordinator.captionMyMic)
        XCTAssertFalse(microphone.isRunning, "Paused source changes cannot start capture")
        await coordinator.setCaptionMyMic(false)
        await coordinator.resume()
        XCTAssertEqual(coordinator.sessionState, .recording)
        XCTAssertFalse(microphone.isRunning, "Resume must preserve mute")
        await coordinator.stop()
    }

    func testFailedSourceStartsPreservePreviousCaptureAndPreferences() async throws {
        let system = SwitchSystemCapture()
        let microphone = SwitchMicrophoneCapture()
        let coordinator = try sourceSwitchCoordinator(system: system, microphone: microphone)
        await coordinator.startGlobal()
        microphone.failsToStart = true
        for mode in [AudioSourceMode.both, .microphone] {
            await coordinator.setAudioSource(mode)
            XCTAssertEqual(coordinator.audioSource, .system)
            XCTAssertFalse(coordinator.captionMyMic)
            XCTAssertTrue(system.isRunning)
            XCTAssertFalse(microphone.isRunning)
            XCTAssertEqual(coordinator.sessionState, .recording)
            XCTAssertTrue(coordinator.statusMessage.contains(URLError(.noPermissionsToReadFile).localizedDescription))
        }
        microphone.failsToStart = false
        await coordinator.setAudioSource(.microphone)
        system.failsToStart = true
        for mode in [AudioSourceMode.system, .both] {
            await coordinator.setAudioSource(mode)
            XCTAssertEqual(coordinator.audioSource, .microphone)
            XCTAssertTrue(coordinator.captionMyMic)
            XCTAssertFalse(system.isRunning)
            XCTAssertTrue(microphone.isRunning)
            XCTAssertEqual(coordinator.sessionState, .recording)
        }
        await coordinator.stop()
    }

    func testMutedStartAndMuteTransitionWaitBeforePause() async throws {
        for source in [AudioSourceMode.microphone, .both] {
            let system = SwitchSystemCapture()
            let microphone = SwitchMicrophoneCapture()
            let coordinator = try sourceSwitchCoordinator(
                source: source, system: system, microphone: microphone
            )
            await coordinator.setCaptionMyMic(false)
            await coordinator.startGlobal()
            XCTAssertEqual(coordinator.sessionState, .recording)
            XCTAssertFalse(microphone.isRunning)
            let gate = SourceSwitchGate()
            microphone.startGate = { await gate.enter() }
            let unmute = Task { await coordinator.setCaptionMyMic(true) }
            await gate.waitUntilEntered()
            XCTAssertFalse(coordinator.canSwitchAudioSource)
            let pause = Task { await coordinator.pause() }
            await Task.yield()
            XCTAssertEqual(coordinator.sessionState, .recording)
            gate.release()
            await unmute.value
            let saved = await pause.value
            XCTAssertTrue(saved)
            XCTAssertEqual(coordinator.sessionState, .paused)
            XCTAssertFalse(microphone.isRunning)
            XCTAssertFalse(system.isRunning)
        }
    }

    func testRetiredMicrophoneErrorCannotMuteReopenedChannel() async throws {
        let system = SwitchSystemCapture()
        let microphone = SwitchMicrophoneCapture()
        let coordinator = try sourceSwitchCoordinator(
            source: .both, system: system, microphone: microphone
        )
        await coordinator.startGlobal()
        let retiredError = try XCTUnwrap(microphone.onError)
        await coordinator.setAudioSource(.system)
        await coordinator.setAudioSource(.both)
        retiredError(URLError(.unknown))
        for _ in 0..<10 { await Task.yield() }
        XCTAssertTrue(coordinator.captionMyMic)
        XCTAssertTrue(microphone.isRunning)
        XCTAssertEqual(coordinator.statusMessage, coordinator.listeningStatusText())
        await coordinator.stop()
    }

    func testSwitchGateRejectsRapidChangesAndLifecycleWaits() async throws {
        for action in ["pause", "stop", "quit"] {
            let system = SwitchSystemCapture()
            let microphone = SwitchMicrophoneCapture()
            let coordinator = try sourceSwitchCoordinator(system: system, microphone: microphone)
            await coordinator.startGlobal()
            let gate = SourceSwitchGate()
            microphone.startGate = { await gate.enter() }
            let switching = Task { await coordinator.setAudioSource(.both) }
            await gate.waitUntilEntered()
            XCTAssertTrue(coordinator.isSwitchingAudioSource)
            XCTAssertFalse(coordinator.canSwitchAudioSource)
            await coordinator.setAudioSource(.microphone)
            await coordinator.setCaptionMyMic(true)
            XCTAssertEqual(coordinator.audioSource, .system)
            let teardown = Task {
                if action == "pause" { _ = await coordinator.pause() }
                else if action == "stop" { await coordinator.stop() }
                else { _ = await coordinator.prepareForTermination() }
            }
            await Task.yield()
            XCTAssertEqual(coordinator.sessionState, .recording, "Teardown must wait for capture startup")
            XCTAssertTrue(system.isRunning)
            gate.release()
            await switching.value
            await teardown.value
            XCTAssertEqual(coordinator.sessionState, action == "stop" ? .idle : .paused)
            XCTAssertFalse(coordinator.isSwitchingAudioSource)
            XCTAssertFalse(system.isRunning)
            XCTAssertFalse(microphone.isRunning)
        }
    }

    func testMicrophoneStartedSessionLoadsSpeakerModelOnDemandOrContinuesWithoutIt() async throws {
        let models = EngineSettings.defaultModelsDirectoryURL
        guard FileManager.default.fileExists(atPath: models.appending(path: ModelManifest.titanetFilename).path) else {
            throw XCTSkip("Local TitaNet model is required for on-demand loading integration.")
        }
        for missing in [false, true] {
            let directory = FileManager.default.temporaryDirectory.appending(path: "SourceSwitchModels-\(UUID())")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            addTeardownBlock { try FileManager.default.removeItem(at: directory) }
            for name in [ModelManifest.sileroVADFilename, ModelManifest.parakeetDir]
                + (missing ? [] : [ModelManifest.titanetFilename]) {
                if name == ModelManifest.parakeetDir {
                    try FileManager.default.createSymbolicLink(
                        at: directory.appending(path: name), withDestinationURL: models.appending(path: name)
                    )
                } else {
                    try FileManager.default.copyItem(
                        at: models.appending(path: name), to: directory.appending(path: name)
                    )
                }
            }
            let system = SwitchSystemCapture()
            let microphone = SwitchMicrophoneCapture()
            let coordinator = try sourceSwitchCoordinator(
                source: .microphone, models: directory, speakerLabels: true,
                system: system, microphone: microphone
            )
            await coordinator.startGlobal()
            XCTAssertEqual(coordinator.sessionState, .recording, coordinator.statusMessage)
            for mode in [AudioSourceMode.system, .microphone, .both] {
                await coordinator.setAudioSource(mode)
                XCTAssertEqual(coordinator.audioSource, mode)
                XCTAssertEqual(coordinator.sessionState, .recording)
                XCTAssertEqual(system.isRunning, mode.includesSystemAudio)
                if missing && mode.includesSystemAudio {
                    XCTAssertTrue(coordinator.statusMessage.contains("TitaNet"))
                }
            }
            await coordinator.pause()
            XCTAssertEqual(coordinator.meetingSpeakerTracker != nil, !missing)
        }
    }

    func testMicrophoneOnlyModeRespectsMuteAndSkipsTitaNetRequirement() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "MicModeTest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }

        let defaults = Phase2Fixture.defaults(self)
        let settings = EngineSettings(defaults: defaults)
        settings.modelsDirectoryPath = dir.path
        settings.speakerLabelsEnabled = true
        settings.translateToChinese = false

        let modelManager = ModelManager(settings: settings)
        let coordinator = CaptureCoordinator(
            speechVocabularySettings: SpeechVocabularySettings(defaults: defaults),
            engineSettings: settings,
            modelManager: modelManager,
            defaults: defaults
        )

        // Switching to .microphone with speakerLabelsEnabled == true must NOT require TitaNet!
        await coordinator.setAudioSource(.microphone)
        XCTAssertFalse(settings.needsDiarization)
        XCTAssertEqual(Set(modelManager.missingRequiredGroups.map(\.group)), [.sileroVAD, .parakeet])

        // Mute in .microphone mode must be respected for opening capture and status text.
        XCTAssertTrue(CaptureCoordinator.shouldOpenMicrophone(sourceMode: .microphone, captionMyMic: true))
        await coordinator.setCaptionMyMic(false)
        XCTAssertFalse(coordinator.captionMyMic)
        XCTAssertFalse(CaptureCoordinator.shouldOpenMicrophone(sourceMode: .microphone, captionMyMic: coordinator.captionMyMic))
        XCTAssertEqual(coordinator.listeningStatusText(), String(localized: "Microphone muted"))

        // Switching to .system blocks mic toggle everywhere; switching back to .both re-enables mic.
        await coordinator.setAudioSource(.system)
        XCTAssertFalse(coordinator.captionMyMic)
        await coordinator.setCaptionMyMic(true)
        XCTAssertFalse(coordinator.captionMyMic, "System-only mode must block enabling microphone")
        await coordinator.setAudioSource(.both)
        XCTAssertTrue(coordinator.captionMyMic, "Switching System -> Both while idle must restore captionMyMic")
        XCTAssertTrue(settings.needsDiarization)
    }

    func testPublishNowAwaitsInFlightDebouncedFlushCompletion() async {
        actor PublishGate {
            private var entered = false
            private var enteredCont: CheckedContinuation<Void, Never>?
            private var releaseCont: CheckedContinuation<Void, Never>?
            private(set) var appliedVersions: [UInt64] = []
            private(set) var appliedTexts: [[String]] = []

            func onPublish(_ snapshot: SubtitleBoardSnapshot) async {
                if !entered {
                    entered = true
                    enteredCont?.resume()
                    enteredCont = nil
                    await withCheckedContinuation { releaseCont = $0 }
                }
                appliedVersions.append(snapshot.version)
                appliedTexts.append(snapshot.sentences.map(\.sourceText))
            }

            func waitUntilFirstPublishEntered() async {
                if entered { return }
                await withCheckedContinuation { enteredCont = $0 }
            }

            func releaseFirstPublish() {
                releaseCont?.resume()
                releaseCont = nil
            }
        }

        let gate = PublishGate()
        let scheduler = TranslationScheduler(
            draft: nil,
            llm: nil,
            translateEnabled: false,
            publishInterval: .milliseconds(10),
            onPublish: { snap in
                await gate.onPublish(snap)
            }
        )

        // Trigger a debounced flush and suspend inside onPublish.
        await scheduler.handle(
            .final(sid: 0, text: "First line.", segmentID: 0, startSeconds: 0.0, endSeconds: 1.0),
            defaultSpeaker: .remote
        )
        await gate.waitUntilFirstPublishEntered()

        // While the first publish is suspended, append a second line, stop, and invoke publishNow().
        await scheduler.handle(
            .final(sid: 1, text: "Final line.", segmentID: 2, startSeconds: 2.0, endSeconds: 3.0),
            defaultSpeaker: .remote
        )
        await scheduler.stop()

        let publishFinished = OSAllocatedUnfairLock(initialState: false)
        let publishTask = Task {
            await scheduler.publishNow()
            publishFinished.withLock { $0 = true }
        }

        // Give publishTask time to reach the gate; it MUST NOT return while in-flight onPublish is still suspended.
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(publishFinished.withLock { $0 }, "publishNow() must await in-flight flushPublish() before returning")

        await gate.releaseFirstPublish()
        await publishTask.value

        let texts = await gate.appliedTexts
        XCTAssertEqual(texts.last, ["First line.", "Final line."],
                       "Latest snapshot must have finished applying before publishNow() returned")
    }

    func testModelDownloaderProxyParsingRangeValidationAndStallFailover() async throws {
        // 1. Proxy parsing: nil when empty, independent HTTPS vs HTTP resolution, SOCKS5/SOCKS5h, explicit HTTP+HTTPS.
        XCTAssertNil(URLSessionModelDownloader.environmentProxyDictionary(from: [:]))

        let socksDefault = URLSessionModelDownloader.environmentProxyDictionary(from: [
            "HTTPS_PROXY": "   ",
            "ALL_PROXY": "socks5://127.0.0.1",
        ])
        XCTAssertEqual(socksDefault?[kCFNetworkProxiesSOCKSEnable as String] as? Int, 1)
        XCTAssertEqual(socksDefault?[kCFNetworkProxiesSOCKSProxy as String] as? String, "127.0.0.1")
        XCTAssertEqual(socksDefault?[kCFNetworkProxiesSOCKSPort as String] as? Int, 1080)
        XCTAssertNil(socksDefault?[kCFNetworkProxiesHTTPSEnable as String])

        // Empty HTTPS_PROXY + HTTP_PROXY + SOCKS ALL_PROXY must NEVER let HTTP_PROXY override ALL_PROXY for HTTPS.
        let independentProtocols = URLSessionModelDownloader.environmentProxyDictionary(from: [
            "HTTPS_PROXY": "",
            "HTTP_PROXY": "http://127.0.0.1:7891",
            "ALL_PROXY": "socks5://127.0.0.1:1080",
        ])
        XCTAssertEqual(independentProtocols?[kCFNetworkProxiesSOCKSEnable as String] as? Int, 1)
        XCTAssertEqual(independentProtocols?[kCFNetworkProxiesSOCKSProxy as String] as? String, "127.0.0.1")
        XCTAssertEqual(independentProtocols?[kCFNetworkProxiesSOCKSPort as String] as? Int, 1080)
        XCTAssertNil(independentProtocols?[kCFNetworkProxiesHTTPSEnable as String])
        XCTAssertEqual(independentProtocols?[kCFNetworkProxiesHTTPEnable as String] as? Int, 1)
        XCTAssertEqual(independentProtocols?[kCFNetworkProxiesHTTPPort as String] as? Int, 7891)

        let socks5hExplicit = URLSessionModelDownloader.environmentProxyDictionary(from: [
            "HTTPS_PROXY": "socks5h://proxy.local:1086",
        ])
        XCTAssertEqual(socks5hExplicit?[kCFNetworkProxiesSOCKSProxy as String] as? String, "proxy.local")
        XCTAssertEqual(socks5hExplicit?[kCFNetworkProxiesSOCKSPort as String] as? Int, 1086)
        XCTAssertNil(socks5hExplicit?[kCFNetworkProxiesHTTPEnable as String])

        let httpAndHttps = URLSessionModelDownloader.environmentProxyDictionary(from: [
            "HTTPS_PROXY": "http://127.0.0.1:7890",
            "HTTP_PROXY": "127.0.0.1:7891",
        ])
        XCTAssertEqual(httpAndHttps?[kCFNetworkProxiesHTTPSProxy as String] as? String, "127.0.0.1")
        XCTAssertEqual(httpAndHttps?[kCFNetworkProxiesHTTPSPort as String] as? Int, 7890)
        XCTAssertEqual(httpAndHttps?[kCFNetworkProxiesHTTPPort as String] as? Int, 7891)

        // 2. HTTP 206 Content-Range checks (including existingBytes == 0 & vanished .part), 416 recovery, timeouts, and broken probes.
        let tmp = FileManager.default.temporaryDirectory.appending(path: "URLDownloaderTest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        addTeardownBlock {
            MockDownloadURLProtocol.setHandler(nil)
            try? FileManager.default.removeItem(at: tmp)
        }
        let downloader = URLSessionModelDownloader(
            environment: [:],
            protocolClasses: [MockDownloadURLProtocol.self],
            stallBytesPerSecond: 100_000,
            stallWindowSeconds: 0.3,
            probeDeadlineSeconds: 0.3
        )

        // 2a. Valid 206 resume appends tail bytes cleanly.
        let resumePart = tmp.appending(path: "resume.part")
        try Data("Hello".utf8).write(to: resumePart)
        MockDownloadURLProtocol.setHandler { req in
            XCTAssertEqual(req.value(forHTTPHeaderField: "Range"), "bytes=5-")
            return .init(statusCode: 206, headers: ["Content-Range": "bytes 5-9/10"], chunks: [Data("World".utf8)])
        }
        let resumeResult = await downloader.downloadFile(from: "https://example.test/file", toPartURL: resumePart, expectedBytes: 10, onProgress: { _ in })
        XCTAssertTrue(resumeResult.success)
        XCTAssertEqual(try Data(contentsOf: resumePart), Data("HelloWorld".utf8))

        // 2b. Mismatched 206 Content-Range discards .part and restarts cleanly from byte 0.
        let mismatchPart = tmp.appending(path: "mismatch.part")
        try Data("Stale".utf8).write(to: mismatchPart)
        let mismatchAttempt = OSAllocatedUnfairLock(initialState: 0)
        MockDownloadURLProtocol.setHandler { req in
            let count = mismatchAttempt.withLock { c -> Int in c += 1; return c }
            if count == 1 {
                return .init(statusCode: 206, headers: ["Content-Range": "bytes 0-9/10"], chunks: [Data("Bad".utf8)])
            }
            XCTAssertNil(req.value(forHTTPHeaderField: "Range"))
            return .init(statusCode: 200, chunks: [Data("FreshBytes".utf8)])
        }
        let mismatchResult = await downloader.downloadFile(from: "https://example.test/mismatch", toPartURL: mismatchPart, expectedBytes: 10, onProgress: { _ in })
        XCTAssertTrue(mismatchResult.success)
        XCTAssertEqual(try Data(contentsOf: mismatchPart), Data("FreshBytes".utf8))

        // 2c. existingBytes == 0 with malformed 206 Content-Range (bytes 5-9/10) rejects and retries cleanly.
        let zeroBad206Part = tmp.appending(path: "zero-bad206.part")
        let zeroBadAttempt = OSAllocatedUnfairLock(initialState: 0)
        MockDownloadURLProtocol.setHandler { _ in
            let count = zeroBadAttempt.withLock { c -> Int in c += 1; return c }
            if count == 1 {
                return .init(statusCode: 206, headers: ["Content-Range": "bytes 5-9/10"], chunks: [Data("Tail!".utf8)])
            }
            return .init(statusCode: 200, chunks: [Data("0123456789".utf8)])
        }
        let zeroBadResult = await downloader.downloadFile(from: "https://example.test/zero206", toPartURL: zeroBad206Part, expectedBytes: 10, onProgress: { _ in })
        XCTAssertTrue(zeroBadResult.success)
        XCTAssertEqual(try Data(contentsOf: zeroBad206Part), Data("0123456789".utf8))

        // 2d. Vanished .part mid-resume fails O_APPEND open and cleanly restarts from byte 0 instead of writing tail at 0.
        let vanishedPart = tmp.appending(path: "vanished.part")
        try Data("Hello".utf8).write(to: vanishedPart)
        let vanishedAttempt = OSAllocatedUnfairLock(initialState: 0)
        MockDownloadURLProtocol.setHandler { req in
            let count = vanishedAttempt.withLock { c -> Int in c += 1; return c }
            if count == 1 {
                try? FileManager.default.removeItem(at: vanishedPart)
                return .init(statusCode: 206, headers: ["Content-Range": "bytes 5-9/10"], chunks: [Data("World".utf8)])
            }
            XCTAssertNil(req.value(forHTTPHeaderField: "Range"))
            return .init(statusCode: 200, chunks: [Data("FullReload".utf8)])
        }
        let vanishedResult = await downloader.downloadFile(from: "https://example.test/vanished", toPartURL: vanishedPart, expectedBytes: 10, onProgress: { _ in })
        XCTAssertTrue(vanishedResult.success)
        XCTAssertEqual(try Data(contentsOf: vanishedPart), Data("FullReload".utf8))

        // 2e. HTTP 416 deletes .part and retries cleanly from byte 0.
        let r416Part = tmp.appending(path: "r416.part")
        try Data("Bad!".utf8).write(to: r416Part)
        let r416Attempt = OSAllocatedUnfairLock(initialState: 0)
        MockDownloadURLProtocol.setHandler { req in
            let count = r416Attempt.withLock { c -> Int in c += 1; return c }
            if count == 1 {
                return .init(statusCode: 416)
            }
            XCTAssertNil(req.value(forHTTPHeaderField: "Range"))
            return .init(statusCode: 200, chunks: [Data("Recovered!".utf8)])
        }
        let r416Result = await downloader.downloadFile(from: "https://example.test/r416", toPartURL: r416Part, expectedBytes: 10, onProgress: { _ in })
        XCTAssertTrue(r416Result.success)
        XCTAssertEqual(try Data(contentsOf: r416Part), Data("Recovered!".utf8))

        // 2f. Sustained stall triggers stall failover immediately.
        let stallPart = tmp.appending(path: "stall.part")
        MockDownloadURLProtocol.setHandler { _ in
            .init(statusCode: 200, chunks: [Data("x".utf8), Data("y".utf8), Data("z".utf8)], delayPerChunkSeconds: 0.25)
        }
        let stallResult = await downloader.downloadFile(from: "https://example.test/stall", toPartURL: stallPart, expectedBytes: 10, onProgress: { _ in })
        XCTAssertFalse(stallResult.success)
        XCTAssertTrue(stallResult.errorDescription.contains("Stalled"), "Expected stall error: \(stallResult.errorDescription)")

        // 2g. NSURLErrorTimedOut maps immediately to .stalled (single attempt, no 3x retry loop).
        let timeoutPart = tmp.appending(path: "timeout.part")
        let timeoutAttempts = OSAllocatedUnfairLock(initialState: 0)
        MockDownloadURLProtocol.setHandler { _ in
            timeoutAttempts.withLock { $0 += 1 }
            return .init(statusCode: 0, terminalError: .timedOut)
        }
        let timeoutResult = await downloader.downloadFile(from: "https://example.test/timeout", toPartURL: timeoutPart, expectedBytes: 10, onProgress: { _ in })
        XCTAssertFalse(timeoutResult.success)
        XCTAssertTrue(timeoutResult.errorDescription.contains("Stalled"), "Expected timedOut -> Stalled: \(timeoutResult.errorDescription)")
        XCTAssertEqual(timeoutAttempts.withLock { $0 }, 1, "Timeout must fail over immediately without 3x retries")

        // 2h. Broken probe that disconnects after > 64 KB with a network error scores 0.0.
        let brokenMirror = ModelManifest.Mirror(name: "Broken", baseURL: "https://broken.test", browseURL: "https://broken.test")
        MockDownloadURLProtocol.setHandler { _ in
            .init(statusCode: 206, chunks: [Data(repeating: 0x55, count: 100_000)], terminalError: .networkConnectionLost)
        }
        let brokenSpeed = await downloader.probeSpeed(mirror: brokenMirror)
        XCTAssertEqual(brokenSpeed, 0.0, "Errored probe must return speed 0 even after >64 KB")
        MockDownloadURLProtocol.setHandler(nil)
    }

    func testModelManagerCancelThenImmediateRetryIsolatesAttemptsAndRefreshesCompletedStatus() async throws {
        // Deterministically wait until the first probe starts before calling cancelDownload().
        actor GatedMockDownloader: ModelFileDownloader {
            private var callCount = 0
            private var probeEntered = false
            private var probeEnteredCont: CheckedContinuation<Void, Never>?

            func waitForFirstProbeStart() async {
                if probeEntered { return }
                await withCheckedContinuation { probeEnteredCont = $0 }
            }

            func probeFastestMirrors() async -> [ModelManifest.Mirror] {
                callCount += 1
                if callCount == 1 {
                    probeEntered = true
                    probeEnteredCont?.resume()
                    probeEnteredCont = nil
                    try? await Task.sleep(for: .seconds(5))
                }
                return [ModelManifest.huggingFace]
            }

            func downloadFile(
                from url: String,
                toPartURL partURL: URL,
                expectedBytes: Int64,
                onProgress: @escaping @Sendable (Int64) -> Void
            ) async -> ModelDownloadOutcome {
                let data = Data(repeating: 0x41, count: Int(expectedBytes))
                try? data.write(to: partURL)
                onProgress(expectedBytes)
                return ModelDownloadOutcome(success: true, errorDescription: "")
            }
        }

        let dir = FileManager.default.temporaryDirectory.appending(path: "ModelCancelRetry-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }

        // Pre-populate Parakeet files so only Silero VAD (643 KB) is missing initially.
        for entry in ModelManifest.files(in: .parakeet) {
            let fileURL = dir.appending(path: entry.relativePath)
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            XCTAssertTrue(FileManager.default.createFile(atPath: fileURL.path, contents: nil))
            let fh = try FileHandle(forWritingTo: fileURL)
            try fh.truncate(atOffset: UInt64(entry.expectedBytes))
            try fh.close()
        }

        let defaults = Phase2Fixture.defaults(self)
        let settings = EngineSettings(defaults: defaults)
        settings.modelsDirectoryPath = dir.path
        settings.translateToChinese = false
        settings.speakerLabelsEnabled = false

        let downloader = GatedMockDownloader()
        let manager = ModelManager(settings: settings, downloader: downloader)
        manager.startDownload()
        XCTAssertTrue(manager.isDownloading)
        await downloader.waitForFirstProbeStart()

        // Simulate a file having finished right before cancelDownload() — cancelDownload() must refreshStatus().
        let vadEntry = try XCTUnwrap(ModelManifest.files(in: .sileroVAD).first)
        let vadURL = dir.appending(path: vadEntry.relativePath)
        try Data(repeating: 0x42, count: Int(vadEntry.expectedBytes)).write(to: vadURL)
        manager.cancelDownload()
        XCTAssertEqual(manager.downloadProgress.state, .cancelled)
        XCTAssertTrue(manager.allRequiredModelsReady, "cancelDownload() must immediately refresh already-installed groups")

        // Remove VAD again and exercise Cancel -> immediate Retry isolation.
        try FileManager.default.removeItem(at: vadURL)
        manager.refreshStatus()
        XCTAssertFalse(manager.allRequiredModelsReady)
        manager.startDownload()
        XCTAssertTrue(manager.isDownloading)

        await manager.activeDownloadTask?.value
        XCTAssertEqual(manager.downloadProgress.state, .completed)
        XCTAssertTrue(manager.allRequiredModelsReady)
    }

    // MARK: - ModelManager & LlamaServerManager

    func testModelManagerRequiredGroupsAdaptToActiveSettings() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "ModelManagerTest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }

        let defaults = Phase2Fixture.defaults(self)
        let settings = EngineSettings(defaults: defaults)
        settings.modelsDirectoryPath = dir.path
        settings.translateToChinese = true
        settings.draftTranslationEnabled = true
        settings.speakerLabelsEnabled = true

        let manager = ModelManager(settings: settings)
        XCTAssertEqual(Set(manager.missingRequiredGroups.map(\.group)), [.sileroVAD, .parakeet, .titanet, .opusMT, .qwen])

        // English-only without diarization requires ONLY Silero VAD + Parakeet.
        settings.translateToChinese = false
        settings.speakerLabelsEnabled = false
        manager.refreshStatus()
        XCTAssertEqual(Set(manager.missingRequiredGroups.map(\.group)), [.sileroVAD, .parakeet])
    }

    func testLlamaServerLowPowerArgumentsProbeHelpFlags() {
        let help = "Usage: llama-server --poll N --cache-ram N --ctx-checkpoints N"
        let args = LlamaServerManager.lowPowerArguments(threads: 2, promptCache: false, helpText: help)
        XCTAssertEqual(args, ["-t", "2", "-tb", "2", "--poll", "0", "--cache-ram", "0", "--ctx-checkpoints", "0"])

        let cachedArgs = LlamaServerManager.lowPowerArguments(threads: 2, promptCache: true, helpText: help)
        XCTAssertEqual(cachedArgs, ["-t", "2", "-tb", "2", "--poll", "0"])

        let olderHelp = "Usage: llama-server --port N"
        XCTAssertEqual(LlamaServerManager.lowPowerArguments(threads: 2, promptCache: false, helpText: olderHelp), ["-t", "2", "-tb", "2"])
    }

    // MARK: - Floating Subtitle Overlay Presentation

    func testFloatingSubtitlePanelSupportsStackedSideBySideAndClickThroughLock() async throws {
        let defaults = Phase2Fixture.defaults(self)
        let settings = EngineSettings(defaults: defaults)
        let coordinator = CaptureCoordinator(
            speechVocabularySettings: SpeechVocabularySettings(defaults: defaults),
            engineSettings: settings,
            defaults: defaults
        )
        var s0 = Section(id: 0, speaker: .remote(label: "S1"))
        s0.startOffsetSec = 0
        s0.endOffsetSec = 2
        s0.committedSource = ["Welcome to the sprint review."]
        s0.committedTarget = "欢迎参加冲刺评审。"
        s0.targetText = "欢迎参加冲刺评审。"
        s0.contentState = .sealed
        s0.translationState = .done
        coordinator.store.upsert(s0)

        for layout in OverlayLayout.allCases {
            settings.overlayLayout = layout
            let view = FloatingSubtitleView(
                coordinator: coordinator,
                settings: settings,
                onApplyWindowBehavior: {},
                onLockClickThrough: { settings.overlayClickThrough = true },
                onReturnToMainWindow: {},
                onClose: {}
            )
            let host = NSHostingView(rootView: view)
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 760, height: 220),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
            window.close()
        }

        let controller = FloatingSubtitlePanelController(
            coordinator: coordinator,
            settings: settings,
            onShowMainWindow: {}
        )
        controller.show()
        XCTAssertTrue(controller.isVisible)
        controller.setClickThrough(true)
        XCTAssertTrue(settings.overlayClickThrough)
        controller.toggleClickThrough()
        XCTAssertFalse(settings.overlayClickThrough)
        controller.hide()
        XCTAssertFalse(controller.isVisible)
    }
}
