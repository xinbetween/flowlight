import Foundation

/// An opaque, scoped wire identifier. Compare decoded UTF-8 bytes so canonically
/// equivalent Unicode spellings cannot merge distinct source IDs.
struct CodexNativeID: Hashable, Encodable, Sendable {
    let rawValue: String

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue.utf8.elementsEqual(rhs.rawValue.utf8)
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(rawValue.utf8.count)
        for byte in rawValue.utf8 { hasher.combine(byte) }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

struct CodexTimestamp: Equatable, Encodable, Sendable {
    let date: Date
    let fractionalDigits: Int
}

struct CodexSessionMetadata: Equatable, Encodable, Sendable {
    let threadID: UUID
    let rootSessionID: UUID?
    let parentThreadID: UUID?
    let forkedFromThreadID: UUID?
    let createdAt: CodexTimestamp?
    let subagentHistoryStartOrdinal: UInt64?
    let displayMetadata: ReplaySessionMetadata?
}

struct CodexEventMetadata: Equatable, Sendable {
    enum Kind: String, Encodable, Sendable {
        case userMessage, assistantMessage, toolCall, toolResult
        case turnStarted, turnCompleted, turnAborted, transcriptBlock
    }
    enum Source: String, Encodable, Sendable { case responseItem, eventMessage, turnItem, transcript }
    enum ToolFamily: String, Encodable, Sendable { case function, custom, shell, mcp, patch, dynamic }
    enum Outcome: String, Encodable, Sendable { case completed, succeeded, failed, denied }
    enum AbortReason: String, Encodable, Sendable {
        case interrupted, replaced, reviewEnded = "review_ended", budgetLimited = "budget_limited"
    }

    let kind: Kind
    let source: Source
    let threadID: UUID?
    let turnID: CodexNativeID?
    let itemID: CodexNativeID?
    let callID: CodexNativeID?
    let occurredAt: CodexTimestamp?
    let toolFamily: ToolFamily?
    let reportedOutcome: Outcome?
    let abortReason: AbortReason?
    let step: CodexReplayStep

    init(_ kind: Kind, source: Source, threadID: UUID? = nil,
                     turnID: CodexNativeID? = nil, itemID: CodexNativeID? = nil,
                     callID: CodexNativeID? = nil, occurredAt: CodexTimestamp? = nil,
                     toolFamily: ToolFamily? = nil, reportedOutcome: Outcome? = nil,
                     abortReason: AbortReason? = nil, step: CodexReplayStep = .init()) {
        self.kind = kind
        self.source = source
        self.threadID = threadID
        self.turnID = turnID
        self.itemID = itemID
        self.callID = callID
        self.occurredAt = occurredAt
        self.toolFamily = toolFamily
        self.reportedOutcome = reportedOutcome
        self.abortReason = abortReason
        self.step = step
    }
}

struct CodexRolloutRecord: Equatable, Sendable {
    enum Content: Equatable, Sendable {
        case session(CodexSessionMetadata)
        case event(CodexEventMetadata)
    }

    let ordinal: UInt64?
    /// Recorder write time. A separately supplied `occurredAt` is event time.
    let writtenAt: CodexTimestamp?
    let content: Content
}

enum CodexRolloutParseResult: Equatable, Sendable {
    case record(CodexRolloutRecord)
    case ignored
    case unknown
    case malformed
    case tooBig
}

enum CodexRolloutParser {
    static let maximumRecordBytes = 1_048_576
    static let maximumIDBytes = 512

    /// Parse one complete UTF-8 JSONL record, optionally including its final LF or CRLF.
    /// File framing, partial writes, checkpoints, deduplication, and attribution belong to the caller.
    static func parse(_ data: Data) -> CodexRolloutParseResult {
        guard data.count <= maximumRecordBytes else { return .tooBig }
        var line = data
        if line.last == 0x0A { line.removeLast() }
        if line.last == 0x0D { line.removeLast() }
        guard !line.isEmpty, !line.contains(where: { $0 == 0 || $0 == 0x0A || $0 == 0x0D }),
              String(data: line, encoding: .utf8) != nil else { return .malformed }

        var syntax = JSONSyntax(bytes: Array(line))
        guard syntax.isValidRecord() else { return .malformed }
        do {
            return try JSONDecoder().decode(Projection.self, from: line).result
        } catch {
            return .malformed
        }
    }

    /// Codex's root session_index.jsonl records explicit names independently of rollouts.
    static func sessionTitle(_ line: Data) -> (id: UUID, title: String?, updatedAt: Date?)? {
        guard line.count <= 65_536 else { return nil }
        let bytes = line.last == 0x0D ? line.dropLast() : line
        guard String(data: bytes, encoding: .utf8) != nil else { return nil }
        var syntax = JSONSyntax(bytes: Array(bytes))
        guard syntax.isValidRecord(), let row = try? JSONDecoder().decode(SessionTitleRow.self, from: bytes) else { return nil }
        return (row.id, row.title, row.updatedAt)
    }

    private struct SessionTitleRow: Decodable {
        let id: UUID
        let title: String?
        let updatedAt: Date?

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: Key.self)
            id = try fields.requiredUUID("id")
            title = (try? fields.tag("thread_name")).flatMap(CodexSessionDisplay.title)
            updatedAt = (try? fields.timestamp("updated_at"))?.date
        }
    }
}

