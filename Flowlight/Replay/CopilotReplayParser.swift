import CoreFoundation
import Foundation

/// GitHub's CLI configuration reference documents `session-state/<session-id>/events.jsonl`.
/// Event field names follow github/copilot-sdk's nodejs/src/generated/session-events.ts.
enum CopilotReplayParser {
    private typealias Object = [String: Any]

    private static let ignoredTypes: Set<String> = [
        "session.resume", "session.shutdown", "session.title_changed", "session.info", "session.warning",
        "session.model_change", "session.mode_changed", "session.plan_changed", "session.context_changed",
        "session.context_cleared", "session.compaction_start", "session.compaction_complete", "session.truncation",
        "session.task_complete", "session.usage_checkpoint", "session.binary_asset", "assistant.reasoning",
        "session.idle", "assistant.idle", "assistant.intent", "assistant.usage", "assistant.message_start",
        "assistant.message_delta", "assistant.reasoning_delta", "assistant.tool_call_delta", "assistant.streaming_delta",
        "tool.shell_output", "tool.execution_progress"
    ]
    private static let knownTools: Set<String> = ["bash", "powershell", "view", "grep", "glob", "edit", "create"]

    private struct Event {
        let item: CodexNativeID
        let writtenAt: CodexTimestamp
        let occurredAt: CodexTimestamp?
        let turn: CodexNativeID?
        let content: Content
    }

    private enum Content {
        case message(String, user: Bool)
        case invocation(label: String?, arguments: String?, shellCommand: String?, call: CodexNativeID,
                        family: CodexEventMetadata.ToolFamily)
        case result(String?, call: CodexNativeID, success: Bool, exitCode: Int32?)
        case turn(CodexEventMetadata.Kind)

        var kind: CodexEventMetadata.Kind {
            switch self {
            case .message(_, let user): return user ? .userMessage : .assistantMessage
            case .invocation: return .toolCall
            case .result: return .toolResult
            case .turn(let kind): return kind
            }
        }
    }

    private enum Entry {
        case start, journalHead, event(Event), ignored, unknown, malformed, tooBig, conflictingSession
    }

    static func parse(_ line: Data, sessionID: UUID) -> ReplayRecordAdapter.Parsed {
        switch decode(line, sessionID: sessionID) {
        case .start: return .record(.ignored, confirmsSession: true)
        case .journalHead: return .record(.unknown, confirmsSession: true)
        case .conflictingSession: return .conflictingSession
        case .ignored: return .record(.ignored)
        case .unknown: return .record(.unknown)
        case .malformed: return .record(.malformed)
        case .tooBig: return .record(.tooBig)
        case .event(let row):
            var step = CodexReplayStep()
            var call: CodexNativeID?
            var family: CodexEventMetadata.ToolFamily?
            var outcome: CodexEventMetadata.Outcome?
            switch row.content {
            case .message(let text, _):
                step.metadata.textUTF8Bytes = step.analyzeText(text, field: .messageText)
            case .invocation(let label, let arguments, _, let id, let kind):
                call = id
                family = kind
                if let label { step.metadata.entities = [.init(kind: .tool, label: label)] }
                if let arguments { step.metadata.argumentsUTF8Bytes = step.analyzeText(arguments, field: .toolArguments) }
            case .result(let text, let id, let success, let exitCode):
                call = id
                if exitCode != nil { family = .shell }
                outcome = success ? .succeeded : .failed
                step.metadata.exitCode = exitCode
                if let text { step.metadata.resultUTF8Bytes = step.analyzeText(text, field: .toolResult) }
            case .turn: break
            }
            let event = CodexEventMetadata(row.content.kind, source: .eventMessage, turnID: row.turn, itemID: row.item,
                                           callID: call, occurredAt: row.occurredAt, toolFamily: family,
                                           reportedOutcome: outcome, step: step)
            return .record(.record(.init(ordinal: nil, writtenAt: row.writtenAt, content: .event(event))))
        }
    }

    static func modelReference(_ line: Data, sessionID: UUID, kind: ReplayEventKind) -> ReplayModelReference? {
        guard case .event(let row) = decode(line, sessionID: sessionID),
              row.content.kind.rawValue == kind.rawValue else { return nil }
        switch row.content {
        case .invocation(_, _, _, let id, _): return .init(role: .call, wire: .chatCompletions, callID: id.rawValue)
        case .result(_, let id, _, _): return .init(role: .result, wire: .chatCompletions, callID: id.rawValue)
        default: return nil
        }
    }

