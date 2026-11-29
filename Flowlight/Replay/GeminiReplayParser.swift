import CoreFoundation
import Foundation

/// Gemini's on-disk conversation log is a series of mutations, including full messages that
/// replace earlier versions. Semantics follow `createJsonlRecordAccumulator` in Gemini CLI's
/// `packages/core/src/services/chatRecordingService.ts` (60f8082b14ffa7f10b608270232f3f57b5abbec8).
/// The reducer carries metadata and field positions only. A Replay caller must commit its state
/// with the cursor and authenticate the current field's complete source line before revealing it.
enum GeminiReplayParser {
    typealias ID = UUID
    enum IdentityDomain: String { case session, message, tool }
    /// Return a grant- and conversation-scoped UUID derived from a domain-separated HMAC of the raw ID.
    typealias Alias = (IdentityDomain, String) throws -> ID
    private typealias Object = [String: Any]

    enum Failure: Error, Equatable {
        case malformed, oversized, unsupported, missingHeader, conflictingSession, stateLimit
    }

    enum SessionKind: String, Codable, Sendable { case main, subagent }
    enum MessageKind: String, Codable, Sendable { case user, gemini, info, warning, error }
    enum ToolStatus: String, Codable, Sendable {
        case validating, scheduled, executing, awaitingApproval = "awaiting_approval", success, error, cancelled
    }

    struct Timestamp: Codable, Equatable, Sendable {
        let date: Date
        let fractionalDigits: Int

        private enum CodingKeys: String, CodingKey { case date = "d", fractionalDigits = "p" }
    }

    struct Metadata: Codable, Equatable, Sendable {
        var sessionID: ID?
        var startTime: Timestamp?
        var lastUpdated: Timestamp?
        var kind: SessionKind?

        fileprivate mutating func merge(_ update: Self) {
            sessionID = update.sessionID ?? sessionID
            startTime = update.startTime ?? startTime
            lastUpdated = update.lastUpdated ?? lastUpdated
            kind = update.kind ?? kind
        }
    }

    /// Multiple events and fields can share a line. Ordinals select the precise value even when
    /// a checkpoint or patch mentions the same message or tool ID more than once.
    struct TextSource: Codable, Equatable, Sendable {
        let range: Range<UInt64>
        let utf8Bytes: Int
        fileprivate let selector: Selector

        private enum CodingKeys: String, CodingKey { case range = "r", utf8Bytes = "n", selector = "s" }
    }

    fileprivate enum Selector: Codable, Equatable, Sendable {
        case content(message: Int?, display: Bool)
        case arguments(message: Int?, tool: Int)
        case result(message: Int?, tool: Int)
        case patchedContent(update: Int?)
        case patchedResult(update: Int?, tool: Int)
    }

    struct Tool: Codable, Equatable, Sendable {
        let id: ID
        let status: ToolStatus
        let timestamp: Timestamp
        let arguments: TextSource?
        fileprivate(set) var result: TextSource?

        private enum CodingKeys: String, CodingKey { case id, status = "s", timestamp = "t", arguments = "a", result = "r" }
    }

    struct Message: Codable, Equatable, Sendable {
        let id: ID
        let kind: MessageKind
        let timestamp: Timestamp
        fileprivate(set) var text: TextSource?
        fileprivate let hasDisplayContent: Bool
        fileprivate(set) var tools: [Tool]

        var hasTextSource: Bool { text != nil || tools.contains { $0.arguments != nil || $0.result != nil } }

        private enum CodingKeys: String, CodingKey { case id, kind = "k", timestamp = "t", text = "x", hasDisplayContent = "d", tools = "c" }
    }

    enum Record: Equatable {
        case metadata(Metadata, messages: [Message])
        case set(Metadata, checkpoint: [Message]?)
        case message(Message)
        case patch(Patch)
        case rewind(ID)
        case blank

        var declaredSessionKind: SessionKind? {
            switch self {
            case .metadata(let metadata, _), .set(let metadata, _): return metadata.kind
            default: return nil
            }
        }

        var canAddTextSource: Bool {
            switch self {
            case .metadata(_, let messages), .set(_, .some(let messages)):
                return messages.contains(where: \.hasTextSource)
            case .message(let message): return message.hasTextSource
            case .patch(let patch):
                return patch.updates.contains { $0.content?.source != nil || $0.results.contains { $0.result != nil } }
            case .set, .rewind, .blank: return false
            }
        }
    }