private enum CodexSessionDisplay {
    // Configurable provider IDs and client identifiers can carry private names or tokens.
    static let providers: Set<String> = ["openai", "ollama", "lmstudio", "amazon-bedrock", "amazon-bedrock-runtime", "gcp"]
    static let origins: Set<String> = [
        "codex_cli_rs", "codex_exec", "codex-tui", "codex_vscode", "Codex Desktop", "codex_atlas", "codex_chatgpt_desktop"
    ]
    private static let versionPattern = try! NSRegularExpression(
        pattern: #"\A[0-9]{1,4}\.[0-9]{1,4}\.[0-9]{1,4}(?:-(?:alpha|beta|rc|dev|nightly|preview)(?:\.[0-9]{1,8})?)?\z"#
    )
    private static let titlePattern = try! NSRegularExpression(
        pattern: #"\A[\p{L}\p{N}][\p{L}\p{M}\p{N}]*(?:[ '’\-][\p{L}\p{N}][\p{L}\p{M}\p{N}]*)*\z"#
    )
    private static let privateTextPattern = try! NSRegularExpression(
        pattern: #"(?i)\b(?:(?:bearer|basic auth|(?:api|access|private|ssh)[ -]?keys?|secrets?|credentials?|passwords?|passwd|passphrases?|tokens?|authorization)\b|sk-|xox[baprs]-|gh[pousr]_|github_pat_|(?:AKIA|ASIA)[A-Z0-9]{8,})"#
    )
    private static let commandNames: Set<String> = [
        "awk", "bash", "cat", "cd", "chmod", "chown", "cmd", "cp", "curl", "docker", "echo", "env", "exec",
        "export", "find", "gh", "git", "id", "kill", "kubectl", "ls", "make", "mkdir", "mv", "node", "npm", "npx",
        "open", "perl", "pip", "pnpm", "powershell", "pwd", "python", "python3", "rm", "ruby", "scp", "sed",
        "sh", "ssh", "sudo", "swift", "tar", "wget", "whoami", "xargs", "yarn", "zsh"
    ]

    static func version(_ value: String) -> String? {
        guard value.utf8.count <= 32, versionPattern.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) != nil
        else { return nil }
        return value
    }

    static func title(_ raw: String) -> String? {
        // Reject whole labels. Truncating a suspicious title can still reveal part of it.
        guard raw.utf8.count <= 384,
              raw.unicodeScalars.allSatisfy({ !$0.properties.isDefaultIgnorableCodePoint }) else { return nil }
        let value = raw.precomposedStringWithCanonicalMapping.split(separator: " ").joined(separator: " ")
        let range = NSRange(value.startIndex..., in: value)
        guard value.utf8.count <= 192, value.count <= 96,
              titlePattern.firstMatch(in: value, range: range) != nil,
              privateTextPattern.firstMatch(in: value, range: range) == nil,
              let first = value.split(separator: " ", maxSplits: 1).first,
              !commandNames.contains(first.lowercased()) else { return nil }
        // Common high-entropy-looking identifiers can lack both punctuation and a known prefix.
        for word in value.split(whereSeparator: { $0 == " " || $0 == "-" }) where word.utf8.allSatisfy({ $0 < 128 }) {
            let digits = word.utf8.filter { (48...57).contains($0) }.count
            guard word.utf8.count <= 24, digits < 12,
                  !(word.utf8.count >= 16 && (digits >= 2 || word.utf8.allSatisfy {
                      (65...70).contains($0) || (97...102).contains($0)
                  })) else { return nil }
        }
        return value
    }
}

/// Foundation's selective decoder can accept trailing commas, duplicate keys, and
/// invalid escapes or numbers in skipped fields. Check syntax without building a
/// raw payload tree. Only key bytes are collected while checking object uniqueness.
struct JSONSyntax {
    let bytes: [UInt8]
    private var next = 0
    private static let maximumDepth = 128
    private let allowNewlines: Bool

    init(bytes: [UInt8], allowNewlines: Bool = false) {
        self.bytes = bytes
        self.allowNewlines = allowNewlines
    }

    private var peek: UInt8? { next < bytes.count ? bytes[next] : nil }
    private var atDigit: Bool { peek.map { (48...57).contains($0) } ?? false }

    mutating func isValidRecord() -> Bool {
        skipWhitespace()
        guard peek == 123, value(depth: 0) else { return false }
        skipWhitespace()
        return next == bytes.count
    }

    private mutating func take(_ byte: UInt8) -> Bool {
        guard peek == byte else { return false }
        next += 1
        return true
    }

    private mutating func skipWhitespace() {
        while peek == 32 || peek == 9 || (allowNewlines && (peek == 10 || peek == 13)) { next += 1 }
    }

    private mutating func value(depth: Int) -> Bool {
        guard depth <= Self.maximumDepth else { return false }
        skipWhitespace()
        switch peek {
        case 123:
            next += 1
            return object(depth: depth)
        case 91:
            next += 1
            skipWhitespace()
            if take(93) { return true }
            repeat {
                guard value(depth: depth + 1) else { return false }
                skipWhitespace()
            } while take(44)
            return take(93)
        case 34: return scanString() != nil
        case 116: return literal("true")
        case 102: return literal("false")
        case 110: return literal("null")
        default: return number()
        }
    }

    private mutating func object(depth: Int) -> Bool {
        skipWhitespace()
        if take(125) { return true }
        var keys = Set<CodexNativeID>()
        repeat {
            skipWhitespace()
            let start = next
            guard let escaped = scanString() else { return false }
            let key: String
            if escaped {
                guard let decoded = try? JSONDecoder().decode(String.self, from: Data(bytes[start..<next])) else {
                    return false
                }
                key = decoded
            } else {
                key = String(decoding: bytes[(start + 1)..<(next - 1)], as: UTF8.self)
            }
            skipWhitespace()
            guard keys.insert(.init(rawValue: key)).inserted, take(58), value(depth: depth + 1) else { return false }
            skipWhitespace()
        } while take(44)
        return take(125)
    }

    private mutating func literal(_ text: String) -> Bool {
        for byte in text.utf8 where !take(byte) { return false }
        return true
    }

    private mutating func number() -> Bool {
        _ = take(45)
        guard atDigit else { return false }
        if !take(48) { while atDigit { next += 1 } }
        if take(46) {
            guard atDigit else { return false }
            while atDigit { next += 1 }
        }
        if take(101) || take(69) {
            if !take(43) { _ = take(45) }
            guard atDigit else { return false }
            while atDigit { next += 1 }
        }
        return true
    }

    /// Returns whether a syntactically valid string contained escapes.
    private mutating func scanString() -> Bool? {
        guard take(34) else { return nil }
        var escaped = false
        while let byte = peek {
            next += 1
            if byte == 34 { return escaped }
            guard byte >= 32 else { return nil }
            if byte != 92 { continue }
            escaped = true
            if take(117) {
                guard let unit = hexUnit(), !(0xDC00...0xDFFF).contains(unit) else { return nil }
                if (0xD800...0xDBFF).contains(unit) {
                    guard take(92), take(117), let low = hexUnit(), (0xDC00...0xDFFF).contains(low) else { return nil }
                }
            } else {
                switch peek {
                case 34, 47, 92, 98, 102, 110, 114, 116: next += 1
                default: return nil
                }
            }
        }
        return nil
    }

