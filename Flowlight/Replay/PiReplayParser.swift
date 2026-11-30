import CoreFoundation
import Foundation

/// Pi SessionManager v3 writes one JSON record per line, starting with the session header.
/// Entry parents survive branch navigation but the running session's leaf does not.
enum PiReplayParser {
    private typealias Object = [String: Any]
    private static let maximumBlocks = 128
    private static let builtInTools: Set<String> = ["bash", "edit", "find", "grep", "ls", "read", "write"]
    private static let metadataTypes: Set<String> = ["model_change", "thinking_level_change", "usage", "label", "session_info"]

    struct BranchState: Codable, Equatable {
        /// A grant- and session-scoped token for the previous eligible physical entry.
        private var previous: String?
        private var pending: ReplayPiBranchTransition?

        mutating func observe(_ entry: Entry, alias: (String) -> String) {
            if entry.isBranchSummary {
                pending = .summary
            } else if let previous {
                if let parent = entry.parentID {
                    if alias(parent) != previous { pending = .differentParent }
                } else {
                    pending = .newRoot
                }
            }
            previous = alias(entry.id)
        }

        mutating func gap() { previous = nil }

        mutating func takeTransition() -> ReplayPiBranchTransition? {
            defer { pending = nil }
            return pending
        }
    }

    struct Entry {
        let id: String
        let parentID: String?
        let timestamp: CodexTimestamp
        let isBranchSummary: Bool
        fileprivate let content: Content?
        fileprivate let issue: ReplayCoverageIssue?

        var record: CodexRolloutParseResult {
            guard let content else {
                if issue == .malformedRecords { return .malformed }
                return issue == nil ? .ignored : .unknown
            }
            var step = CodexReplayStep()
            var outcome: CodexEventMetadata.Outcome?
            var family: CodexEventMetadata.ToolFamily?
            switch content {
            case .message(let text, _):
                step.metadata.textUTF8Bytes = step.analyzeText(text.joined(), field: .messageText)
            case .branchSummary(let text):
                step.metadata.textUTF8Bytes = step.analyzeText(text, field: .messageText)
            case .invocation(let name, let input):
                family = name == "bash" ? .shell : .function
                if builtInTools.contains(name) { step.metadata.entities = [.init(kind: .tool, label: name)] }
                if name == "bash", let command = input["command"] as? String {
                    step.metadata.argumentsUTF8Bytes = step.analyzeText(command, field: .command)
                }
            case .result(let text, let name, let isError):
                if builtInTools.contains(name) { step.metadata.entities = [.init(kind: .tool, label: name)] }
                outcome = isError ? .failed : .completed
                if !text.isEmpty { step.metadata.resultUTF8Bytes = step.analyzeText(text.joined(), field: .toolResult) }
            }
            // Keep byte-offset identities and avoid session-wide call pairing across sibling branches.
            let event = CodexEventMetadata(content.kind, source: .transcript, toolFamily: family,
                                           reportedOutcome: outcome, step: step)
            return .record(.init(ordinal: nil, writtenAt: timestamp, content: .event(event)))
        }

        var omittedFields: Bool { content != nil && issue == .unknownRecords }
    }

    fileprivate enum Content {
        case message([String], user: Bool)
        case branchSummary(String)
        case invocation(name: String, input: [String: Any])
        case result([String], name: String, isError: Bool)

        var kind: CodexEventMetadata.Kind {
            switch self {
            case .message(_, let user): user ? .userMessage : .assistantMessage
            case .branchSummary: .transcriptBlock
            case .invocation: .toolCall
            case .result: .toolResult
            }
        }
    }

    enum Header {
        case valid(CodexTimestamp), unsupported, conflict
    }

    enum Row {
        case entry(Entry), malformed, unexpectedHeader
    }

    static func allowsDirectory(_ components: [String]) -> Bool {
        components.count == 1 && components[0].hasPrefix("--") && components[0].hasSuffix("--")
            && (4...255).contains(components[0].utf8.count)
    }

    static func locatorIdentity(_ components: [String]) -> String? {
        // Pi writes the same filename in a default project bucket or directly in --session-dir.
        guard let name = components.last, (1...255).contains(name.utf8.count),
              components.count == 1 || (components.count == 2 && allowsDirectory(Array(components.dropLast())))
        else { return nil }
        guard name.hasSuffix(".jsonl"), let separator = name.firstIndex(of: "_") else { return nil }
        let stamp = name[..<separator]
        guard stamp.range(of: #"\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}-[0-9]{2}-[0-9]{2}-[0-9]{3}Z\z"#,
                          options: .regularExpression) != nil else { return nil }
        let id = String(name[name.index(after: separator)..<name.index(name.endIndex, offsetBy: -6)])
        guard let first = id.utf8.first, let last = id.utf8.last, asciiAlphanumeric(first), asciiAlphanumeric(last),
              id.utf8.allSatisfy({ asciiAlphanumeric($0) || $0 == 45 || $0 == 46 || $0 == 95 }) else { return nil }
        return id
    }

    static func header(_ line: Data, expectedID: String) -> Header {
        guard let object = decode(line), object["type"] as? String == "session",
              let version = object["version"] as? NSNumber, CFGetTypeID(version) != CFBooleanGetTypeID(),
              version.doubleValue == 3, let id = object["id"] as? String,
              let cwd = object["cwd"] as? String, !cwd.isEmpty,
              let time = timestamp(object["timestamp"]) else { return .unsupported }
        guard id == expectedID else { return .conflict }
        return .valid(time)
    }