    static func sections(_ line: Data, sessionID: UUID, kind: ReplayEventKind) -> [ReplayExcerptSection] {
        guard case .event(let row) = decode(line, sessionID: sessionID), row.content.kind.rawValue == kind.rawValue else { return [] }
        switch row.content {
        case .message(let text, _): return CodexReplayExcerpt.transcriptText([text], kind: .message)
        case .invocation(let label, let arguments, let command, _, _):
            if let command {
                return CodexReplayExcerpt.shellCommand(command, powerShell: label == "powershell")
            }
            let invocation = label.map { CodexReplayExcerpt.transcriptText([$0], kind: .invocation) } ?? []
            return invocation + (arguments.map { CodexReplayExcerpt.transcriptText([$0], kind: .arguments) } ?? [])
        case .result(let text, _, _, _): return text.map { CodexReplayExcerpt.transcriptText([$0], kind: .result) } ?? []
        case .turn: return []
        }
    }

    private static func decode(_ line: Data, sessionID: UUID) -> Entry {
        let limit = ReplayJSONLFramer.defaultMaximumLineBytes
        guard line.count <= limit + 2 else { return .tooBig }
        var bytes = line
        if bytes.last == 0x0A { bytes.removeLast() }
        if bytes.last == 0x0D { bytes.removeLast() }
        guard bytes.count <= limit else { return .tooBig }
        guard !bytes.isEmpty, String(data: bytes, encoding: .utf8) != nil else { return .malformed }
        var syntax = JSONSyntax(bytes: Array(bytes))
        guard syntax.isValidRecord(), let envelope = (try? JSONSerialization.jsonObject(with: bytes)) as? Object,
              let type = envelope["type"] as? String, !type.isEmpty else { return .malformed }

        let payload = envelope["data"] as? Object
        let ownSessionMetadata = type == "session.start" || type == "session.resume" || type == "session.journal_link"
        for explicit in [envelope["sessionId"], ownSessionMetadata ? payload?["sessionId"] : nil].compactMap({ $0 }) {
            guard let id = uuid(explicit) else { return .malformed }
            if id != sessionID { return .conflictingSession }
        }
        guard let payload, let id = uuid(envelope["id"]),
              let parent = envelope["parentId"], parent is NSNull || uuid(parent) != nil,
              let written = timestamp(envelope["timestamp"]) else { return .malformed }
        let occurred = timestamp(envelope["occurredAt"])
        if envelope["occurredAt"] != nil && occurred == nil { return .malformed }
        let ephemeral = boolean(envelope["ephemeral"])
        let checkpoint = boolean(envelope["checkpoint"])
        if envelope["ephemeral"] != nil && ephemeral == nil || envelope["checkpoint"] != nil && checkpoint == nil {
            return .malformed
        }
        if ephemeral == true { return .ignored }
        // Reconstructed rows do not attest session identity or become original history.
        if checkpoint == true { return .unknown }
        if type == "session.start" {
            return payload["sessionId"] != nil && envelope["agentId"] == nil ? .start : .malformed
        }
        if type == "session.journal_link" {
            guard payload["sessionId"] != nil, envelope["agentId"] == nil,
                  let previous = payload["previousFile"] as? String,
                  previous.hasPrefix("events."), previous.hasSuffix(".jsonl"), previous.utf8.count <= 32,
                  let version = payload["version"] as? NSNumber, CFGetTypeID(version) != CFBooleanGetTypeID(),
                  version.doubleValue == 1 else { return .malformed }
            let number = previous.dropFirst(7).dropLast(6)
            guard !number.isEmpty, number.utf8.allSatisfy({ (48...57).contains($0) }) else { return .malformed }
            // Validate the canonical head's identity and record partial coverage. Never open the link target.
            return .journalHead
        }
        if ignoredTypes.contains(type) { return .ignored }
        // The current Replay model has no agent lane or parent/child turn attribution.
        if envelope["agentId"] != nil { return .unknown }

        let turn = opaqueID(payload["turnId"])
        if payload["turnId"] != nil && turn == nil { return .malformed }
        let content: Content
        switch type {
        case "user.message", "assistant.message":
            let user = type == "user.message"
            guard let text = payload["content"] as? String,
                  user || opaqueID(payload["messageId"]) != nil else { return .malformed }
            if user {
                for flag in ["isAutopilotContinuation", "agentAuthored"] {
                    if let raw = payload[flag] {
                        guard let value = boolean(raw) else { return .malformed }
                        if value { return .ignored }
                    }
                }
                if payload["source"] as? String == "skill-pdf" { return .ignored }
            }
            // `assistant.message.toolRequests` declares intent. Standalone execution rows record actual calls.
            guard text.contains(where: { !$0.isWhitespace }) else { return .ignored }
            content = .message(text, user: user)
        case "assistant.turn_start", "assistant.turn_end":
            guard turn != nil else { return .malformed }
            content = .turn(type == "assistant.turn_start" ? .turnStarted : .turnCompleted)
        case "abort":
            guard let reason = payload["reason"] as? String else { return .malformed }
            guard ["user_initiated", "remote_command", "user_abort", "autopilot_credit_limit"].contains(reason) else { return .unknown }
            content = .turn(.turnAborted)
        case "tool.execution_start":
            guard let call = opaqueID(payload["toolCallId"]), let name = opaqueID(payload["toolName"])?.rawValue else { return .malformed }
            let mcp = payload["mcpServerName"] ?? payload["mcpConfigServerName"]
            if mcp != nil && opaqueID(mcp) == nil { return .malformed }
            let label = mcp == nil && knownTools.contains(name) ? name : nil
            let family: CodexEventMetadata.ToolFamily = mcp != nil ? .mcp : (label == "bash" || label == "powershell" ? .shell : .function)
            var arguments: String?
            if let raw = payload["arguments"], !(raw is NSNull) {
                guard let encoded = try? JSONSerialization.data(withJSONObject: raw, options: [.fragmentsAllowed, .sortedKeys]) else { return .malformed }
                arguments = String(decoding: encoded, as: UTF8.self)
            }
            let command = family == .shell ? (payload["arguments"] as? Object)?["command"] as? String : nil
            content = .invocation(label: label, arguments: arguments, shellCommand: command, call: call, family: family)
        case "tool.execution_complete":
            guard let call = opaqueID(payload["toolCallId"]), let success = boolean(payload["success"]) else { return .malformed }
            var text: String?
            if let raw = payload["result"] {
                guard let result = raw as? Object, let value = result["content"] as? String else { return .malformed }
                text = value
            } else if let raw = payload["error"] {
                guard let error = raw as? Object, let value = error["message"] as? String else { return .malformed }
                text = value
            }
            var exitCode: Int32?
            if let raw = payload["shellExecution"] {
                guard let shell = raw as? Object, let code = shell["exitCode"] as? NSNumber,
                      boolean(code) == nil, let value = Int32(code.stringValue) else { return .malformed }
                exitCode = value
            }
            content = .result(text, call: call, success: success, exitCode: exitCode)
        default: return .unknown
        }
        return .event(.init(item: .init(rawValue: id.uuidString), writtenAt: written, occurredAt: occurred, turn: turn, content: content))
    }