    private mutating func hexUnit() -> Int? {
        var result = 0
        for _ in 0..<4 {
            guard let byte = peek else { return nil }
            let digit: UInt8
            switch byte {
            case 48...57: digit = byte - 48
            case 65...70: digit = byte - 55
            case 97...102: digit = byte - 87
            default: return nil
            }
            result = result * 16 + Int(digit)
            next += 1
        }
        return result
    }
}

private struct Projection: Decodable {
    let result: CodexRolloutParseResult

    init(from decoder: Decoder) throws {
        let envelope = try decoder.container(keyedBy: Key.self)
        let ordinal = try envelope.optional(UInt64.self, "ordinal")
        let writtenAt = try envelope.timestamp("timestamp")
        let type = try envelope.tag("type")
        let content: CodexRolloutRecord.Content
        switch type {
        case "session_meta":
            content = .session(try Self.session(envelope.object("payload")))
        case "response_item", "event_msg":
            let payload = try envelope.object("payload")
            let event = try type == "response_item" ? Self.response(payload) : Self.event(payload)
            switch event {
            case .event(let metadata): content = .event(metadata)
            case .ignored: result = .ignored; return
            case .unknown: result = .unknown; return
            }
        case "turn_context", "compacted", "dynamic_tools_updated", "token_usage_record", "world_state",
             "retained_context", "security_risk_score", "realtime_item", "inter_agent_communication",
             "inter_agent_communication_metadata":
            _ = try envelope.object("payload")
            result = .ignored
            return
        default:
            guard envelope.contains(Key("payload")) else { throw InvalidRecord() }
            result = .unknown
            return
        }
        result = .record(.init(ordinal: ordinal, writtenAt: writtenAt, content: content))
    }

    private enum EventProjection {
        case event(CodexEventMetadata), ignored, unknown
    }

    private static func session(_ payload: Fields) throws -> CodexSessionMetadata {
        let thread = try payload.requiredUUID("id")
        let explicitParent = try payload.uuid("parent_thread_id")
        // Historical external-tagged SessionSource::SubAgent(SubAgentSource::ThreadSpawn).
        let source = try payload.objectIfPresent("source", orString: true)
        let spawn = try source?.objectIfPresent("subagent", orString: true)?
            .objectIfPresent("thread_spawn")
        let historicalParent = try spawn?.requiredUUID("parent_thread_id")
        if let explicitParent, let historicalParent, explicitParent != historicalParent {
            throw InvalidRecord()
        }
        let display = ReplaySessionMetadata(
            clientVersion: (try? payload.tag("cli_version")).flatMap(CodexSessionDisplay.version),
            modelProvider: (try? payload.tag("model_provider")).flatMap { CodexSessionDisplay.providers.contains($0) ? $0 : nil },
            origin: (try? payload.tag("originator")).flatMap { CodexSessionDisplay.origins.contains($0) ? $0 : nil }
        )
        return try .init(threadID: thread, rootSessionID: payload.uuid("session_id"),
                         parentThreadID: explicitParent ?? historicalParent,
                         forkedFromThreadID: payload.uuid("forked_from_id"),
                         createdAt: payload.timestamp("timestamp"),
                         subagentHistoryStartOrdinal: payload.optional(UInt64.self, "subagent_history_start_ordinal"),
                         displayMetadata: display.ifPresent)
    }

    private static func response(_ payload: Fields) throws -> EventProjection {
        let type = try payload.tag("type")
        switch type {
        case "message", "function_call", "custom_tool_call", "function_call_output", "custom_tool_call_output",
             "local_shell_call": break
        case "reasoning", "agent_message", "additional_tools", "web_search_call", "tool_search_call",
             "tool_search_output", "image_generation_call", "configuration_update", "compaction",
             "compaction_trigger", "context_compaction", "other": return .ignored
        default: return .unknown
        }

        let item = try payload.id("id")
        let metadata = try payload.objectIfPresent("internal_chat_message_metadata_passthrough")
        let turn = try metadata?.id("turn_id")
        if type == "message" {
            let role = try payload.tag("role")
            var blocks = try payload.nestedUnkeyedContainer(forKey: Key("content"))
            switch role {
            case "user", "assistant":
                let assistant = role == "assistant"
                var step = CodexReplayStep()
                if assistant { step.metadata.responsePhase = payload.responsePhase }
                step.metadata.textUTF8Bytes = step.analyzeBlocks(&blocks, field: .messageText,
                                                                types: assistant ? ["output_text"] : ["input_text"])
                return .event(.init(assistant ? .assistantMessage : .userMessage, source: .responseItem,
                                    turnID: turn, itemID: item, step: step))
            case "system", "developer", "tool", "function": return .ignored
            default: return .unknown
            }
        }

        let call = try payload.id("call_id")
        let family: CodexEventMetadata.ToolFamily = type.hasPrefix("custom_") ? .custom : .function
        switch type {
        case "function_call", "custom_tool_call":
            guard let call else { throw InvalidRecord() }
            let name = try payload.decode(String.self, forKey: Key("name"))
            let arguments = try payload.decode(String.self, forKey: Key(type == "function_call" ? "arguments" : "input"))
            var step = CodexReplayStep()
            if payload.hasNoNamespace {
                let tool = ReplayBuiltInTool(rawValue: name)
                // Only the known custom tool is shared with the function call format.
                if family == .function || tool == .applyPatch { step.metadata.builtInTool = tool }
            }
            step.metadata.argumentsUTF8Bytes = step.analyzeText(arguments, field: .toolArguments)
            if step.metadata.builtInTool == .execCommand, let fields = CodexReplayStep.commandArguments(arguments),
               let command = fields.command {
                step.analyzeCommand(command)
            }
            return .event(.init(.toolCall, source: .responseItem, turnID: turn, itemID: item,
                                callID: call, toolFamily: family, step: step))
        case "function_call_output", "custom_tool_call_output":
            if type == "custom_tool_call_output" && call == nil { throw InvalidRecord() }
            var step = CodexReplayStep()
            try step.analyzeOutput(payload)
            // Both supported wire encodings omit the in-memory success flag.
            return .event(.init(.toolResult, source: .responseItem, turnID: turn, itemID: item,
                                callID: call, toolFamily: family, step: step))
        case "local_shell_call":
            _ = try payload.tag("status")
            let action = try payload.object("action")
            var step = CodexReplayStep()
            if (try? action.tag("type")) == "exec" { step.analyzeCommandFields(action) }
            return .event(.init(.toolCall, source: .responseItem, turnID: turn, itemID: item,
                                callID: call, toolFamily: .shell, step: step))
        default:
            return .unknown
        }
    }

