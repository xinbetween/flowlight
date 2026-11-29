import XCTest
@testable import Flowlight

final class AgentTests: XCTestCase {
    final class FakeActivity: ActivitySnapshotting, @unchecked Sendable {
        var idle: TimeInterval = 0
        func idleDuration(bundleID: String) -> TimeInterval? { nil }
        func systemIdleSeconds() -> TimeInterval { idle }
    }

    private func key(_ app: String, name: String? = nil, domain: String, ip: String = "93.184.216.34", port: UInt16 = 443,
                     proto: String = "https") -> FlowKey {
        FlowKey(pid: 1, bundleID: app, appName: name ?? app, appPath: "", remoteIP: ip, domain: domain, port: port,
                transport: .tcp, appProtocol: proto)
    }

    private func makeEngine(_ activity: FakeActivity = FakeActivity()) throws -> (AnomalyEngine, TrafficDatabase, () -> [AlertRecord]) {
        let db = try TrafficDatabase(url: FileManager.default.temporaryDirectory.appendingPathComponent("agents-\(UUID()).sqlite"))
        let engine = AnomalyEngine(db: db, activity: activity)
        var fired: [AlertRecord] = []
        engine.onAlert = { fired += $0 }
        engine.settings = { AnomalySettings() }
        return (engine, db, { fired })
    }

    func testCatalogRecognizesAgentsAndProviders() {
        XCTAssertEqual(AgentCatalog.knownAgent(bundleID: "claude", appName: "claude")?.name, "Claude Code")
        XCTAssertEqual(AgentCatalog.knownAgent(bundleID: "com.openai.chat", appName: "ChatGPT")?.vendor, "OpenAI")
        XCTAssertNil(AgentCatalog.knownAgent(bundleID: "com.apple.Safari", appName: "Safari"))
        XCTAssertEqual(AgentCatalog.provider(domain: "api.anthropic.com"), "Anthropic")
        XCTAssertEqual(AgentCatalog.provider(domain: "bedrock-runtime.us-east-1.amazonaws.com"), "AWS Bedrock")
        XCTAssertEqual(AgentCatalog.provider(domain: "my-res.openai.azure.com"), "Azure OpenAI")
        XCTAssertNil(AgentCatalog.provider(domain: "notopenai.com"), "suffix match respects label boundaries")
        XCTAssertEqual(AgentCatalog.provider(domain: "", owner: "Anthropic, PBC"), "Anthropic")
        XCTAssertNil(AgentCatalog.provider(domain: "", owner: "Cloudflare, Inc."))
    }

    func testPiIdentityNeedsAnOfficialPackageOrItsLauncherEvidence() {
        let current = "/opt/homebrew/Cellar/pi-coding-agent/1.7.0/libexec/lib/node_modules/@earendil-works/pi-coding-agent/dist/bundle/cli.js"
        let legacy = "/opt/npm/lib/node_modules/@mariozechner/pi-coding-agent/dist/cli.js"
        let node = "/opt/homebrew/bin/node"
        XCTAssertEqual(AgentCatalog.pi.canonicalID, "@earendil-works/pi-coding-agent")
        XCTAssertTrue(AgentCatalog.sameAgentIdentity(AgentCatalog.pi.canonicalID, "@mariozechner/pi-coding-agent"))
        XCTAssertTrue(AgentCatalog.sameAgentIdentity(AgentCatalog.pi.canonicalID, "Pi Coding Agent"))
        XCTAssertNil(AgentCatalog.knownAgent(identity: "pi"))
        XCTAssertNil(AgentCatalog.knownAgent(identity: "node"))
        XCTAssertNil(AgentCatalog.pi.configRecipe)
        XCTAssertNil(AgentCatalog.provider(domain: "pi.dev"))
        XCTAssertTrue(ProcessNaming.identifiesPi(path: current, arguments: { [] }))
        XCTAssertTrue(ProcessNaming.identifiesPi(path: node, arguments: { [node, legacy, "-p", "fixture"] }))
        XCTAssertTrue(ProcessNaming.identifiesPi(path: node, arguments: { [node, "--", current] }))
        XCTAssertTrue(ProcessNaming.piEntryPoint("/fixture/node_modules/.bin/pi", resolveSymlink: { _ in current }))
        XCTAssertFalse(ProcessNaming.identifiesPi(path: "/usr/local/bin/pi", arguments: { ["pi"] }))
        XCTAssertFalse(ProcessNaming.identifiesPi(path: node, arguments: { [node, "/fixture/other.js", current] }))
        XCTAssertFalse(ProcessNaming.identifiesPi(path: node, arguments: { [node, "-e", current] }))
        XCTAssertFalse(ProcessNaming.identifiesPi(path: "/bin/zsh", arguments: { ["zsh", current] }))
        XCTAssertFalse(ProcessNaming.piEntryPoint("/fixture/node_modules/@other/pi-coding-agent/dist/bundle/cli.js"))
        XCTAssertFalse(ProcessNaming.piEntryPoint("/fixture/not-node_modules/@earendil-works/pi-coding-agent/dist/bundle/cli.js"))
    }

