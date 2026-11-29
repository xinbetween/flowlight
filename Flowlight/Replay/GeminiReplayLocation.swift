import Foundation

/// Recognizes main-session files beneath an approved Gemini runtime root. Gemini's project
/// registry uses lowercase slugs and older projects can retain their hexadecimal hash directory.
struct GeminiReplayLocation: Equatable, Sendable {
    static let defaultRootPath = ".gemini/tmp"
    static let seatbeltRootPath = ".cache/.gemini/tmp"

    private static let filename = try! NSRegularExpression(
        pattern: #"\Asession-([0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2})-([0-9]{2})(?:-[1-9][0-9]*)?-([0-9a-fA-F]{8})\.jsonl\z"#
    )

    private let sessionPrefix: String

    init?(components: [String]) {
        guard components.count == 3, Self.allowsDirectory(Array(components.dropLast())) else { return nil }
        let leaf = components[2]
        guard leaf.utf8.count <= 255,
              let match = Self.filename.firstMatch(in: leaf, range: NSRange(leaf.startIndex..., in: leaf)),
              let hour = Range(match.range(at: 1), in: leaf), let minute = Range(match.range(at: 2), in: leaf),
              let prefix = Range(match.range(at: 3), in: leaf),
              (try? CodexTimestamp.parseUTC("\(leaf[hour]):\(leaf[minute]):00Z")) != nil else { return nil }
        sessionPrefix = leaf[prefix].lowercased()
    }

    static func allowsDirectory(_ components: [String]) -> Bool {
        guard let project = components.first, isProjectDirectory(project) else { return false }
        return components.count == 1 || (components.count == 2 && components[1] == "chats")
    }

    private static func isProjectDirectory(_ name: String) -> Bool {
        let bytes = name.utf8
        func alphanumeric(_ byte: UInt8) -> Bool { (48...57).contains(byte) || (97...122).contains(byte) }
        guard (1...255).contains(bytes.count), let first = bytes.first, let last = bytes.last,
              alphanumeric(first), alphanumeric(last) else { return false }
        return bytes.allSatisfy { alphanumeric($0) || $0 == 45 } && !name.contains("--")
    }

    /// The full wire UUID comes from the header. The first eight hexadecimal digits bind it to
    /// the writer's filename before the full value is passed to the grant-scoped alias function.
    func alias(_ domain: GeminiReplayParser.IdentityDomain, _ wire: String,
               using alias: GeminiReplayParser.Alias) throws -> UUID {
        guard domain == .session else { return try alias(domain, wire) }
        guard wire.utf8.count == 36, let uuid = UUID(uuidString: wire),
              uuid.uuidString.lowercased() == wire.lowercased() else { throw GeminiReplayParser.Failure.malformed }
        guard wire.lowercased().hasPrefix(sessionPrefix) else { throw GeminiReplayParser.Failure.conflictingSession }
        return try alias(.session, uuid.uuidString.lowercased())
    }

    /// Validate the complete first header independently when binding a resumed checkpoint to an
    /// opened recording. `framedLine` comes from the bounded framer and starts at byte zero.
    func sessionAlias(in framedLine: Data, range: Range<UInt64>, alias: GeminiReplayParser.Alias) throws -> UUID {
        guard range.lowerBound == 0 else { throw GeminiReplayParser.Failure.missingHeader }
        let record = try GeminiReplayParser.parse(framedLine, range: range) { domain, wire in
            try self.alias(domain, wire, using: alias)
        }
        guard case .metadata(let metadata, _) = record, let id = metadata.sessionID else {
            throw GeminiReplayParser.Failure.missingHeader
        }
        guard metadata.kind != .subagent else { throw GeminiReplayParser.Failure.unsupported }
        return id
    }
}
