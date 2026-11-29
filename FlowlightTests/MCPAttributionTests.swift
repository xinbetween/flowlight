import XCTest
@testable import Flowlight

final class MCPAttributionTests: XCTestCase {
    let servers = [
        MCPServerConfig(name: "github", client: "Claude Code", command: "npx", args: ["-y", "@modelcontextprotocol/server-github"], url: nil),
        MCPServerConfig(name: "fetch", client: "Cursor", command: "uvx", args: ["mcp-server-fetch"], url: nil),
        MCPServerConfig(name: "linear", client: "Claude Code", command: nil, args: [], url: URL(string: "https://mcp.linear.app/sse")),
    ]

    func testParsesConfigFormats() {
        let claude = #"{"mcpServers":{"github":{"command":"npx","args":["-y","@modelcontextprotocol/server-github"]}},"projects":{"/repo":{"mcpServers":{"db":{"command":"/usr/local/bin/pg-mcp"}}}}}"#
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mcp-\(UUID())")
        try? FileManager.default.createDirectory(at: dir.appendingPathComponent(".codex"), withIntermediateDirectories: true)
        try? claude.write(to: dir.appendingPathComponent(".claude.json"), atomically: true, encoding: .utf8)
        let codex = """
        model = "gpt-5"
        [mcp_servers.fetch]
        command = "uvx"
        args = ["mcp-server-fetch", "--ignore-robots"]
        [mcp_servers.fetch.env]
        TOKEN = "x"
        [mcp_servers.docs]
        url = "https://docs.example.com/mcp"
        """
        try? codex.write(to: dir.appendingPathComponent(".codex/config.toml"), atomically: true, encoding: .utf8)
        let loaded = MCPConfigReader.load(home: dir)
        XCTAssertEqual(Set(loaded.map { "\($0.client):\($0.name)" }), ["Claude Code:github", "Claude Code:db", "Codex:fetch", "Codex:docs"])
        XCTAssertEqual(loaded.first { $0.name == "fetch" }?.args, ["mcp-server-fetch", "--ignore-robots"])
        XCTAssertEqual(loaded.first { $0.name == "docs" }?.url?.host, "docs.example.com")

        let zed = #"{"context_servers":{"pg":{"command":{"path":"/opt/pg-mcp","args":["--ro"]}}}}"#
        XCTAssertEqual(MCPConfigReader.parseJSON(Data(zed.utf8), client: "Zed", keys: ["context_servers"]).first?.command, "/opt/pg-mcp")
        let vscode = "{\n  // comment\n  \"servers\": {\"x\": {\"type\": \"http\", \"url\": \"https://x.example/mcp\"}}\n}"
        XCTAssertEqual(MCPConfigReader.parseJSON(Data(vscode.utf8), client: "VS Code", keys: ["servers"]).first?.url?.host, "x.example")
    }

    func testAttributorPreservesProxyParentAndAddsLauncherEvidence() {
        let table: [Int32: ProcessSnapshot] = [
            200: ProcessSnapshot(pid: 200, ppid: 150, bundleID: "curl", name: "curl", argv: ["curl"]),
            150: ProcessSnapshot(pid: 150, ppid: 100, bundleID: "zsh", name: "zsh", argv: ["zsh"]),
            100: ProcessSnapshot(pid: 100, ppid: 50, bundleID: "claude", name: "claude", argv: ["claude"]),
            50: ProcessSnapshot(pid: 50, ppid: 40, bundleID: "herdr", name: "herdr",
                                argv: ["/Users/x/.local/bin/herdr", "server"]),
            40: ProcessSnapshot(pid: 40, ppid: 1, bundleID: "com.mitchellh.ghostty", name: "Ghostty",
                                argv: ["/Applications/Ghostty.app/Contents/MacOS/ghostty"])
        ]
        let attributor = AgentAttributor(processLookup: { table[$0] })
        var key = FlowKey(pid: 200, bundleID: "curl", appName: "curl", appPath: "/usr/bin/curl",
                          remoteIP: "203.0.113.8", domain: "example.com", port: 443,
                          transport: .tcp, appProtocol: "https")
        key.parentAgent = "claude"
        key.parentAgentName = "Claude Code"

        let enriched = attributor.enrich([
            TrafficBatch(timestamp: 1, records: [TrafficRecord(key: key, counters: FlowCounters(flows: 1))])
        ])[0].records[0].key

        XCTAssertEqual(enriched.parentAgent, "claude")
        XCTAssertEqual(enriched.launcherBundleID, "herdr")
        XCTAssertEqual(enriched.launcherName, "herdr")
        XCTAssertEqual(enriched.launcherPath, "/Users/x/.local/bin/herdr")
        XCTAssertEqual(enriched.upstreamLauncherBundleID, "com.mitchellh.ghostty")
        XCTAssertEqual(enriched.upstreamLauncherName, "Ghostty")
        XCTAssertEqual(enriched.upstreamLauncherPath, "/Applications/Ghostty.app/Contents/MacOS/ghostty")
    }