    private static func event(_ payload: Fields) throws -> EventProjection {
        switch try payload.tag("type") {
        case "user_message", "agent_message":
            let text = try payload.decode(String.self, forKey: Key("message"))
            let isUser = try payload.tag("type") == "user_message"
            var step = CodexReplayStep()
            if !isUser { step.metadata.responsePhase = payload.responsePhase }
            step.metadata.textUTF8Bytes = step.analyzeText(text, field: .messageText)
            return .event(.init(isUser ? .userMessage : .assistantMessage, source: .eventMessage, step: step))
        case "task_started", "turn_started", "task_complete", "turn_complete", "turn_aborted":
            return try lifecycle(payload)
        case "item_completed", "item_started":
            return try turnItem(payload)
        case "exec_command_begin", "exec_command_end", "patch_apply_begin", "patch_apply_end",
             "mcp_tool_call_begin", "mcp_tool_call_end":
            return try legacyTool(payload)
        case "agent_reasoning", "agent_reasoning_raw_content", "agent_reasoning_section_break",
             "agent_reasoning_delta", "agent_reasoning_raw_content_delta", "agent_reasoning_content_delta",
             "agent_message_delta", "agent_message_content_delta", "token_count", "context_compacted",
             "turn_diff", "thread_rolled_back", "exec_command_output_delta", "error", "warning",
             "exec_approval_request", "apply_patch_approval_request", "guardian_assessment", "thread_settings_applied":
            return .ignored
        default:
            return .unknown
        }
    }

    private static func lifecycle(_ payload: Fields) throws -> EventProjection {
        let type = try payload.tag("type")
        // Pre-turn-ID archives used task_started/task_complete without an ID.
        let turn = try payload.id("turn_id")
        if (type == "turn_started" || type == "turn_complete") && turn == nil { throw InvalidRecord() }
        switch type {
        case "task_started", "turn_started":
            return .event(.init(.turnStarted, source: .eventMessage, turnID: turn,
                                occurredAt: try payload.epoch("started_at")))
        case "task_complete", "turn_complete":
            let error = try payload.objectIfPresent("error")
            try error?.requireString("message")
            return .event(.init(.turnCompleted, source: .eventMessage, turnID: turn,
                                occurredAt: try payload.epoch("completed_at"),
                                reportedOutcome: error == nil ? .completed : .failed))
        default:
            let reason = try CodexEventMetadata.AbortReason(rawValue: payload.tag("reason"))
            return .event(.init(.turnAborted, source: .eventMessage, turnID: turn,
                                occurredAt: try payload.epoch("completed_at"), abortReason: reason))
        }
    }

    private static func turnItem(_ payload: Fields) throws -> EventProjection {
        let item = try payload.object("item")
        let type = try item.tag("type")
        let started = try payload.tag("type") == "item_started"
        switch type {
        case "UserMessage", "AgentMessage", "FunctionCallOutput", "CommandExecution", "McpToolCall",
             "FileChange", "DynamicToolCall": break
        case "Reasoning", "HookPrompt", "Plan", "ContextCompaction", "Extension", "SubAgentActivity",
             "CollabAgentToolCall", "ImageView", "ImageGeneration", "EnteredReviewMode", "ExitedReviewMode", "WebSearch":
            return .ignored
        default: return .unknown
        }

        let thread = try payload.requiredUUID("thread_id")
        let turn = try payload.requiredID("turn_id")
        let id = try item.requiredID("id")
        let time = try payload.epoch(started ? "started_at_ms" : "completed_at_ms", milliseconds: true)
        var step = CodexReplayStep()
        switch type {
        case "UserMessage", "AgentMessage":
            if started { return .ignored }
            var blocks = try item.nestedUnkeyedContainer(forKey: Key("content"))
            if type == "AgentMessage" { step.metadata.responsePhase = item.responsePhase }
            step.metadata.textUTF8Bytes = step.analyzeBlocks(&blocks, field: .messageText, types: ["text", "Text"])
            return .event(.init(type == "UserMessage" ? .userMessage : .assistantMessage, source: .turnItem,
                                threadID: thread, turnID: turn, itemID: id, occurredAt: time, step: step))
        case "FunctionCallOutput":
            if started { return .ignored }
            try step.analyzeOutput(item)
            return .event(.init(.toolResult, source: .turnItem, threadID: thread, turnID: turn,
                                itemID: id, occurredAt: time, toolFamily: .function, step: step))
        default:
            let family: CodexEventMetadata.ToolFamily
            let status: String? = try item.optional(String.self, "status")
            var outcome = started ? nil : Self.outcome(status)
            switch type {
            case "CommandExecution":
                family = .shell
                if started {
                    step.analyzeCommandFields(item)
                } else {
                    step.addCommandResult(item, outcome: outcome)
                }
            case "FileChange": family = .patch
            case "DynamicToolCall":
                family = .dynamic
                if !started, let success = try item.optional(Bool.self, "success"), outcome != .failed {
                    outcome = success ? .succeeded : .failed
                }
            default:
                family = .mcp
                if started {
                    step.analyzeMCPInvocation(item)
                } else if let reported = try item.objectIfPresent("result") {
                    try step.analyzeMCPContent(reported)
                    if let isError = try reported.optional(Bool.self, "isError"), outcome != .failed {
                        outcome = isError ? .failed : .succeeded
                    }
                }
            }
            return .event(.init(started ? .toolCall : .toolResult, source: .turnItem,
                                threadID: thread, turnID: turn, itemID: id, callID: id, occurredAt: time,
                                toolFamily: family, reportedOutcome: outcome, step: step))
        }
    }

