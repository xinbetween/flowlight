import Foundation

/// Text projection of Cursor's local agent-transcripts JSONL. The matching directory
/// and leaf UUIDs identify the locator. Message records do not attest to that UUID.
enum CursorReplayParser {
    private typealias Object = [String: Any]
    private static let maximumBlocks = 128

    private enum Entry {
        case message(CodexEventMetadata.Kind, [String])
        case skipped(CodexRolloutParseResult)
    }

    static func parse(_ line: Data, sessionID _: UUID) -> ReplayRecordAdapter.Parsed {
        switch decode(line) {
        case .skipped(let result):
            return .record(result)
        case .message(let kind, let text):
            var step = CodexReplayStep()
            step.metadata.textUTF8Bytes = step.analyzeText(text.joined(), field: .messageText)
            let event = CodexEventMetadata(kind, source: .responseItem, step: step)
            // The minute-resolution timestamp inside some prompts is display text,
            // not an authoritative recorder or event timestamp.
            return .record(.record(.init(ordinal: nil, writtenAt: nil, content: .event(event))))
        }
    }

    static func sections(_ line: Data, sessionID _: UUID, kind: ReplayEventKind) -> [ReplayExcerptSection] {
        guard case .message(let recordedKind, let text) = decode(line), recordedKind.rawValue == kind.rawValue else { return [] }
        return CodexReplayExcerpt.transcriptText(text, kind: .message)
    }

    private static func decode(_ line: Data) -> Entry {
        guard line.count <= ReplayJSONLFramer.defaultMaximumLineBytes else { return .skipped(.tooBig) }
        guard !line.isEmpty, String(data: line, encoding: .utf8) != nil else { return .skipped(.malformed) }
        var syntax = JSONSyntax(bytes: Array(line))
        guard syntax.isValidRecord(), let entry = (try? JSONSerialization.jsonObject(with: line)) as? Object else {
            return .skipped(.malformed)
        }
        if entry["role"] == nil, entry["type"] as? String == "turn_ended" { return .skipped(.ignored) }
        let kind: CodexEventMetadata.Kind
        switch entry["role"] as? String {
        case "user": kind = .userMessage
        case "assistant": kind = .assistantMessage
        case nil where entry["role"] != nil: return .skipped(.malformed)
        default: return .skipped(.unknown)
        }
        guard let message = entry["message"] as? Object, let blocks = message["content"] as? [Object] else {
            return .skipped(.malformed)
        }
        guard blocks.count <= maximumBlocks else { return .skipped(.unknown) }
        var text: [String] = []
        for block in blocks {
            switch block["type"] as? String {
            case "text":
                guard let value = block["text"] as? String else { return .skipped(.malformed) }
                let part = kind == .userMessage ? userQuery(value) : value
                if part.contains(where: { !$0.isWhitespace }) { text.append(part) }
            case "tool_use", "thinking":
                guard kind == .assistantMessage else { return .skipped(.unknown) }
                // Keep visible assistant text only. The observed tool calls have no
                // stable call ID or paired result.
                continue
            case nil:
                return .skipped(.malformed)
            default:
                return .skipped(.unknown)
            }
        }
        return text.isEmpty ? .skipped(.ignored) : .message(kind, text)
    }

    private static func userQuery(_ value: String) -> String {
        var text = value.drop(while: \.isWhitespace)
        if text.hasPrefix("<timestamp>"), let end = text.range(of: "</timestamp>") {
            text = text[end.upperBound...].drop(while: \.isWhitespace)
        }
        guard let start = text.range(of: "<user_query>", options: .anchored),
              let end = text[start.upperBound...].range(of: "</user_query>", options: .backwards) else {
            return value
        }
        return text[start.upperBound..<end.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
