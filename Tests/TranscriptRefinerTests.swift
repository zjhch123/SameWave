import XCTest
@testable import SameWave

@MainActor
final class TranscriptRefinerTests: XCTestCase {
    func testDynamicBatchPlansRespectContextAndOutputCaps() {
        for (budget, translatedCap) in [(16_000, 6_075), (32_000, 12_000), (200_000, 12_000), (1_000_000, 12_000)] {
            let plan = TranscriptRefiner.batchPlan(totalLines: 355, totalCharacters: 13_707,
                                                   contextTokenBudget: budget, translateToChinese: true)
            XCTAssertEqual(plan.maxBatchCharacters, translatedCap)
            XCTAssertEqual(plan.targetBatchCharacters, 3_500)
            XCTAssertEqual(plan.targetBatchLines, 89)
        }
        let short = TranscriptRefiner.batchPlan(totalLines: 30, totalCharacters: 1_200, translateToChinese: true)
        XCTAssertEqual(short.targetBatchLines, 40)
        XCTAssertGreaterThanOrEqual(short.targetBatchCharacters, 1_200)
        let long = TranscriptRefiner.batchPlan(totalLines: 1_200, totalCharacters: 48_000, translateToChinese: true)
        XCTAssertEqual(long.targetBatchLines, 120)
        XCTAssertEqual(long.targetBatchCharacters, 12_000)
        XCTAssertEqual(
            TranscriptRefiner.batchPlan(totalLines: 500, totalCharacters: 100_000,
                                        contextTokenBudget: 1_000_000, translateToChinese: false).maxBatchCharacters,
            18_000
        )
    }

    func testAudited355LineShapeBalancesIntoFourBatchesInsteadOfTinyTail() {
        let lengths = [
            8, 4, 4, 9, 52, 23, 5, 35, 64, 76, 20, 8, 5, 48, 56, 52, 12, 28, 40, 52, 7, 33, 31, 37,
            75, 32, 28, 21, 20, 21, 73, 18, 40, 69, 7, 26, 93, 16, 94, 37, 12, 64, 36, 103, 28, 11, 17, 80,
            51, 22, 4, 9, 129, 16, 11, 125, 71, 32, 2, 73, 45, 51, 25, 28, 64, 129, 10, 47, 10, 20, 32, 35,
            2, 5, 23, 4, 33, 17, 97, 18, 11, 53, 13, 86, 24, 38, 108, 45, 5, 73, 6, 19, 75, 86, 24, 9,
            121, 76, 5, 20, 43, 114, 5, 4, 8, 51, 63, 32, 45, 6, 5, 7, 62, 21, 8, 5, 30, 17, 57, 50,
            91, 44, 6, 59, 23, 88, 2, 34, 43, 42, 27, 14, 2, 71, 7, 30, 28, 68, 31, 29, 29, 54, 137, 96,
            53, 57, 29, 3, 123, 21, 70, 17, 165, 87, 142, 25, 36, 5, 5, 53, 4, 56, 54, 26, 22, 90, 18, 59,
            25, 63, 10, 64, 56, 20, 154, 71, 2, 36, 91, 20, 57, 78, 24, 102, 53, 38, 50, 104, 43, 45, 46, 33,
            81, 10, 47, 108, 65, 48, 45, 73, 8, 16, 78, 49, 36, 55, 11, 2, 16, 19, 7, 2, 2, 67, 31, 5,
            8, 2, 74, 2, 121, 4, 24, 15, 42, 6, 48, 2, 30, 107, 2, 56, 15, 4, 10, 4, 28, 22, 5, 5,
            39, 34, 5, 36, 27, 15, 19, 1, 15, 48, 4, 11, 6, 18, 25, 98, 23, 81, 56, 58, 106, 76, 62, 22,
            65, 33, 36, 5, 25, 52, 17, 18, 7, 39, 45, 5, 27, 112, 83, 89, 124, 93, 151, 9, 68, 11, 16, 17,
            27, 11, 15, 18, 26, 67, 9, 62, 60, 2, 74, 56, 78, 5, 13, 6, 18, 2, 51, 9, 21, 82, 4, 4,
            39, 19, 55, 85, 47, 23, 33, 48, 21, 3, 71, 10, 59, 5, 6, 2, 18, 79, 8, 8, 5, 5, 5, 29,
            69, 62, 80, 39, 45, 36, 34, 37, 78, 37, 27, 38, 25, 22, 10, 8, 28, 10, 10
        ]
        let lines = lengths.enumerated().map { makeLine(index: $0.offset, text: String(repeating: "x", count: $0.element)) }
        XCTAssertEqual(lengths.count, 355)
        XCTAssertEqual(lengths.reduce(0, +), 13_707)
        for budget in [16_000, 32_000, 200_000, 1_000_000] {
            let batches = TranscriptRefiner.makeBatches(lines, contextTokenBudget: budget, translateToChinese: true)
            XCTAssertEqual(batches.map(\.count), [89, 89, 89, 88])
            XCTAssertTrue(batches.allSatisfy { $0.reduce(0) { $0 + $1.sourceText.count } <= 6_075 })
        }
        let long = (0..<1_200).map { makeLine(index: $0, text: String(repeating: "x", count: 40)) }
        XCTAssertEqual(TranscriptRefiner.makeBatches(long, contextTokenBudget: 200_000, translateToChinese: true).count, 10)
        let short = Array(long.prefix(30))
        XCTAssertEqual(TranscriptRefiner.makeBatches(short, contextTokenBudget: 200_000, translateToChinese: true).count, 1)
    }