    private static func legacyTool(_ payload: Fields) throws -> EventProjection {
        let type = try payload.tag("type")
        let started = type.hasSuffix("_begin")
        let call = try payload.requiredID("call_id")
        // Some Codex event producers serialize an empty default turn_id for older records.
        let turn = try payload.id("turn_id", emptyIsAbsent: true)
        let family: CodexEventMetadata.ToolFamily
        var time: CodexTimestamp?
        var outcome: CodexEventMetadata.Outcome?
        var step = CodexReplayStep()
        switch type {
        case "exec_command_begin", "exec_command_end":
            family = .shell
            time = try payload.epoch(started ? "started_at_ms" : "completed_at_ms", milliseconds: true)
            if started {
                step.analyzeCommandFields(payload)
            } else {
                if let status = try payload.optional(String.self, "status") {
                    outcome = Self.outcome(status)
                } else {
                    let code = try payload.decode(Int32.self, forKey: Key("exit_code"))
                    outcome = code == 0 ? .succeeded : .failed
                }
                step.addCommandResult(payload, outcome: outcome)
            }
        case "patch_apply_begin", "patch_apply_end":
            family = .patch
            if !started {
                let success = try payload.decode(Bool.self, forKey: Key("success"))
                let status = try Self.outcome(payload.optional(String.self, "status"))
                if status == .denied || status == .failed { outcome = status }
                else { outcome = success ? .succeeded : .failed }
            }
        default:
            family = .mcp
            let invocation = try payload.object("invocation")
            if started {
                step.analyzeMCPInvocation(invocation)
            } else {
                let result = try payload.object("result")
                let ok = result.contains(Key("Ok"))
                let err = result.contains(Key("Err"))
                guard ok != err else { throw InvalidRecord() }
                if ok {
                    let reported = try result.object("Ok")
                    try step.analyzeMCPContent(reported)
                    switch try reported.optional(Bool.self, "isError") {
                    case true?: outcome = .failed
                    case false?: outcome = .succeeded
                    case nil: outcome = .completed
                    }
                } else {
                    let text = try result.decode(String.self, forKey: Key("Err"))
                    step.metadata.resultUTF8Bytes = step.analyzeText(text, field: .toolResult)
                    outcome = .failed
                }
            }
        }
        return .event(.init(started ? .toolCall : .toolResult, source: .eventMessage, turnID: turn,
                            callID: call, occurredAt: time, toolFamily: family, reportedOutcome: outcome, step: step))
    }

    private static func outcome(_ status: String?) -> CodexEventMetadata.Outcome? {
        switch status {
        case "completed": return .completed
        case "failed": return .failed
        case "declined": return .denied
        default: return nil
        }
    }
}

/// The parser's working projection. Unrecognized names and hostnames stay transient
/// until the ingestor turns them into grant-scoped aliases. This type cannot be encoded.
struct CodexReplayStep: Equatable, Sendable {
    struct PrivateEntity: Equatable, Sendable {
        let kind: ReplayStepEntity.Kind
        let identifier: String
    }

    var metadata = ReplayStepMetadata()
    private(set) var privateEntities: [PrivateEntity] = []

    private static let maxTextBlocks = 128
    private static let maxTextBytes = CodexRolloutParser.maximumRecordBytes
    private static let maxAnalysisBytes = 16 * 1024
    private static let maxDurationMilliseconds = 7 * 24 * 60 * 60 * 1000

    mutating func analyzeText(_ text: String, field: ReplayStepFinding.Field) -> Int? {
        let bytes = text.utf8.count
        if bytes <= Self.maxAnalysisBytes, Self.containsCredential(text) {
            addFinding(.possibleCredential, field: field)
        }
        return bytes <= Self.maxTextBytes ? bytes : nil
    }

    /// Count only explicitly recognized text blocks. An invalid recognized block or an
    /// over-budget collection makes the total unavailable. Image and binary data are skipped.
    fileprivate mutating func analyzeBlocks(_ blocks: inout UnkeyedDecodingContainer,
                                            field: ReplayStepFinding.Field, types: Set<String>) -> Int? {
        guard let count = blocks.count, count <= Self.maxTextBlocks else { return nil }
        var total = 0
        var recognized = false
        var valid = true
        while !blocks.isAtEnd {
            // superDecoder advances even when the array element is not an object.
            guard let decoder = try? blocks.superDecoder() else { return nil }
            guard let block = try? decoder.container(keyedBy: Key.self),
                  let type = try? block.tag("type"), types.contains(type) else { continue }
            recognized = true
            guard let text = try? block.decode(String.self, forKey: Key("text")),
                  let bytes = analyzeText(text, field: field) else { valid = false; continue }
            total += bytes
            guard total <= Self.maxTextBytes else { return nil }
        }
        return recognized && valid ? total : nil
    }

    fileprivate mutating func analyzeOutput(_ payload: Fields) throws {
        if var blocks = try? payload.nestedUnkeyedContainer(forKey: Key("output")) {
            metadata.resultUTF8Bytes = analyzeBlocks(&blocks, field: .toolResult, types: ["input_text", "output_text"])
        } else {
            let text = try payload.decode(String.self, forKey: Key("output"))
            metadata.resultUTF8Bytes = analyzeText(text, field: .toolResult)
        }
    }

    fileprivate mutating func analyzeMCPContent(_ fields: Fields) throws {
        var blocks = try fields.nestedUnkeyedContainer(forKey: Key("content"))
        metadata.resultUTF8Bytes = analyzeBlocks(&blocks, field: .toolResult, types: ["text"])
    }

