import XCTest
@testable import Flowlight

final class CodexReplayExcerptTests: XCTestCase {
    func testProjectsOnlyRecognizedMessageAndOutputBlocks() throws {
        let image: [String: String] = ["type": "input_image", "text": "hidden image", "image_url": "hidden URL"]
        let assistant: [String: Any] = ["type": "message", "role": "assistant", "content": [
            ["type": "input_text", "text": "wrong role"],
            ["type": "output_text", "text": "Hello\u{202e}\u{2067}\u{1b}\u{7}"], image,
            ["type": "output_text", "text": "World"]
        ], "request": "unrelated field"]
        XCTAssertEqual(try Self.replay(assistant), [.init(kind: .message, text: "Hello\nWorld", truncated: false)])
        XCTAssertEqual(try Self.replay(["type": "message", "role": "developer", "content": assistant["content"]!]), [])
        XCTAssertEqual(try Self.replay(["type": "function_call_output", "output": [image]]), [])
        XCTAssertEqual(try Self.replay(["type": "custom_tool_call_output", "output": "plain result"]).map(\.text), ["plain result"])
        XCTAssertEqual(try Self.replay(["type": "reasoning", "text": "hidden reasoning"]), [])
    }

    func testFunctionAndMCPArgumentsRedactCredentialValuesBeforeFormatting() throws {
        let arguments: [String: Any] = [
            "label": "keep this", "nested": ["X-Api-Key": "private-one", "secretKey": ["private-two"]],
            "headers": [["name": "Authorization", "value": "private-three"]],
            "headerPairs": [["Set-Cookie", "private-four"]],
            "json": #"{"password":"private-five","enabled":true}"#,
            "url": "postgres://user:private-six@example.invalid/db",
            "signed": "https://example.invalid/a?custom=private-seven",
            "safeURL": "https://example.invalid/a", "binary": "private-eight"
        ]
        let encoded = String(decoding: try JSONSerialization.data(withJSONObject: arguments), as: UTF8.self)
        let calls = [
            try Self.replay(["type": "function_call", "name": "browse", "arguments": encoded]),
            try Self.replay(["type": "mcp_tool_call_begin", "invocation": ["server": "test-server", "tool": "browse", "arguments": arguments]], envelope: "event_msg")
        ]
        for sections in calls {
            XCTAssertEqual(sections.map(\.kind), [.invocation, .arguments])
            let text = try XCTUnwrap(sections.last?.text)
            XCTAssertTrue(text.contains("keep this"))
            XCTAssertTrue(text.contains("https://example.invalid/a"))
            XCTAssertTrue(text.contains("[Redacted]"))
            XCTAssertFalse(text.contains("private-"))
        }
        XCTAssertEqual(try Self.replay(["type": "function_call", "name": "tool", "arguments": #"{"password":"private-incomplete"#]).last?.truncated, true)
    }

    func testFreeTextCredentialPatternsAndBinaryAreWithheld() throws {
        let text = [
            "Authorization: secret-label-value", "Bearer short-value", "Cookie: session=private-cookie",
            "-----BEGIN OPENSSH PRIVATE KEY-----\nprivate-body\n-----END OPENSSH PRIVATE KEY-----",
            "github_pat_ExampleSyntheticCredential123", "\u{200b}sk-abcdefghijklmnop", "token%3Dprivate-value",
            "sk-\u{1b}[31mabcdefghijklmnop", "https://example.invalid/#private-fragment", "https://user:private-url@example.invalid/",
        ]
        for value in text {
            let result = try Self.replay(["type": "custom_tool_call_output", "output": value])
            XCTAssertEqual(result.map(\.text), ["[Redacted]"], value)
        }
        let binary = ["data:image/png;base64,private-blob", "prefix\0private-blob", String(repeating: "abCD", count: 40)]
        for value in binary {
            XCTAssertEqual(try Self.replay(["type": "custom_tool_call_output", "output": value]).map(\.text), ["[Binary content omitted]"])
        }
        for fragments in [["Bearer", "separate-token"], ["sk-abc", "defghijklmnop"]] {
            let split = fragments.map { ["type": "output_text", "text": $0] }
            XCTAssertEqual(try Self.replay(["type": "function_call_output", "output": split]).map(\.text), ["[Redacted]"])
        }
    }

    func testLegacyShellAndMCPResultSectionsUseTheirRecordedFields() throws {
        let shell = try Self.replay([
            "type": "exec_command_begin", "command": ["tool", "--password", "private-flag"], "cwd": "/path/to/project",
            "env": ["OTHER": "private-env"]
        ], envelope: "event_msg")
        XCTAssertEqual(shell.map(\.kind), [.invocation, .arguments])
        XCTAssertEqual(shell.map(\.text), ["[Redacted]", "Working directory: /path/to/project"])
        let safeShell = try Self.replay(["type": "exec_command_begin", "command": ["echo", "one argument", ""],
                                        "interaction_input": "private shell input"], envelope: "event_msg")
        XCTAssertEqual(safeShell, [.init(kind: .invocation, text: #"["echo","one argument",""]"#, truncated: false)])
        let result = try Self.replay(["type": "exec_command_end", "aggregated_output": "recorded output", "stdout": "duplicate", "stdin": "unrelated"], envelope: "event_msg")
        XCTAssertEqual(result.map(\.text), ["recorded output"])
        let mcp = try Self.replay([
            "type": "mcp_tool_call_end", "invocation": ["server": "example", "tool": "fixture"], "result": ["Ok": [
                "content": [["type": "text", "text": "returned data"], ["type": "image", "text": "hidden image"]],
                "structuredContent": ["access_token": "private-result", "format": "example"]
            ]]
        ], envelope: "event_msg")
        let mcpResult = try XCTUnwrap(mcp.first)
        XCTAssertEqual(mcpResult.kind, .result)
        XCTAssertTrue(mcpResult.text.contains("returned data"))
        XCTAssertTrue(mcpResult.text.contains("example"))
        XCTAssertFalse(mcpResult.text.contains("hidden image"))
        XCTAssertFalse(mcpResult.text.contains("private-result"))
    }

    func testFileRecordsKeepRequestedOperationsAndReportedOutcomeDistinct() throws {
        let changes = [
            "a.txt": ["type": "add", "content": "private-file-content"],
            "b.txt": ["type": "update", "move_path": "c.txt", "unified_diff": "private-diff"],
            "d\nAdd: fake.txt": ["type": "delete"],
            "unknown.txt": ["type": "unsupported"]
        ]
        let start = try Self.replay(["type": "patch_apply_begin", "changes": changes, "status": "completed"], envelope: "event_msg")
        XCTAssertEqual(start, [.init(kind: .requestedFiles, text: #"Add: "a.txt""# + "\n" + #"Update and move: "b.txt" → "c.txt""# + "\n" + #"Delete: "d\nAdd: fake.txt""#, truncated: false)])
        let declined = try Self.replay(["type": "patch_apply_end", "changes": changes, "success": true, "status": "declined"], envelope: "event_msg")
        XCTAssertEqual(declined.first?.kind, .reportedFiles)
        XCTAssertTrue(declined.first?.text.hasPrefix("Reported patch outcome: declined\n") == true)
        let completed = try Self.replay(["type": "item_completed", "item": ["type": "FileChange", "changes": changes, "status": "completed"]], envelope: "event_msg")
        XCTAssertTrue(completed.first?.text.hasPrefix("Reported patch outcome: completed\n") == true)
        let unconfirmed = try Self.replay(["type": "item_completed", "item": ["type": "FileChange", "changes": changes]], envelope: "event_msg")
        XCTAssertTrue(unconfirmed.first?.text.hasPrefix("Reported patch outcome: unspecified\n") == true)
        let patchCall = try Self.replay(["type": "custom_tool_call", "name": "apply_patch", "input": "private-diff"])
        XCTAssertEqual(patchCall.map(\.kind), [.invocation])
    }

    func testDisplayClipsOnlyFullyScannedFields() throws {
        let prefix = String(repeating: "📚 word ", count: 1_000)
        let safe = try XCTUnwrap(Self.replay(["type": "custom_tool_call_output", "output": prefix]).first)
        XCTAssertTrue(safe.truncated)
        XCTAssertLessThanOrEqual(safe.text.utf8.count, 8 * 1024)
        XCTAssertTrue(prefix.hasPrefix(safe.text))
        let credentialAfterDisplayLimit = try Self.replay(["type": "custom_tool_call_output", "output": prefix + "\nSECRET=synthetic-value"])
        XCTAssertEqual(credentialAfterDisplayLimit.map(\.text), ["[Redacted]"])
        let oversized = try Self.replay(["type": "custom_tool_call_output", "output": String(repeating: "words ", count: 10_000)])
        XCTAssertEqual(oversized, [.init(kind: .result, text: "[Excerpt omitted]", truncated: true)])
        XCTAssertEqual(CodexReplayExcerpt.sections(from: Data(repeating: 0, count: 256 * 1024 + 1)), [])
    }

    func testCapturedBodiesRequireCompleteSupportedInputAndKeepStreamDeltasPrivate() throws {
        let json = Data(#"{"model":"fixture-model","password":"private-json"}"#.utf8)
        let preview = try XCTUnwrap(CodexReplayExcerpt.httpBody(json, isTruncated: false, contentType: "Application/JSON; charset=utf-8"))
        XCTAssertFalse(preview.truncated)
        XCTAssertTrue(preview.text.contains("fixture-model"))
        XCTAssertFalse(preview.text.contains("private-json"))
        XCTAssertNil(CodexReplayExcerpt.httpBody(json, isTruncated: true, contentType: "application/json"))
        XCTAssertNil(CodexReplayExcerpt.httpBody(Data(json.dropLast()), isTruncated: false, contentType: "application/json"))
        XCTAssertNil(CodexReplayExcerpt.httpBody(json, isTruncated: false, contentType: "application/octet-stream"))

        let delta = #"data: {"type":"response.output_text.delta","delta":"private-delta"}"# + "\n\n"
        let completed = #"data: {"type":"response.completed","response":{"object":"response","status":"completed","message":"fixture-response"}}"# + "\n\n"
        let stream = delta + completed + "data: [DONE]\n\n"
        let sse = try XCTUnwrap(CodexReplayExcerpt.httpBody(Data(stream.utf8), isTruncated: false, contentType: "text/event-stream"))
        XCTAssertTrue(sse.text.contains("fixture-response"))
        XCTAssertFalse(sse.text.contains("private-delta"))
        XCTAssertNil(CodexReplayExcerpt.httpBody(Data(delta.utf8), isTruncated: false, contentType: "text/event-stream"))
        XCTAssertNil(CodexReplayExcerpt.httpBody(Data(stream.dropLast().utf8), isTruncated: false, contentType: "text/event-stream"))
    }

    private static func replay(_ payload: [String: Any], envelope: String = "response_item") throws -> [ReplayExcerptSection] {
        let data = try JSONSerialization.data(withJSONObject: ["type": envelope, "payload": payload])
        return CodexReplayExcerpt.sections(from: data)
    }
}