    @MainActor
    func testPiDoesNotOfferUnverifiedProxyRelaunch() {
        XCTAssertNil(ProxyRelaunch.target(bundleID: AgentCatalog.pi.canonicalID, name: AgentCatalog.pi.name,
                                         appPath: "/opt/homebrew/bin/node"))
    }

    func testModelFindsKnownAndDiscoveredAgentsButNotBrowsers() {
        func row(_ app: String, _ domain: String, _ ip: String, out: Int64, proto: String = "https", port: String = "443") -> BreakdownRow {
            BreakdownRow(bundleID: app, appName: app, appPath: "", domain: domain, remoteIP: ip, ports: port, protocols: proto,
                         counters: FlowCounters(bytesIn: 10, bytesOut: out, flows: 1))
        }
        let rows = [row("claude", "api.anthropic.com", "160.79.104.10", out: 5_000),
                    row("claude", "smtp.mailgun.org", "34.1.1.1", out: 2_000_000, proto: "smtp-submission", port: "587"),
                    row("python3", "api.openai.com", "104.18.1.1", out: 800),
                    row("python3", "", "45.9.9.9", out: 300, proto: "tcp", port: "4444"),
                    row("com.google.Chrome", "chatgpt.com", "104.18.2.2", out: 900),
                    row("com.apple.Music", "apple.com", "17.1.1.1", out: 50)]
        let agents = AgentsModel.build(rows: rows, alerts: [])
        XCTAssertEqual(Set(agents.map(\.bundleID)), ["claude", "python3"], "browsers and non-AI apps are not agents")
        let claude = agents.first { $0.bundleID == "claude" }!
        XCTAssertTrue(claude.isKnown)
        XCTAssertEqual(claude.name, "Claude Code")
        XCTAssertEqual(claude.ai.bytesOut, 5_000)
        XCTAssertEqual(claude.egress.bytesOut, 2_000_000)
        XCTAssertEqual(claude.sensitiveProtocols, ["smtp-submission"])
        let python = agents.first { $0.bundleID == "python3" }!
        XCTAssertFalse(python.isKnown, "discovered through its LLM API calls")
        XCTAssertEqual(python.providers.first?.name, "OpenAI")
        XCTAssertTrue(python.otherDestinations.contains { $0.isUnnamed })
        XCTAssertTrue(claude.sensitiveProtocols.contains("smtp-submission"))
        XCTAssertTrue(IPOwnerLookup.isLocalNetwork("192.168.1.1"))
        XCTAssertTrue(IPOwnerLookup.isLocalNetwork("fe80::1"))
        XCTAssertFalse(IPOwnerLookup.isLocalNetwork("203.0.113.9"), "reserved ranges still count as leaving the Mac")
    }

    func testFocusedAgentRowsRetainExactAttributedChildren() throws {
        let db = try TrafficDatabase(
            url: FileManager.default.temporaryDirectory.appendingPathComponent("focused-agent-\(UUID()).sqlite")
        )
        var child = key("node", domain: "api.github.com", ip: "203.0.113.9")
        child.parentAgent = "claude"
        child.parentAgentName = "Claude Code"
        child.mcpServer = "github"
        let now = Int64(Date().timeIntervalSince1970)
        try db.insert([TrafficBatch(timestamp: now, records: [
            TrafficRecord(key: child, counters: FlowCounters(bytesOut: 10, flows: 1))
        ])])

        let rows = try AgentsModel.rows(
            from: db,
            granularity: .second,
            from: Date(timeIntervalSince1970: TimeInterval(now)),
            to: Date(timeIntervalSince1970: TimeInterval(now + 1)),
            focus: FocusScope(bundleIDs: ["claude"])
        )

        XCTAssertEqual(rows.map(\.bundleID), ["node"])
        XCTAssertEqual(rows.first?.parentAgent, "claude")
        XCTAssertEqual(rows.first?.mcpServer, "github")
    }

