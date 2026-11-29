import Foundation

/// A verified transcript's provider-native tool reference. Instances stay inside the
/// lookup and are neither persisted nor published to a view.
struct ReplayModelReference: Sendable {
    enum Role: Equatable, Sendable {
        case call, result

        var bodySide: TrafficDatabase.ExchangeBodySide { self == .call ? .response : .request }
    }

    enum Wire: Sendable {
        case responsesFunction, responsesCustom, anthropicMessages, chatCompletions, gemini

        var provider: LLMFacts.Provider {
            switch self {
            case .responsesFunction, .responsesCustom: .openAIResponses
            case .anthropicMessages: .anthropic
            case .chatCompletions: .openAIChat
            case .gemini: .gemini
            }
        }
    }

    let role: Role
    let wire: Wire
    private let callID: Data

    init?(role: Role, wire: Wire, callID: String) {
        guard (1...256).contains(callID.utf8.count) else { return nil }
        self.role = role
        self.wire = wire
        self.callID = Data(callID.utf8)
    }

    static func codexRecord(_ line: Data, kind: ReplayEventKind) -> Self? {
        guard let envelope = object(line), envelope["type"] as? String == "response_item",
              let item = envelope["payload"] as? Object, let id = item["call_id"] as? String else { return nil }
        switch (kind, item["type"] as? String) {
        case (.toolCall, "function_call"): return .init(role: .call, wire: .responsesFunction, callID: id)
        case (.toolCall, "custom_tool_call"): return .init(role: .call, wire: .responsesCustom, callID: id)
        case (.toolResult, "function_call_output"): return .init(role: .result, wire: .responsesFunction, callID: id)
        case (.toolResult, "custom_tool_call_output"): return .init(role: .result, wire: .responsesCustom, callID: id)
        default: return nil
        }
    }

    /// Nil means this payload cannot rule a candidate in or out. A zero count is
    /// reserved for a complete, recognized envelope on the applicable side.
    func occurrences(in data: Data, contentType: String) -> Int? {
        let mime = contentType.split(separator: ";", maxSplits: 1).first?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let items: [Object]?
        switch mime {
        case "application/json":
            items = Self.object(data).flatMap(jsonItems)
        case "text/event-stream" where role == .call:
            items = streamItems(data)
        default:
            return nil
        }
        guard let items else { return nil }
        return items.count { item in
            let field: String
            switch (wire, role) {
            case (.responsesFunction, .call), (.responsesFunction, .result),
                 (.responsesCustom, .call), (.responsesCustom, .result): field = "call_id"
            case (.anthropicMessages, .result): field = "tool_use_id"
            case (.chatCompletions, .result): field = "tool_call_id"
            default: field = "id"
            }
            guard let id = item[field] as? String else { return false }
            return id.utf8.elementsEqual(callID)
        }
    }

    private typealias Object = [String: Any]

    private static func object(_ data: Data) -> Object? {
        var syntax = JSONSyntax(bytes: Array(data), allowNewlines: true)
        guard syntax.isValidRecord() else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? Object
    }

    private func jsonItems(_ root: Object) -> [Object]? {
        switch (wire, role) {
        case (.responsesFunction, .call), (.responsesCustom, .call):
            guard root["object"] as? String == "response", root["status"] as? String == "completed",
                  let output = root["output"] as? [Object] else { return nil }
            let type = wire == .responsesCustom ? "custom_tool_call" : "function_call"
            return output.filter { $0["type"] as? String == type }
        case (.responsesFunction, .result), (.responsesCustom, .result):
            if root["input"] is String { return [] }
            guard let input = root["input"] as? [Object] else { return nil }
            let type = wire == .responsesCustom ? "custom_tool_call_output" : "function_call_output"
            return input.filter { $0["type"] as? String == type }
        case (.anthropicMessages, .call):
            guard root["type"] as? String == "message", root["role"] as? String == "assistant",
                  let blocks = root["content"] as? [Object] else { return nil }
            return blocks.filter { $0["type"] as? String == "tool_use" }
        case (.anthropicMessages, .result):
            guard let messages = root["messages"] as? [Object] else { return nil }
            return messages.filter { $0["role"] as? String == "user" }
                .flatMap { $0["content"] as? [Object] ?? [] }
                .filter { $0["type"] as? String == "tool_result" }
        case (.chatCompletions, .call):
            guard root["object"] as? String == "chat.completion", let choices = root["choices"] as? [Object],
                  choices.allSatisfy({ $0["message"] is Object }) else { return nil }
            return choices.compactMap { $0["message"] as? Object }
                .filter { $0["role"] as? String == "assistant" }
                .flatMap { $0["tool_calls"] as? [Object] ?? [] }
                .filter { $0["type"] as? String == "function" }
        case (.chatCompletions, .result):
            return (root["messages"] as? [Object])?.filter { $0["role"] as? String == "tool" }
        case (.gemini, .call):
            guard let candidates = root["candidates"] as? [Object] else { return nil }
            return candidates.compactMap { $0["content"] as? Object }
                .filter { $0["role"] as? String == "model" }
                .flatMap { $0["parts"] as? [Object] ?? [] }
                .compactMap { $0["functionCall"] as? Object }
        case (.gemini, .result):
            guard let contents = root["contents"] as? [Object] else { return nil }
            return contents.filter { $0["role"] as? String == "user" }
                .flatMap { $0["parts"] as? [Object] ?? [] }
                .compactMap { $0["functionResponse"] as? Object }
        }
    }

