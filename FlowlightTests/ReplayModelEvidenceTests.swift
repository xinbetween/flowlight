import XCTest
@testable import Flowlight

final class ReplayModelEvidenceTests: XCTestCase {
    func testResponsesReferencesUseTheCorrectSideAndFamily() throws {
        let record = Data(#"{"type":"response_item","payload":{"type":"custom_tool_call","call_id":"call_fixture","name":"exec","input":"example"}}"#.utf8)
        let call = try XCTUnwrap(ReplayModelReference.codexRecord(record, kind: .toolCall))
        XCTAssertNil(ReplayModelReference.codexRecord(record, kind: .toolResult))
        let response = Data(#"{"object":"response","status":"completed","output":[{"type":"custom_tool_call","call_id":"call_fixture"},{"type":"function_call","call_id":"call_fixture"}]}"#.utf8)
        XCTAssertEqual(call.occurrences(in: response, contentType: "application/json; charset=utf-8"), 1)
        XCTAssertNil(call.occurrences(in: response, contentType: "application/octet-stream"))
        let result = try XCTUnwrap(ReplayModelReference(role: .result, wire: .responsesCustom, callID: "call_fixture"))
        XCTAssertNil(result.occurrences(in: response, contentType: "application/json"))
        let request = Data(#"{"input":[{"type":"custom_tool_call","call_id":"call_fixture"},{"type":"custom_tool_call_output","call_id":"call_fixture"}]}"#.utf8)
        XCTAssertEqual(result.occurrences(in: request, contentType: "application/json"), 1)
    }

    func testAnthropicStreamRequiresTerminalEvent() throws {
        let call = try XCTUnwrap(ReplayModelReference(role: .call, wire: .anthropicMessages, callID: "toolu_fixture"))
        let partial = #"data: {"type":"message_start"}"# + "\n\n"
            + #"data: {"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"toolu_fixture"}}"# + "\n\n"
        let complete = partial + #"data: {"type":"message_stop"}"# + "\n\n"
        XCTAssertNil(call.occurrences(in: Data(partial.utf8), contentType: "text/event-stream"))
        XCTAssertEqual(call.occurrences(in: Data(complete.utf8), contentType: "text/event-stream"), 1)
    }

    func testClaudeTranscriptReferenceMatchesProviderIdentifier() throws {
        let sessionID = UUID()
        let entry: [String: Any] = [
            "type": "assistant", "sessionId": sessionID.uuidString, "timestamp": "2026-03-04T12:12:00Z",
            "message": ["role": "assistant", "content": [["type": "tool_use", "id": "toolu_fixture",
                        "name": "Bash", "input": ["command": "git status"]]]]
        ]
        let adapter = ReplayRecordAdapter(layout: .claudeCode)
        let data = try JSONSerialization.data(withJSONObject: entry)
        XCTAssertNil(adapter.modelReference(data, expectedNativeSessionID: UUID(), kind: .toolCall))
        let reference = try XCTUnwrap(adapter.modelReference(data, expectedNativeSessionID: sessionID, kind: .toolCall))
        let response = Data(#"{"type":"message","role":"assistant","content":[{"type":"tool_use","id":"toolu_fixture"}]}"#.utf8)
        XCTAssertEqual(reference.occurrences(in: response, contentType: "application/json"), 1)
    }

    func testLookupWithholdsAmbiguousTruncatedOrExcludedExchanges() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("flowlight-evidence-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        let db = try TrafficDatabase(url: directory.appendingPathComponent("traffic.sqlite"))
        let step = Date(timeIntervalSince1970: 1_000)
        let interval = DateInterval(start: step.addingTimeInterval(-120), duration: 150)
        let scope = ReplayModelExchangeScope(focus: .none, apps: ["codex"], interval: interval)
        let call = try XCTUnwrap(ReplayModelReference(role: .call, wire: .responsesCustom, callID: "call_fixture"))
        let result = try XCTUnwrap(ReplayModelReference(role: .result, wire: .responsesCustom, callID: "call_fixture"))
        let id = try db.insertExchange(exchange(start: step.addingTimeInterval(-90), matched: true))
        let followUp = try db.insertExchange(exchange(start: step.addingTimeInterval(1), matched: false, carriesResult: true))
        XCTAssertEqual(try scope.exact(in: db, reference: call, stepTime: step)?.exchange.id, id)
        XCTAssertEqual(try scope.exact(in: db, reference: result, stepTime: step)?.exchange.id, followUp)
        let excluded = ReplayModelExchangeScope(focus: .none, apps: ["another-agent"], interval: interval)
        XCTAssertNil(try excluded.exact(in: db, reference: call, stepTime: step))
        _ = try db.insertExchange(exchange(start: step.addingTimeInterval(2), matched: false, carriesResult: true))
        XCTAssertNil(try scope.exact(in: db, reference: result, stepTime: step))
        var truncated = exchange(start: step, matched: false)
        truncated.responseTruncated = true
        _ = try db.insertExchange(truncated)
        XCTAssertNil(try scope.exact(in: db, reference: call, stepTime: step))
        try db.deleteAllExchanges()
        XCTAssertNil(try scope.exact(in: db, reference: call, stepTime: step))
    }

    private func exchange(start: Date, matched: Bool, carriesResult: Bool = false) -> HTTPExchange {
        let request = Data((carriesResult
            ? #"{"input":[{"type":"custom_tool_call_output","call_id":"call_fixture"}]}"#
            : #"{"input":"fixture"}"#).utf8)
        let response = Data((matched
            ? #"{"object":"response","status":"completed","output":[{"type":"custom_tool_call","call_id":"call_fixture"}]}"#
            : #"{"object":"response","status":"completed","output":[]}"#).utf8)
        let headers: [HTTPHeader] = [.init(name: "Content-Type", value: "application/json")]
        return .init(id: nil, started: start, duration: 90, scheme: "https", host: "api.openai.com", port: 443,
                     method: "POST", path: "/v1/responses", status: 200, requestHeaders: headers,
                     requestBody: request, requestSize: request.count, requestTruncated: false, responseHeaders: headers,
                     responseBody: response, responseSize: response.count, responseTruncated: false,
                     contentType: "application/json", pid: 10, bundleID: "codex", appName: "Codex", agent: "codex",
                     agentName: "Codex", mcpServer: nil, toolCalls: [], note: nil, mockRule: nil, guardrail: nil)
    }
}