    private static func boolean(_ raw: Any?) -> Bool? {
        guard let value = raw as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() else { return nil }
        return value.boolValue
    }

    private static func uuid(_ raw: Any?) -> UUID? {
        guard let value = raw as? String, value.utf8.count == 36, let id = UUID(uuidString: value),
              id.uuidString.lowercased() == value.lowercased() else { return nil }
        return id
    }

    private static func opaqueID(_ raw: Any?) -> CodexNativeID? {
        guard let value = raw as? String, (1...CodexRolloutParser.maximumIDBytes).contains(value.utf8.count) else { return nil }
        return .init(rawValue: value)
    }

    private static func timestamp(_ raw: Any?) -> CodexTimestamp? {
        guard let value = raw as? String, (20...35).contains(value.utf8.count) else { return nil }
        if value.last == "Z" { return try? .parseUTC(value) }
        let suffix = Array(value.utf8.suffix(6))
        guard suffix[0] == 43 || suffix[0] == 45, suffix[3] == 58,
              [suffix[1], suffix[2], suffix[4], suffix[5]].allSatisfy({ (48...57).contains($0) }) else { return nil }
        let hours = Int(suffix[1] - 48) * 10 + Int(suffix[2] - 48)
        let minutes = Int(suffix[4] - 48) * 10 + Int(suffix[5] - 48)
        guard hours < 24, minutes < 60, let local = try? CodexTimestamp.parseUTC(value.dropLast(6) + "Z") else { return nil }
        let offset = (hours * 60 + minutes) * (suffix[0] == 43 ? 60 : -60)
        return .init(date: local.date.addingTimeInterval(-Double(offset)), fractionalDigits: local.fractionalDigits)
    }
}
