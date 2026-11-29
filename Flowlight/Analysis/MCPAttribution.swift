import Darwin
import Foundation
#if APP_STORE
import CryptoKit
#endif

/// An MCP server as an agent's configuration declares it.
struct MCPServerConfig: Equatable, Sendable, Codable {
    var name: String
    var client: String          // "Claude Code", "Cursor", …
    var command: String?
    var args: [String]
    var url: URL?

    /// The part of the launch command that identifies this server ("@modelcontextprotocol/server-github", "mcp-server-fetch",
    /// "/path/server.py"). Launcher names and flags are skipped.
    var signature: String? {
        let launchers: Set<String> = ["npx", "node", "bunx", "bun", "deno", "uvx", "uv", "python", "python3", "pipx", "docker", "sh", "bash", "zsh", "env"]
        let verbs: Set<String> = ["run", "exec", "x", "--from", "mcp", "tool", "-m", "--"]
        for arg in args where !arg.hasPrefix("-") && !verbs.contains(arg) && !arg.contains("=") { return arg }
        if let command, !launchers.contains((command as NSString).lastPathComponent) { return command }
        return nil
    }
}

enum MCPConfigReader {
    enum Format { case json(keys: [String]), claudeCode, codexTOML, pi }

    /// Where the common agents keep their MCP configuration.
    static func knownFiles(home: URL) -> [(client: String, url: URL, format: Format)] {
        let support = home.appendingPathComponent("Library/Application Support")
        return [
            ("Claude Code", home.appendingPathComponent(".claude.json"), .claudeCode),
            ("Claude Code", home.appendingPathComponent(".claude/settings.json"), .json(keys: ["mcpServers"])),
            ("Claude", support.appendingPathComponent("Claude/claude_desktop_config.json"), .json(keys: ["mcpServers"])),
            ("Cursor", home.appendingPathComponent(".cursor/mcp.json"), .json(keys: ["mcpServers"])),
            ("Windsurf", home.appendingPathComponent(".codeium/windsurf/mcp_config.json"), .json(keys: ["mcpServers"])),
            ("Visual Studio Code", support.appendingPathComponent("Code/User/mcp.json"), .json(keys: ["servers", "mcpServers"])),
            ("Codex", home.appendingPathComponent(".codex/config.toml"), .codexTOML),
            ("Zed", home.appendingPathComponent(".config/zed/settings.json"), .json(keys: ["context_servers"])),
            ("Gemini CLI", home.appendingPathComponent(".gemini/settings.json"), .json(keys: ["mcpServers"])),
            (AgentCatalog.pi.name, home.appendingPathComponent(AgentCatalog.piUserMCPConfig), .pi),
        ]
    }

