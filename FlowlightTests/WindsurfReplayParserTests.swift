import XCTest
@testable import Flowlight

final class WindsurfReplayParserTests: XCTestCase {
    func testPublicFixtureProjectsOnlyCompletedMessageText() {
        // TAP-Runtime's synthetic windsurf-transcripts/traj-1.jsonl, commit 8aeb79711cf4.
        let messages: [(line: String, kind: CodexEventMetadata.Kind, excerptKind: ReplayEventKind, text: String)] = [
            (#"{"status": "done", "type": "user_input", "user_input": {"rules_applied": {"always_on": []}, "user_response": "find the open issues"}}"#,
             .userMessage, .userMessage, "find the open issues"),
            (#"{"planner_response": {"response": "Searching the tracker."}, "status": "done", "type": "planner_response"}"#,
             .assistantMessage, .assistantMessage, "Searching the tracker.")
        ]
        for message in messages {
            let bytes = Data(message.line.utf8)
            guard case .record(.record(let record), false) = WindsurfReplayParser.parse(bytes),
                  case .event(let event) = record.content else {
                return XCTFail("Expected a message without in-band session confirmation")
            }
            XCTAssertEqual(event.kind, message.kind)
            XCTAssertNil(record.ordinal)
            XCTAssertNil(record.writtenAt)
            XCTAssertNil(event.occurredAt)
            XCTAssertNil(event.threadID)
            XCTAssertNil(event.turnID)
            XCTAssertNil(event.itemID)
            XCTAssertNil(event.callID)
            XCTAssertEqual(event.step.metadata.textUTF8Bytes, message.text.utf8.count)
            XCTAssertTrue(event.step.privateEntities.isEmpty)
            XCTAssertEqual(WindsurfReplayParser.sections(bytes, kind: message.excerptKind),
                           [.init(kind: .message, text: message.text, truncated: false)])
            let otherKind: ReplayEventKind = message.excerptKind == .userMessage ? .assistantMessage : .userMessage
            XCTAssertTrue(WindsurfReplayParser.sections(bytes, kind: otherKind).isEmpty)
        }
    }

    func testExtraFieldsDoNotSupplyIdentityTimeOrExcerptText() {
        let bytes = Data(#"{"type":"planner_response","status":"done","trajectory_id":"unverified-id","timestamp":"2026-01-02T03:04:05Z","planner_response":{"response":"All set.","thinking":"fixture private reasoning"}}"#.utf8)
        guard case .record(.record(let record), false) = WindsurfReplayParser.parse(bytes),
              case .event(let event) = record.content else {
            return XCTFail("Expected an untimed message without session confirmation")
        }
        XCTAssertNil(event.threadID)
        XCTAssertNil(record.writtenAt)
        XCTAssertNil(event.occurredAt)
        XCTAssertEqual(WindsurfReplayParser.sections(bytes, kind: .assistantMessage).map(\.text), ["All set."])
    }

    func testSkipsToolStepsAndUnverifiedOrEmptyMessages() {
        assertSkipped(#"{"code_action":{"new_content":"fixture file data","path":"/fixture/file"},"status":"done","type":"code_action"}"#, as: .ignored)
        assertSkipped(#"{"mcp_tool_use":{"mcp_tool_name":"search_issues","mcp_tool_arguments":{"jql":"status = open"},"status":"done"},"type":"mcp_tool_use"}"#, as: .ignored)
        assertSkipped(#"{"command_execution":{"command_line":"git status --short","status":"done"},"type":"run_command"}"#, as: .ignored)
        assertSkipped(#"{"type":"future_step","status":"done","planner_response":{"response":"not a planner step"}}"#, as: .unknown)
        assertSkipped(#"{"type":"planner_response","status":"pending","planner_response":{"response":"partial"}}"#, as: .ignored)
        assertSkipped(#"{"type":"user_input","status":"done","user_input":{"user_response":" \t\n"}}"#, as: .ignored)
    }

    func testRejectsMalformedRecordsAndHookEnvelopes() {
        assertSkipped(#"{"type":"user_input","status":"done","user_input":{"user_response":"one","user_response":"two"}}"#, as: .malformed)
        assertSkipped(#"{"type":"planner_response","status":true,"planner_response":{"response":"wrong status type"}}"#, as: .malformed)
        assertSkipped(#"{"type":"planner_response","planner_response":{"response":"missing status"}}"#, as: .malformed)
        assertSkipped(#"{"type":"planner_response","status":"done","planner_response":{"response":["wrong shape"]}}"#, as: .malformed)
        assertSkipped(#"{"type":"user_input","status":"done","planner_response":{"response":"wrong payload"}}"#, as: .malformed)
        assertSkipped(#"{"agent_action_name":"post_cascade_response_with_transcript","trajectory_id":"traj-1","tool_info":{"transcript_path":"/fixture/traj-1.jsonl"}}"#, as: .malformed)
        assertSkipped(Data([0xff]), as: .malformed)
    }

    func testBoundsAndSanitizesExcerpts() {
        let secret = #"{"type":"user_input","status":"done","user_input":{"user_response":"password=fixture-only-value"}}"#
        XCTAssertEqual(WindsurfReplayParser.sections(Data(secret.utf8), kind: .userMessage).map(\.text), ["[Redacted]"])
        let nativeID = #"{"type":"planner_response","status":"done","planner_response":{"response":"Session 00000000-0000-4000-8000-000000000001"}}"#
        XCTAssertEqual(WindsurfReplayParser.sections(Data(nativeID.utf8), kind: .assistantMessage).map(\.text), ["Session [Redacted]"])
        assertSkipped(Data(repeating: 0x20, count: ReplayJSONLFramer.defaultMaximumLineBytes + 1), as: .tooBig)
    }

    private func assertSkipped(_ value: String, as expected: CodexRolloutParseResult,
                               file: StaticString = #filePath, line: UInt = #line) {
        assertSkipped(Data(value.utf8), as: expected, file: file, line: line)
    }

    private func assertSkipped(_ bytes: Data, as expected: CodexRolloutParseResult,
                               file: StaticString = #filePath, line: UInt = #line) {
        guard case .record(let result, false) = WindsurfReplayParser.parse(bytes) else {
            return XCTFail("Expected a skipped record", file: file, line: line)
        }
        XCTAssertEqual(result, expected, file: file, line: line)
        for kind: ReplayEventKind in [.userMessage, .assistantMessage, .toolCall, .toolResult] {
            XCTAssertTrue(WindsurfReplayParser.sections(bytes, kind: kind).isEmpty, file: file, line: line)
        }
    }
}