    struct CommandArguments: Decodable {
        let command: String?
        let workingDirectory: String?
        enum CodingKeys: String, CodingKey { case command = "cmd", workingDirectory = "workdir" }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            command = try fields.decodeIfPresent(String.self, forKey: .command)
            workingDirectory = try? fields.decode(String.self, forKey: .workingDirectory)
        }
    }

    static func commandArguments(_ text: String) -> CommandArguments? {
        guard text.utf8.count <= maxAnalysisBytes else { return nil }
        let bytes = Array(text.utf8)
        var syntax = JSONSyntax(bytes: bytes, allowNewlines: true)
        guard syntax.isValidRecord() else { return nil }
        return try? JSONDecoder().decode(CommandArguments.self, from: Data(bytes))
    }

    fileprivate mutating func analyzeCommandFields(_ fields: Fields) {
        if let command = try? fields.decode(String.self, forKey: Key("command")) {
            analyzeCommand(command)
            return
        }
        guard var argv = try? fields.nestedUnkeyedContainer(forKey: Key("command")),
              let count = argv.count, (1...64).contains(count) else { return }
        var words: [String] = []
        var bytes = 0
        while !argv.isAtEnd {
            guard let word = try? argv.decode(String.self) else { return }
            bytes += word.utf8.count
            guard bytes <= Self.maxAnalysisBytes else { return }
            words.append(word)
        }
        if let command = ReplayShellSyntax.wrappedCommand(words) {
            analyzeCommand(command)
        } else {
            for word in words { _ = analyzeText(word, field: .command) }
            // A structured argv already records one executable and its literal arguments.
            analyzeCommandWords(words)
        }
    }

    fileprivate mutating func analyzeCommand(_ command: String) {
        guard command.utf8.count <= Self.maxAnalysisBytes else { return }
        _ = analyzeText(command, field: .command)
        if let words = ReplayShellSyntax.literalWords(command) { analyzeCommandWords(words) }
    }

    fileprivate mutating func addCommandResult(_ fields: Fields, outcome: CodexEventMetadata.Outcome?) {
        if outcome != .denied {
            metadata.exitCode = try? fields.decode(Int32.self, forKey: Key("exit_code"))
        }
        if let duration = try? fields.decode(Int.self, forKey: Key("duration_ms")),
           (0...Self.maxDurationMilliseconds).contains(duration) {
            metadata.elapsedMilliseconds = duration
        } else if let duration = try? fields.object("duration"),
                  let seconds = try? duration.decode(Int.self, forKey: Key("secs")),
                  let nanos = try? duration.decode(Int.self, forKey: Key("nanos")),
                  (0...(Self.maxDurationMilliseconds / 1_000)).contains(seconds), (0..<1_000_000_000).contains(nanos) {
            let elapsed = seconds * 1_000 + nanos / 1_000_000
            if elapsed <= Self.maxDurationMilliseconds { metadata.elapsedMilliseconds = elapsed }
        }
        if let text = try? fields.decode(String.self, forKey: Key("aggregated_output")) {
            metadata.resultUTF8Bytes = analyzeText(text, field: .toolResult)
        }
    }

    fileprivate mutating func analyzeMCPInvocation(_ fields: Fields) {
        guard let server = try? fields.tag("server"), Self.isIdentifier(server),
              let tool = try? fields.tag("tool"), Self.isIdentifier(tool) else { return }
        let documentedTools: Set<String> = ["browser_navigate", "browser_snapshot", "browser_click", "browser_type", "browser_take_screenshot"]
        let isKnownPlaywright = server == "playwright" && documentedTools.contains(tool)
        let isKnownGitHub = server == "github" && ["get_file_contents", "list_issues", "search_code"].contains(tool)
        if isKnownPlaywright || isKnownGitHub {
            addEntity(.mcpServer, server)
            addEntity(.tool, tool)
        } else {
            privateEntities.append(.init(kind: .mcpServer, identifier: server))
            privateEntities.append(.init(kind: .tool, identifier: "\(server)/\(tool)"))
        }
        // Only the exact operation with a defined URL field gets a requested domain.
        if isKnownPlaywright, tool == "browser_navigate", let arguments = try? fields.object("arguments"),
           let url = try? arguments.tag("url") {
            _ = analyzeText(url, field: .toolArguments)
            if let host = Self.requestHost(url) { addHost(host) }
        }
    }

    private mutating func addFinding(_ category: ReplayStepFinding.Category, field: ReplayStepFinding.Field) {
        let finding = ReplayStepFinding(category: category, field: field)
        if !metadata.findings.contains(finding) { metadata.findings.append(finding) }
    }

    private mutating func addEntity(_ kind: ReplayStepEntity.Kind, _ label: String) {
        let entity = ReplayStepEntity(kind: kind, label: label)
        if metadata.entities == nil { metadata.entities = [] }
        if metadata.entities?.contains(entity) == false { metadata.entities?.append(entity) }
    }

    private static func isIdentifier(_ text: String) -> Bool {
        (1...64).contains(text.utf8.count) && text.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 95 || $0 == 45
        }
    }

    private static let credentialPattern = try! NSRegularExpression(pattern: #"(?<![A-Za-z0-9_-])(?:-----BEGIN (?:(?:RSA|EC|DSA|OPENSSH|ENCRYPTED) )?PRIVATE KEY-----\R[A-Za-z0-9+/]{32,}|(?:AKIA|ASIA)[A-Z0-9]{16}|gh[pousr]_[A-Za-z0-9]{24,}|github_pat_[A-Za-z0-9_]{30,}|sk-(?:proj-|svcacct-)?[A-Za-z0-9_-]{20,}|xox[baprs]-[A-Za-z0-9-]{15,}|(?i:bearer)[\t ]+[A-Za-z0-9_.~+/-]{20,}={0,2})(?![A-Za-z0-9_-])"#)
    private static let placeholderPattern = try! NSRegularExpression(pattern: #"(?:^|[-_])(?:your|example|dummy|placeholder|redacted|changeme|test)(?:[-_]|$)|^x{3,}$"#, options: .caseInsensitive)

    private static func containsCredential(_ text: String) -> Bool {
        // This is a bounded token-signature check for text, not the advisory scanner's
        // configuration-key heuristic. It suppresses template tokens and values with one repeated byte.
        let range = NSRange(text.startIndex..., in: text)
        var found = false
        credentialPattern.enumerateMatches(in: text, range: range) { result, _, stop in
            guard let result, let matchRange = Range(result.range, in: text) else { return }
            let match = text[matchRange]
            var token = match.split(whereSeparator: \.isWhitespace).last.map(String.init) ?? ""
            for prefix in ["sk-proj-", "sk-svcacct-", "sk-", "ghp_", "github_pat_", "AKIA", "ASIA"] where token.hasPrefix(prefix) {
                token.removeFirst(prefix.count)
                break
            }
            guard Set(token.utf8).count >= 6,
                  placeholderPattern.firstMatch(in: token, range: NSRange(token.startIndex..., in: token)) == nil else { return }
            found = true
            stop.pointee = true
        }
        return found
    }

    private mutating func analyzeCommandWords(_ words: [String]) {
        guard let name = ReplayShellSyntax.programLabel(words) else { return }
        addEntity(.application, name)
        if name == "curl", let request = Self.curlRequest(words.dropFirst()) {
            addHost(request.host)
            if request.upload { addFinding(.fileUploadIntent, field: .command) }
        }
    }

    private static func curlRequest(_ args: ArraySlice<String>) -> (host: String, upload: Bool)? {
        var index = args.startIndex
        var host: String?
        var upload = false
        while index < args.endIndex {
            let argument = args[index]
            index += 1
            switch argument {
            case "-s", "-S", "-f", "-L", "-fsS", "--silent", "--show-error", "--fail", "--location": continue
            case "--upload-file", "-T", "--url":
                guard index < args.endIndex else { return nil }
                let value = args[index]
                index += 1
                if argument == "--url" {
                    guard host == nil, let requested = requestHost(value) else { return nil }
                    host = requested
                } else {
                    guard !upload, !value.isEmpty, !value.hasPrefix("-"),
                          !value.contains(where: { "{}[]\r\n".contains($0) }) else { return nil }
                    upload = true
                }
            default:
                guard host == nil, let requested = requestHost(argument) else { return nil }
                host = requested
            }
        }
        return host.map { ($0, upload) }
    }

    private static func requestHost(_ url: String) -> String? {
        guard url.utf8.count <= 2_048, !url.contains(where: { "{}[]\\\r\n".contains($0) }),
              let parsed = URLComponents(string: url), ["http", "https"].contains(parsed.scheme?.lowercased() ?? ""),
              parsed.user == nil, parsed.password == nil, let host = parsed.host?.lowercased(), host.utf8.count <= 253 else { return nil }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2, labels.last?.utf8.contains(where: { (97...122).contains($0) }) == true,
              labels.allSatisfy({ (1...63).contains($0.utf8.count) && !$0.hasPrefix("-") && !$0.hasSuffix("-") &&
                  $0.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
              }) else { return nil }
        return host
    }

    private mutating func addHost(_ host: String) {
        // Exact public labels only. Arbitrary subdomains and private DNS names can carry user data.
        if ["example.com", "example.net", "example.org", "github.com", "api.github.com", "api.openai.com", "registry.npmjs.org"].contains(host) {
            addEntity(.domain, host)
        } else {
            let entity = PrivateEntity(kind: .domain, identifier: host)
            if !privateEntities.contains(entity) { privateEntities.append(entity) }
        }
    }
}

/// Recognizes one literal shell command and returns names only from a fixed allowlist.
enum ReplayShellSyntax {
    private static let programs: Set<String> = ["curl", "wget", "git", "swift", "xcodebuild", "python3", "node", "npm", "rg", "ls", "cat", "sed", "jq"]

    static func wrappedCommand(_ words: [String]) -> String? {
        guard words.count == 3, ["/bin/sh", "/bin/bash", "/bin/zsh"].contains(words[0]),
              ["-c", "-lc"].contains(words[1]) else { return nil }
        return words[2]
    }

    static func programLabel(_ words: [String]) -> String? {
        guard let executable = words.first,
              let name = executable.split(separator: "/").last.map(String.init), programs.contains(name),
              [name, "/bin/\(name)", "/usr/bin/\(name)", "/usr/local/bin/\(name)", "/opt/homebrew/bin/\(name)"].contains(executable)
        else { return nil }
        return name
    }

    // Expansions, shell operators, escaped content, and executable wrappers are outside this recognizer's coverage.
    static func literalWords(_ command: String) -> [String]? {
        var quote: UInt8?
        var current: [UInt8] = []
        var words: [String] = []
        var inWord = false
        for byte in command.utf8 {
            if let active = quote {
                if byte == active { quote = nil }
                else if byte < 32 || (active == 34 && [36, 92, 96].contains(byte)) { return nil }
                else { current.append(byte) }
            } else if byte == 32 || byte == 9 {
                if inWord {
                    words.append(String(decoding: current, as: UTF8.self))
                    guard words.count < 64 else { return nil }
                    current.removeAll(keepingCapacity: true)
                    inWord = false
                }
            } else if byte == 34 || byte == 39 {
                quote = byte
                inWord = true
            } else {
                guard byte >= 32, ![35, 36, 38, 40, 41, 42, 59, 60, 62, 63, 91, 92, 96, 123, 124, 125, 126].contains(byte) else { return nil }
                current.append(byte)
                inWord = true
            }
        }
        guard quote == nil else { return nil }
        if inWord { words.append(String(decoding: current, as: UTF8.self)) }
        return words
    }
}

/// Display-only extraction of the observed Code Mode wrapper. All bytes must match
/// the supported grammar. In particular, nothing evaluates JavaScript or substitutes arguments.
struct CodexCodeModeShell {
    let command: String
    let workingDirectory: String?

    static func decode(_ source: String) -> Self? {
        guard source.utf8.count <= 16 * 1024 else { return nil }
        var scanner = Scanner(bytes: Array(source.utf8))
        scanner.skipWhitespace()
        if scanner.take("const") {
            // A recorded form assigns the result to `r` without using it elsewhere.
            guard scanner.skipWhitespace(), scanner.take("r"), scanner.token("=") else { return nil }
            scanner.skipWhitespace()
        }
        guard scanner.take("await"), scanner.skipWhitespace(), scanner.take("tools.exec_command"),
              scanner.token("("), scanner.token("{") else { return nil }

        var seen: Set<String> = []
        var command: String?
        var workingDirectory: String?
        while !scanner.token("}") {
            guard let key = scanner.key(), seen.insert(key).inserted, scanner.token(":") else { return nil }
            scanner.skipWhitespace()
            switch key {
            case "cmd":
                guard let value = scanner.string() else { return nil }
                command = value
            case "workdir":
                guard let value = scanner.string() else { return nil }
                workingDirectory = value
            case "yield_time_ms", "max_output_tokens":
                guard scanner.unsignedInteger() else { return nil }
            default: return nil
            }
            if !scanner.token(",") {
                guard scanner.take("}") else { return nil }
                break
            }
        }
        guard scanner.token(")") else { return nil }
        _ = scanner.token(";")
        scanner.skipWhitespace()
        guard scanner.atEnd, let command, let words = ReplayShellSyntax.literalWords(command),
              let executable = words.first, !executable.isEmpty else { return nil }
        return .init(command: command, workingDirectory: workingDirectory)
    }

    private struct Scanner {
        let bytes: [UInt8]
        private var next = 0
        private var peek: UInt8? { next < bytes.count ? bytes[next] : nil }
        var atEnd: Bool { next == bytes.count }

        init(bytes: [UInt8]) { self.bytes = bytes }

        @discardableResult
        mutating func skipWhitespace() -> Bool {
            let start = next
            while let byte = peek, [9, 10, 13, 32].contains(byte) { next += 1 }
            return next != start
        }

        mutating func token(_ value: String) -> Bool {
            skipWhitespace()
            return take(value)
        }

        mutating func take(_ value: String) -> Bool {
            guard bytes[next...].starts(with: value.utf8) else { return false }
            next += value.utf8.count
            return true
        }

        mutating func key() -> String? {
            if peek == 34 { return string() }
            let start = next
            while let byte = peek, (97...122).contains(byte) || byte == 95 { next += 1 }
            return start == next ? nil : String(decoding: bytes[start..<next], as: UTF8.self)
        }

        mutating func string() -> String? {
            let start = next
            guard take("\"") else { return nil }
            while let byte = peek {
                next += 1
                if byte == 34 {
                    // JSON escapes are a narrow subset of JavaScript string literal escapes.
                    return try? JSONDecoder().decode(String.self, from: Data(bytes[start..<next]))
                }
                if byte == 92 {
                    guard !atEnd else { return nil }
                    next += 1
                }
            }
            return nil
        }

        mutating func unsignedInteger() -> Bool {
            let start = next
            if take("0") { return true }
            while let byte = peek, (48...57).contains(byte) { next += 1 }
            guard (1...10).contains(next - start) else { return false }
            return UInt32(String(decoding: bytes[start..<next], as: UTF8.self)) != nil
        }
    }
}

private struct InvalidRecord: Error {}

private struct Key: CodingKey {
    let stringValue: String
    let intValue: Int? = nil
    init(_ name: String) { stringValue = name }
    init?(stringValue: String) { self.init(stringValue) }
    init?(intValue: Int) { return nil }
}

private typealias Fields = KeyedDecodingContainer<Key>

private extension Fields {
    func optional<T: Decodable>(_ type: T.Type, _ name: String) throws -> T? {
        try decodeIfPresent(type, forKey: Key(name))
    }

    func tag(_ name: String) throws -> String {
        let value = try decode(String.self, forKey: Key(name))
        guard !value.isEmpty else { throw InvalidRecord() }
        return value
    }

    func object(_ name: String) throws -> Fields {
        try nestedContainer(keyedBy: Key.self, forKey: Key(name))
    }

    func objectIfPresent(_ name: String, orString: Bool = false) throws -> Fields? {
        let key = Key(name)
        guard contains(key), try !decodeNil(forKey: key) else { return nil }
        if orString, (try? decode(String.self, forKey: key)) != nil { return nil }
        return try object(name)
    }

    func requireString(_ name: String) throws {
        _ = try decode(String.self, forKey: Key(name))
    }

    var responsePhase: ReplayResponsePhase? {
        (try? tag("phase")).flatMap(ReplayResponsePhase.init(rawValue:))
    }

    var hasNoNamespace: Bool {
        let key = Key("namespace")
        return !contains(key) || (try? decodeNil(forKey: key)) == true
    }

    func id(_ name: String, emptyIsAbsent: Bool = false) throws -> CodexNativeID? {
        guard let value = try optional(String.self, name) else { return nil }
        if emptyIsAbsent && value.isEmpty { return nil }
        guard !value.isEmpty, value.utf8.count <= CodexRolloutParser.maximumIDBytes else { throw InvalidRecord() }
        return .init(rawValue: value)
    }

    func requiredID(_ name: String) throws -> CodexNativeID {
        guard let value = try id(name) else { throw InvalidRecord() }
        return value
    }

    func uuid(_ name: String) throws -> UUID? {
        guard let value = try optional(String.self, name) else { return nil }
        guard let uuid = UUID(uuidString: value) else { throw InvalidRecord() }
        return uuid
    }

    func requiredUUID(_ name: String) throws -> UUID {
        guard let value = try uuid(name) else { throw InvalidRecord() }
        return value
    }

    func timestamp(_ name: String) throws -> CodexTimestamp? {
        try optional(String.self, name).map(CodexTimestamp.parseUTC)
    }

    func epoch(_ name: String, milliseconds: Bool = false) throws -> CodexTimestamp? {
        guard let value = try optional(Int64.self, name), !milliseconds || value != 0 else { return nil }
        let seconds = Double(value) / (milliseconds ? 1000 : 1)
        return .init(date: Date(timeIntervalSince1970: seconds), fractionalDigits: milliseconds ? 3 : 0)
    }
}

extension CodexTimestamp {
    static func parseUTC(_ value: String) throws -> Self {
        // The recorders write UTC timestamps. Admit whole seconds and
        // up to nine explicit fractional digits. Reject normalized invalid dates.
        let bytes = Array(value.utf8.prefix(31))
        guard value.utf8.count == bytes.count,
              bytes.count == 20 || (22...30).contains(bytes.count),
              bytes[4] == 45, bytes[7] == 45, bytes[10] == 84, bytes[13] == 58,
              bytes[16] == 58, bytes.last == 90 else { throw InvalidRecord() }
        let digits = bytes.count == 20 ? 0 : bytes.count - 21
        if digits > 0 && bytes[19] != 46 { throw InvalidRecord() }

        func number(_ range: Range<Int>) throws -> Int {
            var result = 0
            for byte in bytes[range] {
                guard (48...57).contains(byte) else { throw InvalidRecord() }
                result = result * 10 + Int(byte - 48)
            }
            return result
        }

        let year = try number(0..<4), month = try number(5..<7), day = try number(8..<10)
        let hour = try number(11..<13), minute = try number(14..<16), second = try number(17..<19)
        guard year >= 1, (1...12).contains(month), (1...31).contains(day),
              hour < 24, minute < 60, second < 60 else { throw InvalidRecord() }
        var calendar = Calendar(identifier: .iso8601)
        calendar.timeZone = .gmt
        let components = DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: second)
        guard let date = calendar.date(from: components), calendar.component(.day, from: date) == day else {
            throw InvalidRecord()
        }
        let fraction = digits == 0 ? 0 : try Double(number(20..<(20 + digits))) / pow(10, Double(digits))
        return .init(date: date.addingTimeInterval(fraction), fractionalDigits: digits)
    }
}