    static func load(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [MCPServerConfig] {
        knownFiles(home: home).flatMap { file -> [MCPServerConfig] in
            if case .pi = file.format { return loadPiFile(file.url) }
            guard let data = try? Data(contentsOf: file.url) else { return [] }
            switch file.format {
            case .json(let keys): return parseJSON(data, client: file.client, keys: keys)
            case .claudeCode:
                // Top-level servers plus every project's servers.
                var servers = parseJSON(data, client: file.client, keys: ["mcpServers"])
                if let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                   let projects = root["projects"] as? [String: Any] {
                    for case let project as [String: Any] in projects.values {
                        if let block = project["mcpServers"] as? [String: Any] { servers += entries(block, client: file.client) }
                    }
                }
                return servers
            case .codexTOML: return parseCodexTOML(String(decoding: data, as: UTF8.self))
            case .pi: return [] // handled by the bounded reader above
            }
        }
    }

    /// Pi advertises only enabled stdio and streamable HTTP servers in this documented file. Never read auth stores.
    static func loadPiFile(_ url: URL) -> [MCPServerConfig] {
        let limit = 256 * 1024
        let descriptor = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { return [] }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size <= limit, let data = try? handle.read(upToCount: limit + 1), data.count <= limit else { return [] }
        return parsePi(data)
    }

    static func parsePi(_ data: Data) -> [MCPServerConfig] {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let block = root["mcpServers"] as? [String: Any] else { return [] }
        return block.compactMap { name, value -> MCPServerConfig? in
            let nameCharacters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_")
            guard !name.isEmpty, name.unicodeScalars.allSatisfy(nameCharacters.contains),
                  let spec = value as? [String: Any], spec["enabled"] as? Bool != false else { return nil }
            let client = AgentCatalog.pi.name
            let kind = spec["type"] as? String
            if let command = spec["command"] as? String {
                guard !command.isEmpty, spec["url"] == nil, kind == nil || kind == "stdio" else { return nil }
                return MCPServerConfig(name: name, client: client, command: command,
                                       args: spec["args"] as? [String] ?? [], url: nil)
            }
            guard kind == nil || kind == "http" || kind == "streamable-http",
                  let raw = spec["url"] as? String, var components = URLComponents(string: raw),
                  let scheme = components.scheme?.lowercased(), scheme == "https" || scheme == "http",
                  components.host?.isEmpty == false else { return nil }
            // Attribution only uses the hostname. Omit credentials and URL parameters from retained metadata.
            components.user = nil
            components.password = nil
            components.query = nil
            components.fragment = nil
            return MCPServerConfig(name: name, client: client, command: nil, args: [], url: components.url)
        }.sorted { $0.name < $1.name }
    }

    static func parseJSON(_ data: Data, client: String, keys: [String], enabledOnly: Bool = false) -> [MCPServerConfig] {
        guard let root = (try? JSONSerialization.jsonObject(with: stripJSONComments(data))) as? [String: Any] else { return [] }
        return keys.flatMap { key in
            (root[key] as? [String: Any]).map { entries($0, client: client, enabledOnly: enabledOnly) } ?? []
        }
    }

    static func entries(_ block: [String: Any], client: String, enabledOnly: Bool = false) -> [MCPServerConfig] {
        block.compactMap { name, value in
            guard let spec = value as? [String: Any], !enabledOnly || spec["enabled"] as? Bool != false else { return nil }
            var command = spec["command"] as? String
            var args = spec["args"] as? [String] ?? []
            if let nested = spec["command"] as? [String: Any] { // Zed: {"command": {"path": …, "args": […]}}
                command = nested["path"] as? String
                args = nested["args"] as? [String] ?? args
            }
            let url = (spec["url"] as? String ?? spec["serverUrl"] as? String ?? spec["httpUrl"] as? String).flatMap(URL.init(string:))
            guard command != nil || url != nil else { return nil }
            return MCPServerConfig(name: name, client: client, command: command, args: args, url: url)
        }
        .sorted { $0.name < $1.name }
    }

    /// Codex: `[mcp_servers.name]` tables with `command`, `args` and `url` keys.
    static func parseCodexTOML(_ text: String, enabledOnly: Bool = false) -> [MCPServerConfig] {
        var servers: [MCPServerConfig] = []
        var current: MCPServerConfig?
        var disabled = false
        func flush() {
            if let c = current, !disabled, c.command != nil || c.url != nil { servers.append(c) }
            current = nil
            disabled = false
        }
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") {
                flush()
                if line.hasPrefix("[mcp_servers."), line.hasSuffix("]"), !line.contains(".env") {
                    let name = String(line.dropFirst("[mcp_servers.".count).dropLast()).trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                    if enabledOnly, name.contains(".") { continue }
                    current = MCPServerConfig(name: name, client: "Codex", command: nil, args: [], url: nil)
                }
                continue
            }
            guard current != nil, let eq = line.firstIndex(of: "=") else { continue }
            let key = line[..<eq].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            let strings = value.split(separator: "\"", omittingEmptySubsequences: false).enumerated().filter { $0.offset % 2 == 1 }.map { String($0.element) }
            switch key {
            case "command": current?.command = strings.first
            case "args": current?.args = strings
            case "url": current?.url = strings.first.flatMap(URL.init(string:))
            case "enabled" where enabledOnly:
                disabled = value.split(separator: "#", maxSplits: 1).first?
                    .trimmingCharacters(in: .whitespaces) == "false"
            default: break
            }
        }
        flush()
        return servers
    }

    private static func stripJSONComments(_ data: Data) -> Data {
        // VS Code and Zed settings allow // comments; drop whole-line comments (good enough for config files).
        let text = String(decoding: data, as: UTF8.self).components(separatedBy: "\n")
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
        return Data(text.utf8)
    }
}

#if APP_STORE
/// Only the fields needed to label verified traffic survive a scan. Full URLs, arguments and config data stay transient.
struct ApprovedMCPServer: Hashable, Sendable {
    struct Endpoint: Hashable, Sendable {
        let host: String
        let port: UInt16

        init?(host: String, port: UInt16) {
            guard let host = HostCanonicalizer.host(host), port > 0 else { return nil }
            self.host = host
            self.port = port
        }

        init?(_ url: URL) {
            guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
                  let host = url.host, let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  components.rangeOfPort == nil || url.port != nil,
                  let port = UInt16(exactly: url.port ?? (scheme == "https" ? 443 : 80)) else { return nil }
            self.init(host: host, port: port)
        }
    }

    let root: String
    let agentID: String
    let name: String
    let endpoint: Endpoint?
    let command: SHA256Digest?

    static func digest(_ token: String) -> SHA256Digest { SHA256.hash(data: Data(token.utf8)) }
}