    struct Patch: Equatable {
        fileprivate let updates: [Update]
        fileprivate let removals: [ID]
        fileprivate let order: [ID]
    }

    fileprivate struct Update: Equatable {
        let id: ID
        let content: Change?
        let results: [ResultUpdate]
    }

    fileprivate struct ResultUpdate: Equatable {
        let id: ID
        let result: TextSource?
    }

    // A present content field without visible text still supersedes an older source.
    fileprivate struct Change: Equatable { let source: TextSource? }

    struct State {
        private(set) var metadata: Metadata?
        private var order: [ID] = []
        private var messagesByID: [ID: Message] = [:]
        private var toolCount = 0
        private let maximumEntries: Int
        private let expectedSessionID: ID?

        init(expectedSessionID: ID? = nil, maximumEntries: Int = 50_000) {
            precondition(maximumEntries > 0)
            self.expectedSessionID = expectedSessionID
            self.maximumEntries = maximumEntries
        }

        var messages: [Message] { order.compactMap { messagesByID[$0] } }
        func message(_ id: ID) -> Message? { messagesByID[id] }

        init(metadata: Metadata?, messages: [Message], expectedSessionID: ID?, maximumEntries: Int) throws {
            self.init(expectedSessionID: expectedSessionID, maximumEntries: maximumEntries)
            if let metadata {
                guard metadata.sessionID != nil else { throw Failure.missingHeader }
                try checkIdentity(metadata)
                self.metadata = metadata
            } else if !messages.isEmpty { throw Failure.missingHeader }
            for message in messages {
                guard messagesByID[message.id] == nil else { throw Failure.malformed }
                try put(message)
            }
        }

        /// `authenticatedLine` must be proof-verified for `source.range` by the caller. Recheck
        /// membership so a previously authenticated field cannot reveal a superseded value.
        func sections(from authenticatedLine: Data, messageID: ID, source: TextSource,
                      alias: Alias) -> [ReplayExcerptSection] {
            guard let message = messagesByID[messageID],
                  message.text == source || message.tools.contains(where: { $0.arguments == source || $0.result == source }) else {
                return []
            }
            return GeminiReplayParser.sections(from: authenticatedLine, source: source, alias: alias)
        }

        /// Apply only complete records in source order. Any thrown error leaves the state intact.
        mutating func apply(_ record: Record) throws {
            switch record {
            case .blank: return
            case .metadata(let update, let messages):
                try checkIdentity(update)
                guard update.sessionID != nil else { throw Failure.malformed }
                if !messages.isEmpty {
                    var staged = self
                    for message in messages { try staged.put(message) }
                    self = staged
                }
                if metadata == nil { metadata = update } else { metadata?.merge(update) }
            default:
                guard metadata != nil else { throw Failure.missingHeader }
                try applyBoundRecord(record)
            }
        }

        private mutating func applyBoundRecord(_ record: Record) throws {
            switch record {
            case .set(let update, let checkpoint):
                try checkIdentity(update)
                if let checkpoint {
                    var staged = Self(expectedSessionID: expectedSessionID, maximumEntries: maximumEntries)
                    staged.metadata = metadata
                    for message in checkpoint { try staged.put(message) }
                    self = staged
                }
                metadata?.merge(update)
            case .message(let message): try put(message)
            case .rewind(let id):
                // The target itself is excluded. A missing target clears the reader's history.
                let start = order.firstIndex(of: id) ?? order.startIndex
                for removed in order[start...] { remove(removed) }
                order.removeSubrange(start...)
            case .patch(let patch):
                for update in patch.updates { apply(update) }
                if !patch.removals.isEmpty {
                    let removed = Set(patch.removals)
                    for id in removed { remove(id) }
                    order.removeAll { removed.contains($0) }
                }
                if !patch.order.isEmpty {
                    var seen = Set<ID>()
                    let tail = patch.order.filter { messagesByID[$0] != nil && seen.insert($0).inserted }
                    order.removeAll { seen.contains($0) }
                    order.append(contentsOf: tail)
                }
            case .metadata, .blank: return
            }
        }

        private func checkIdentity(_ update: Metadata) throws {
            if let supplied = update.sessionID, let expected = metadata?.sessionID ?? expectedSessionID,
               supplied != expected { throw Failure.conflictingSession }
        }