    private func streamItems(_ data: Data) -> [Object]? {
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        guard normalized.hasSuffix("\n\n") else { return nil }
        var dataLines: [Substring] = []
        var events: [Object] = []
        var done = false
        for line in normalized.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("data:") {
                let value = line.dropFirst(5)
                dataLines.append(value.first == " " ? value.dropFirst() : value)
            } else if line.isEmpty, !dataLines.isEmpty {
                guard !done, events.count < 512 else { return nil }
                let payload = dataLines.joined(separator: "\n")
                dataLines.removeAll(keepingCapacity: true)
                if payload == "[DONE]" { done = true; continue }
                guard let event = Self.object(Data(payload.utf8)) else { return nil }
                events.append(event)
            }
        }
        switch wire {
        case .responsesFunction, .responsesCustom:
            guard let last = events.last, last["type"] as? String == "response.completed",
                  let response = last["response"] as? Object else { return nil }
            return jsonItems(response)
        case .anthropicMessages:
            let lifecycle = events.filter { $0["type"] as? String != "ping" }
            guard lifecycle.first?["type"] as? String == "message_start",
                  lifecycle.last?["type"] as? String == "message_stop",
                  !lifecycle.contains(where: { $0["type"] as? String == "error" }) else { return nil }
            return lifecycle.filter { $0["type"] as? String == "content_block_start" }
                .compactMap { $0["content_block"] as? Object }
                .filter { $0["type"] as? String == "tool_use" }
        case .chatCompletions:
            guard done, !events.isEmpty else { return nil }
            var calls: [Int: [Int: Object]] = [:]
            var finished = Set<Int>()
            for event in events {
                guard event["object"] as? String == "chat.completion.chunk",
                      let choices = event["choices"] as? [Object] else { return nil }
                for choice in choices {
                    guard let index = choice["index"] as? Int,
                          let delta = choice["delta"] as? Object else { return nil }
                    if let raw = delta["tool_calls"] {
                        guard let entries = raw as? [Object], !finished.contains(index) else { return nil }
                        for entry in entries where entry["id"] != nil {
                            guard let toolIndex = entry["index"] as? Int, entry["type"] as? String == "function",
                                  entry["id"] is String, calls[index]?[toolIndex] == nil else { return nil }
                            calls[index, default: [:]][toolIndex] = entry
                        }
                    }
                    if choice["finish_reason"] is String { finished.insert(index) }
                }
            }
            guard !finished.isEmpty, calls.keys.allSatisfy(finished.contains) else { return nil }
            return calls.values.flatMap { $0.values }
        case .gemini:
            return nil
        }
    }
}

struct ReplayModelExchangeMatch: Equatable, Sendable {
    let exchange: HTTPExchange
    let role: ReplayModelReference.Role?
}

/// Shared across Replay layouts. The conservative row and byte ceilings bound a
/// lookup even when the step occurs during a burst of unrelated app requests.
struct ReplayModelExchangeScope: Equatable, Sendable {
    let focus: FocusScope
    let apps: [String]
    let interval: DateInterval

    static func protocolAtEndpoint(_ exchange: HTTPExchange) -> LLMFacts.Provider? {
        guard exchange.scheme == "https", exchange.method == "POST", exchange.id != nil,
              exchange.via == nil, exchange.agent == nil || exchange.agent == exchange.bundleID else { return nil }
        let path = exchange.path.prefix { $0 != "?" }
        switch (exchange.host, path) {
        case ("api.openai.com", "/v1/responses"), ("chatgpt.com", "/backend-api/codex/responses"):
            return .openAIResponses
        case ("api.openai.com", "/v1/chat/completions"), ("api.githubcopilot.com", "/chat/completions"):
            return .openAIChat
        case ("api.anthropic.com", "/v1/messages"):
            return .anthropic
        case ("generativelanguage.googleapis.com", _):
            guard path.hasPrefix("/v1beta/models/") || path.hasPrefix("/v1/models/"),
                  path.hasSuffix(":generateContent") || path.hasSuffix(":streamGenerateContent") else { return nil }
            return .gemini
        default: return nil
        }
    }

    func exact(in db: TrafficDatabase, reference: ReplayModelReference, stepTime: Date) throws -> ReplayModelExchangeMatch? {
        guard !apps.isEmpty else { return nil }
        let limit = 128
        let rows = try db.exchanges(since: interval.start, limit: limit, focus: focus, apps: apps, until: interval.end)
        guard rows.count < limit else { return nil }
        var remaining = 512 * 1024
        var matched: HTTPExchange?
        for row in rows where Self.protocolAtEndpoint(row) == reference.wire.provider {
            // Transcript timestamps can be rounded or written just before/after the SDK records an item.
            if reference.role == .call, row.started > stepTime.addingTimeInterval(5) { continue }
            if reference.role == .result, row.started < stepTime.addingTimeInterval(-2) { continue }
            let headers = reference.role == .call ? row.responseHeaders : row.requestHeaders
            let truncated = reference.role == .call ? row.responseTruncated : row.requestTruncated
            guard row.note == nil, !truncated, let id = row.id,
                  let mime = headers.first(where: { $0.name.caseInsensitiveCompare("Content-Type") == .orderedSame })?.value,
                  let data = try db.replayExchangeBody(id: id, side: reference.role.bodySide, maxBytes: min(remaining, 256 * 1024)),
                  let count = reference.occurrences(in: data, contentType: mime) else { return nil }
            remaining -= data.count
            if count == 0 { continue }
            guard count == 1, matched == nil else { return nil }
            matched = row
        }
        return matched.map { .init(exchange: $0.replayDisplayMetadata, role: reference.role) }
    }
}

extension HTTPExchange {
    /// Keep raw provider tool references and arguments out of Replay view state.
    var replayDisplayMetadata: Self {
        var value = self
        value.toolCalls = []
        value.toolResults = []
        value.mcp = []
        return value
    }
}