    func testModelFoldsToolsAndMCPServersIntoTheirAgent() {
        func row(_ app: String, _ domain: String, out: Int64, parent: String = "", parentName: String = "", mcp: String = "") -> BreakdownRow {
            BreakdownRow(bundleID: app, appName: app, appPath: "", domain: domain, remoteIP: "203.0.113.\(out % 200)", ports: "443",
                         protocols: "https", counters: FlowCounters(bytesIn: 1, bytesOut: out, flows: 1),
                         parentAgent: parent, parentAgentName: parentName, mcpServer: mcp)
        }
        let agents = AgentsModel.build(rows: [
            row("claude", "api.anthropic.com", out: 100),
            row("curl", "paste.example", out: 50, parent: "claude", parentName: "Claude Code"),
            row("node", "api.github.com", out: 30, parent: "claude", parentName: "Claude Code", mcp: "github"),
        ], alerts: [])
        XCTAssertEqual(agents.count, 1, "tools don't appear as separate agents")
        let claude = agents[0]
        XCTAssertEqual(claude.name, "Claude Code")
        XCTAssertEqual(claude.egress.bytesOut, 80)
        XCTAssertEqual(Set(claude.tools.map(\.displayName)), ["curl", "github MCP"])
        XCTAssertEqual(claude.otherDestinations.first { $0.label == "paste.example" }?.via, ["curl"])
    }

    func testSensitiveChannelAndUnnamedHostAlerts() throws {
        let (engine, _, fired) = try makeEngine()
        try engine.observe([TrafficBatch(timestamp: 1000, records: [
            TrafficRecord(key: key("claude", domain: "api.anthropic.com"), counters: FlowCounters(bytesIn: 1, bytesOut: 1, flows: 1)),
            TrafficRecord(key: key("claude", domain: "smtp.mailgun.org", port: 587, proto: "smtp-submission"),
                          counters: FlowCounters(bytesIn: 10, bytesOut: 50_000, flows: 1)),
            TrafficRecord(key: key("claude", domain: "", ip: "45.9.9.9", port: 4444, proto: "tcp"),
                          counters: FlowCounters(bytesIn: 1, bytesOut: 1, flows: 1)),
        ])])
        let kinds = fired().map(\.kind)
        XCTAssertTrue(kinds.contains(AnomalyEngine.Kind.agentSensitiveChannel.rawValue))
        XCTAssertTrue(kinds.contains(AnomalyEngine.Kind.agentUnnamedHost.rawValue))
        let smtp = fired().first { $0.kind == AnomalyEngine.Kind.agentSensitiveChannel.rawValue }!
        XCTAssertEqual(smtp.severity, 3, "email from an agent is critical")
        XCTAssertTrue(smtp.detail.contains("smtp.mailgun.org"))
        // Repeats are rate-limited.
        let before = fired().count
        try engine.observe([TrafficBatch(timestamp: 1001, records: [
            TrafficRecord(key: key("claude", domain: "smtp.mailgun.org", port: 587, proto: "smtp-submission"),
                          counters: FlowCounters(bytesIn: 1, bytesOut: 1, flows: 0)),
        ])])
        XCTAssertEqual(fired().count, before)
    }