        private mutating func put(_ message: Message) throws {
            let existing = messagesByID[message.id]
            let nextToolCount = toolCount - (existing?.tools.count ?? 0) + message.tools.count
            let nextMessageCount = messagesByID.count + (existing == nil ? 1 : 0)
            guard nextToolCount <= maximumEntries - nextMessageCount else { throw Failure.stateLimit }
            if existing == nil { order.append(message.id) }
            messagesByID[message.id] = message
            toolCount = nextToolCount
        }

        private mutating func remove(_ id: ID) {
            toolCount -= messagesByID.removeValue(forKey: id)?.tools.count ?? 0
        }

        private mutating func apply(_ update: Update) {
            guard var message = messagesByID[update.id] else { return }
            if let content = update.content, !message.hasDisplayContent,
               message.kind == .user || message.kind == .gemini {
                message.text = content.source
            }
            if message.kind == .gemini && !update.results.isEmpty {
                // Upstream patches the first matching tool when a malformed snapshot repeats an ID.
                var firstIndex: [ID: Int] = [:]
                for (index, tool) in message.tools.enumerated() where firstIndex[tool.id] == nil {
                    firstIndex[tool.id] = index
                }
                for update in update.results {
                    if let index = firstIndex[update.id] { message.tools[index].result = update.result }
                }
            }
            messagesByID[update.id] = message
        }
    }

    /// Accepts a complete framed line, optionally with its LF or CRLF still present. `range` is
    /// the framer's physical byte range including the terminator (which is absent from framed data).
    static func parse(_ line: Data, range: Range<UInt64>, alias: Alias) throws -> Record {
        try decode(line, range: range, alias: alias, visit: nil)
    }

    /// Use the same authenticated field selector as excerpts. Gemini tool ids can be
    /// synthesized by the client, so the caller still requires a matching wire id.
    static func modelReference(from authenticatedLine: Data, source: TextSource) -> ReplayModelReference? {
        guard let root = (try? JSONSerialization.jsonObject(with: authenticatedLine)) as? Object else { return nil }
        func tool(in message: Object?, index: Int) -> Object? {
            guard let tools = message?["toolCalls"] as? [Object], tools.indices.contains(index) else { return nil }
            return tools[index]
        }
        func message(at index: Int?) -> Object? {
            guard let index else { return root }
            let container = root["$set"] as? Object ?? root
            guard let messages = container["messages"] as? [Object], messages.indices.contains(index) else { return nil }
            return messages[index]
        }
        let item: Object?
        let role: ReplayModelReference.Role
        switch source.selector {
        case .arguments(let index, let toolIndex):
            item = tool(in: message(at: index), index: toolIndex)
            role = .call
        case .result(let index, let toolIndex):
            item = tool(in: message(at: index), index: toolIndex)
            role = .result
        case .patchedResult(let update, let toolIndex):
            guard let patch = root["$patch"] as? Object else { return nil }
            if let update {
                guard let updates = patch["updates"] as? [Object], updates.indices.contains(update) else { return nil }
                item = tool(in: updates[update], index: toolIndex)
            } else {
                item = tool(in: patch, index: toolIndex)
            }
            role = .result
        default: return nil
        }
        guard let id = item?["id"] as? String else { return nil }
        return .init(role: role, wire: .gemini, callID: id)
    }

    private static func sections(from authenticatedLine: Data, source: TextSource, alias: Alias) -> [ReplayExcerptSection] {
        var sections: [ReplayExcerptSection] = []
        do {
            _ = try decode(authenticatedLine, range: source.range, alias: alias) { candidate, render in
                if candidate == source { sections = render() }
            }
        } catch { return [] }
        return sections
    }

    private static func decode(_ line: Data, range: Range<UInt64>, alias: Alias, visit: Decoder.Visit?) throws -> Record {
        let limit = ReplayJSONLFramer.defaultMaximumLineBytes
        guard line.count <= limit + 2 else { throw Failure.oversized }
        let length = range.upperBound - range.lowerBound
        guard length >= line.count, length <= line.count + 2 else { throw Failure.malformed }
        var bytes = line
        if bytes.last == 0x0A { bytes.removeLast() }
        if bytes.last == 0x0D { bytes.removeLast() }
        guard bytes.count <= limit else { throw Failure.oversized }
        if bytes.allSatisfy({ $0 == 0x20 || $0 == 0x09 }) { return .blank }
        var syntax = JSONSyntax(bytes: Array(bytes))
        guard String(data: bytes, encoding: .utf8) != nil, syntax.isValidRecord(),
              let object = (try? JSONSerialization.jsonObject(with: bytes)) as? Object else { throw Failure.malformed }
        return try decodeRecord(object, range: range, alias: alias, visit: visit)
    }