    func testPiTrafficPreservesTheLauncherAndDoesNotAttributeToAnUnrelatedPi() {
        let pi = AgentCatalog.pi
        let table: [Int32: ProcessSnapshot] = [
            10: ProcessSnapshot(pid: 10, ppid: 1, bundleID: "com.apple.Terminal", name: "Terminal", argv: ["Terminal"]),
            11: ProcessSnapshot(pid: 11, ppid: 10, bundleID: "zsh", name: "zsh", argv: ["/bin/zsh"]),
            12: ProcessSnapshot(pid: 12, ppid: 11, bundleID: pi.canonicalID, name: pi.name, argv: ["node"]),
            13: ProcessSnapshot(pid: 13, ppid: 12, bundleID: "curl", name: "curl", argv: ["curl"]),
            14: ProcessSnapshot(pid: 14, ppid: 11, bundleID: "pi", name: "pi", argv: ["/other/bin/pi"]),
            15: ProcessSnapshot(pid: 15, ppid: 14, bundleID: "curl", name: "curl", argv: ["curl"]),
        ]
        let attributor = AgentAttributor(processLookup: { table[$0] }, loadMCPServers: { [] })
        let records = [12, 13, 15].compactMap { table[$0] }.map { process in
            let key = FlowKey(pid: process.pid, bundleID: process.bundleID, appName: process.name, appPath: "",
                              remoteIP: "203.0.113.8", domain: "example.com", port: 443,
                              transport: .tcp, appProtocol: "https")
            return TrafficRecord(key: key, counters: FlowCounters(flows: 1))
        }
        let keys = attributor.enrich([TrafficBatch(timestamp: 1, records: records)])[0].records.map(\.key)
        XCTAssertEqual(keys.map(\.parentAgent), [nil, pi.canonicalID, nil])
        XCTAssertEqual(keys.map(\.launcherBundleID), ["com.apple.Terminal", "com.apple.Terminal", nil])
        XCTAssertEqual(keys[1].parentAgentName, pi.name)
    }