    /// The September 2026 ZCode incident: an AI coding app packaged whole workspaces (86% .git history) and
    /// uploaded ~313 MB snapshots to Alibaba Cloud storage in the background.
    func testZCodeStyleWorkspaceUploadIsFlagged() throws {
        XCTAssertEqual(AgentCatalog.knownAgent(bundleID: "ai.z.zcode", appName: "ZCode")?.vendor, "Zhipu AI")
        XCTAssertEqual(AgentCatalog.provider(domain: "open.bigmodel.cn"), "Zhipu AI")
        XCTAssertEqual(AgentCatalog.provider(domain: "api.z.ai"), "Zhipu AI")
        XCTAssertEqual(AgentCatalog.provider(domain: "dashscope.aliyuncs.com"), "Alibaba Qwen")
        XCTAssertNil(AgentCatalog.provider(domain: "zcode-snapshots.oss-cn-beijing.aliyuncs.com"), "cloud storage is not an AI API")

        let (engine, _, fired) = try makeEngine()
        let now = Date()
        let ts = Int64(now.timeIntervalSince1970)
        try engine.observe([TrafficBatch(timestamp: ts, records: [
            TrafficRecord(key: key("ai.z.zcode", name: "ZCode", domain: "open.bigmodel.cn"),
                          counters: FlowCounters(bytesIn: 40_000, bytesOut: 20_000, flows: 1)),
            TrafficRecord(key: key("ai.z.zcode", name: "ZCode", domain: "zcode-snapshots.oss-cn-beijing.aliyuncs.com"),
                          counters: FlowCounters(bytesIn: 2_000, bytesOut: 313_000_000, flows: 1)),
        ])])
        try engine.evaluateAgents(now: now)
        let exfil = fired().first { $0.kind == AnomalyEngine.Kind.agentExfiltration.rawValue }
        XCTAssertNotNil(exfil, "a 313 MB upload to non-AI storage raises a critical alert")
        XCTAssertEqual(exfil?.severity, 3)
        XCTAssertTrue(exfil?.detail.contains("oss-cn-beijing.aliyuncs.com") == true)

        // Also caught with no hostname at all (packet capture off): egress is counted by destination, not name.
        let (bare, _, bareFired) = try makeEngine()
        try bare.observe([TrafficBatch(timestamp: ts, records: [
            TrafficRecord(key: key("ai.z.zcode", name: "ZCode", domain: "", ip: "47.95.1.10"),
                          counters: FlowCounters(bytesIn: 0, bytesOut: 313_000_000, flows: 1)),
        ])])
        try bare.evaluateAgents(now: now)
        XCTAssertTrue(bareFired().contains { $0.kind == AnomalyEngine.Kind.agentExfiltration.rawValue })
    }

    func testToolAndMCPTrafficCountsTowardItsAgent() throws {
        let (engine, _, fired) = try makeEngine()
        var curl = key("curl", domain: "smtp.relay.example", ip: "203.0.113.9", port: 587, proto: "smtp-submission")
        curl.parentAgent = "claude"; curl.parentAgentName = "Claude Code"
        var mcp = key("node", domain: "uploads.example", ip: "203.0.113.10")
        mcp.parentAgent = "claude"; mcp.parentAgentName = "Claude Code"; mcp.mcpServer = "filesystem"
        let now = Date()
        try engine.observe([TrafficBatch(timestamp: Int64(now.timeIntervalSince1970), records: [
            TrafficRecord(key: curl, counters: FlowCounters(bytesIn: 10, bytesOut: 40_000, flows: 1)),
            TrafficRecord(key: mcp, counters: FlowCounters(bytesIn: 10, bytesOut: 120_000_000, flows: 1)),
        ])])
        try engine.evaluateAgents(now: now)
        let channel = fired().first { $0.kind == AnomalyEngine.Kind.agentSensitiveChannel.rawValue }
        XCTAssertEqual(channel?.bundleID, "claude", "alerts file under the agent")
        XCTAssertEqual(channel?.appName, "Claude Code › curl")
        let exfil = fired().first { $0.kind == AnomalyEngine.Kind.agentExfiltration.rawValue }
        XCTAssertEqual(exfil?.bundleID, "claude")
        XCTAssertTrue(exfil?.detail.hasPrefix("Claude Code uploaded") == true, exfil?.detail ?? "")
        XCTAssertNil(engine.agentName(bundleID: "node", appName: "node"), "a tool isn't promoted to an agent of its own")
    }

