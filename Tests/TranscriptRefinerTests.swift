import XCTest
@testable import SameWave

@MainActor
final class TranscriptRefinerTests: XCTestCase {
    func testBatchingHonorsLineLimit() {
        let lines = (0..<5).map { makeLine(index: $0, text: "x") }

        let batches = TranscriptRefiner.makeBatches(
            lines,
            maxLines: 2,
            maxCharacters: 100
        )

        XCTAssertEqual(batches.map(\.count), [2, 2, 1])
    }

    func testBatchingStartsNewBatchBeforeCharacterLimitIsExceeded() {
        let lines = [
            makeLine(index: 0, text: "abc"),
            makeLine(index: 1, text: "def")
        ]

        let batches = TranscriptRefiner.makeBatches(
            lines,
            maxLines: 8,
            maxCharacters: 5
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
