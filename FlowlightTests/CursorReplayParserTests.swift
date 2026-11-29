import XCTest
@testable import Flowlight

final class CursorReplayParserTests: XCTestCase {
    private let sessionID = UUID()

    func testPromptWrapperProjectsTextWithoutIdentityOrTime() throws {
        let bytes = line(#"{"role":"user","message":{"content":[{"type":"text","text":"<timestamp>Saturday, Sep 20, 2026, 10:12 AM (UTC+8)</timestamp>\n<user_query>\nAdd a retry.\n</user_query>"}]}}"#)
        guard case .record(.record(let record), let confirmsSession) = CursorReplayParser.parse(bytes, sessionID: sessionID),
              case .event(let event) = record.content else {
            return XCTFail("Expected a Cursor message")
        }
        XCTAssertFalse(confirmsSession)
        XCTAssertNil(record.writtenAt)
        XCTAssertNil(event.itemID)
        XCTAssertNil(event.threadID)
        XCTAssertEqual(event.kind, .userMessage)
        XCTAssertEqual(event.step.metadata.textUTF8Bytes, "Add a retry.".utf8.count)
        XCTAssertEqual(CursorReplayParser.sections(bytes, sessionID: sessionID, kind: .userMessage).map(\.text), ["Add a retry."])
        XCTAssertTrue(CursorReplayParser.sections(bytes, sessionID: sessionID, kind: .assistantMessage).isEmpty)
    }

    func testAssistantTextSurvivesMixedLineWithoutToolPayload() {
        let bytes = line(#"{"role":"assistant","message":{"content":[{"type":"text","text":"I'll read the client."},{"type":"tool_use","name":"Read","input":{"path":"private-fixture-path"}}]}}"#)
        guard case .record(.record(let record), false) = CursorReplayParser.parse(bytes, sessionID: sessionID),
              case .event(let event) = record.content else {
            return XCTFail("Expected only the assistant's text")
        }
        XCTAssertEqual(event.kind, .assistantMessage)
        XCTAssertNil(event.callID)
        XCTAssertEqual(CursorReplayParser.sections(bytes, sessionID: sessionID, kind: .assistantMessage).map(\.text), ["I'll read the client."])
        XCTAssertTrue(CursorReplayParser.sections(bytes, sessionID: sessionID, kind: .toolCall).isEmpty)
        assertSkipped(#"{"role":"assistant","message":{"content":[{"type":"thinking","text":"private-fixture-thinking"},{"type":"tool_use","name":"Read","input":{"path":"private-fixture-path"}}]}}"#, as: .ignored)
        assertSkipped(#"{"type":"turn_ended","status":"success"}"#, as: .ignored)
    }

    func testRejectsMalformedAndUnsupportedRecordsWithinBounds() {
        assertSkipped(#"{"role":"user","role":"assistant","message":{"content":[]}}"#, as: .malformed)
        assertSkipped(#"{"role":"user","message":{"content":[{"type":"text","text":7}]}}"#, as: .malformed)
        assertSkipped(#"{"type":"user","sessionId":"aaaaaaaa-1111-4222-8333-444444444444","message":{"role":"user","content":[{"type":"text","text":"Other format"}]}}"#, as: .unknown)
        assertSkipped(#"{"role":"user","message":{"content":[{"type":"text","text":"   "}]}}"#, as: .ignored)
        let blocks = Array(repeating: #"{"type":"text","text":"x"}"#, count: 129).joined(separator: ",")
        assertSkipped("{\"role\":\"user\",\"message\":{\"content\":[\(blocks)]}}", as: .unknown)
        assertSkipped(String(repeating: " ", count: ReplayJSONLFramer.defaultMaximumLineBytes + 1), as: .tooBig)
    }

    func testExcerptRedactsCredentialsAndNativeIDs() {
        let fragments = line(#"{"role":"assistant","message":{"content":[{"type":"text","text":"sk-abc"},{"type":"text","text":"defghijklmnop"}]}}"#)
        XCTAssertEqual(CursorReplayParser.sections(fragments, sessionID: sessionID, kind: .assistantMessage).map(\.text), ["[Redacted]"])
        let identifiers = line(#"{"role":"assistant","message":{"content":[{"type":"text","text":"Session aaaaaaaa-1111-4222-8333-444444444444"}]}}"#)
        XCTAssertEqual(CursorReplayParser.sections(identifiers, sessionID: sessionID, kind: .assistantMessage).map(\.text), ["Session [Redacted]"])
    }

    private func line(_ value: String) -> Data { Data(value.utf8) }

    private func assertSkipped(_ value: String, as expected: CodexRolloutParseResult,
                               file: StaticString = #filePath, line sourceLine: UInt = #line) {
        let bytes = line(value)
        guard case .record(let result, false) = CursorReplayParser.parse(bytes, sessionID: sessionID) else {
            return XCTFail("Expected a skipped record", file: file, line: sourceLine)
        }
        XCTAssertEqual(result, expected, file: file, line: sourceLine)
        XCTAssertTrue(CursorReplayParser.sections(bytes, sessionID: sessionID, kind: .userMessage).isEmpty,
                      file: file, line: sourceLine)
    }
}
