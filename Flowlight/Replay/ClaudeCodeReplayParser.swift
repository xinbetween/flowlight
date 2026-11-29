import CoreFoundation
import Foundation

/// Dispatches record semantics and excerpt rendering. The ingestor owns byte framing,
/// checkpointing, consent, event identity, and proof verification for every layout.
struct ReplayRecordAdapter {
    enum Parsed {
        case record(CodexRolloutParseResult, confirmsSession: Bool = false)
        case conflictingSession
    }

    let layout: ReplaySourceKind

    func parse(_ line: Data, expectedNativeSessionID: UUID?) -> Parsed {
        switch layout {
        case .codex: return .record(CodexRolloutParser.parse(line))
        case .claudeCode:
            guard let expectedNativeSessionID else { return .conflictingSession }
            return ClaudeCodeReplayParser.parse(line, sessionID: expectedNativeSessionID)
        case .copilot:
            guard let expectedNativeSessionID else { return .conflictingSession }
            return CopilotReplayParser.parse(line, sessionID: expectedNativeSessionID)
        case .cursor:
            guard let expectedNativeSessionID else { return .conflictingSession }
            return CursorReplayParser.parse(line, sessionID: expectedNativeSessionID)
        case .windsurf:
            return WindsurfReplayParser.parse(line)
        case .aider, .openCode, .geminiCLI, .goose, .pi:
            return .record(.unknown) // These adapters have independent state or framing.
        }
    }

    var supportsModelReference: Bool {
        layout == .codex || layout == .claudeCode || layout == .copilot
    }

    func modelReference(_ line: Data, expectedNativeSessionID: UUID?, kind: ReplayEventKind) -> ReplayModelReference? {
        switch layout {
        case .codex: return ReplayModelReference.codexRecord(line, kind: kind)
        case .claudeCode:
            guard let expectedNativeSessionID else { return nil }
            return ClaudeCodeReplayParser.modelReference(line, sessionID: expectedNativeSessionID, kind: kind)
        case .copilot:
            guard let expectedNativeSessionID else { return nil }
            return CopilotReplayParser.modelReference(line, sessionID: expectedNativeSessionID, kind: kind)
        default: return nil
        }
    }

    func sections(_ line: Data, expectedNativeSessionID: UUID?, kind: ReplayEventKind) -> [ReplayExcerptSection] {
        switch layout {
        case .codex: return CodexReplayExcerpt.sections(from: line)
        case .claudeCode:
            guard let expectedNativeSessionID else { return [] }
            return ClaudeCodeReplayParser.sections(line, sessionID: expectedNativeSessionID, kind: kind)
        case .copilot:
            guard let expectedNativeSessionID else { return [] }
            return CopilotReplayParser.sections(line, sessionID: expectedNativeSessionID, kind: kind)
        case .cursor:
            guard let expectedNativeSessionID else { return [] }
            return CursorReplayParser.sections(line, sessionID: expectedNativeSessionID, kind: kind)
        case .windsurf:
            return WindsurfReplayParser.sections(line, kind: kind)
        case .pi:
            return PiReplayParser.sections(line, kind: kind)
        case .aider:
            return kind == .transcriptBlock ? AiderReplayParser.sections(from: line) : []
        case .openCode, .geminiCLI, .goose:
            return [] // These readers authenticate their own field sources.
        }
    }
}

/// A bounded projection of local Claude Code JSONL entries. Public SDK session-reader
/// fixtures document the persisted envelope, which differs from SDK stream messages.
private enum ClaudeCodeReplayParser {
    private typealias Object = [String: Any]
    private static let maximumBlocks = 128
    private static let ignoredEntries: Set<String> = [
        "summary", "custom-title", "ai-title", "tag", "progress", "system", "attachment",
        "file-history-snapshot", "queue-operation", "pr-link", "agent-name", "agent-color",
        "last-prompt", "session-title", "content-replacement", "rate-limit-event"
    ]
    private static let nonTextBlocks: Set<String> = ["thinking", "redacted_thinking", "image", "document"]
    private static let knownTools: Set<String> = [
        "Bash", "Read", "Edit", "Write", "MultiEdit", "Glob", "Grep", "NotebookEdit", "WebFetch", "WebSearch",
        "Agent", "Task", "TaskOutput", "TaskStop", "TodoWrite", "AskUserQuestion", "Skill", "ToolSearch"
    ]
    private static let syntheticUserPrefixes = [
        "<local-command-", "<command-name>", "<command-message>", "<command-args>", "<system-reminder>",
        "<task-notification>", "<bash-input>", "<bash-stdout>", "<bash-stderr>", "<user-prompt-submit-hook>"
    ]