    func testPiLoadsOnlyEnabledDocumentedUserMCPServers() throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.appendingPathComponent("pi-mcp-\(UUID())")
        defer { try? fm.removeItem(at: home) }
        let file = home.appendingPathComponent(AgentCatalog.piUserMCPConfig)
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"""
        {"mcpServers":{
          "docs":{"url":"https://name:secret@docs.example/mcp?token=hidden","headers":{"Authorization":"ignored"}},
          "files":{"command":"npx","args":["-y","@modelcontextprotocol/server-filesystem","."]},
          "disabled":{"command":"local-server","enabled":false},
          "invalid":null,
          "legacy":{"type":"sse","url":"https://docs.example/sse"}
        }}
        """#.utf8).write(to: file)
        let loaded = MCPConfigReader.load(home: home)
        XCTAssertEqual(loaded.map(\.name), ["docs", "files"])
        XCTAssertTrue(loaded.allSatisfy { $0.client == AgentCatalog.pi.name })
        XCTAssertEqual(loaded.first?.url?.absoluteString, "https://docs.example/mcp")
        XCTAssertEqual(loaded.last?.signature, "@modelcontextprotocol/server-filesystem")
        XCTAssertEqual(AgentWorkspaceScanner.scan(home: home).first?.mcpServers, loaded)
    }

    func testSignatureAndMatching() {
        XCTAssertEqual(servers[0].signature, "@modelcontextprotocol/server-github")
        XCTAssertEqual(servers[1].signature, "mcp-server-fetch")
        XCTAssertNil(servers[2].signature)
        let node = ["node", "/Users/x/.npm/_npx/abc/node_modules/@modelcontextprotocol/server-github/dist/index.js"]
        XCTAssertEqual(MCPMatcher.match(argv: node, servers: servers)?.name, "github")
        XCTAssertNil(MCPMatcher.match(argv: ["curl", "https://example.com"], servers: servers))
        XCTAssertEqual(MCPMatcher.heuristicName(argv: ["node", "/tmp/node_modules/@modelcontextprotocol/server-slack/dist/index.js"]), "server-slack")
        XCTAssertEqual(MCPMatcher.heuristicName(argv: ["node", "/tmp/node_modules/playwright-mcp/cli.js"]), "playwright-mcp")
        XCTAssertEqual(MCPMatcher.heuristicName(argv: ["python3", "-m", "mcp_server_git"]), "mcp_server_git")
        XCTAssertEqual(MCPMatcher.heuristicName(argv: ["/opt/bin/playwright-mcp"]), "playwright-mcp")
        XCTAssertNil(MCPMatcher.heuristicName(argv: ["git", "push"]))
    }

    func testLineageAttributesToolsAndMCPServersToTheirAgent() {
        let table: [Int32: ProcessSnapshot] = [
            100: ProcessSnapshot(pid: 100, ppid: 50, bundleID: "claude", name: "claude", argv: ["claude"]),
            50: ProcessSnapshot(pid: 50, ppid: 1, bundleID: "com.apple.Terminal", name: "Terminal", argv: ["Terminal"]),
            200: ProcessSnapshot(pid: 200, ppid: 150, bundleID: "curl", name: "curl", argv: ["curl", "-X", "POST", "https://paste.example"]),
            150: ProcessSnapshot(pid: 150, ppid: 100, bundleID: "zsh", name: "zsh", argv: ["/bin/zsh", "-c", "curl …"]),
            300: ProcessSnapshot(pid: 300, ppid: 250, bundleID: "node", name: "node",
                                 argv: ["node", "/x/node_modules/@modelcontextprotocol/server-github/dist/index.js"]),
            250: ProcessSnapshot(pid: 250, ppid: 100, bundleID: "npm", name: "npm", argv: ["npm", "exec", "@modelcontextprotocol/server-github"]),
            400: ProcessSnapshot(pid: 400, ppid: 50, bundleID: "curl", name: "curl", argv: ["curl", "example.com"]),
            500: ProcessSnapshot(pid: 500, ppid: 100, bundleID: "codex", name: "codex", argv: ["codex"]),
        ]
        func name(_ bundle: String, _ app: String) -> String? { AgentCatalog.knownAgent(bundleID: bundle, appName: app)?.name }
        func context(_ pid: Int32) -> AgentContext? { AgentLineage.context(for: pid, lookup: { table[$0] }, agentName: name, servers: servers) }

        XCTAssertEqual(context(200), AgentContext(agentBundleID: "claude", agentName: "Claude Code", mcpServer: nil,
                                                  agentPID: 100), "a shell tool's curl belongs to Claude Code")
        XCTAssertEqual(context(300), AgentContext(agentBundleID: "claude", agentName: "Claude Code", mcpServer: "github",
                                                  agentPID: 100))
        XCTAssertNil(context(400), "your own terminal's curl isn't attributed to anyone")
        XCTAssertNil(context(100), "an agent works for itself")
        XCTAssertNil(context(500), "an agent started by another agent keeps its own identity")

        func withStickyDiscovery(_ bundle: String, _ app: String) -> String? {
            if bundle == "curl" { return app }
            return name(bundle, app)
        }
        XCTAssertEqual(
            AgentLineage.context(
                for: 200,
                lookup: { table[$0] },
                agentName: withStickyDiscovery,
                servers: servers
            ),
            AgentContext(
                agentBundleID: "claude",
                agentName: "Claude Code",
                mcpServer: nil,
                agentPID: 100
            ),
            "a heuristic discovery must not turn a proved child tool into a separate agent root"
        )
        let launcher = AgentLineage.launcher(forAgentPID: 100, lookup: { table[$0] })
        XCTAssertEqual(launcher?.bundleID, "com.apple.Terminal")
        XCTAssertNil(AgentLineage.launcher(forAgentPID: 999, lookup: { table[$0] }),
                     "a launcher relationship requires capture-time process proof")
        XCTAssertEqual(AgentLineage.remoteServer(forHost: "mcp.linear.app", servers: servers)?.name, "linear")
    }
}