    private static func decodeRecord(_ object: Object, range: Range<UInt64>, alias: Alias, visit: Decoder.Visit?) throws -> Record {
        try withoutActuallyEscaping(alias) { alias in
            try Decoder(range: range, alias: alias, visit: visit).record(object)
        }
    }

    private struct Decoder {
        typealias Visit = (TextSource, () -> [ReplayExcerptSection]) -> Void
        let range: Range<UInt64>
        let alias: Alias
        let visit: Visit?

        func record(_ object: Object) throws -> Record {
            let operations = object.keys.filter { $0.hasPrefix("$") }
            guard operations.count <= 1 else { throw Failure.malformed }
            if let operation = operations.first {
                guard object["id"] == nil, object["sessionId"] == nil else { throw Failure.malformed }
                switch operation {
                case "$rewindTo": return .rewind(try id(object[operation], .message))
                case "$patch": return .patch(try patch(dictionary(object[operation])))
                case "$set":
                    let set = try dictionary(object[operation])
                    return .set(try metadata(set), checkpoint: try messages(set["messages"]))
                default: throw Failure.unsupported
                }
            }
            if object["sessionId"] != nil || object["projectHash"] != nil {
                guard object["id"] == nil, object["sessionId"] != nil, object["projectHash"] != nil else {
                    throw Failure.malformed
                }
                return .metadata(try metadata(object), messages: try messages(object["messages"]) ?? [])
            }
            guard object["id"] != nil else { throw Failure.unsupported }
            return .message(try message(object, index: nil))
        }

        private func metadata(_ object: Object) throws -> Metadata {
            let kind = try object["kind"].map { raw in
                guard let value = raw as? String, let kind = SessionKind(rawValue: value) else { throw Failure.unsupported }
                return kind
            }
            if let projectHash = object["projectHash"] { _ = try Self.identifier(projectHash) }
            return try .init(sessionID: object["sessionId"].map { try id($0, .session) },
                             startTime: object["startTime"].map(timestamp), lastUpdated: object["lastUpdated"].map(timestamp),
                             kind: kind)
        }

        private func messages(_ raw: Any?) throws -> [Message]? {
            try raw.map { try array($0).enumerated().map { try message(dictionary($0.element), index: $0.offset) } }
        }

        private func message(_ object: Object, index: Int?) throws -> Message {
            let identifier = try id(object["id"], .message)
            let time = try timestamp(object["timestamp"])
            guard let type = object["type"] as? String else { throw Failure.malformed }
            guard let kind = MessageKind(rawValue: type) else { throw Failure.unsupported }
            guard let raw = object["content"] else { throw Failure.malformed }
            let visible = kind == .user || kind == .gemini
            let display = object["displayContent"]
            let content = visible ? try text(display ?? raw, .content(message: index, display: display != nil), kind: .message) : nil
            let tools: [Tool]
            if let calls = object["toolCalls"], kind == .gemini {
                tools = try array(calls).enumerated().map { try tool(dictionary($0.element), message: index, index: $0.offset) }
            } else {
                tools = []
            }
            return .init(id: identifier, kind: kind, timestamp: time, text: content,
                         hasDisplayContent: display != nil, tools: tools)
        }

        private func tool(_ object: Object, message: Int?, index: Int) throws -> Tool {
            let identifier = try id(object["id"], .tool)
            let name = try Self.identifier(object["name"])
            let time = try timestamp(object["timestamp"])
            guard let rawStatus = object["status"] as? String else { throw Failure.malformed }
            guard let status = ToolStatus(rawValue: rawStatus) else { throw Failure.unsupported }
            let args = try dictionary(object["args"])
            let encoded = try JSONSerialization.data(withJSONObject: args, options: [.sortedKeys])
            let arguments = source([String(decoding: encoded, as: UTF8.self)], .arguments(message: message, tool: index),
                                   kind: .arguments) {
                guard name == "run_shell_command", let command = args["command"] as? String else { return nil }
                return CodexReplayExcerpt.shellCommand(command, workingDirectory: args["dir_path"] as? String)
            }
            let result = try object["result"].flatMap {
                try text($0, .result(message: message, tool: index), kind: .result, responseID: identifier)
            }
            return .init(id: identifier, status: status, timestamp: time, arguments: arguments, result: result)
        }

