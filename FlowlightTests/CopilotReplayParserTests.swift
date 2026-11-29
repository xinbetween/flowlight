import Foundation
import XCTest
@testable import Flowlight

final class CopilotReplayParserTests: XCTestCase {
    private let session = UUID(uuidString: "a95e1d32-4713-443e-818d-bf7bf7bcc141")!
    private let otherSession = UUID(uuidString: "ffcac914-b341-46c9-8fe6-2bfd81fc91d9")!
    private let eventID = "b38cee64-c3db-47cb-9015-b2d1cb63c23a"

    // Follows the public generated SDK schema and SessionEventSerializationTests.cs.
    private func event(_ type: String, data: String, fields: String = "", parent: String = "null") -> Data {
        Data(#"{"type":"\#(type)","id":"\#(eventID)","timestamp":"2026-09-18T22:00:00.123+00:00","parentId":\#(parent),"data":\#(data)\#(fields)}"#.utf8)
    }

    private func start(_ id: UUID) -> Data {
        event("session.start", data: #"{"sessionId":"\#(id.uuidString.lowercased())","version":1,"producer":"copilot","copilotVersion":"1.0.82-1","startTime":"2026-09-18T22:00:00Z","context":{"cwd":"/private/fixture"}}"#)
    }

    private func parse(_ data: Data) -> ReplayRecordAdapter.Parsed {
        CopilotReplayParser.parse(data, sessionID: session)
    }

    private func sections(_ data: Data, _ kind: ReplayEventKind) -> [ReplayExcerptSection] {
        CopilotReplayParser.sections(data, sessionID: session, kind: kind)
    }

    private func result(_ data: Data, confirms: Bool = false, file: StaticString = #filePath, line: UInt = #line) throws -> CodexRolloutParseResult {
        guard case .record(let result, let confirmsSession) = parse(data) else {
            return try XCTUnwrap(nil as CodexRolloutParseResult?, "Expected a record", file: file, line: line)
        }
        XCTAssertEqual(confirmsSession, confirms, file: file, line: line)
        return result
    }

    private func row(_ data: Data, file: StaticString = #filePath, line: UInt = #line) throws -> (CodexRolloutRecord, CodexEventMetadata) {
        if case .record(let record) = try result(data, file: file, line: line), case .event(let event) = record.content {
            return (record, event)
        }
        return try XCTUnwrap(nil as (CodexRolloutRecord, CodexEventMetadata)?, "Expected an event", file: file, line: line)
    }

    func testOnlyStartBindsAndContradictoryMetadataRejects() throws {
        XCTAssertEqual(try result(start(session), confirms: true), .ignored)
        XCTAssertEqual(try result(event("session.start", data: "{}")), .malformed)
        let ordinary = event("user.message", data: #"{"content":"Hello"}"#)
        XCTAssertEqual(try row(ordinary).1.kind, .userMessage)
        for conflict in [start(otherSession),
                         event("session.resume", data: #"{"sessionId":"\#(otherSession)"}"#),
                         event("session.journal_link", data: #"{"sessionId":"\#(otherSession)","previousFile":"events.2.jsonl","version":1}"#),
                         event("future.type", data: "{}", fields: #", "sessionId":"\#(otherSession)","ephemeral":true"#)] {
            guard case .conflictingSession = parse(conflict) else { return XCTFail("Conflicting explicit session ID accepted") }
        }
    }

    func testMessageUsesDisplayedTextAndOneEventPerLine() throws {
        let prompt = event("user.message", data: #"{"content":"Review résumé","transformedContent":"model-only-context","turnId":"1","attachments":[{"type":"session_reference","sessionId":"\#(otherSession)","displayName":"attachment-only"}]}"#)
        let (record, user) = try row(prompt)
        XCTAssertEqual(user.kind, .userMessage)
        XCTAssertEqual(user.itemID?.rawValue.lowercased(), eventID)
        XCTAssertEqual(user.turnID?.rawValue, "1")
        XCTAssertEqual(user.step.metadata.textUTF8Bytes, "Review résumé".utf8.count)
        XCTAssertEqual(record.writtenAt?.fractionalDigits, 3)
        XCTAssertEqual(record.writtenAt, try CodexTimestamp.parseUTC("2026-09-18T22:00:00.123Z"))
        XCTAssertEqual(sections(prompt, .userMessage).map(\.text), ["Review résumé"])
        XCTAssertTrue(sections(prompt, .assistantMessage).isEmpty)

        let responseFields = #""messageId":"msg_abc","turnId":"1","reasoningText":"private reasoning","toolRequests":[{"toolCallId":"call_abc","name":"view","arguments":{"path":"private-intent"}}]"#
        let response = event("assistant.message", data: #"{"content":"I found it.",\#(responseFields)}"#,
                             fields: #", "occurredAt":"2026-09-18T14:59:59.999999-07:00""#)
        let assistant = try row(response).1
        XCTAssertEqual(assistant.kind, .assistantMessage)
        XCTAssertNil(assistant.callID)
        XCTAssertEqual(assistant.occurredAt, try CodexTimestamp.parseUTC("2026-09-18T21:59:59.999999Z"))
        XCTAssertEqual(sections(response, .assistantMessage).map(\.text), ["I found it."])
        XCTAssertEqual(try result(event("assistant.message", data: #"{"content":"",\#(responseFields)}"#)), .ignored)
        XCTAssertEqual(try result(event("user.message", data: #"{"content":"Continue","isAutopilotContinuation":true}"#)), .ignored)
    }

    func testExecutionUsesExplicitFieldsAndRedactedExcerpts() throws {
        let invocation = event("tool.execution_start", data: #"{"toolCallId":"call_abc","toolName":"view","arguments":{"path":"README.md","password":"private-value"}}"#)
        let call = try row(invocation).1
        XCTAssertEqual(call.kind, .toolCall)
        XCTAssertEqual(call.callID?.rawValue, "call_abc")
        XCTAssertEqual(call.step.metadata.entities, [.init(kind: .tool, label: "view")])
        XCTAssertGreaterThan(call.step.metadata.argumentsUTF8Bytes ?? 0, 0)
        let excerpts = sections(invocation, .toolCall)
        XCTAssertEqual(excerpts.map(\.kind), [.invocation, .arguments])
        XCTAssertTrue(excerpts[1].text.contains("README.md"))
        XCTAssertFalse(excerpts[1].text.contains("private-value"))

        let privateTool = event("tool.execution_start", data: #"{"toolCallId":"call_abc","toolName":"view","mcpServerName":"Private MCP","arguments":["fixture",true]}"#)
        let mcp = try row(privateTool).1
        XCTAssertEqual(mcp.toolFamily, .mcp)
        XCTAssertNil(mcp.step.metadata.entities)
        XCTAssertEqual(sections(privateTool, .toolCall).map(\.kind), [.arguments])

        let completion = event("tool.execution_complete", data: #"{"toolCallId":"call_abc","success":true,"result":{"content":"ok","detailedContent":"private details","structuredContent":{"secret":"hidden"}},"toolTelemetry":{"command":"private telemetry"}}"#)
        let completed = try row(completion).1
        XCTAssertEqual(completed.kind, .toolResult)
        XCTAssertEqual(completed.callID, call.callID)
        XCTAssertEqual(completed.reportedOutcome, .succeeded)
        XCTAssertEqual(completed.step.metadata.resultUTF8Bytes, 2)
        XCTAssertEqual(sections(completion, .toolResult).map(\.text), ["ok"])

        let failure = event("tool.execution_complete", data: #"{"toolCallId":"call_abc","success":false,"error":{"message":"\u001b[31mFailed\u001b[0m"},"shellExecution":{"exitCode":7}}"#)
        let failed = try row(failure).1
        XCTAssertEqual(failed.reportedOutcome, .failed)
        XCTAssertEqual(failed.step.metadata.exitCode, 7)
        XCTAssertEqual(sections(failure, .toolResult).map(\.text), ["Failed"])
        XCTAssertEqual(try result(event("tool.execution_complete", data: #"{"toolCallId":"call_abc","success":1}"#)), .malformed)
    }

    func testNativeShellToolsRenderTheirRecordedCommand() throws {
        let bash = event("tool.execution_start", data: #"{"toolCallId":"call_abc","toolName":"bash","arguments":{"command":"git worktree list --porcelain","description":"metadata only"}}"#)
        XCTAssertEqual(try row(bash).1.toolFamily, .shell)
        XCTAssertEqual(sections(bash, .toolCall), [.init(kind: .command, text: "git worktree list --porcelain", truncated: false, programLabel: "git")])
        let powershell = event("tool.execution_start", data: #"{"toolCallId":"call_abc","toolName":"powershell","arguments":{"command":"Set-Example -Password hidden-value"}}"#)
        XCTAssertEqual(try row(powershell).1.toolFamily, .shell)
        XCTAssertEqual(sections(powershell, .toolCall), [.init(kind: .command, text: "[Redacted]", truncated: false)])
        let mcp = event("tool.execution_start", data: #"{"toolCallId":"call_abc","toolName":"bash","mcpConfigServerName":"external","arguments":{"command":"git status"}}"#)
        XCTAssertEqual(try row(mcp).1.toolFamily, .mcp)
        XCTAssertEqual(sections(mcp, .toolCall).map(\.kind), [.arguments])
    }

    func testTurnsAndPartialCoverage() throws {
        let begin = event("assistant.turn_start", data: #"{"turnId":"0"}"#)
        let end = event("assistant.turn_end", data: #"{"turnId":"0"}"#)
        XCTAssertEqual(try row(begin).1.kind, .turnStarted)
        XCTAssertEqual(try row(end).1.kind, .turnCompleted)
        XCTAssertEqual(try row(begin).1.turnID, try row(end).1.turnID)
        XCTAssertEqual(try row(event("abort", data: #"{"reason":"user_initiated"}"#)).1.kind, .turnAborted)
        XCTAssertTrue(sections(begin, .turnStarted).isEmpty)
        XCTAssertEqual(try result(event("assistant.turn_end", data: "{}")), .malformed)
        XCTAssertEqual(try result(event("future.type", data: "{}")), .unknown)
        XCTAssertEqual(try result(event("assistant.message_delta", data: "{}")), .ignored)
        XCTAssertEqual(try result(event("future.type", data: "{}", fields: #", "ephemeral":true"#)), .ignored)
        XCTAssertEqual(try result(event("future.type", data: "{}", fields: #", "ephemeral":1"#)), .malformed)
        let rotation = event("session.journal_link", data: #"{"sessionId":"\#(session)","previousFile":"events.2.jsonl","version":1}"#)
        XCTAssertEqual(try result(rotation, confirms: true), .unknown)
        for previous in ["../events.2.jsonl", "events.jsonl", "events.x.jsonl"] {
            let invalid = event("session.journal_link", data: #"{"sessionId":"\#(session)","previousFile":"\#(previous)","version":1}"#)
            XCTAssertEqual(try result(invalid), .malformed)
        }
        for fields in [#", "checkpoint":true"#, #", "agentId":"agent-1""#] {
            let unsupported = event("user.message", data: #"{"content":"Hidden context"}"#, fields: fields)
            XCTAssertEqual(try result(unsupported), .unknown)
            XCTAssertTrue(sections(unsupported, .userMessage).isEmpty)
        }
    }

    func testAcceptsOnlyOneBoundedUTF8Line() throws {
        let valid = event("user.message", data: #"{"content":"Hello\nthere"}"#)
        XCTAssertEqual(try row(valid + Data([13, 10])).1.kind, .userMessage)
        XCTAssertEqual(try result(valid + Data([10]) + valid), .malformed)
        XCTAssertEqual(try result(Data([255])), .malformed)
        XCTAssertEqual(try result(event("user.message", data: #"{"content":"first","content":"second"}"#)), .malformed)
        XCTAssertEqual(try result(Data(repeating: 32, count: ReplayJSONLFramer.defaultMaximumLineBytes + 1)), .tooBig)
        let deep = String(repeating: "[", count: 130) + "0" + String(repeating: "]", count: 130)
        XCTAssertEqual(try result(event("user.message", data: #"{"content":"hello","unread":\#(deep)}"#)), .malformed)
    }
}