    func testShortMeetingUsesOneCombinedRequestAndClearsOmittedFillers() async throws {
        let provider = RefinementTestProvider(omitIndex: 1)
        let refiner = makeRefiner(provider)
        let lines = [makeLine(index: 0, text: "A useful statement."), makeLine(index: 1, text: "Um")]
        let outcome = try await refiner.refine(lines: lines, translateToChinese: true, priorGlossaryJSON: nil)
        let requests = await provider.requests
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests[0].schema, "translated_transcript_batch")
        XCTAssertEqual(outcome.byIndex.count, 2)
        XCTAssertEqual(outcome.byIndex[1]?.source, "")
        XCTAssertEqual(outcome.byIndex[1]?.target, "")
        XCTAssertTrue(requests[0].system.contains("NEVER omit their index"))
    }

    func testMediumMeetingScansGlossaryThenRunsFourBatchesWithIdenticalPrompts() async throws {
        let provider = RefinementTestProvider()
        let refiner = makeRefiner(provider)
        let lines = (0..<355).map { makeLine(index: $0, text: String(repeating: "x", count: $0 < 217 ? 39 : 38)) }
        XCTAssertEqual(lines.reduce(0) { $0 + $1.sourceText.count }, 13_707)
        let outcome = try await refiner.refine(lines: lines, translateToChinese: true,
                                               priorGlossaryJSON: #"[{"term":"Prior","target":"Prior"}]"#)
        let requests = await provider.requests
        XCTAssertEqual(requests.first?.schema, "transcript_glossary")
        let refinements = requests.filter { $0.schema == "translated_transcript_batch" }
        XCTAssertEqual(refinements.count, 4)
        XCTAssertEqual(Set(refinements.map(\.system)).count, 1)
        XCTAssertTrue(refinements.allSatisfy { $0.system.contains("Shared") && $0.system.contains("Prior") })
        XCTAssertEqual(refinements.filter { $0.user.contains("[Previous context (reference only; do not include in output)]") }.count, 3)
        let peak = await provider.peakActive
        XCTAssertEqual(peak, 4)
        XCTAssertEqual(outcome.byIndex.count, 355)
        XCTAssertEqual(refiner.state, .idle)
    }

    func testTruncatedBatchesBisectRecursivelyToSingleLines() async throws {
        let provider = RefinementTestProvider(truncateAbove: 1)
        let outcome = try await makeRefiner(provider).refine(
            lines: (0..<4).map { makeLine(index: $0, text: "A useful statement.") },
            translateToChinese: false, priorGlossaryJSON: nil
        )
        let requests = await provider.requests
        XCTAssertEqual(requests.map(\.indices.count), [4, 2, 1, 1, 2, 1, 1])
        XCTAssertEqual(Set(requests.map(\.system)).count, 1)
        XCTAssertEqual(outcome.byIndex.count, 4)
        XCTAssertTrue(requests.last?.user.contains("Previous context") == true)
    }

    func testGlossaryScanFailureSeedsFirstBatchAndStillRefinesAllLines() async throws {
        let provider = RefinementTestProvider(failGlossary: true)
        let outcome = try await makeRefiner(provider).refine(
            lines: (0..<81).map { makeLine(index: $0, text: "A useful statement.") },
            translateToChinese: true, priorGlossaryJSON: nil
        )
        let requests = await provider.requests
        XCTAssertEqual(requests.first?.schema, "transcript_glossary")
        XCTAssertEqual(requests.count, 4)
        XCTAssertEqual(Set(requests.dropFirst(2).map(\.system)).count, 1)
        XCTAssertEqual(outcome.byIndex.count, 81)
    }

    func testHugeMeetingSkipsFullGlossaryScanAndUsesBoundedConcurrency() async throws {
        let provider = RefinementTestProvider()
        let refiner = makeRefiner(provider, budget: "16,384")
        let outcome = try await refiner.refine(
            lines: (0..<100).map { makeLine(index: $0, text: String(repeating: "x", count: 400)) },
            translateToChinese: true, priorGlossaryJSON: nil
        )
        let requests = await provider.requests
        XCTAssertFalse(requests.contains { $0.schema == "transcript_glossary" })
        XCTAssertTrue(requests.allSatisfy { $0.indices.count <= 120 })
        let peak = await provider.peakActive
        XCTAssertEqual(peak, 4)
        XCTAssertEqual(outcome.byIndex.count, 100)
    }

    private func makeRefiner(_ provider: RefinementTestProvider, budget: String = "") -> TranscriptRefiner {
        let defaults = Phase2Fixture.defaults(self)
        let settings = AISettings(defaults: defaults)
        settings.contextBudgetText = budget
        return TranscriptRefiner(settings: settings, vocabularySettings: SpeechVocabularySettings(defaults: defaults),
                                 providerFactory: { provider })
    }

    func testBatchingHonorsHardLineLimit() {
        let lines = (0..<500).map { makeLine(index: $0, text: "x") }

        let batches = TranscriptRefiner.makeBatches(
            lines,
            contextTokenBudget: 200_000,
            translateToChinese: true
        )

        XCTAssertEqual(batches.map(\.count), [100, 100, 100, 100, 100])
        XCTAssertTrue(batches.allSatisfy { $0.count <= 120 })
    }

    private actor RefinementTestProvider: LLMProvider {
        struct Request: Sendable {
            let system: String
            let user: String
            let schema: String
            let indices: [Int]
        }
        private(set) var requests: [Request] = []
        private(set) var peakActive = 0
        private var active = 0
        let truncateAbove: Int
        let omitIndex: Int?
        let failGlossary: Bool

        init(truncateAbove: Int = .max, omitIndex: Int? = nil, failGlossary: Bool = false) {
            self.truncateAbove = truncateAbove
            self.omitIndex = omitIndex
            self.failGlossary = failGlossary
        }

        func complete(system: String, user: String, schema: LLMResponseSchema) async throws -> String {
            let indices = user.split(separator: "\n").compactMap { line -> Int? in
                guard line.first == "[", let end = line.firstIndex(of: "]") else { return nil }
                return Int(line[line.index(after: line.startIndex)..<end])
            }
            requests.append(Request(system: system, user: user, schema: schema.name, indices: indices))
            active += 1
            peakActive = max(peakActive, active)
            defer { active -= 1 }
            try await Task.sleep(for: .milliseconds(20))
            if schema.name == "transcript_glossary" {
                if failGlossary { throw LLMError.rateLimited }
                return #"{"glossary":[{"term":"Shared","target":"Shared"}]}"#
            }
            if indices.count > truncateAbove { throw LLMError.truncated }
            let target = schema.name == "translated_transcript_batch" ? #""Clean""# : "null"
            let lines = indices.filter { $0 != omitIndex }.map {
                #"{"i":\#($0),"source":"Clean","target":\#(target)}"#
            }.joined(separator: ",")
            return #"{"glossary":[{"term":"Shared","target":"Shared"}],"lines":[\#(lines)]}"#
        }
    }

    func testBatchingStartsNewBatchBeforeCharacterLimitIsExceeded() {
        let lines = [
            makeLine(index: 0, text: String(repeating: "x", count: 4_000)),
            makeLine(index: 1, text: String(repeating: "x", count: 4_000))
        ]

        let batches = TranscriptRefiner.makeBatches(
            lines,
            contextTokenBudget: 16_000,
            translateToChinese: true
        )

        XCTAssertEqual(batches.map(\.count), [1, 1])
    }

    func testTranslationPromptUsesEnglishToSimplifiedChinese() {
        let prompt = TranscriptRefiner.prompt(
            translateToChinese: true,
            configuredVocabulary: ["XPay", "M365 Copilot"],
            glossary: []
        )

        XCTAssertTrue(prompt.contains("The source language is English and the target language is Simplified Chinese"))
        XCTAssertTrue(prompt.contains("target must be in Simplified Chinese"))
        XCTAssertTrue(prompt.contains("JSON object"))
        XCTAssertTrue(prompt.contains("glossary"))
        XCTAssertTrue(prompt.contains("lines"))
        XCTAssertTrue(prompt.contains("- XPay"))
        XCTAssertTrue(prompt.contains("- M365 Copilot"))
        XCTAssertTrue(prompt.contains("do not insert terms absent from the conversation"))
    }

    func testEnglishOnlyPromptExplicitlyDisablesTranslation() {
        let prompt = TranscriptRefiner.prompt(
            translateToChinese: false,
            configuredVocabulary: [],
            glossary: []
        )

        XCTAssertTrue(prompt.contains("Do not translate"))
        XCTAssertTrue(prompt.contains("Return null for target"))
        XCTAssertFalse(prompt.contains("translate it again"))
        XCTAssertTrue(prompt.contains("(No user vocabulary)"))
    }

    func testDecodedLineStripsEchoedSpeakerPrefixesIncludingDiarizedLabels() throws {
        let data = try XCTUnwrap(
            #"{"i":3,"source":" S1: Let's ship Friday.","target":"S1: 我们周五发布。"}"#
                .data(using: .utf8)
        )

        let line = try JSONDecoder().decode(TranscriptRefiner.RefinedLine.self, from: data)

        XCTAssertEqual(line.source, "Let's ship Friday.")
        XCTAssertEqual(line.target, "我们周五发布。")
        XCTAssertEqual(TranscriptRefiner.strippingSpeakerPrefix(from: " 对方： 不。"), "不。")
        XCTAssertEqual(TranscriptRefiner.strippingSpeakerPrefix(from: "Other party: No."), "No.")
    }

    func testSpeakerPrefixCleanupDoesNotStripOrdinaryFirstPersonText() {
        XCTAssertEqual(
            TranscriptRefiner.strippingSpeakerPrefix(from: "我觉得这个方案可行。"),
            "我觉得这个方案可行。"
        )
        XCTAssertEqual(
            TranscriptRefiner.strippingSpeakerPrefix(from: "Me too."),
            "Me too."
        )
    }

    func testResponseSchemaFixesTargetTypeForEachMode() throws {
        XCTAssertEqual(
            try targetType(in: TranscriptRefiner.responseSchema(needsTranslation: true)),
            "string"
        )
        XCTAssertEqual(
            try targetType(in: TranscriptRefiner.responseSchema(needsTranslation: false)),
            "null"
        )
    }

    private func targetType(in schema: LLMResponseSchema) throws -> String {
        let data = try OpenAICompatibleProvider.makeRequestBody(
            model: "test-model",
            system: "system",
            user: "user",
            temperature: 0.3,
            schema: schema
        )
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let responseFormat = try XCTUnwrap(body["response_format"] as? [String: Any])
        let jsonSchema = try XCTUnwrap(responseFormat["json_schema"] as? [String: Any])
        let root = try XCTUnwrap(jsonSchema["schema"] as? [String: Any])
        let properties = try XCTUnwrap(root["properties"] as? [String: Any])
        let lines = try XCTUnwrap(properties["lines"] as? [String: Any])
        let items = try XCTUnwrap(lines["items"] as? [String: Any])
        let lineProperties = try XCTUnwrap(items["properties"] as? [String: Any])
        let target = try XCTUnwrap(lineProperties["target"] as? [String: Any])
        return try XCTUnwrap(target["type"] as? String)
    }

    private func makeLine(index: Int, text: String) -> TranscriptLine {
        TranscriptLine(
            speaker: .remote,
            sourceText: text,
            targetText: "",
            spokenAt: .now,
            orderIndex: index,
            sectionId: index
        )
    }
}