        private func patch(_ object: Object) throws -> Patch {
            let allowed: Set<String> = ["id", "content", "toolCalls", "updates", "removeIds", "orderIds"]
            guard object.keys.allSatisfy(allowed.contains) else { throw Failure.unsupported }
            var updates: [Update] = []
            if object["id"] != nil { updates.append(try update(object, index: nil)) }
            else if object["content"] != nil || object["toolCalls"] != nil { throw Failure.malformed }
            if let batch = object["updates"] {
                updates += try array(batch).enumerated().map { try update(dictionary($0.element), index: $0.offset) }
            }
            return try .init(updates: updates, removals: ids(object["removeIds"]), order: ids(object["orderIds"]))
        }

        private func update(_ object: Object, index: Int?) throws -> Update {
            let identifier = try id(object["id"], .message)
            let content = try object["content"].map {
                Change(source: try text($0, .patchedContent(update: index), kind: .message))
            }
            let results = try object["toolCalls"].map { raw in
                try array(raw).enumerated().compactMap { (toolIndex, item) -> ResultUpdate? in
                    let tool = try dictionary(item)
                    let toolID = try id(tool["id"], .tool)
                    guard let result = tool["result"] else { return nil }
                    return .init(id: toolID, result: try text(result, .patchedResult(update: index, tool: toolIndex),
                                                             kind: .result, responseID: toolID))
                }
            } ?? []
            return .init(id: identifier, content: content, results: results)
        }

        private func text(_ raw: Any, _ selector: Selector, kind: ReplayExcerptSection.Kind,
                          responseID: ID? = nil) throws -> TextSource? {
            if let value = raw as? String { return source([value], selector, kind: kind) }
            if responseID != nil && raw is NSNull { return nil }
            let parts: [Any]
            if let value = raw as? Object { parts = [value] }
            else { parts = try array(raw) }
            let text = try parts.compactMap { part -> String? in
                if let value = part as? String { return value }
                let part = try dictionary(part)
                if let rawThought = part["thought"] {
                    guard let flag = rawThought as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() else {
                        throw Failure.malformed
                    }
                    if flag.boolValue { return nil }
                }
                if let reply = part["functionResponse"] as? Object, let responseID,
                   let responseIDString = reply["id"] as? String, try id(responseIDString, .tool) == responseID,
                   let response = reply["response"] as? Object { return response["output"] as? String }
                // `Part` is a union. Avoid presenting text attached to a binary or executable part.
                let nonText = ["functionCall", "functionResponse", "inlineData", "fileData", "executableCode", "codeExecutionResult"]
                guard !nonText.contains(where: { part[$0] != nil }) else { return nil }
                return part["text"] as? String
            }
            return source(text, selector, kind: kind)
        }

        private func source(_ text: [String], _ selector: Selector, kind: ReplayExcerptSection.Kind,
                            render: (() -> [ReplayExcerptSection]?)? = nil) -> TextSource? {
            guard text.contains(where: { $0.contains(where: { !$0.isWhitespace }) }) else { return nil }
            let source = TextSource(range: range, utf8Bytes: text.reduce(0) { $0 + $1.utf8.count }, selector: selector)
            visit?(source) { render?() ?? CodexReplayExcerpt.transcriptText(text, kind: kind) }
            return source
        }

        private func id(_ raw: Any?, _ domain: IdentityDomain) throws -> ID {
            try alias(domain, Self.identifier(raw))
        }

        private static func identifier(_ raw: Any?) throws -> String {
            guard let value = raw as? String, (1...CodexRolloutParser.maximumIDBytes).contains(value.utf8.count) else {
                throw Failure.malformed
            }
            return value
        }

        private func ids(_ raw: Any?) throws -> [ID] {
            try raw.map { try array($0).map { try id($0, .message) } } ?? []
        }

        private func timestamp(_ raw: Any?) throws -> Timestamp {
            guard let value = raw as? String, let time = try? CodexTimestamp.parseUTC(value) else { throw Failure.malformed }
            return .init(date: time.date, fractionalDigits: time.fractionalDigits)
        }

        private func dictionary(_ raw: Any?) throws -> Object {
            guard let value = raw as? Object else { throw Failure.malformed }
            return value
        }

        private func array(_ raw: Any?) throws -> [Any] {
            guard let value = raw as? [Any] else { throw Failure.malformed }
            return value
        }
    }
}