    private enum Content {
        case message([String], user: Bool)
        case invocation(name: String, input: Object, call: CodexNativeID)
        case result([String], call: CodexNativeID, isError: Bool?)

        var kind: CodexEventMetadata.Kind {
            switch self {
            case .message(_, let user): return user ? .userMessage : .assistantMessage
            case .invocation: return .toolCall
            case .result: return .toolResult
            }
        }
    }

    private enum Entry {
        case event(Content, item: CodexNativeID?, timestamp: CodexTimestamp)
        case ignored, unknown, malformed, conflictingSession
    }

    static func parse(_ line: Data, sessionID: UUID) -> ReplayRecordAdapter.Parsed {
        switch decode(line, sessionID: sessionID) {
        case .conflictingSession: return .conflictingSession
        case .ignored: return .record(.ignored)
        case .unknown: return .record(.unknown)
        case .malformed: return .record(.malformed)
        case .event(let content, let item, let timestamp):
            var step = CodexReplayStep()
            var call: CodexNativeID?
            var outcome: CodexEventMetadata.Outcome?
            switch content {
            case .message(let text, _):
                step.metadata.textUTF8Bytes = step.analyzeText(text.joined(), field: .messageText)
            case .invocation(let name, _, let id):
                call = id
                if knownTools.contains(name) { step.metadata.entities = [.init(kind: .tool, label: name)] }
            case .result(let text, let id, let isError):
                call = id
                if let isError { outcome = isError ? .failed : .completed }
                if !text.isEmpty { step.metadata.resultUTF8Bytes = step.analyzeText(text.joined(), field: .toolResult) }
            }
            let event = CodexEventMetadata(content.kind, source: .responseItem, itemID: item,
                                           callID: call, toolFamily: call == nil ? nil : .function,
                                           reportedOutcome: outcome, step: step)
            return .record(.record(.init(ordinal: nil, writtenAt: timestamp, content: .event(event))), confirmsSession: true)
        }
    }

    static func modelReference(_ line: Data, sessionID: UUID, kind: ReplayEventKind) -> ReplayModelReference? {
        guard case .event(let content, _, _) = decode(line, sessionID: sessionID),
              content.kind.rawValue == kind.rawValue else { return nil }
        switch content {
        case .invocation(_, _, let call): return .init(role: .call, wire: .anthropicMessages, callID: call.rawValue)
        case .result(_, let call, _): return .init(role: .result, wire: .anthropicMessages, callID: call.rawValue)
        case .message: return nil
        }
    }

    static func sections(_ line: Data, sessionID: UUID, kind: ReplayEventKind) -> [ReplayExcerptSection] {
        guard case .event(let content, _, _) = decode(line, sessionID: sessionID), content.kind.rawValue == kind.rawValue else { return [] }
        switch content {
        case .message(let text, _): return CodexReplayExcerpt.transcriptText(text, kind: .message)
        case .invocation(let name, let input, _):
            if name == "Bash", let command = input["command"] as? String {
                return CodexReplayExcerpt.shellCommand(command)
            }
            return CodexReplayExcerpt.transcriptTool(name: knownTools.contains(name) ? name : nil, input: input)
        case .result(let text, _, _): return CodexReplayExcerpt.transcriptText(text, kind: .result)
        }
    }