/// A fixed allowlist of files relative to an approved directory descriptor. No symlink or nonregular file is opened
/// for reading, and no project references, auth stores or arbitrary paths from the configuration are followed.
enum ApprovedMCPConfigReader {
    static let maxFileBytes = 256 * 1024
    private static let maxServersPerFile = 128

    struct Budget {
        private(set) var remainingBytes = 4 * 1024 * 1024
        private(set) var exceeded = false

        mutating func charge(_ bytes: Int) -> Bool {
            guard bytes <= remainingBytes else {
                exceeded = true
                return false
            }
            remainingBytes -= bytes
            return true
        }
    }

    static func load(root: URL, path: [String], agent: KnownAgent, format: MCPConfigReader.Format,
                     directory: Int32, budget: inout Budget) -> [ApprovedMCPServer] {
        guard !budget.exceeded, let data = read(path[...], relativeTo: directory, budget: &budget) else { return [] }
        let configs: [MCPServerConfig]
        switch format {
        case .codexTOML:
            guard let text = String(data: data, encoding: .utf8) else { return [] }
            configs = MCPConfigReader.parseCodexTOML(text, enabledOnly: true)
        case .pi:
            configs = MCPConfigReader.parsePi(data)
        case .json(let keys):
            configs = MCPConfigReader.parseJSON(data, client: agent.name, keys: keys, enabledOnly: true)
        case .claudeCode:
            // The projects table can reference other, unapproved directories.
            configs = MCPConfigReader.parseJSON(data, client: agent.name, keys: ["mcpServers"], enabledOnly: true)
        }
        guard configs.count <= maxServersPerFile else { return [] }
        return configs.compactMap { config in
            guard !config.name.isEmpty, config.name.utf8.count <= 128,
                  config.name.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
            let endpoint = config.url.flatMap(ApprovedMCPServer.Endpoint.init)
            let command = config.url == nil ? commandSignature(config).map(ApprovedMCPServer.digest) : nil
            guard endpoint != nil || command != nil else { return nil }
            return ApprovedMCPServer(root: root.path, agentID: agent.canonicalID, name: config.name,
                                     endpoint: endpoint, command: command)
        }
    }

    private static func commandSignature(_ config: MCPServerConfig) -> String? {
        guard let command = config.command, !command.isEmpty else { return nil }
        // An explicit executable is better evidence than one of its arguments. For a runtime, the package or
        // entry-point token must later appear independently in verified process evidence.
        let executable = (command as NSString).lastPathComponent
        var invocation = config
        invocation.command = executable
        invocation.args = []
        guard let token = invocation.signature == nil ? config.signature : command,
              token.utf8.count <= 1024, token.rangeOfCharacter(from: .controlCharacters) == nil,
              !token.contains("://"), !token.contains("="), !token.hasPrefix("~"), !token.hasPrefix(".") else { return nil }
        return token
    }

    private static func read(_ path: ArraySlice<String>, relativeTo directory: Int32, budget: inout Budget) -> Data? {
        guard let component = path.first else { return nil }
        let rest = path.dropFirst()
        let flags = O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK | (rest.isEmpty ? 0 : O_DIRECTORY)
        let descriptor = openat(directory, component, flags)
        guard descriptor >= 0 else { return nil }
        if !rest.isEmpty {
            defer { close(descriptor) }
            return read(rest, relativeTo: descriptor, budget: &budget)
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size > 0, info.st_size <= maxFileBytes else { return nil }
        let size = Int(info.st_size)
        guard budget.charge(size), let data = try? handle.read(upToCount: size + 1), data.count == size else { return nil }
        return data
    }
}

/// Identity supplied by a capture source which has already bound the process to the connection.
struct ApprovedMCPOwner: Sendable {
    let bundleID: String
    let parentAgent: String?
    let executablePath: String

    var agentID: String? {
        guard !bundleID.isEmpty, bundleID != "unknown" else { return nil }
        return AgentCatalog.knownAgent(identity: parentAgent ?? bundleID)?.canonicalID
    }

    var commandEvidence: Set<SHA256Digest> {
        // Agent executables themselves are not child MCP servers. Do not infer parentage from a filename or label.
        guard let parentAgent, !AgentCatalog.sameAgentIdentity(parentAgent, bundleID) else { return [] }
        var tokens: Set<String> = [bundleID]
        if executablePath.hasPrefix("/") {
            tokens.insert(executablePath)
            tokens.insert((executablePath as NSString).lastPathComponent)
        }
        return Set(tokens.filter { !$0.isEmpty && $0.utf8.count <= 1024 }.map(ApprovedMCPServer.digest))
    }
}
#endif

enum MCPMatcher {
    /// The configured server whose signature appears in this command line.
    static func match(argv: [String], servers: [MCPServerConfig]) -> MCPServerConfig? {
        let line = argv.joined(separator: " ")
        return servers.first { server in
            guard let signature = server.signature, signature.count >= 3 else { return false }
            return line.contains(signature)
        }
    }

