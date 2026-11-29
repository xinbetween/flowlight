import Foundation

/// Text projection of the local JSONL emitted by Windsurf's `post_cascade_response_with_transcript`.
/// The hook envelope's trajectory ID and trigger time are outside the transcript rows.
enum WindsurfReplayParser {
    private enum Entry: Decodable {
        case message(CodexEventMetadata.Kind, String)
        case skipped(CodexRolloutParseResult)

        private enum Key: String, CodingKey {
            case type, status, response
            case userInput = "user_input"
            case userResponse = "user_response"
            case plannerResponse = "planner_response"
        }

        init(from decoder: Decoder) throws {
            let row = try decoder.container(keyedBy: Key.self)
            let type = try row.decode(String.self, forKey: .type)
            let kind: CodexEventMetadata.Kind
            let payloadKey: Key
            let textKey: Key
            switch type {
            case Key.userInput.rawValue:
                (kind, payloadKey, textKey) = (.userMessage, .userInput, .userResponse)
            case Key.plannerResponse.rawValue:
                (kind, payloadKey, textKey) = (.assistantMessage, .plannerResponse, .response)
            case "code_action", "mcp_tool_use", "run_command":
                // These steps can contain code and tool data without verified call/result identity.
                self = .skipped(.ignored)
                return
            case "":
                self = .skipped(.malformed)
                return
            default:
                self = .skipped(.unknown)
                return
            }

            // The upstream examples and fixture only establish the completed representation.
            let status = try row.decode(String.self, forKey: .status)
            guard status == "done" else {
                self = .skipped(status.isEmpty ? .malformed : .ignored)
                return
            }
            let payload = try row.nestedContainer(keyedBy: Key.self, forKey: payloadKey)
            let text = try payload.decode(String.self, forKey: textKey)
            self = text.contains(where: { !$0.isWhitespace }) ? .message(kind, text) : .skipped(.ignored)
        }
    }

    static func parse(_ line: Data) -> ReplayRecordAdapter.Parsed {
        switch decode(line) {
        case .skipped(let result):
            return .record(result)
        case .message(let kind, let text):
            var step = CodexReplayStep()
            step.metadata.textUTF8Bytes = step.analyzeText(text, field: .messageText)
            let event = CodexEventMetadata(kind, source: .responseItem, step: step)
            return .record(.record(.init(ordinal: nil, writtenAt: nil, content: .event(event))))
        }
    }

    static func sections(_ line: Data, kind: ReplayEventKind) -> [ReplayExcerptSection] {
        guard case .message(let recordedKind, let text) = decode(line), recordedKind.rawValue == kind.rawValue else { return [] }
        return CodexReplayExcerpt.transcriptText([text], kind: .message)
    }

    private static func decode(_ line: Data) -> Entry {
        guard line.count <= ReplayJSONLFramer.defaultMaximumLineBytes else { return .skipped(.tooBig) }
        guard !line.isEmpty, String(data: line, encoding: .utf8) != nil else { return .skipped(.malformed) }
        var syntax = JSONSyntax(bytes: Array(line))
        guard syntax.isValidRecord() else { return .skipped(.malformed) }
        return (try? JSONDecoder().decode(Entry.self, from: line)) ?? .skipped(.malformed)
    }
}