    private static func decode(_ line: Data, sessionID: UUID) -> Entry {
        guard !line.isEmpty, line.count <= ReplayJSONLFramer.defaultMaximumLineBytes,
              String(data: line, encoding: .utf8) != nil else { return .malformed }
        var syntax = JSONSyntax(bytes: Array(line))
        guard syntax.isValidRecord(), let entry = (try? JSONSerialization.jsonObject(with: line)) as? Object,
              let type = entry["type"] as? String else { return .malformed }
        // A filename is only a locator. A contradictory explicit session ID invalidates
        // the indexed file, including when it appears in an otherwise ignored entry.
        let recordedSessionID = strictUUID(entry["sessionId"])
        if let recordedSessionID, recordedSessionID != sessionID { return .conflictingSession }
        if ignoredEntries.contains(type) { return .ignored }
        guard type == "user" || type == "assistant" else { return .unknown }
        guard recordedSessionID == sessionID else { return .malformed }
        for flag in ["isMeta", "isSidechain", "isCompactSummary", "isApiErrorMessage", "isVirtual"] {
            if let raw = entry[flag] {
                guard let value = boolean(raw) else { return .malformed }
                if value { return .ignored }
            }
        }
        if let team = entry["teamName"] as? String, !team.isEmpty { return .ignored }
        guard let message = entry["message"] as? Object, message["role"] as? String == type,
              let rawTime = entry["timestamp"] as? String, let timestamp = try? CodexTimestamp.parseUTC(rawTime),
              let rawContent = message["content"] else { return .malformed }
        if message["model"] as? String == "<synthetic>" { return .ignored }
        let itemID: CodexNativeID?
        if let rawItem = entry["uuid"] {
            guard let id = strictUUID(rawItem) else { return .malformed }
            itemID = .init(rawValue: id.uuidString)
        } else {
            itemID = nil
        }

        let user = type == "user"
        if let text = rawContent as? String {
            return visibleText(text, user: user) ? .event(.message([text], user: user), item: itemID, timestamp: timestamp) : .ignored
        }
        guard let blocks = rawContent as? [Object] else { return .malformed }
        guard blocks.count <= maximumBlocks else { return .unknown }
        var text: [String] = []
        var tool: Content?
        for block in blocks {
            guard let type = block["type"] as? String else { return .malformed }
            switch type {
            case "text":
                guard let part = block["text"] as? String else { return .malformed }
                if visibleText(part, user: user) { text.append(part) }
            case "tool_use" where !user:
                guard tool == nil else { return .unknown }
                guard let id = opaqueID(block["id"]), let name = block["name"] as? String,
                      !name.isEmpty, name.utf8.count <= CodexRolloutParser.maximumIDBytes,
                      let input = block["input"] as? Object else { return .malformed }
                tool = .invocation(name: name, input: input, call: id)
            case "tool_result" where user:
                guard tool == nil else { return .unknown }
                guard let id = opaqueID(block["tool_use_id"]) else { return .malformed }
                let isError = boolean(block["is_error"])
                if block["is_error"] != nil && isError == nil { return .malformed }
                guard let result = resultText(block["content"]) else { return .unknown }
                tool = .result(result, call: id, isError: isError)
            default:
                if !nonTextBlocks.contains(type) { return .unknown }
            }
        }
        // Sequence and excerpt locator both identify the physical line. Preserve that
        // contract by skipping ambiguous mixed or multi-tool lines with a coverage issue.
        if let tool {
            guard text.isEmpty else { return .unknown }
            return .event(tool, item: itemID, timestamp: timestamp)
        }
        return text.isEmpty ? .ignored : .event(.message(text, user: user), item: itemID, timestamp: timestamp)
    }

    private static func visibleText(_ text: String, user: Bool) -> Bool {
        let trimmed = text.drop(while: \.isWhitespace)
        return !trimmed.isEmpty && (!user || !syntheticUserPrefixes.contains { trimmed.hasPrefix($0) })
    }

    private static func resultText(_ raw: Any?) -> [String]? {
        guard let raw else { return [] }
        if let text = raw as? String { return [text] }
        guard let blocks = raw as? [Object], blocks.count <= maximumBlocks else { return nil }
        var result: [String] = []
        for block in blocks {
            if block["type"] as? String == "text", let text = block["text"] as? String {
                result.append(text)
            } else if block["type"] as? String != "image", block["type"] as? String != "document" {
                return nil
            }
        }
        return result
    }

    private static func boolean(_ value: Any?) -> Bool? {
        guard let value = value as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() else { return nil }
        return value.boolValue
    }

    private static func strictUUID(_ value: Any?) -> UUID? {
        guard let text = value as? String, text.utf8.count == 36, let id = UUID(uuidString: text),
              id.uuidString.lowercased() == text.lowercased() else { return nil }
        return id
    }

    private static func opaqueID(_ value: Any?) -> CodexNativeID? {
        guard let id = value as? String, (1...CodexRolloutParser.maximumIDBytes).contains(id.utf8.count),
              id.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95 })
        else { return nil }
        return .init(rawValue: id)
    }
}
