import Combine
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

    func testCodeModeLiteralShellDisplaysOnlyTheRecordedCommand() throws {
        let command = "git worktree list --porcelain"
        let expected = ReplayExcerptSection(kind: .command, text: command, truncated: false, programLabel: "git")
        let upstream = #"await tools.exec_command({ cmd: "printf code_mode_exec_marker" })"#
        XCTAssertEqual(try Self.customExec(upstream), [.init(kind: .command, text: "printf code_mode_exec_marker", truncated: false)])
        XCTAssertEqual(try Self.customExec(#"await tools.exec_command({cmd: "git worktree list --porcelain"})"#), [expected])
        XCTAssertEqual(try Self.customExec(#"""
            const r = await tools.exec_command({
                "cmd": "git worktree list --porcelain", workdir: "/synthetic/project",
                yield_time_ms: 1000, max_output_tokens: 2000,
            });
            """#, namespace: NSNull()), [expected, .init(kind: .arguments, text: "Working directory: /synthetic/project", truncated: false)])
        XCTAssertEqual(try Self.customExec(#"await tools.exec_command({cmd:"git worktree list --porcelain"})"#), [expected])
    }

    func testCodeModeUnprovenOrNamespacedFormsStayGeneric() throws {
        let rejected = [
            #"await tools.exec_command({cmd: command})"#,
            #"await tools.exec_command({cmd: `git ${operation}`})"#,
            #"await tools.exec_command({cmd: "git " + "status"})"#,
            #"await tools.exec_command({cmd: tools.exec_command({cmd: "git status"})})"#,
            #"await tools.exec_command({cmd: "git status", workdir: getDirectory()})"#,
            #"await tools.exec_command({cmd: "git status", yield_time_ms: timeout})"#,
            #"await tools.exec_command({cmd: "git status", max_output_tokens: 10 * 20})"#,
            #"await tools.exec_command({cmd: "git status", cmd: "pwd"})"#,
            #"await tools.exec_command({cmd: "git status", "cmd": "pwd"})"#,
            #"await tools.exec_command({cmd: "git status", ...options})"#,
            #"await tools.exec_command({cmd: "git status", env: {TOKEN: "private"}})"#,
            #"await Promise.all([tools.exec_command({cmd: "git status"})])"#,
            #"await tools["exec_command"]({cmd: "git status"})"#,
            #"log("await tools.exec_command({cmd: 'git status'})")"#,
            #"await tools.exec_command({cmd: "git status"}); await tools.exec_command({cmd: "git status"})"#,
            #"if (false) await tools.exec_command({cmd: "git status"})"#,
            #"await tools.exec_command({cmd: "git status""#,
            #"await tools.exec_command({cmd: "git status && git worktree list"})"#,
            #"await tools.exec_command({cmd: "git status \n git worktree list"})"#,
            #"await tools.exec_command({cmd: "git $(pwd)"})"#,
            #"await tools.exec_command({cmd: "git status"})"# + String(repeating: " ", count: 16 * 1024)
        ]
        let generic = ReplayExcerptSection(kind: .invocation, text: "exec", truncated: false)
        for source in rejected {
            XCTAssertEqual(try Self.customExec(source), [generic], source)
        }
        for namespace in ["third_party", "", true] as [Any] {
            let parts = try Self.customExec(#"await tools.exec_command({cmd: "git status"})"#, namespace: namespace)
            XCTAssertEqual(parts.map(\.kind), [.invocation])
            XCTAssertTrue(parts.allSatisfy { $0.programLabel == nil && !$0.text.contains("git status") })
        }
        XCTAssertEqual(try Self.replay(["type": "function_call", "name": "exec", "arguments": #"{"cmd":"git status"}"#]).map(\.kind), [.invocation, .arguments])
    }

    func testShellRedactsDecodedSecretsBeforeClippingAndLabelsOnlyFixedPrograms() throws {
        for source in [#"await tools.exec_command({cmd: "git --password hidden-value"})"#,
                       #"await tools.exec_command({cmd: "git --pass'word' 'hidden-value'"})"#,
                       #"await tools.exec_command({cmd: "git 'https://example.test/?value=hidden-value'"})"#,
                       #"await tools.exec_command({cmd: "git " , workdir: "token=hidden-value"})"#] {
            let rendered = try Self.customExec(source)
            XCTAssertTrue(rendered.contains { $0.text.contains("[Redacted]") }, source)
            XCTAssertTrue(rendered.allSatisfy { !$0.text.contains("hidden-value") })
        }
        let command = "git '" + String(repeating: "long ", count: 1_800) + "' --password late-secret"
        XCTAssertEqual(CodexReplayExcerpt.shellCommand(command), [.init(kind: .command, text: "[Redacted]", truncated: false, programLabel: "git")])
        for raw in ["/private/synthetic/git status", "git status | cat", "env git status", "./git status", "git\u{200b} status"] {
            XCTAssertNil(CodexReplayExcerpt.shellCommand(raw).first?.programLabel, raw)
        }
        XCTAssertEqual(CodexReplayExcerpt.shellCommand(["/bin/zsh", "-lc", "git status"]),
                       [.init(kind: .command, text: "git status", truncated: false, programLabel: "git")])
        XCTAssertEqual(CodexReplayExcerpt.shellCommand(["/usr/bin/git", "status"]).first?.programLabel, "git")
    }

    func testStructuredShellRequestsUseSharedDisplay() throws {
        let expected = [ReplayExcerptSection(kind: .command, text: "git status", truncated: false, programLabel: "git"),
                        .init(kind: .arguments, text: "Working directory: /synthetic/project", truncated: false)]
        let fields = ["command": "git status", "cwd": "/synthetic/project"]
        XCTAssertEqual(try Self.replay(["type": "local_shell_call", "action": fields.merging(["type": "exec"]) { $1 }]), expected)
        XCTAssertEqual(try Self.replay(["type": "exec_command_begin"].merging(fields) { $1 }, envelope: "event_msg"), expected)
        XCTAssertEqual(try Self.replay(["type": "item_started", "item": fields.merging(["type": "CommandExecution"]) { $1 }], envelope: "event_msg"), expected)
        let arguments = #"{"cmd":"git status","workdir":"/synthetic/project","ignored":"secret-value"}"#
        XCTAssertEqual(try Self.replay(["type": "function_call", "name": "exec_command", "arguments": arguments]), expected)
        XCTAssertEqual(try Self.replay(["type": "function_call", "namespace": "foreign", "name": "exec_command", "arguments": arguments]).map(\.kind), [.invocation, .arguments])
    }

    func testLegacyShellAndMCPResultSectionsUseTheirRecordedFields() throws {
        let shell = try Self.replay([
            "type": "exec_command_begin", "command": ["tool", "--password", "private-flag"], "cwd": "/path/to/project",
            "env": ["OTHER": "private-env"]
        ], envelope: "event_msg")
        XCTAssertEqual(shell.map(\.kind), [.command, .arguments])
        XCTAssertEqual(shell.map(\.text), ["[Redacted]", "Working directory: /path/to/project"])
        let safeShell = try Self.replay(["type": "exec_command_begin", "command": ["echo", "one argument", ""],
                                        "interaction_input": "private shell input"], envelope: "event_msg")
        XCTAssertEqual(safeShell, [.init(kind: .command, text: #"["echo","one argument",""]"#, truncated: false)])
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

    func testRetainedJSONRequestAndSSEResponseUseTheirOwnMIMETypes() throws {
        let stream = #"data: {"type":"response.output_text.delta","delta":"private-delta"}"# + "\n\n"
            + #"data: {"type":"response.completed","response":{"object":"response","status":"completed","message":"fixture-response"}}"# + "\n\n"
            + "data: [DONE]\n\n"
        let (db, scope) = try replayExchangeFixture()
        let exchange = replayExchange(response: stream, mime: "Text/Event-Stream; charset=utf-8")
        _ = try db.insertExchange(exchange)

        let match = try XCTUnwrap(scope.candidate(in: db))
        XCTAssertEqual(match.contentType, "application/json", "The stored legacy MIME field describes the request")
        XCTAssertTrue(match.responseBody.isEmpty, "Candidate lookup does not load raw bodies")
        let detail = try XCTUnwrap(scope.detail(in: db, matching: match))
        XCTAssertTrue(try XCTUnwrap(detail.request?.text).contains("fixture-model"))
        let response = try XCTUnwrap(detail.response?.text)
        XCTAssertTrue(response.contains("fixture-response"))
        XCTAssertFalse(response.contains("private-delta"))
    }

    func testReplayWithholdsResponsePreviewWhenItsMIMEWasNotRetained() throws {
        let response = #"{"message":"fixture-response"}"#
        for mime in [nil, "••• not kept (16 characters)"] {
            let (db, scope) = try replayExchangeFixture()
            _ = try db.insertExchange(replayExchange(response: response, mime: mime))
            let match = try XCTUnwrap(scope.candidate(in: db))
            let detail = try XCTUnwrap(scope.detail(in: db, matching: match))
            XCTAssertNotNil(detail.request)
            XCTAssertNil(detail.response, "A retained request MIME does not establish the response format")
        }
    }

    func testReplayRevalidationStartsOnlyAfterCommittedCaptureRemoval() throws {
        let (writer, scope) = try replayExchangeFixture()
        let reader = try TrafficDatabase(url: writer.url, readOnly: true)
        let exchange = replayExchange(response: #"{"message":"fixture-response"}"#, mime: "application/json")
        let selectedID = try writer.insertExchange(exchange)
        let selected = try XCTUnwrap(scope.candidate(in: reader))
        XCTAssertEqual(selected.id, selectedID)
        XCTAssertNotNil(try scope.detail(in: reader, matching: selected)?.response)

        var revisions: [UInt64] = []
        var remainingIDs: [Int64?] = []
        let subscription = writer.exchangeRemovalRevisions.dropFirst().sink { revision in
            revisions.append(revision)
            do { remainingIDs.append(try scope.candidate(in: reader)?.id) }
            catch { XCTFail("Revalidation after deletion: \(error)") }
        }
        defer { subscription.cancel() }

        // Neither inserts nor no-op prunes should send Replay back to the database.
        var unrelated = exchange
        unrelated.started = exchange.started.addingTimeInterval(-60)
        _ = try writer.insertExchange(unrelated)
        try writer.pruneExchanges(olderThan: unrelated.started)
        XCTAssertTrue(revisions.isEmpty)

        try writer.pruneExchanges(olderThan: exchange.started)
        XCTAssertEqual(remainingIDs, [selectedID], "An unrelated deletion leaves the selected match retained")
        try writer.pruneExchanges(olderThan: exchange.started.addingTimeInterval(1))
        XCTAssertNil(try scope.detail(in: reader, matching: selected))
        _ = try writer.insertExchange(exchange)
        try writer.deleteAllExchanges()
        _ = try writer.insertExchange(exchange)
        try writer.clearAll()
        XCTAssertEqual(revisions, [1, 2, 3, 4])
        XCTAssertEqual(writer.exchangeRemovalRevision, 4)
        XCTAssertEqual(remainingIDs, [selectedID, nil, nil, nil], "Each notification sees its deletion committed")
    }

    private func replayExchangeFixture() throws -> (TrafficDatabase, ReplayNearbyModelExchange.Scope) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("replay-http-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: dir) }
        let db = try TrafficDatabase(url: dir.appendingPathComponent("traffic.sqlite"))
        let scope = ReplayNearbyModelExchange.Scope(focus: .none, apps: ["codex"],
            interval: DateInterval(start: Date(timeIntervalSince1970: 970), duration: 61))
        return (db, scope)
    }

    private func replayExchange(response: String, mime: String?) -> HTTPExchange {
        let request = Data(#"{"model":"fixture-model","stream":true}"#.utf8)
        let body = Data(response.utf8)
        return HTTPExchange(id: nil, started: Date(timeIntervalSince1970: 1_000), duration: 0.1, scheme: "https",
            host: "api.openai.com", port: 443, method: "POST", path: "/v1/responses", status: 200,
            requestHeaders: [.init(name: "Content-Type", value: "application/json")], requestBody: request,
            requestSize: request.count, requestTruncated: false,
            responseHeaders: mime.map { [.init(name: "cOnTeNt-TyPe", value: $0)] } ?? [], responseBody: body,
            responseSize: body.count, responseTruncated: false, contentType: "application/json", pid: 1,
            bundleID: "codex", appName: "Codex", agent: "codex", agentName: "Codex", mcpServer: nil,
            toolCalls: [], llm: .init(provider: .openAIResponses, model: "fixture-model"), note: nil, mockRule: nil,
            guardrail: nil)
    }

    private static func customExec(_ source: String, namespace: Any? = nil) throws -> [ReplayExcerptSection] {
        var payload: [String: Any] = ["type": "custom_tool_call", "name": "exec", "input": source]
        payload["namespace"] = namespace
        return try replay(payload)
    }

    private static func replay(_ payload: [String: Any], envelope: String = "response_item") throws -> [ReplayExcerptSection] {
        let data = try JSONSerialization.data(withJSONObject: ["type": envelope, "payload": payload])
        return CodexReplayExcerpt.sections(from: data)
    }
}
