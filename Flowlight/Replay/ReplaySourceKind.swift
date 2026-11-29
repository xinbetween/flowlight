import Foundation

/// The layout is fixed when access is approved. Inventory aliases resolve to a layout,
/// but an approved folder never discovers or switches to another agent's adapter.
enum ReplaySourceKind: String, Codable, CaseIterable, Sendable {
    case codex
    case claudeCode
    case copilot
    case cursor
    case windsurf
    case aider
    case openCode
    case geminiCLI
    case goose
    case pi

    var displayName: String {
        switch self {
        case .codex: "Codex"
        case .claudeCode: "Claude Code"
        case .copilot: "GitHub Copilot"
        case .cursor: "Cursor"
        case .windsurf: "Windsurf"
        case .aider: "Aider"
        case .openCode: "OpenCode"
        case .geminiCLI: "Gemini CLI"
        case .goose: "Goose"
        case .pi: "Pi Coding Agent"
        }
    }

    var defaultPath: String {
        switch self {
        case .codex: ".codex"
        case .claudeCode: ".claude/projects"
        case .copilot: ".copilot/session-state"
        case .cursor: ".cursor/projects"
        case .windsurf: ".windsurf/transcripts"
        case .aider, .openCode, .goose: ""
        case .geminiCLI: GeminiReplayLocation.defaultRootPath
        case .pi: ".pi/agent/sessions"
        }
    }

    var hasDefaultFolder: Bool { !defaultPath.isEmpty }
    var usesExportFile: Bool { self == .openCode || self == .goose }
    var supportsLivePlayback: Bool { self != .aider && !usesExportFile }
    var requiresHistoricalApproval: Bool { self == .geminiCLI || !supportsLivePlayback }
    var usesLocatorIdentity: Bool { self != .codex && !usesExportFile }
    var recordsWithoutTimestamps: Bool { self == .cursor || self == .windsurf }
    var acceptsLocatorWithSupportedRecord: Bool { self == .cursor || self == .windsurf }

    func locatorIdentity(in path: [String]) -> String? {
        if self == .geminiCLI {
            return GeminiReplayLocation(components: path) == nil ? nil : path.joined(separator: "/")
        }
        if self == .pi { return PiReplayParser.locatorIdentity(path) }
        if self == .aider {
            return path == [AiderReplayParser.filename] ? AiderReplayParser.filename : nil
        }
        if self == .windsurf {
            guard path.count == 1, path[0].hasSuffix(".jsonl") else { return nil }
            let stem = path[0].dropLast(6)
            guard (1...128).contains(stem.utf8.count), stem.utf8.allSatisfy({
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
            }) else { return nil }
            return String(stem)
        }
        return nativeSessionID(in: path)?.uuidString
    }

    func nativeSessionID(in path: [String]) -> UUID? {
        switch self {
        case .codex, .windsurf, .aider, .openCode, .geminiCLI, .goose, .pi: return nil
        case .claudeCode:
            guard path.count == 2, allowsDirectory(Array(path.dropLast())) else { return nil }
            return Self.jsonlUUID(path[1])
        case .copilot:
            guard path.count == 2, path[1] == "events.jsonl" else { return nil }
            return Self.strictUUID(path[0])
        case .cursor:
            guard path.count == 4, allowsDirectory(Array(path.dropLast())),
                  let id = Self.strictUUID(path[2]), Self.jsonlUUID(path[3]) == id else { return nil }
            return id
        }
    }

    func allowsDirectory(_ path: [String]) -> Bool {
        switch self {
        case .codex: return path.count <= 7
        case .claudeCode: return path.count == 1 && Self.isClaudeProject(path[0])
        case .copilot: return path.count == 1 && Self.strictUUID(path[0]) != nil
        case .windsurf, .aider, .openCode, .goose: return false
        case .geminiCLI: return GeminiReplayLocation.allowsDirectory(path)
        case .pi: return PiReplayParser.allowsDirectory(path)
        case .cursor:
            switch path.count {
            case 1: return !path[0].hasPrefix(".") // Workspace slugs are opaque directory entries.
            case 2: return path[1] == "agent-transcripts"
            case 3: return path[1] == "agent-transcripts" && Self.strictUUID(path[2]) != nil
            default: return false
            }
        }
    }

    func allowsFile(_ path: [String]) -> Bool {
        if self == .codex {
            guard (2...8).contains(path.count), ["sessions", "archived_sessions"].contains(path[0]),
                  let leaf = path.last else { return false }
            return leaf.hasPrefix("rollout-") && leaf.hasSuffix(".jsonl")
        }
        return locatorIdentity(in: path) != nil
    }

    private static func jsonlUUID(_ name: String) -> UUID? {
        guard name.hasSuffix(".jsonl") else { return nil }
        return strictUUID(String(name.dropLast(6)))
    }

    private static func strictUUID(_ name: String) -> UUID? {
        guard name.utf8.count == 36, let uuid = UUID(uuidString: name),
              uuid.uuidString.lowercased() == name.lowercased() else { return nil }
        return uuid
    }

    private static func isClaudeProject(_ name: String) -> Bool {
        // Project names may encode an absolute path or come from a configured project name.
        let encoded = name.hasPrefix("-") && !name.utf8.contains(95)
        let maxLength = encoded ? 255 : 64
        return (1...maxLength).contains(name.utf8.count) && name.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || (!encoded && $0 == 95)
        }
    }

    static func resolve(identities: [String]) -> Self? {
        let known = Set(identities.compactMap { AgentCatalog.knownAgent(identity: $0)?.name })
        guard known.count == 1, let name = known.first else { return nil }
        return allCases.first { $0.displayName == name }
    }
}