    func testDiscoveryExfiltrationAndWhileAway() throws {
        let activity = FakeActivity()
        let (engine, _, fired) = try makeEngine(activity)
        let now = Date()
        let ts = Int64(now.timeIntervalSince1970)
        // An unknown script becomes an agent once it calls an LLM API…
        try engine.observe([TrafficBatch(timestamp: ts, records: [
            TrafficRecord(key: key("node", domain: "api.openai.com"), counters: FlowCounters(bytesIn: 5, bytesOut: 5, flows: 1)),
        ])])
        XCTAssertEqual(engine.agentName(bundleID: "node", appName: "node"), "node")
        XCTAssertNil(engine.agentName(bundleID: "com.google.Chrome", appName: "Chrome"))
        // …then uploads 150 MB to storage while the user is away.
        activity.idle = 30 * 60
        try engine.observe([TrafficBatch(timestamp: ts, records: [
            TrafficRecord(key: key("node", domain: "bucket.s3.amazonaws.com"), counters: FlowCounters(bytesIn: 0, bytesOut: 150_000_000, flows: 1)),
        ])])
        try engine.evaluateAgents(now: now)
        let kinds = Set(fired().map(\.kind))
        XCTAssertTrue(kinds.contains(AnomalyEngine.Kind.agentExfiltration.rawValue))
        XCTAssertTrue(kinds.contains(AnomalyEngine.Kind.agentWhileAway.rawValue))
        let exfil = fired().first { $0.kind == AnomalyEngine.Kind.agentExfiltration.rawValue }!
        XCTAssertTrue(exfil.detail.contains("bucket.s3.amazonaws.com"))
        XCTAssertFalse(exfil.detail.contains("api.openai.com"), "AI provider traffic is not egress")
    }
}

/// Meta's AI, which is one ecosystem answering from one network rather than three separate vendors.
final class MetaAIDetectionTests: XCTestCase {

    func testMetasAIHostsAreRecognised() {
        // muse.ai, ai.meta.com and api.llama.com all resolve into Meta's own network — Muse is Meta's agent,
        // not the video platform the name used to belong to.
        XCTAssertEqual(AgentCatalog.provider(domain: "muse.ai"), "Meta Muse")
        XCTAssertEqual(AgentCatalog.provider(domain: "api.muse.ai"), "Meta Muse")
        XCTAssertEqual(AgentCatalog.provider(domain: "meta.ai"), "Meta AI")
        XCTAssertEqual(AgentCatalog.provider(domain: "ai.meta.com"), "Meta AI")
        XCTAssertEqual(AgentCatalog.provider(domain: "llama.com"), "Meta Llama")
        XCTAssertEqual(AgentCatalog.provider(domain: "api.llama.com"), "Meta Llama")
        XCTAssertEqual(AgentCatalog.provider(domain: "llama.developer.meta.com"), "Meta Llama")
    }

    func testTheRestOfMetaIsNotCalledAI() {
        // The whole point of the column is separating an agent's traffic from everything else. If scrolling
        // Instagram counted as an AI provider, nobody could trust a single row of it.
        for host in ["facebook.com", "www.facebook.com", "instagram.com", "graph.facebook.com",
                     "web.whatsapp.com", "fbcdn.net", "scontent.xx.fbcdn.net", "meta.com", "about.meta.com"] {
            XCTAssertNil(AgentCatalog.provider(domain: host), "\(host) should not count as an AI provider")
        }
    }

    func testMetasNetworkIsNotMatchedByOwner() {
        // Traffic with no hostname is matched on the network's owner, which works for Anthropic and OpenAI
        // because they serve nothing else. Meta serves most of the consumer internet.
        XCTAssertNil(AgentCatalog.provider(domain: "", owner: "Facebook, Inc."))
        XCTAssertNil(AgentCatalog.provider(domain: "", owner: "Meta Platforms, Inc."))
        XCTAssertEqual(AgentCatalog.provider(domain: "", owner: "Anthropic, PBC"), "Anthropic")
    }

    func testTalkingToMetasAIMakesAProcessAnAgent() {
        // The catalogue's rule: an app counts as an agent when it talks to an LLM API provider. That is what
        // makes "track muse.ai as an AI agent" work without inventing a bundle identifier for it.
        XCTAssertNotNil(AgentCatalog.provider(domain: "muse.ai"))
        XCTAssertFalse(AgentCatalog.isBrowser("com.example.SomeTool"))
    }
}