    static func row(_ line: Data) -> Row {
        guard let object = decode(line), let type = object["type"] as? String else { return .malformed }
        guard type != "session" else { return .unexpectedHeader }
        guard let id = entryID(object["id"]), let parent = object["parentId"],
              let timestamp = timestamp(object["timestamp"]) else { return .malformed }
        let parentID = entryID(parent)
        guard (parent is NSNull || parentID != nil), parentID != id else { return .malformed }
        var content: Content?
        var issue: ReplayCoverageIssue?
        let isBranchSummary = type == "branch_summary"
        if type == "message" {
            (content, issue) = message(object["message"])
        } else if isBranchSummary {
            let from = object["fromId"]
            guard entryID(from) != nil || from as? String == "root",
                  let summary = object["summary"] as? String else { return .malformed }
            content = .branchSummary(summary)
        } else if !metadataTypes.contains(type) {
            // Context changes and extension messages participate in ancestry, but their payloads are omitted.
            issue = .unknownRecords
        }
        return .entry(.init(id: id, parentID: parentID, timestamp: timestamp, isBranchSummary: isBranchSummary,
                            content: content, issue: issue))
    }

    static func sections(_ line: Data, kind: ReplayEventKind) -> [ReplayExcerptSection] {
        guard case .entry(let entry) = row(line), let content = entry.content,
              content.kind.rawValue == kind.rawValue else { return [] }
        switch content {
        case .message(let text, _): return CodexReplayExcerpt.transcriptText(text, kind: .message)
        case .branchSummary(let text): return CodexReplayExcerpt.transcriptText([text], kind: .message)
        case .invocation(let name, let input):
            if name == "bash", let command = input["command"] as? String {
                return CodexReplayExcerpt.shellCommand(command)
            }
            return CodexReplayExcerpt.transcriptTool(name: builtInTools.contains(name) ? name : nil, input: input)
        case .result(let text, _, _): return CodexReplayExcerpt.transcriptText(text, kind: .result)
        }
    }

    private static func message(_ raw: Any?) -> (Content?, ReplayCoverageIssue?) {
        guard let message = raw as? Object, let role = message["role"] as? String else { return (nil, .malformedRecords) }
        switch role {
        case "user", "assistant", "toolResult": break
        case "system": return (nil, nil)
        default: return (nil, .unknownRecords)
        }
        if role == "user", let text = message["content"] as? String {
            return text.isEmpty ? (nil, nil) : (.message([text], user: true), nil)
        }
        guard let blocks = message["content"] as? [Object] else { return (nil, .malformedRecords) }
        guard blocks.count <= maximumBlocks else { return (nil, .unknownRecords) }
        var text: [String] = []
        var invocation: Content?
        var invocationCount = 0
        var unsupported = false
        for block in blocks {
            guard let type = block["type"] as? String else { return (nil, .malformedRecords) }
            switch type {
            case "text":
                guard let part = block["text"] as? String else { return (nil, .malformedRecords) }
                if !part.isEmpty { text.append(part) }
            case "toolCall" where role == "assistant":
                invocationCount += 1
                guard let name = toolName(block["name"]), let input = block["arguments"] as? Object else {
                    return (nil, .malformedRecords)
                }
                invocation = .invocation(name: name, input: input)
            case "image", "thinking": break
            default: unsupported = true
            }
        }
        if role == "toolResult" {
            guard let name = toolName(message["toolName"]), let error = message["isError"] as? NSNumber,
                  CFGetTypeID(error) == CFBooleanGetTypeID() else { return (nil, .malformedRecords) }
            return (.result(text, name: name, isError: error.boolValue), unsupported ? .unknownRecords : nil)
        }
        if !text.isEmpty {
            return (.message(text, user: role == "user"), unsupported || invocationCount > 0 ? .unknownRecords : nil)
        }
        if invocationCount == 1 { return (invocation, unsupported ? .unknownRecords : nil) }
        return (nil, unsupported || invocationCount > 1 ? .unknownRecords : nil)
    }

    private static func decode(_ line: Data) -> Object? {
        guard !line.isEmpty, line.count <= ReplayJSONLFramer.defaultMaximumLineBytes,
              String(data: line, encoding: .utf8) != nil else { return nil }
        var syntax = JSONSyntax(bytes: Array(line))
        guard syntax.isValidRecord() else { return nil }
        return (try? JSONSerialization.jsonObject(with: line)) as? Object
    }

    private static func timestamp(_ value: Any?) -> CodexTimestamp? {
        guard let value = value as? String else { return nil }
        return try? CodexTimestamp.parseUTC(value)
    }

    private static func entryID(_ value: Any?) -> String? {
        guard let id = value as? String else { return nil }
        if id.utf8.count == 8 && id.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) { return id }
        if id.utf8.count == 36 && UUID(uuidString: id)?.uuidString.lowercased() == id { return id }
        return nil
    }

    private static func toolName(_ value: Any?) -> String? {
        guard let name = value as? String, (1...CodexRolloutParser.maximumIDBytes).contains(name.utf8.count) else { return nil }
        return name
    }

    private static func asciiAlphanumeric(_ byte: UInt8) -> Bool {
        (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
    }
}