    /// Unconfigured but recognizably an MCP server: a path or argument naming an MCP package
    /// ("@modelcontextprotocol/server-slack", "mcp-server-git", "playwright-mcp"). Returns the package name.
    static func heuristicName(argv: [String]) -> String? {
        for arg in argv {
            if let range = arg.range(of: "@modelcontextprotocol/") {
                let name = arg[range.upperBound...].split(separator: "/").first.map(String.init) ?? ""
                if !name.isEmpty { return name }
            }
            for component in arg.split(separator: "/").map({ String($0).lowercased() }) {
                let name = component.replacingOccurrences(of: ".js", with: "").replacingOccurrences(of: ".py", with: "")
                if name.hasPrefix("mcp-server-") || name.hasPrefix("mcp_server") || name.hasSuffix("-mcp")
                    || name.hasSuffix("-mcp-server") || name.contains("-mcp-") || name.hasSuffix("_mcp") {
                    return name
                }
            }
        }
        return nil
    }
}

/// One process, as far as attribution needs it.
struct ProcessSnapshot: Sendable {
    var pid: Int32
    var ppid: Int32
    var bundleID: String
    var name: String
    var argv: [String]
}

/// Who a process works for: the agent it descends from, and the MCP server it is (if any).
struct AgentContext: Equatable, Sendable {
    var agentBundleID: String
    var agentName: String
    var mcpServer: String?
    /// The live agent process whose ancestry was inspected. Zero only for older synthetic callers.
    var agentPID: Int32 = 0
}

enum AgentLineage {
    /// Capture-time launcher evidence for an agent. Historical PIDs are never consulted by visualization queries.
    static func launcher(forAgentPID pid: Int32, lookup: (Int32) -> ProcessSnapshot?,
                         maxDepth: Int = 8) -> AgentLauncher.Launcher? {
        launchers(forAgentPID: pid, lookup: lookup, maxDepth: maxDepth).first
    }

    /// Distinct non-shell launchers, nearest first. The first item retains restart semantics; the second preserves
    /// the terminal or supervisor that started that launcher for topology evidence.
    static func launchers(forAgentPID pid: Int32, lookup: (Int32) -> ProcessSnapshot?,
                          maxDepth: Int = 8) -> [AgentLauncher.Launcher] {
        var ancestors: [(pid: Int32, name: String, bundleID: String, argv: [String])] = []
        var current = pid
        for _ in 0..<maxDepth {
            guard let snapshot = lookup(current), snapshot.ppid > 1, snapshot.ppid != current,
                  let parent = lookup(snapshot.ppid) else { break }
            ancestors.append((parent.pid, parent.name, parent.bundleID, parent.argv))
            current = parent.pid
        }
        return Array(AgentLauncher.findChain(ancestors: ancestors).prefix(2))
    }

    /// Walks up from `pid` to the nearest ancestor that is an agent. The process itself being an agent means it
    /// works for itself (no context). `agentName` returns a display name for agents, nil otherwise.
    static func context(for pid: Int32, lookup: (Int32) -> ProcessSnapshot?, agentName: (String, String) -> String?,
                        servers: [MCPServerConfig], maxDepth: Int = 16) -> AgentContext? {
        guard let start = lookup(pid) else { return nil }
        // A catalogued agent owns its own traffic even when another agent launched it. A heuristic discovery is weaker:
        // `curl` or another short-lived tool may have reached an AI host after an earlier lineage lookup missed, so it
        // must not stop a later, successful walk to the proved parent agent.
        if AgentCatalog.knownAgent(bundleID: start.bundleID, appName: start.name) != nil { return nil }
        var visited = [start]
        var current = start
        for _ in 0..<maxDepth {
            guard current.ppid > 1, let parent = lookup(current.ppid), parent.pid != current.pid else { return nil }
            if let name = agentName(parent.bundleID, parent.name) {
                let candidates = servers.filter {
                    ($0.client == AgentCatalog.pi.name) == (name == AgentCatalog.pi.name)
                }
                let server = visited.lazy.compactMap { MCPMatcher.match(argv: $0.argv, servers: candidates)?.name }.first
                    ?? visited.lazy.compactMap { MCPMatcher.heuristicName(argv: $0.argv) }.first
                return AgentContext(agentBundleID: parent.bundleID, agentName: name, mcpServer: server,
                                    agentPID: parent.pid)
            }
            visited.append(parent)
            current = parent
        }
        return nil
    }

    /// Remote (HTTP) MCP servers, by hostname.
    static func remoteServer(forHost host: String, servers: [MCPServerConfig]) -> MCPServerConfig? {
        guard !host.isEmpty else { return nil }
        return servers.first { $0.url?.host?.lowercased() == host.lowercased() }
    }
}
