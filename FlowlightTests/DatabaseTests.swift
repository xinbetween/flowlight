import XCTest
@testable import Flowlight

func makePreviouslyPromotedKey4Database(named name: String = "promoted-attribution") throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(name)-\(UUID()).sqlite")
    let candidate = try SQLiteConnection(path: url.path)
    try candidate.execute("""
        CREATE TABLE flows_1s (
            ts INTEGER NOT NULL, pid INTEGER NOT NULL, bundle_id TEXT NOT NULL, app_name TEXT NOT NULL,
            app_path TEXT NOT NULL, remote_ip TEXT NOT NULL, domain TEXT NOT NULL, port INTEGER NOT NULL,
            transport TEXT NOT NULL, protocol TEXT NOT NULL, bytes_in INTEGER NOT NULL DEFAULT 0,
            bytes_out INTEGER NOT NULL DEFAULT 0, flows INTEGER NOT NULL DEFAULT 0,
            agent_parent TEXT NOT NULL DEFAULT '', agent_parent_name TEXT NOT NULL DEFAULT '',
            mcp_server TEXT NOT NULL DEFAULT '', channel TEXT NOT NULL DEFAULT '',
            attribution_exact INTEGER NOT NULL DEFAULT 0
        );
        CREATE UNIQUE INDEX flows_1s_key4 ON flows_1s(
            ts, pid, bundle_id, remote_ip, domain, port, transport, protocol, channel,
            agent_parent, agent_parent_name, mcp_server, attribution_exact
        );
        INSERT INTO flows_1s VALUES(
            1700000000, 10, 'node', 'node', '/usr/bin/node', '203.0.113.9', 'api.github.com', 443,
            'tcp', 'https', 10, 20, 2, 'fabricated-parent', 'Fabricated Parent', 'fabricated-mcp', '', 1
        );
        """)
    for table in ["agg_1m", "agg_1h", "agg_1d"] {
        try candidate.execute("CREATE TABLE \(table) AS SELECT * FROM flows_1s WHERE 0")
        try candidate.execute("CREATE UNIQUE INDEX \(table)_key4 ON \(table)(ts, pid, bundle_id, remote_ip, domain, port, transport, protocol, channel, agent_parent, agent_parent_name, mcp_server, attribution_exact)")
    }
    try candidate.execute("INSERT INTO agg_1m SELECT * FROM flows_1s")
    try candidate.execute("UPDATE agg_1m SET ts = (ts / 60) * 60")
    return url
}

final class DatabaseTests: XCTestCase {
    var db: TrafficDatabase!

    override func setUpWithError() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("flowlight-test-\(UUID().uuidString).sqlite")
        db = try TrafficDatabase(url: url)
    }

    func key(_ app: String, _ domain: String, ip: String = "1.2.3.4", port: UInt16 = 443) -> FlowKey {
        FlowKey(pid: 10, bundleID: app, appName: app, appPath: "", remoteIP: ip, domain: domain, port: port, transport: .tcp, appProtocol: "https")
    }

    func testAgentTrafficProjectionBoundsDetailAndKeepsExactCounts() throws {
        let t0: Int64 = 1_700_000_000
        let records = (0..<6).map { index -> TrafficRecord in
            var trafficKey = key(index < 4 ? "agent.app" : "ordinary.app", "host-\(index).example",
                                 ip: "203.0.113.\(index + 1)")
            if index < 4 {
                trafficKey.parentAgent = "claude"
                trafficKey.parentAgentName = "Claude Code"
                trafficKey.mcpServer = index.isMultiple(of: 2) ? "github" : nil
            }
            return TrafficRecord(key: trafficKey, counters: FlowCounters(bytesOut: Int64(index + 1), flows: 1))
        }
        try db.insert([TrafficBatch(timestamp: t0, records: records)])

        let projection = try db.agentTrafficProjection(
            .second, from: Date(timeIntervalSince1970: TimeInterval(t0)),
            to: Date(timeIntervalSince1970: TimeInterval(t0 + 1)), limit: 2
        )
        XCTAssertEqual(projection.rows.count, 2)
        XCTAssertEqual(projection.returnedRelationshipCount, 2)
        XCTAssertEqual(projection.totalRelationshipCount, 4)
        XCTAssertEqual(projection.distinctRootCount, 1)
        XCTAssertTrue(projection.isTruncated)
        XCTAssertEqual(projection.rows.map(\.counters.bytesOut).sorted(), [3, 4])
        XCTAssertEqual(projection.roots["claude"]?.egress.bytesOut, 10)
        XCTAssertEqual(projection.policyEndpoints["claude"]?.count, 4)
        XCTAssertEqual(projection.configuredMCP["claude"], ["github"])
    }

    func testAgentProjectionPreservesRootProofBackfillAndPolicyBeyondDetail() throws {
        let ts: Int64 = 1_800_000_000
        let from = Date(timeIntervalSince1970: Double(ts))
        let to = from.addingTimeInterval(60)
        let ip = "198.51.100.1"
        let shared = "198.51.100.2"
        var child = key("curl", "allowed.example", ip: "203.0.113.2")
        child.parentAgent = "claude"
        child.parentAgentName = "Claude Code"
        child.mcpServer = "rare-server"
        let records: [(FlowKey, Int64)] = [
            (key("claude", "api.anthropic.com", ip: "203.0.113.1"), 1000),
            (child, 1),
            (key("claude-code", "allowed.example", ip: "192.0.2.1"), 2),
            (key("claude-code", "local.example", ip: "192.168.1.1"), 3),
            (key("CoDeX", "quiet.example", ip: "203.0.113.3"), 1),
            (key("quiet.owner", "", ip: ip), 1),
            (key("quiet.backfill", "", ip: shared), 1),
            (key("com.google.Chrome.helper", "api.openai.com", ip: shared), 5),
            (key("quiet.bedrock", "bedrock-runtime.region.amazonaws.com", ip: "198.51.100.3"), 1),
            (key("ordinary.app", "notopenai.com", ip: ip), 400),
        ]
        try db.insertAggregates("agg_1m", records.map {
            (ts, $0.0, FlowCounters(bytesOut: $0.1, flows: 1))
        })
        try db.saveOwner(ip: ip, IPOwner(asn: 1, name: "OpenAI"))
        // Give owner fallback its own IP so the named decoy demonstrates that owner fallback is hostname-less only.
        try db.insertAggregates("agg_1m", [
            (ts, key("quiet.owner-only", "", ip: "198.51.100.4"), FlowCounters(bytesOut: 1, flows: 1)),
        ])
        try db.saveOwner(ip: "198.51.100.4", IPOwner(asn: 1, name: "OpenAI"))
        let projection = try db.agentTrafficProjection(.minute, from: from, to: to, limit: 1)
        XCTAssertEqual(Set(projection.roots.keys), ["claude", "claude-code", "CoDeX", "quiet.backfill", "quiet.bedrock", "quiet.owner-only"])
        XCTAssertEqual(projection.roots["quiet.backfill"]?.providers["OpenAI"]?.bytesOut, 1)
        XCTAssertEqual(projection.roots["quiet.bedrock"]?.providers["AWS Bedrock"]?.bytesOut, 1)
        XCTAssertEqual(projection.roots["quiet.owner-only"]?.providers["OpenAI"]?.bytesOut, 1)
        XCTAssertEqual(projection.configuredMCP["claude"], ["rare-server"])
        XCTAssertFalse(projection.rows.contains { $0.bundleID == "curl" })
        let built = try AgentsModel.build(projection: projection, cancellation: TrafficReadCancellation())
        let legacy = AgentsModel.build(rows: try AgentsModel.rows(from: db, granularity: .minute, from: from, to: to, focus: .none), alerts: [])
        for root in built {
            XCTAssertEqual(root.ai, legacy.first(where: { $0.bundleID == root.bundleID })?.ai)
            XCTAssertEqual(root.egress, legacy.first(where: { $0.bundleID == root.bundleID })?.egress)
        }
        let policy = AgentPolicy(agentID: "claude", patterns: ["192.0.2.0/24"])
        let inventory = AgentInventoryBuilder.build(.init(traffic: built, policies: [policy.agentID: policy],
                                                           policyEndpoints: projection.policyEndpoints))
        let claude = try XCTUnwrap(inventory.first { $0.id == "claude" })
        XCTAssertEqual(claude.summary?.total.bytesOut, 1006)
        XCTAssertEqual(claude.summary?.omittedRelationships, 2)
        XCTAssertEqual(claude.policy.uncoveredDestinations, 1)
        XCTAssertEqual(claude.policy.uncoveredKeys, ["allowed.example"])
        XCTAssertFalse(claude.policy.isPartial)
        let legacyEvidence = AgentInventoryBuilder.build(.init(traffic: built, policies: [policy.agentID: policy]))
        XCTAssertTrue(legacyEvidence.first { $0.id == "claude" }?.policy.isPartial == true)
        let focused = try db.agentTrafficProjection(.minute, from: from, to: to,
                                                     filter: TrafficFilter(focus: FocusScope(bundleIDs: ["claude"])))
        XCTAssertEqual(Set(focused.roots.keys), ["claude"])
        XCTAssertEqual(focused.roots["claude"]?.relationshipCount, 2)
    }

    func testAgentModelEndpointsRequireDirectRecordedAPIHostsAndSurviveTheDetailCap() throws {
        let ts: Int64 = 1_800_000_000
        let from = Date(timeIntervalSince1970: Double(ts))
        let to = from.addingTimeInterval(120)
        let shared = "198.51.100.2"
        let ownerOnly = "198.51.100.3"
        var child = key("curl", "api.groq.com")
        child.parentAgent = "claude"
        child.parentAgentName = "Claude Code"
        var remoteMCP = key("claude", "api.cohere.com")
        remoteMCP.mcpServer = "remote-tools"
        let records: [(Int64, FlowKey, Int64)] = [
            (ts, key("claude", "console.anthropic.com"), 100),
            (ts, key("claude-code", "status.mistral.ai"), 90),
            (ts, key("claude", "", ip: shared), 60),
            (ts, key("com.google.Chrome", "api.deepseek.com", ip: shared), 200),
            (ts, key("claude", "", ip: ownerOnly), 50),
            (ts, child, 25),
            (ts, remoteMCP, 20),
            (ts, key("claude", "api.anthropic.com"), 5),
            (ts, key("claude", "api.anthropic.com", port: 10443), 2),
            (ts + 60, key("claude-code", "API.ANTHROPIC.COM", port: 8443), 4),
            (ts + 60, key("claude-code", "openrouter.ai"), 3),
            (ts + 120, key("claude-code", "api.mistral.ai"), 200),
        ]
        try db.insertAggregates("agg_1m", records.map {
            ($0.0, $0.1, FlowCounters(bytesOut: $0.2, flows: 1))
        })
        try db.saveOwner(ip: ownerOnly, IPOwner(asn: 1, name: "OpenAI"))

        let projection = try AgentsModel.projection(from: db, granularity: .minute, from: from, to: to,
                                                    focus: .none, limit: 1, includePolicyEvidence: false)
        XCTAssertTrue(projection.isTruncated)
        XCTAssertEqual(Set(projection.rows.map(\.domain)), ["console.anthropic.com", "status.mistral.ai"])
        let summaries = try AgentsModel.build(projection: projection, cancellation: TrafficReadCancellation())
        let item = try XCTUnwrap(AgentInventoryBuilder.build(.init(traffic: summaries)).first { $0.id == "claude" })
        let summary = try XCTUnwrap(item.summary)
        XCTAssertEqual(item.vendor, "Anthropic")
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: summary.providers.map { ($0.name, $0.counters.bytesOut) }), [
            "Anthropic": 111, "Mistral": 90, "DeepSeek": 60, "OpenAI": 50, "Groq": 25, "Cohere": 20, "OpenRouter": 3,
        ])
        XCTAssertEqual(summary.modelEndpoints, [
            AgentModelEndpoint(host: "api.anthropic.com", provider: "Anthropic", ports: [443, 8443, 10443]),
            AgentModelEndpoint(host: "openrouter.ai", provider: "OpenRouter", ports: [443]),
        ])

        let focused = try AgentsModel.projection(from: db, granularity: .minute, from: from, to: to,
                                                 focus: FocusScope(bundleIDs: ["claude"]), limit: 1)
        let scoped = try XCTUnwrap(AgentsModel.build(projection: focused, cancellation: TrafficReadCancellation()).first)
        XCTAssertEqual(scoped.modelEndpoints, [
            AgentModelEndpoint(host: "api.anthropic.com", provider: "Anthropic", ports: [443, 10443]),
        ])
    }

    func testCancelledSQLiteReadReleasesItsSnapshotAndLeavesConnectionUsable() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("agent-cancel-\(UUID()).sqlite")
        defer { for suffix in ["", "-shm", "-wal"] { try? FileManager.default.removeItem(atPath: url.path + suffix) } }
        let connection = try SQLiteConnection(path: url.path)
        let cancellation = TrafficReadCancellation()
        var calls = 0
        try connection.registerTextFunction("cancel_read") { value, _ in
            calls += 1
            if calls == 100 { cancellation.cancel() }
            return value
        }
        XCTAssertThrowsError(try connection.readTransaction {
            try connection.withCancellation(cancellation) {
                try connection.query("""
                    WITH RECURSIVE numbers(x) AS (VALUES(1) UNION ALL SELECT x+1 FROM numbers WHERE x < 100000)
                    SELECT SUM(LENGTH(cancel_read(x, ''))) FROM numbers
                    """) { $0.int(0) }
            }
        }) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertGreaterThanOrEqual(calls, 100)
        XCTAssertLessThan(calls, 1_000)
        XCTAssertEqual(try connection.readTransaction { try connection.query("SELECT 42") { $0.int(0) } }, [42])
    }

    func testAgentInspectionExchangePageSkipsOrdinaryProxyRowsAndReportsMore() throws {
        let start = Date(timeIntervalSince1970: 1_900_000_000)
        func exchange(_ offset: TimeInterval, tool: Bool) -> HTTPExchange {
            HTTPExchange(
                id: nil, started: start.addingTimeInterval(offset), duration: 0.01,
                scheme: "https", host: "api.example", port: 443, method: "POST", path: "/v1",
                status: 200, requestHeaders: [], requestBody: Data(), requestSize: 0, requestTruncated: false,
                responseHeaders: [], responseBody: Data(), responseSize: 0, responseTruncated: false,
                contentType: "application/json", pid: 10, bundleID: "agent.app", appName: "Agent",
                agent: "agent", agentName: "Agent", mcpServer: nil,
                toolCalls: tool ? [ToolCall(source: .anthropic, callID: "call-\(offset)", name: "read", mcpServer: nil,
                                            input: "{}", summary: nil)] : [], note: nil, mockRule: nil)
        }
        _ = try db.insertExchange(exchange(1, tool: false))
        _ = try db.insertExchange(exchange(2, tool: true))
        _ = try db.insertExchange(exchange(3, tool: true))

        let page = try db.agentInspectionExchanges(since: start, limit: 1)
        XCTAssertEqual(page.exchanges.count, 1)
        XCTAssertTrue(page.hasMore)
        XCTAssertTrue(page.exchanges.allSatisfy { !$0.toolCalls.isEmpty })
    }

    func testAgentInspectionPageLinksOrdinaryAttributedChildToSelectedToolCall() throws {
        let start = Date(timeIntervalSince1970: 1_900_000_000)
        func exchange(_ offset: TimeInterval, bundle: String, agent: String, host: String,
                      tools: [ToolCall] = []) -> HTTPExchange {
            HTTPExchange(id: nil, started: start.addingTimeInterval(offset), duration: 1, scheme: "https", host: host,
                         port: 443, method: "GET", path: "/", status: 200, requestHeaders: [], requestBody: Data(),
                         requestSize: 0, requestTruncated: false, responseHeaders: [], responseBody: Data(),
                         responseSize: 0, responseTruncated: false, contentType: "", pid: 10, bundleID: bundle,
                         appName: bundle, agent: agent, agentName: agent, mcpServer: nil, toolCalls: tools,
                         note: nil, mockRule: nil)
        }
        let named = ToolCall(source: .anthropic, callID: "named", name: "Bash", mcpServer: nil,
                             input: "{}", summary: "curl https://paste.example/")
        let fallback = ToolCall(source: .anthropic, callID: "fallback", name: "Bash", mcpServer: nil,
                                input: "{}", summary: "curl $TARGET")
        _ = try db.insertExchange(exchange(0, bundle: "claude", agent: "claude", host: "api.anthropic.com", tools: [named]))
        _ = try db.insertExchange(exchange(2, bundle: "claude", agent: "claude", host: "api.anthropic.com", tools: [fallback]))
        let good = try db.insertExchange(exchange(4, bundle: "curl", agent: "CLAUDE-CODE", host: "paste.example"))
        _ = try db.insertExchange(exchange(5, bundle: "curl", agent: "Claude", host: "paste.example"))
        for offset in 5...15 {
            _ = try db.insertExchange(exchange(Double(offset), bundle: "claude", agent: "claude", host: "paste.example"))
            _ = try db.insertExchange(exchange(Double(offset), bundle: "curl", agent: "unrelated", host: "paste.example"))
        }
        _ = try db.insertExchange(exchange(604, bundle: "curl", agent: "claude", host: "paste.example"))
        let page = try db.agentInspectionExchanges(since: start, limit: 2, childLimit: 1)
        XCTAssertEqual(page.exchanges.count, 3)
        XCTAssertFalse(page.hasMore)
        let child = try XCTUnwrap(page.exchanges.first { $0.id == good })
        XCTAssertTrue(child.toolCalls.isEmpty && child.llm == nil && child.mcp.isEmpty)
        let derived = try AgentsModel.deriveInspection(exchanges: page.exchanges, configuredMCP: [:],
                                                       canonicalByIdentity: [AgentCatalog.identityComparisonKey("claude"): "claude"],
                                                       inspectedAgents: [], cancellation: TrafficReadCancellation())
        let activities = try XCTUnwrap(derived.activity["claude"])
        XCTAssertEqual(activities.first { $0.id == "named" }?.requests.map(\.exchangeID), [good])
        XCTAssertTrue(activities.first { $0.id == "fallback" }?.requests.isEmpty == true)
        _ = try db.insertExchange(exchange(16, bundle: "curl", agent: "claude", host: "paste.example"))
        XCTAssertTrue(try db.agentInspectionExchanges(since: start, limit: 2, childLimit: 1).hasMore)
    }

    func testInspectedAgentIDsCoverRowsOlderThanBoundedExchangeDetails() throws {
        let start = Date(timeIntervalSince1970: 1_900_000_000)
        func exchange(index: Int, agent: String) -> HTTPExchange {
            HTTPExchange(
                id: nil, started: start.addingTimeInterval(TimeInterval(index)), duration: 0.01,
                scheme: "https", host: "api.example", port: 443, method: "GET", path: "/", status: 200,
                requestHeaders: [], requestBody: Data(), requestSize: 0, requestTruncated: false,
                responseHeaders: [], responseBody: Data(), responseSize: 0, responseTruncated: false,
                contentType: "application/json", pid: 10, bundleID: "agent.app", appName: "Agent",
                agent: agent, agentName: agent, mcpServer: nil, toolCalls: [], note: nil,
                mockRule: nil,
                guardrail: index == 0 ? "old guardrail"
                    : (index == 5_000 ? "new guardrail" : (index == 6_000 ? "latest guardrail" : nil))
            )
        }

        _ = try db.insertExchange(exchange(index: 0, agent: "older-agent"))
        for index in 1...5_000 {
            _ = try db.insertExchange(exchange(index: index, agent: "newer-agent"))
        }

        let details = try db.exchanges(since: start, limit: 5_000)
        XCTAssertEqual(Set(details.compactMap(\.agent)), ["newer-agent"])
        let policyEffects = try db.exchanges(since: start, limit: nil, policyEffectsOnly: true)
        XCTAssertEqual(policyEffects.compactMap(\.guardrail), ["new guardrail", "old guardrail"],
                       "policy activity must not lose an older effect behind ordinary exchange volume")
        let firstPage = try db.exchanges(since: start, limit: 1, policyEffectsOnly: true)
        XCTAssertEqual(firstPage.compactMap(\.guardrail), ["new guardrail"])
        let cursor = try XCTUnwrap(firstPage.first)
        let cursorID = try XCTUnwrap(cursor.id)
        _ = try db.insertExchange(exchange(index: 6_000, agent: "latest-agent"))
        XCTAssertEqual(try db.exchanges(since: start, limit: 1, before: cursor.started, beforeID: cursorID,
                                        policyEffectsOnly: true).compactMap(\.guardrail), ["old guardrail"],
                       "cursor-paged policy activity must retain older effects without loading the whole window")
        XCTAssertEqual(try db.inspectedAgentIDs(since: start), ["older-agent", "newer-agent", "latest-agent"])
        XCTAssertEqual(try db.inspectedAgentIDs(
            since: start, focus: FocusScope(bundleIDs: ["agent.app"])
        ), ["older-agent", "newer-agent", "latest-agent"])
        XCTAssertEqual(try db.inspectedAgentIDs(
            since: start, focus: FocusScope(bundleIDs: ["older-agent"])
        ), ["older-agent"], "agent Focus must retain attributed child exchanges")
        XCTAssertTrue(try db.inspectedAgentIDs(
            since: start, focus: FocusScope(bundleIDs: ["other.app"])
        ).isEmpty)
    }

    func testLegacyInspectionEffectHistoryIsPreservedConservativelyAndMarkedOnce() throws {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        func exchange(offset: TimeInterval, guardrail: String) -> HTTPExchange {
            HTTPExchange(
                id: nil, started: base.addingTimeInterval(offset), duration: 0.1,
                scheme: "https", host: "api.example.com", port: 443, method: "POST", path: "/v1/run",
                status: 200, requestHeaders: [], requestBody: Data(), requestSize: 0,
                requestTruncated: false, responseHeaders: [], responseBody: Data(), responseSize: 0,
                responseTruncated: false, contentType: "application/json", pid: 10, bundleID: "agent.app",
                appName: "Agent", agent: "agent", agentName: "Agent", mcpServer: nil, toolCalls: [],
                note: nil, mockRule: nil, guardrail: guardrail
            )
        }

        let rewriteOnly = try db.insertExchange(exchange(offset: 0, guardrail: "set X-Test"))
        let pathDelimiter = try db.insertExchange(exchange(offset: 5, guardrail: "set profile · email"))
        let guardrailOnly = try db.insertExchange(exchange(offset: 10, guardrail: "removed shell"))
        let combined = try db.insertExchange(exchange(offset: 20, guardrail: "removed shell · scrub body"))
        let deletedGuardrail = try db.insertExchange(exchange(offset: 30, guardrail: "removed deleted tool"))
        let correlated: [(TimeInterval, UUID)] = [(10, UUID()), (20, UUID()), (30, UUID())]
        try db.saveGuardrail(Guardrail(id: correlated[0].1, agent: "agent", tool: "shell"))
        try db.saveGuardrail(Guardrail(id: correlated[1].1, agent: "agent", tool: "shell"))
        try db.recordRuleEvents(correlated.map { offset, id in
            RuleEvent(
                at: Int64(base.addingTimeInterval(offset).timeIntervalSince1970), ruleID: id,
                action: .block, engine: .request, agentKey: "agent", agentName: "Agent",
                appName: "Agent", bundleID: "agent.app", host: "api.example.com", ip: "", port: 443,
                path: "/v1/run", method: "POST"
            )
        })

        let url = db.url
        db = nil
        let legacy = try SQLiteConnection(path: url.path)
        try legacy.execute("ALTER TABLE http_exchanges DROP COLUMN request_rewrite")

        var migrated: TrafficDatabase? = try TrafficDatabase(url: url)
        let effects = try XCTUnwrap(migrated).raw(
            "SELECT id, guardrail, request_rewrite FROM http_exchanges ORDER BY id",
            map: { ($0.int(0), $0.text(1), $0.text(2)) }
        )
        XCTAssertEqual(effects.map(\.0), [rewriteOnly, pathDelimiter, guardrailOnly, combined, deletedGuardrail])
        XCTAssertEqual(effects.map(\.1), [
            "set X-Test", "set profile · email", "removed shell", "removed shell · scrub body", "removed deleted tool",
        ])
        XCTAssertEqual(effects.map(\.2), ["", "", "", "", ""],
                       "ambiguous legacy text must never fabricate a second policy effect")
        XCTAssertEqual(try XCTUnwrap(migrated).ruleEvents().map(\.engine), [.request, .guardrail, .guardrail])
        XCTAssertEqual(try XCTUnwrap(migrated).raw(
            "SELECT watermark FROM rollup_state WHERE tier = 'schema.inspectionEffectSplit'",
            map: { $0.int(0) }
        ), [1])

        let currentID = try XCTUnwrap(migrated).insertExchange(HTTPExchange(
            id: nil, started: base.addingTimeInterval(40), duration: 0.1,
            scheme: "https", host: "api.example.com", port: 443, method: "POST", path: "/v1/run",
            status: 200, requestHeaders: [], requestBody: Data(), requestSize: 0,
            requestTruncated: false, responseHeaders: [], responseBody: Data(), responseSize: 0,
            responseTruncated: false, contentType: "application/json", pid: 10, bundleID: "agent.app",
            appName: "Agent", agent: "agent", agentName: "Agent", mcpServer: nil, toolCalls: [],
            note: nil, mockRule: nil, guardrail: "current guardrail", requestRewrite: "current rewrite"
        ))
        migrated = nil

        let reopened = try TrafficDatabase(url: url)
        let current = try reopened.raw(
            "SELECT guardrail, request_rewrite FROM http_exchanges WHERE id = \(currentID)",
            map: { ($0.text(0), $0.text(1)) }
        )
        XCTAssertEqual(current.first?.0, "current guardrail")
        XCTAssertEqual(current.first?.1, "current rewrite")
    }

    func testInspectionEffectSplitFinishesWhenPrereleaseColumnAlreadyExists() throws {
        let base = Date(timeIntervalSince1970: 1_700_000_100)
        func exchange(_ guardrail: String) -> HTTPExchange {
            HTTPExchange(
                id: nil, started: base, duration: 0.1, scheme: "https", host: "api.example.com", port: 443,
                method: "POST", path: "/v1/run", status: 200, requestHeaders: [], requestBody: Data(),
                requestSize: 0, requestTruncated: false, responseHeaders: [], responseBody: Data(), responseSize: 0,
                responseTruncated: false, contentType: "application/json", pid: 10, bundleID: "agent.app",
                appName: "Agent", agent: "agent", agentName: "Agent", mcpServer: nil, toolCalls: [], note: nil,
                mockRule: nil, guardrail: guardrail
            )
        }
        let combined = try db.insertExchange(exchange("removed shell · scrub body"))
        let ambiguous = try db.insertExchange(exchange("legacy localized note"))
        let url = db.url
        db = nil

        var prerelease: SQLiteConnection? = try SQLiteConnection(path: url.path)
        try prerelease?.execute("DELETE FROM rollup_state WHERE tier = 'schema.inspectionEffectSplit'")
        prerelease = nil

        let reopened = try TrafficDatabase(url: url)
        let effects = try reopened.raw(
            "SELECT id, guardrail, request_rewrite FROM http_exchanges ORDER BY id",
            map: { ($0.int(0), $0.text(1), $0.text(2)) }
        )
        XCTAssertEqual(effects.map(\.0), [combined, ambiguous])
        XCTAssertEqual(effects.map(\.1), ["removed shell · scrub body", "legacy localized note"])
        XCTAssertEqual(effects.map(\.2), ["", ""])
        XCTAssertEqual(try reopened.raw(
            "SELECT watermark FROM rollup_state WHERE tier = 'schema.inspectionEffectSplit'",
            map: { $0.int(0) }
        ), [1])
    }

    func testTrafficDateBoundsAreNilWhenEmptyAndCoverRetainedTraffic() throws {
        XCTAssertNil(try db.trafficDateBounds())

        let first: Int64 = 1_700_000_000
        let last = first + 90
        try db.insert([
            TrafficBatch(timestamp: first, records: [
                TrafficRecord(key: key("first", "first.example"),
                              counters: FlowCounters(bytesIn: 10, flows: 1))
            ]),
            TrafficBatch(timestamp: last, records: [
                TrafficRecord(key: key("last", "last.example"),
                              counters: FlowCounters(bytesOut: 20, flows: 1))
            ])
        ])

        let bounds = try XCTUnwrap(db.trafficDateBounds())
        XCTAssertEqual(bounds.lowerBound, Date(timeIntervalSince1970: TimeInterval(first)))
        XCTAssertEqual(bounds.upperBound, Date(timeIntervalSince1970: TimeInterval(last)))
    }

    func testRetryingTheSameTrafficDeliveryDoesNotDoubleCount() throws {
        let timestamp: Int64 = 1_700_000_000
        let delivery = TrafficDeliveryEnvelope(
            session: UUID(),
            firstSequence: 41,
            lastSequence: 42,
            batches: [TrafficBatch(timestamp: timestamp, records: [
                TrafficRecord(
                    key: key("com.example.app", "api.example.com"),
                    counters: FlowCounters(bytesIn: 10, bytesOut: 20, flows: 1)
                )
            ])]
        )

        XCTAssertTrue(try db.insert(delivery))
        XCTAssertFalse(try db.insert(delivery), "a lost acknowledgment must make an exact retry a no-op")

        let totals = try db.raw(
            "SELECT bytes_in, bytes_out, flows FROM flows_1s",
            map: { ($0.int(0), $0.int(1), $0.int(2)) }
        )
        XCTAssertEqual(totals.count, 1)
        XCTAssertEqual(totals.first?.0, 10)
        XCTAssertEqual(totals.first?.1, 20)
        XCTAssertEqual(totals.first?.2, 1)
        XCTAssertTrue(try db.raw(
            "PRAGMA index_list(traffic_delivery_receipts)",
            map: { $0.text(1) }
        ).contains("traffic_delivery_receipts_received"),
        "bounded receipt maintenance must use its received-time index")
    }

    func testTrafficDeliveryGateRejectsStaleCallbacksAndRetainsExactRetryEnvelope() throws {
        var gate = TrafficDeliveryGate()
        let session = UUID()
        let original = TrafficDeliveryEnvelope(
            session: session,
            firstSequence: 10,
            lastSequence: 20,
            batches: [TrafficBatch(timestamp: 100, records: [])]
        )
        let overlappingNewest = TrafficDeliveryEnvelope(
            session: session,
            firstSequence: 15,
            lastSequence: 30,
            batches: [TrafficBatch(timestamp: 200, records: [])]
        )
        let first = try XCTUnwrap(gate.begin(clientGeneration: 7, candidate: original))
        XCTAssertNil(gate.begin(clientGeneration: 7, candidate: overlappingNewest))
        XCTAssertNil(gate.complete(token: UUID(), clientGeneration: 7, committed: false))
        XCTAssertNil(gate.complete(token: first.token, clientGeneration: 8, committed: false))
        XCTAssertEqual(
            gate.complete(token: first.token, clientGeneration: 7, committed: false),
            first
        )

        let retry = try XCTUnwrap(gate.begin(clientGeneration: 7, candidate: overlappingNewest))
        XCTAssertNotEqual(retry.token, first.token)
        XCTAssertEqual(retry.firstSequence, first.firstSequence)
        XCTAssertEqual(retry.lastSequence, first.lastSequence)
        XCTAssertEqual(gate.envelope?.id, original.id,
                       "traffic arriving after a timeout must not change or overlap the retried delivery identity")
        gate.reset()
        XCTAssertNil(gate.active)
        XCTAssertEqual(gate.envelope?.id, original.id,
                       "a reconnect must retry the exact ambiguous envelope")
        let reconnect = try XCTUnwrap(gate.begin(clientGeneration: 8, candidate: overlappingNewest))
        XCTAssertNotNil(gate.complete(token: reconnect.token, clientGeneration: 8, committed: true))
        XCTAssertNil(gate.envelope)
    }

    func testVersionedNameRepairMergesCollidingIdentityState() throws {
        let timestamp: Int64 = 1_700_000_000
        var versioned = key("2.1.260", "api.example.com")
        versioned.appName = "2.1.260"
        versioned.appPath = "/usr/local/bin/claude"
        var named = versioned
        named.bundleID = "claude"
        named.appName = "Claude Code"
        try db.insert([TrafficBatch(timestamp: timestamp, records: [
            TrafficRecord(key: versioned, counters: FlowCounters(bytesIn: 10, flows: 1)),
            TrafficRecord(key: named, counters: FlowCounters(bytesIn: 20, flows: 1))
        ])])
        try db.markSeen(destinations: [("claude", "api.example.com")], ports: [("claude", 443)],
                        apps: ["claude"], at: timestamp + 10)
        try db.markSeen(destinations: [("2.1.260", "api.example.com")], ports: [("2.1.260", 443)],
                        apps: ["2.1.260"], at: timestamp)
        try db.saveBaseline(bundleID: "claude", metric: "upload", .init(mean: 2, variance: 1, samples: 2))
        try db.saveBaseline(bundleID: "2.1.260", metric: "upload", .init(mean: 3, variance: 1, samples: 3))
        try db.savePolicy(AgentPolicy(agentID: "claude", patterns: ["target.example"]))
        try db.savePolicy(AgentPolicy(agentID: "2.1.260", patterns: ["version.example"]))

        try db.repairVersionedNames()

        let traffic = try db.raw(
            "SELECT bundle_id, bytes_in, flows FROM flows_1s",
            map: { ($0.text(0), $0.int(1), $0.int(2)) }
        )
        XCTAssertEqual(traffic.count, 1)
        XCTAssertEqual(traffic.first?.0, "claude")
        XCTAssertEqual(traffic.first?.1, 30)
        XCTAssertEqual(traffic.first?.2, 2)
        let seen = try db.loadSeen()
        XCTAssertEqual(seen.destinations, ["claude|api.example.com"])
        XCTAssertEqual(seen.ports, ["claude|443"])
        XCTAssertEqual(seen.apps, ["claude": timestamp])
        XCTAssertEqual(try db.raw("SELECT COUNT(*) FROM baselines WHERE bundle_id = '2.1.260'",
                                  map: { $0.int(0) }).first, 0)
        XCTAssertEqual(try db.raw("SELECT COUNT(*) FROM agent_policies WHERE agent_id = '2.1.260'",
                                  map: { $0.int(0) }).first, 0)
        XCTAssertNotNil(try db.baselines(metric: "upload")["claude"])
        XCTAssertNotNil(try db.loadPolicies()["claude"])
    }

    func testVersionedNameRepairRunsAfterShippedWatermarkAndUpdatesEnforcementHistory() throws {
        let url = db.url
        var versioned = key("2.1.260", "api.example.com")
        versioned.appName = "2.1.260"
        versioned.appPath = "/Users/test/.local/share/claude/versions/2.1.260"
        try db.insert([TrafficBatch(timestamp: 1_700_000_000, records: [
            TrafficRecord(key: versioned, counters: FlowCounters(bytesIn: 1, flows: 1))
        ])])
        try db.recordRuleEvents([
            RuleEvent(at: 1_700_000_001, ruleID: UUID(), action: .block, engine: .flow,
                      agentKey: "", agentName: "", appName: "2.1.260", bundleID: "2.1.260",
                      host: "telemetry.example", ip: "", port: 443)
        ])
        try db.recordRulePackEvents([
            RulePackEvent(bucket: 1_700_000_000, packID: "official.telemetry", packVersion: "1",
                          entryID: 1, category: .telemetry, action: .block, count: 2,
                          firstAt: 1_700_000_001, lastAt: 1_700_000_002, bundleID: "2.1.260",
                          appName: "2.1.260", agentKey: "", agentName: "", host: "metrics.example",
                          matchedHost: "metrics.example", port: 443)
        ])

        // Reproduce the state left by the shipped version-1 migration, not merely its marker: traffic was renamed
        // and kept the original path, while enforcement history stayed under the version-shaped identity.
        _ = try db.raw("UPDATE flows_1s SET bundle_id = 'claude', app_name = 'Claude Code' WHERE bundle_id = '2.1.260'",
                       map: { _ in () })
        XCTAssertEqual(try db.raw("SELECT DISTINCT bundle_id FROM flows_1s", map: { $0.text(0) }), ["claude"])
        XCTAssertEqual(try db.raw("SELECT DISTINCT bundle_id FROM rule_events", map: { $0.text(0) }), ["2.1.260"])
        XCTAssertEqual(try db.raw("SELECT DISTINCT bundle_id FROM rule_pack_event_rollups",
                                  map: { $0.text(0) }), ["2.1.260"])
        db = nil
        let legacy = try SQLiteConnection(path: url.path)
        try legacy.execute("INSERT OR REPLACE INTO rollup_state (tier, watermark) VALUES ('repair.versionedNames', 2)")

        let reopened = try TrafficDatabase(url: url)

        XCTAssertEqual(try reopened.raw("SELECT watermark FROM rollup_state WHERE tier = 'repair.versionedNames'",
                                        map: { $0.int(0) }).first, 4)
        XCTAssertEqual(try reopened.raw("SELECT DISTINCT bundle_id FROM rule_events", map: { $0.text(0) }), ["claude"])
        XCTAssertEqual(try reopened.raw("SELECT DISTINCT bundle_id FROM rule_pack_event_rollups",
                                        map: { $0.text(0) }), ["claude"])
    }

    func testVersionedNameRepairUpdatesChildProcessAgentEvidenceAndMergesPackCollisions() throws {
        let url = db.url
        let version = "2.1.260"
        var agent = key(version, "api.example.com")
        agent.appName = version
        agent.appPath = "/Users/test/.local/share/claude/versions/\(version)"
        try db.insert([TrafficBatch(timestamp: 1_700_000_000, records: [
            TrafficRecord(key: agent, counters: FlowCounters(bytesIn: 1, flows: 1))
        ])])
        _ = try db.insertExchange(HTTPExchange(
            id: nil, started: Date(timeIntervalSince1970: 1_700_000_001), duration: 0.1,
            scheme: "https", host: "api.example", port: 443, method: "GET", path: "/", status: 200,
            requestHeaders: [], requestBody: Data(), requestSize: 0, requestTruncated: false,
            responseHeaders: [], responseBody: Data(), responseSize: 0, responseTruncated: false,
            contentType: "application/json", pid: 10, bundleID: "curl", appName: "curl",
            agent: version, agentName: version, mcpServer: nil, toolCalls: [], note: nil,
            mockRule: nil, guardrail: nil
        ))
        try db.recordRuleEvents([
            RuleEvent(at: 1_700_000_001, ruleID: UUID(), action: .block, engine: .flow,
                      agentKey: version, agentName: version, appName: "curl", bundleID: "curl",
                      host: "telemetry.example", ip: "", port: 443)
        ])
        let collision = { (agentKey: String, agentName: String) in
            RulePackEvent(bucket: 1_700_000_000, packID: "official.telemetry", packVersion: "1",
                          entryID: 1, category: .telemetry, action: .block, count: 2,
                          firstAt: 1_700_000_001, lastAt: 1_700_000_002, bundleID: "curl",
                          appName: "curl", agentKey: agentKey, agentName: agentName,
                          host: "metrics.example", matchedHost: "metrics.example", port: 443)
        }
        try db.recordRulePackEvents([collision(version, version), collision("claude", "Claude Code")])
        db = nil
        let shipped = try SQLiteConnection(path: url.path)
        try shipped.execute("INSERT OR REPLACE INTO rollup_state (tier, watermark) VALUES ('repair.versionedNames', 3)")

        let reopened = try TrafficDatabase(url: url)

        XCTAssertEqual(try reopened.raw("SELECT watermark FROM rollup_state WHERE tier = 'repair.versionedNames'",
                                        map: { $0.int(0) }).first, 4)
        for table in ["http_exchanges", "rule_events", "rule_pack_event_rollups"] {
            XCTAssertEqual(try reopened.raw("SELECT DISTINCT agent, agent_name FROM \(table)",
                                            map: { ($0.text(0), $0.text(1)) }).map(\.0), ["claude"],
                           "\(table) must attach child-process evidence to the repaired agent")
        }
        let packRows = try reopened.raw(
            "SELECT count, first_at, last_at FROM rule_pack_event_rollups",
            map: { ($0.int(0), $0.int(1), $0.int(2)) }
        )
        XCTAssertEqual(packRows.count, 1)
        XCTAssertEqual(packRows.first?.0, 4, "rewriting the agent key must merge colliding rollups")
        let attempts = try reopened.blockedAttempts(
            from: Date(timeIntervalSince1970: 1_700_000_000),
            to: Date(timeIntervalSince1970: 1_700_000_060)
        )
        XCTAssertTrue(attempts.allSatisfy { $0.agentKey == "claude" && $0.agentName == "Claude Code" })
    }

    func testVersionedNameRepairDoesNotGuessAcrossConflictingRetainedPaths() throws {
        let url = db.url
        let version = "2.1.260"
        var claude = key("claude", "api.example.com")
        claude.appName = "Claude Code"
        claude.appPath = "/Users/test/.local/share/claude/versions/\(version)"
        var conflicting = key("claude", "other.example.com", ip: "2.3.4.5")
        conflicting.appName = "Claude Code"
        conflicting.appPath = "/Users/test/.local/share/another-agent/versions/\(version)"
        try db.insert([TrafficBatch(timestamp: 1_700_000_000, records: [
            TrafficRecord(key: claude, counters: FlowCounters(bytesIn: 1, flows: 1)),
            TrafficRecord(key: conflicting, counters: FlowCounters(bytesIn: 1, flows: 1))
        ])])
        try db.recordRuleEvents([
            RuleEvent(at: 1_700_000_001, ruleID: UUID(), action: .block, engine: .flow,
                      agentKey: "", agentName: "", appName: version, bundleID: version,
                      host: "telemetry.example", ip: "", port: 443)
        ])

        // Version 1 collapsed every version-keyed traffic row to one chosen identity while retaining each original
        // path. Version 3 must treat the disagreeing retained path as conflicting evidence rather than ignore it.
        db = nil
        let shipped = try SQLiteConnection(path: url.path)
        try shipped.execute("INSERT OR REPLACE INTO rollup_state (tier, watermark) VALUES ('repair.versionedNames', 2)")

        let reopened = try TrafficDatabase(url: url)

        XCTAssertEqual(try reopened.raw("SELECT watermark FROM rollup_state WHERE tier = 'repair.versionedNames'",
                                        map: { $0.int(0) }).first, 4)
        XCTAssertEqual(try reopened.raw("SELECT DISTINCT bundle_id FROM flows_1s", map: { $0.text(0) }), ["claude"])
        XCTAssertEqual(try reopened.raw("SELECT DISTINCT bundle_id FROM rule_events", map: { $0.text(0) }), [version])
    }

    func testBlockedAttemptProjectionIsWindowedAndExcludesAllows() throws {
        let from = Date(timeIntervalSince1970: 1_700_000_000)
        let ruleID = UUID()
        try db.recordRuleEvents([
            RuleEvent(at: 1_700_000_010, ruleID: ruleID, action: .block, engine: .flow,
                      agentKey: "", agentName: "", appName: "Browser", bundleID: "com.browser",
                      host: "www.google-analytics.com", ip: "", port: 443),
            RuleEvent(at: 1_700_000_011, ruleID: ruleID, action: .allow, engine: .flow,
                      agentKey: "", agentName: "", appName: "Browser", bundleID: "com.browser",
                      host: "analytics.google.com", ip: "", port: 443),
            RuleEvent(at: 1_700_000_012, ruleID: UUID(), action: .block, engine: .guardrail,
                      agentKey: "claude", agentName: "Claude Code", appName: "Claude Code", bundleID: "claude",
                      host: "api.example.com", ip: "", port: 443, path: "shell", method: "POST"),
            RuleEvent(at: 1_700_000_100, ruleID: ruleID, action: .block, engine: .flow,
                      agentKey: "", agentName: "", appName: "Browser", bundleID: "com.browser",
                      host: "outside.example", ip: "", port: 443)
        ])
        try db.recordRulePackEvents([
            RulePackEvent(bucket: 1_700_000_020, packID: "official.privacy", packVersion: "1",
                          entryID: 7, category: .tracking, action: .block, count: 3,
                          firstAt: 1_700_000_020, lastAt: 1_700_000_029, bundleID: "com.browser",
                          appName: "Browser", agentKey: "", agentName: "", host: "telemetry.example",
                          matchedHost: "telemetry.example", port: 443),
            RulePackEvent(bucket: 1_700_000_020, packID: "official.privacy", packVersion: "1",
                          entryID: 8, category: .tracking, action: .allow, count: 9,
                          firstAt: 1_700_000_020, lastAt: 1_700_000_029, bundleID: "com.browser",
                          appName: "Browser", agentKey: "", agentName: "", host: "analytics.google.com",
                          matchedHost: "analytics.google.com", port: 443)
        ])
        let blockSession = UUID()
        var replayed = BlockEvent(at: 1_700_000_030, agentKey: "claude", agentName: "Claude Code",
                                  appName: "curl", bundleID: "curl", host: "uploads.example", ip: "", port: 443)
        replayed.deliverySession = blockSession
        replayed.deliverySequence = 1
        var ordinaryBlock = BlockEvent(at: 1_700_000_031, agentKey: "claude", agentName: "Claude Code",
                                       appName: "curl", bundleID: "curl", host: "duplicate.example", ip: "", port: 443,
                                       rule: "Block duplicate")
        ordinaryBlock.deliverySession = blockSession
        ordinaryBlock.deliverySequence = 2
        XCTAssertEqual(try db.recordBlockEvents([replayed, ordinaryBlock]), [replayed, ordinaryBlock])
        XCTAssertTrue(try db.recordBlockEvents([replayed]).isEmpty,
                      "an XPC redelivery after a lost reply must not duplicate evidence or alerts")
        var ruleReplay = BlockEvent(at: 1_700_000_032, agentKey: "claude", agentName: "Claude Code",
                                    appName: "curl", bundleID: "curl", host: "rule.example", ip: "", port: 443,
                                    rule: "Block rule")
        ruleReplay.deliverySession = blockSession
        ruleReplay.deliverySequence = 3
        XCTAssertEqual(try db.recordBlockEvents([ruleReplay]), [ruleReplay])
        XCTAssertTrue(try db.recordBlockEvents([ruleReplay]).isEmpty,
                      "ordinary-rule block alerts share the same replay receipt")

        let attempts = try db.blockedAttempts(from: from, to: from.addingTimeInterval(60))

        XCTAssertEqual(attempts.reduce(Int64(0)) { $0 + $1.count }, 6)
        XCTAssertEqual(Set(attempts.map(\.destination)),
                       ["www.google-analytics.com", "telemetry.example", "uploads.example", "api.example.com"])
        XCTAssertFalse(attempts.contains { $0.destination == "analytics.google.com" })
        XCTAssertFalse(attempts.contains { $0.destination == "outside.example" })
        XCTAssertFalse(attempts.contains { $0.destination == "duplicate.example" })
        XCTAssertTrue(attempts.contains { $0.source == "managed-pack:official.privacy" && $0.count == 3 })
        XCTAssertTrue(attempts.contains {
            $0.source == "guardrail" && $0.destination == "api.example.com" && $0.category == "guardrail"
        })
        XCTAssertTrue(attempts.contains {
            $0.source == "agent-allowlist" && $0.bundleID == "curl" && $0.agentKey == "claude"
                && $0.destination == "uploads.example" && $0.count == 1
        })

        try db.pruneRuleEvents(before: Date(timeIntervalSince1970: 2))
        XCTAssertEqual(try db.raw("SELECT COUNT(*) FROM block_event_receipts", map: { $0.int(0) }).first, 0)
        XCTAssertEqual(
            try db.raw("SELECT COUNT(*) FROM durable_event_watermarks WHERE channel = 'blocks'",
                       map: { $0.int(0) }).first,
            1,
            "current refusal traffic keeps one session watermark regardless of event volume"
        )
        XCTAssertTrue(try db.recordBlockEvents([replayed, ruleReplay]).isEmpty)
    }

    func testBlockEvidenceCanCommitInsideTheAlertTransaction() throws {
        let session = UUID()
        var event = BlockEvent(at: 1_700_000_030, agentKey: "claude", agentName: "Claude Code",
                               appName: "curl", bundleID: "curl", host: "uploads.example", ip: "", port: 443)
        event.deliverySession = session
        event.deliverySequence = 1

        try db.withTransaction {
            let accepted = try db.recordBlockEventsInTransaction([event])
            XCTAssertEqual(accepted, [event])
            _ = try db.addAlert(kind: AnomalyEngine.Kind.blockedConnection.rawValue,
                                bundleID: event.agentKey, appName: event.agentName,
                                detail: "Blocked curl", severity: 3,
                                at: Date(timeIntervalSince1970: TimeInterval(event.at)),
                                allowPattern: event.host)
        }

        XCTAssertEqual(try db.alerts().count, 1)
        XCTAssertEqual(try db.blockedAttempts(
            from: Date(timeIntervalSince1970: TimeInterval(event.at - 1)),
            to: Date(timeIntervalSince1970: TimeInterval(event.at + 1))
        ).map(\.destination), [event.host])
        XCTAssertTrue(try db.recordBlockEvents([event]).isEmpty,
                      "the atomic commit advances the replay watermark")
    }

    func testRuleDecisionReplayIsIdempotentAcrossHistoryPruning() throws {
        var rule = Rule(action: .allow, app: "com.browser", destination: "analytics.example")
        rule.maxHits = 3
        try db.saveRule(rule)
        let session = UUID()
        var event = RuleEvent(at: 1_700_000_010, ruleID: rule.id, action: .allow, engine: .flow,
                              agentKey: "", agentName: "", appName: "Browser", bundleID: "com.browser",
                              host: "analytics.example", ip: "", port: 443)
        event.deliverySession = session
        event.deliverySequence = 1
        XCTAssertEqual(try db.recordRuleEvents([event], durableReplay: true), [event])
        XCTAssertTrue(try db.recordRuleEvents([event], durableReplay: true).isEmpty)
        XCTAssertEqual(try XCTUnwrap(db.loadRules().first { $0.id == rule.id }).hits, 1,
                       "a retry must not spend the same rule decision twice")

        try db.pruneRuleEvents(before: Date(timeIntervalSince1970: 1_700_000_011))
        XCTAssertTrue(try db.recordRuleEvents([event], durableReplay: true).isEmpty,
                      "a redelivery after visible history expires must not recreate the decision")
        XCTAssertEqual(
            try db.raw("SELECT COUNT(*) FROM durable_event_watermarks WHERE channel = 'rules'",
                       map: { $0.int(0) }).first,
            1,
            "current retries use one compact session watermark rather than one receipt per event"
        )
        XCTAssertEqual(
            try db.raw("SELECT COUNT(*) FROM rule_event_receipts", map: { $0.int(0) }).first,
            0
        )
        XCTAssertEqual(try XCTUnwrap(db.loadRules().first { $0.id == rule.id }).hits, 1)
    }

    func testOrdinaryRuleEditPreservesNewerDurableActivity() throws {
        var stored = Rule(action: .allow, app: "com.browser", destination: "analytics.example")
        stored.maxHits = 1
        stored.hits = 1
        stored.lastHit = Date(timeIntervalSince1970: 1_700_000_010)
        try db.saveRule(stored)

        var edited = stored
        edited.name = "Edited"
        edited.hits = 0
        edited.lastHit = Date(timeIntervalSince1970: 1_700_000_000)
        try db.saveRule(edited, preservingActivity: true)

        let loaded = try XCTUnwrap(db.loadRules().first { $0.id == stored.id })
        XCTAssertEqual(loaded.name, "Edited")
        XCTAssertEqual(loaded.hits, 1)
        XCTAssertEqual(loaded.lastHit, stored.lastHit)
    }

    func testDurableEventWatermarksStayBoundedAcrossExtensionSessions() throws {
        let rule = Rule(action: .allow, app: "com.browser", destination: "analytics.example")
        try db.saveRule(rule)
        var latest: RuleEvent?
        for sequence in 1...100 {
            var event = RuleEvent(at: Int64(sequence), ruleID: rule.id, action: .allow, engine: .flow,
                                  agentKey: "", agentName: "", appName: "Browser", bundleID: "com.browser",
                                  host: "analytics.example", ip: "", port: 443)
            event.deliverySession = UUID()
            event.deliverySequence = 1
            _ = try db.recordRuleEvents([event], durableReplay: true)
            latest = event
        }
        XCTAssertTrue(try db.recordRuleEvents([XCTUnwrap(latest)], durableReplay: true).isEmpty,
                      "the most recently committed session must survive same-second retention pruning")
        XCTAssertEqual(
            try db.raw("SELECT COUNT(*) FROM durable_event_watermarks WHERE channel = 'rules'",
                       map: { $0.int(0) }).first,
            64
        )
        XCTAssertEqual(
            try db.raw("SELECT COUNT(*) FROM rule_event_receipts", map: { $0.int(0) }).first,
            0
        )
    }

    func testRollupsAndQueries() throws {
        let utc = TimeZone(identifier: "UTC")!
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = utc
        let t0: Int64 = 1_700_000_000 - (1_700_000_000 % 86400) // midnight UTC
        var batches: [TrafficBatch] = []
        for s in 0..<180 { // 3 minutes of traffic
            batches.append(TrafficBatch(timestamp: t0 + Int64(s), records: [
                TrafficRecord(key: key("com.a", "a.com"), counters: FlowCounters(bytesIn: 100, bytesOut: 10, flows: s == 0 ? 1 : 0)),
                TrafficRecord(key: key("com.b", "b.com", ip: "5.6.7.8"), counters: FlowCounters(bytesIn: 1, bytesOut: 2, flows: 0)),
            ]))
        }
        try db.insert(batches)
        try db.insert([TrafficBatch(timestamp: t0, records: [TrafficRecord(key: key("com.a", "a.com"), counters: FlowCounters(bytesIn: 5, bytesOut: 0, flows: 0))])])

        let now = Date(timeIntervalSince1970: TimeInterval(t0 + 3 * 60 + 30))
        try db.rollup(now: now, timeZone: utc)

        let from = Date(timeIntervalSince1970: TimeInterval(t0)), to = Date(timeIntervalSince1970: TimeInterval(t0 + 3600))
        let minutes = try db.series(.minute, from: from, to: to, calendar: calendar)
        XCTAssertEqual(minutes.count, 60)
        XCTAssertEqual(minutes[0].bytesIn, 60 * 101 + 5)
        XCTAssertEqual(minutes[2].bytesOut, 60 * 12)
        XCTAssertEqual(minutes[3].total, 0)

        let hour = try db.series(.hour, from: from, to: to, calendar: calendar)
        XCTAssertEqual(hour.first?.bytesIn, 180 * 101 + 5)
        let day = try db.series(.day, from: from, to: Date(timeIntervalSince1970: TimeInterval(t0 + 86400)), calendar: calendar)
        XCTAssertEqual(day.first?.bytesOut, 180 * 12)

        // Rolling up again must not double count.
        try db.rollup(now: now, timeZone: utc)
        XCTAssertEqual(try db.series(.hour, from: from, to: to, calendar: calendar).first?.bytesIn, 180 * 101 + 5)

        let breakdown = try db.breakdown(.hour, from: from, to: to)
        XCTAssertEqual(breakdown.first?.bundleID, "com.a")
        XCTAssertEqual(breakdown.first?.counters.flows, 1)

        let filtered = try db.series(.minute, from: from, to: to, filter: TrafficFilter(bundleID: "com.b"), calendar: calendar)
        XCTAssertEqual(filtered[0].bytesIn, 60)

        let nodes = TrafficNode.tree(from: breakdown)
        XCTAssertEqual(nodes.count, 2)
        XCTAssertEqual(nodes.first { $0.bundleID == "com.a" }?.children?.first?.children?.first?.remoteIP, "1.2.3.4")
    }

    func testHistoryCoverageUsesSelectedWindowAndExactAppScope() throws {
        let t0: Int64 = 1_700_000_040 // minute-aligned rollup bucket
        try db.insert([
            TrafficBatch(timestamp: t0, records: [
                TrafficRecord(key: key("com.example.agent", "named.example"),
                              counters: FlowCounters(bytesIn: 90, bytesOut: 10, flows: 1)),
                TrafficRecord(key: key("com.example.other", ""),
                              counters: FlowCounters(bytesIn: 100, bytesOut: 0, flows: 1)),
                TrafficRecord(key: key("com.example.agent", "", ip: "(unconnected)"),
                              counters: FlowCounters(bytesIn: 50, bytesOut: 0, flows: 1))
            ]),
            TrafficBatch(timestamp: t0 + 60, records: [
                TrafficRecord(key: key("com.example.agent", ""),
                              counters: FlowCounters(bytesIn: 50, bytesOut: 0, flows: 1))
            ])
        ])
        try db.rollup(now: Date(timeIntervalSince1970: TimeInterval(t0 + 180)))

        let from = Date(timeIntervalSince1970: TimeInterval(t0))
        let firstMinute = Date(timeIntervalSince1970: TimeInterval(t0 + 60))
        let to = Date(timeIntervalSince1970: TimeInterval(t0 + 120))
        let selected = try db.coverage(.minute, from: from, to: firstMinute,
                                        filter: TrafficFilter(bundleID: "com.example.agent"))
        XCTAssertTrue(selected.hasTraffic)
        XCTAssertEqual(selected.named, 2.0 / 3.0, accuracy: 0.0001)
        XCTAssertEqual(selected.owned, 2.0 / 3.0, accuracy: 0.0001)

        let later = try db.coverage(.minute, from: firstMinute, to: to,
                                     filter: TrafficFilter(bundleID: "com.example.agent"))
        XCTAssertTrue(later.hasTraffic)
        XCTAssertEqual(later.named, 0, accuracy: 0.0001)

        let empty = try db.coverage(.minute, from: to, to: to.addingTimeInterval(60),
                                    filter: TrafficFilter(bundleID: "com.example.agent"))
        XCTAssertFalse(empty.hasTraffic)
    }

    func testTrafficVisualizationProjectionPreservesProtocolAndChannelScope() throws {
        let t0: Int64 = 1_700_000_000
        var https = key("com.example", "api.example.com", ip: "203.0.113.8")
        https.channel = .ip
        var quicTunnel = https
        quicTunnel.appProtocol = "quic"
        quicTunnel.transport = .udp
        quicTunnel.channel = .tunnel
        try db.insert([TrafficBatch(timestamp: t0, records: [
            TrafficRecord(key: https, counters: FlowCounters(bytesIn: 10, flows: 1)),
            TrafficRecord(key: quicTunnel, counters: FlowCounters(bytesOut: 20, flows: 1))
        ])])

        let from = Date(timeIntervalSince1970: TimeInterval(t0))
        let to = Date(timeIntervalSince1970: TimeInterval(t0 + 1))
        let rows = try db.appDestinationRows(.second, from: from, to: to)

        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(Set(rows.map(\.protocols)), ["https", "quic"])
        XCTAssertEqual(Set(rows.map(\.channel)), [.ip, .tunnel])
        XCTAssertEqual(rows.reduce(Int64(0)) { $0 + $1.counters.total }, 30)
    }

    func testVisualizationProjectionsPreserveExactPortsForGatewayReconciliation() throws {
        let t0: Int64 = 1_700_000_000
        var configured = key("claude", "localhost", ip: "127.0.0.1", port: 3425)
        configured.channel = .loopback
        var unrelated = configured
        unrelated.port = 9999
        try db.insert([TrafficBatch(timestamp: t0, records: [
            TrafficRecord(key: configured, counters: FlowCounters(bytesOut: 10, flows: 1)),
            TrafficRecord(key: unrelated, counters: FlowCounters(bytesOut: 20, flows: 1))
        ])])

        let from = Date(timeIntervalSince1970: TimeInterval(t0))
        let to = Date(timeIntervalSince1970: TimeInterval(t0 + 1))
        let traffic = try db.appDestinationRows(.second, from: from, to: to)
        let ai = try db.aiVisualizationRows(.second, from: from, to: to)

        XCTAssertEqual(Set(traffic.map(\.ports)), ["3425", "9999"])
        XCTAssertEqual(Set(ai.map(\.ports)), ["3425", "9999"])
        XCTAssertEqual(traffic.reduce(Int64(0)) { $0 + $1.counters.bytesOut }, 30)
        XCTAssertEqual(ai.reduce(Int64(0)) { $0 + $1.counters.bytesOut }, 30)
    }

    func testReportsBreakdownKeepsApplicationsPastRelationshipDisplayLimit() throws {
        let t0: Int64 = 1_700_000_000
        let records = (0...TrafficDatabase.breakdownLimit).map { index in
            TrafficRecord(
                key: key(
                    index == TrafficDatabase.breakdownLimit ? "late-app" : "busy-app",
                    "host-\(index).example",
                    ip: "203.0.\(index / 256).\(index % 256)"
                ),
                counters: FlowCounters(bytesIn: 1, flows: 1)
            )
        }
        try db.insert([TrafficBatch(timestamp: t0, records: records)])

        let from = Date(timeIntervalSince1970: TimeInterval(t0))
        let to = Date(timeIntervalSince1970: TimeInterval(t0 + 1))
        let limited = try db.breakdown(.second, from: from, to: to)
        let reports = try db.reportsBreakdown(.second, from: from, to: to)

        XCTAssertEqual(limited.count, TrafficDatabase.breakdownLimit)
        XCTAssertEqual(reports.rows.count, TrafficDatabase.breakdownLimit)
        XCTAssertTrue(reports.isTruncated)
        XCTAssertEqual(Set(reports.appTotals.map(\.bundleID)), ["busy-app", "late-app"])
        XCTAssertEqual(
            reports.appTotals.reduce(Int64(0)) { $0 + $1.counters.bytesIn },
            Int64(records.count)
        )
        let base = TrafficFilter(channel: .tunnel, focus: FocusScope(bundleIDs: ["late-app"]))
        let tree = TrafficNode.tree(from: reports.rows, appTotals: reports.appTotals, base: base)
        XCTAssertEqual(Set(tree.compactMap(\.bundleID)), ["busy-app", "late-app"])
        XCTAssertEqual(tree.reduce(Int64(0)) { $0 + $1.counters.bytesIn }, Int64(records.count))
        let late = try XCTUnwrap(tree.first { $0.bundleID == "late-app" })
        XCTAssertEqual(late.filter.channel, .tunnel)
        XCTAssertEqual(late.filter.focus, base.focus)
        XCTAssertEqual(late.filter.bundleID, "late-app")

        let destinations = TrafficNode.tree(
            from: reports.rows,
            appTotals: [],
            grouping: .destination,
            base: base
        )
        XCTAssertFalse(destinations.contains { $0.bundleID == "late-app" },
                       "bounded destination detail must not synthesize an app-only aggregate")
    }

    func testAppTreeDrillDownReplacesMergedAliasScope() throws {
        let base = TrafficFilter(
            bundleIDs: ["claude", "claude-code"],
            includeAttributedChildren: true
        )
        let rows = [
            BreakdownRow(
                bundleID: "claude", appName: "Claude Code", appPath: "", domain: "api.anthropic.com",
                remoteIP: "203.0.113.10", ports: "443", protocols: "https",
                counters: FlowCounters(bytesOut: 10, flows: 1)
            ),
            BreakdownRow(
                bundleID: "claude-code", appName: "Claude Code", appPath: "", domain: "api.anthropic.com",
                remoteIP: "203.0.113.11", ports: "443", protocols: "https",
                counters: FlowCounters(bytesOut: 20, flows: 1)
            )
        ]

        let tree = TrafficNode.tree(from: rows, grouping: .app, base: base)
        let claude = try XCTUnwrap(tree.first { $0.bundleID == "claude" })

        XCTAssertEqual(claude.filter.bundleID, "claude")
        XCTAssertTrue(claude.filter.bundleIDs.isEmpty,
                      "choosing one app row must replace the parent card's merged alias scope")
        XCTAssertFalse(claude.filter.includeAttributedChildren,
                       "an exact app row must not inherit its parent card's child-inclusive scope")
    }

    func testReportsAppTotalsKeepNameAndPathFromOneMetadataRow() throws {
        let t0: Int64 = 1_700_000_000
        var loud = key("app", "loud.example")
        loud.appName = "Alpha"
        loud.appPath = "/Applications/Zulu.app"
        var quiet = key("app", "quiet.example")
        quiet.appName = "Zulu"
        quiet.appPath = "/Applications/Alpha.app"
        try db.insert([TrafficBatch(timestamp: t0, records: [
            TrafficRecord(key: loud, counters: FlowCounters(bytesOut: 100, flows: 1)),
            TrafficRecord(key: quiet, counters: FlowCounters(bytesOut: 1, flows: 1))
        ])])

        let total = try XCTUnwrap(db.reportsBreakdown(
            .second,
            from: Date(timeIntervalSince1970: TimeInterval(t0)),
            to: Date(timeIntervalSince1970: TimeInterval(t0 + 1))
        ).appTotals.first)

        XCTAssertEqual(total.counters.bytesOut, 101)
        XCTAssertEqual(total.appName, "Alpha")
        XCTAssertEqual(total.appPath, "/Applications/Zulu.app",
                       "app metadata must come from one real row, not independent maxima")
    }

    func testReportsProjectionUsesOneReadSnapshot() throws {
        let t0: Int64 = 1_700_000_000
        let writer = try TrafficDatabase(url: db.url)
        try db.insert([TrafficBatch(timestamp: t0, records: [
            TrafficRecord(key: key("claude", "api.anthropic.com"),
                          counters: FlowCounters(bytesOut: 10, flows: 1))
        ])])
        let from = Date(timeIntervalSince1970: TimeInterval(t0))
        let to = Date(timeIntervalSince1970: TimeInterval(t0 + 1))

        let projection = try db.readSnapshot { () -> (Int64, Int64) in
            let seriesTotal = try db.series(.second, from: from, to: to)
                .reduce(0) { $0 + $1.bytesOut }
            try writer.insert([TrafficBatch(timestamp: t0, records: [
                TrafficRecord(key: key("claude", "api.anthropic.com"),
                              counters: FlowCounters(bytesOut: 20, flows: 1))
            ])])
            let appTotal = try db.reportsBreakdown(.second, from: from, to: to)
                .appTotals.reduce(0) { $0 + $1.counters.bytesOut }
            return (seriesTotal, appTotal)
        }

        XCTAssertEqual(projection.0, 10)
        XCTAssertEqual(projection.1, 10,
                       "series and exact app totals must share one committed WAL snapshot")
        XCTAssertEqual(try db.series(.second, from: from, to: to)
            .reduce(0) { $0 + $1.bytesOut }, 30,
                       "the concurrent capture commit becomes visible after the read snapshot ends")
    }

    func testConnectionsProjectionUsesOneCommittedReadSnapshot() throws {
        let t0: Int64 = 1_700_000_000
        let writer = try TrafficDatabase(url: db.url)
        try db.insert([TrafficBatch(timestamp: t0, records: [
            TrafficRecord(key: key("browser", "example.com"),
                          counters: FlowCounters(bytesIn: 10, flows: 1))
        ])])
        let from = Date(timeIntervalSince1970: TimeInterval(t0))
        let to = Date(timeIntervalSince1970: TimeInterval(t0 + 60))

        let projection = try db.readSnapshot { () -> (Int64, Int) in
            let trafficTotal = try db.appDestinationRows(.second, from: from, to: to)
                .reduce(Int64(0)) { $0 + $1.counters.bytesIn }
            try writer.recordRuleEvents([
                RuleEvent(at: t0 + 1, ruleID: UUID(), action: .block, engine: .flow,
                          agentKey: "", agentName: "", appName: "Browser", bundleID: "browser",
                          host: "blocked.example", ip: "", port: 443)
            ])
            let blockedCount = try db.blockedAttempts(from: from, to: to).count
            return (trafficTotal, blockedCount)
        }

        XCTAssertEqual(projection.0, 10)
        XCTAssertEqual(projection.1, 0,
                       "traffic and refusal evidence must share one committed WAL snapshot")
        XCTAssertEqual(try db.blockedAttempts(from: from, to: to).count, 1,
                       "the concurrent refusal becomes visible after the Connections read snapshot ends")
    }

    func testReportsAndTrafficVisualizationAgreeOnPerAppTotals() throws {
        let t0: Int64 = 1_700_000_000
        var routed = key("claude", "api.anthropic.com", ip: "203.0.113.8")
        routed.routeProxyBundleID = "com.flowlight.app"
        routed.routeProxyName = "Flowlight"
        var quic = routed
        quic.appProtocol = "quic"
        quic.transport = .udp
        var launched = key("codex", "api.openai.com", ip: "203.0.113.9")
        launched.launcherBundleID = "com.mitchellh.ghostty"
        launched.launcherName = "Ghostty"
        try db.insert([TrafficBatch(timestamp: t0, records: [
            TrafficRecord(key: routed, counters: FlowCounters(bytesIn: 20, bytesOut: 10, flows: 1)),
            TrafficRecord(key: quic, counters: FlowCounters(bytesIn: 5, bytesOut: 5, flows: 1)),
            TrafficRecord(key: launched, counters: FlowCounters(bytesIn: 99, bytesOut: 1, flows: 2))
        ])])

        let from = Date(timeIntervalSince1970: TimeInterval(t0))
        let to = Date(timeIntervalSince1970: TimeInterval(t0 + 1))
        let (reports, visualization) = try db.readSnapshot {
            (
                try db.breakdown(.second, from: from, to: to, limit: .max),
                try db.appDestinationRows(.second, from: from, to: to)
            )
        }
        let reportTotals = Dictionary(grouping: reports, by: \.bundleID).mapValues {
            $0.reduce(into: FlowCounters()) { $0 += $1.counters }
        }
        let visualizationTotals = Dictionary(grouping: visualization, by: \.bundleID).mapValues {
            $0.reduce(into: FlowCounters()) { $0 += $1.counters }
        }

        let reportRelationships = Set(reports.map {
            "\($0.bundleID)|\($0.domain)|\($0.remoteIP)"
        })
        let visualizationRelationships = Set(visualization.map {
            "\($0.bundleID)|\($0.domain)|\($0.remoteIP)"
        })
        let reportTotal = reports.reduce(into: FlowCounters()) { $0 += $1.counters }
        let build = TrafficGraphBuilder.buildForPresentation(rows: visualization)
        let observed = build.complete.edges.filter { $0.relationship == .observed }
        let graphApps = Set(build.complete.nodes.compactMap { node in
            node.kind == .app ? node.filter.bundleID : nil
        })

        XCTAssertEqual(visualizationTotals, reportTotals)
        XCTAssertEqual(visualizationRelationships, reportRelationships)
        XCTAssertEqual(Set(visualization.map(\.bundleID)), Set(reports.map(\.bundleID)))
        XCTAssertEqual(graphApps, Set(reports.map(\.bundleID)))
        XCTAssertEqual(observed.count, reportRelationships.count)
        XCTAssertEqual(build.complete.visibleTotal, reportTotal)
        XCTAssertEqual(build.map.visibleTotal, reportTotal)
        XCTAssertEqual(build.map.representedNodeIDs, Set(build.complete.nodes.map(\.id)))
        XCTAssertEqual(build.map.representedEdgeIDs, Set(build.complete.edges.map(\.id)))
        XCTAssertEqual(build.map.hidden, .none)
    }

    func testAIVisualizationProjectionPreservesAttributionAndScope() throws {
        let t0: Int64 = 1_700_000_000
        var attributed = key("node", "api.github.com", ip: "203.0.113.9")
        attributed.appName = "node"
        attributed.appPath = "/usr/local/bin/node"
        attributed.parentAgent = "claude"
        attributed.parentAgentName = "Claude Code"
        attributed.mcpServer = "github"
        attributed.channel = .tunnel
        var attributedQUIC = attributed
        attributedQUIC.appProtocol = "quic"
        attributedQUIC.transport = .udp
        try db.insert([TrafficBatch(timestamp: t0, records: [
            TrafficRecord(key: attributed, counters: FlowCounters(bytesIn: 20, bytesOut: 10, flows: 1)),
            TrafficRecord(key: attributedQUIC, counters: FlowCounters(bytesIn: 5, bytesOut: 5, flows: 1)),
            TrafficRecord(key: key("other", "example.com"), counters: FlowCounters(bytesIn: 99, bytesOut: 0, flows: 1)),
        ])])

        let from = Date(timeIntervalSince1970: TimeInterval(t0))
        let to = Date(timeIntervalSince1970: TimeInterval(t0 + 1))
        let rows = try db.aiVisualizationRows(.second, from: from, to: to,
                                               filter: TrafficFilter(focus: FocusScope(bundleIDs: ["node"])))

        XCTAssertEqual(rows.count, 2)
        XCTAssertTrue(rows.allSatisfy { $0.bundleID == "node" })
        XCTAssertTrue(rows.allSatisfy { $0.appPath == "/usr/local/bin/node" })
        XCTAssertTrue(rows.allSatisfy { $0.parentAgent == "claude" })
        XCTAssertTrue(rows.allSatisfy { $0.parentAgentName == "Claude Code" })
        XCTAssertTrue(rows.allSatisfy { $0.mcpServer == "github" })
        XCTAssertTrue(rows.allSatisfy { $0.channel == .tunnel })
        XCTAssertEqual(Set(rows.map(\.protocols)), ["https", "quic"])
        XCTAssertEqual(rows.reduce(Int64(0)) { $0 + $1.counters.total }, 40)
        XCTAssertTrue(try db.aiVisualizationRows(.second, from: to, to: to.addingTimeInterval(1)).isEmpty,
                      "the projection keeps the database's half-open time window")
        let parentFocus = try db.aiVisualizationRows(.second, from: from, to: to,
                                                      filter: TrafficFilter(focus: FocusScope(bundleIDs: ["claude"])))
        XCTAssertEqual(parentFocus.map(\.bundleID), ["node", "node"],
                       "focusing an AI root retains traffic from its attributed children")

        let bounded = try db.aiVisualizationRows(.second, from: from, to: to,
                                                   filter: TrafficFilter(bundleIDs: ["claude"]), limit: 1)
        XCTAssertEqual(bounded.map(\.protocols), ["https"])
        XCTAssertEqual(bounded.map(\.parentAgent), ["claude"])

        let exactChild = TrafficFilter(
            bundleID: "node",
            agentParent: "claude",
            mcpServer: "github",
            domain: "api.github.com",
            remoteIP: "203.0.113.9",
            appProtocol: "https",
            channel: .tunnel,
            focus: FocusScope(bundleIDs: ["claude"])
        )
        let report = try db.series(.second, from: from, to: to, filter: exactChild, calendar: Calendar(identifier: .gregorian))
        XCTAssertEqual(report.reduce(Int64(0)) { $0 + $1.bytesIn + $1.bytesOut }, 30,
                       "a child visible through its focused parent must remain visible after Reports drill-down")
    }

    func testAIVisualizationRowsRetainsEveryRelationshipBeyondMapCaps() throws {
        let timestamp: Int64 = 1_700_100_000
        let records = (0..<35).map { index -> TrafficRecord in
            var identity = key(
                "claude",
                "host\(index).example",
                ip: "203.0.113.\(index)"
            )
            identity.appName = "Claude Code"
            return TrafficRecord(
                key: identity,
                counters: FlowCounters(bytesIn: Int64(index + 1), flows: 1)
            )
        }
        try db.insert([TrafficBatch(timestamp: timestamp, records: records)])

        let rows = try db.aiVisualizationRows(
            .second,
            from: Date(timeIntervalSince1970: TimeInterval(timestamp)),
            to: Date(timeIntervalSince1970: TimeInterval(timestamp + 1))
        )

        XCTAssertEqual(rows.count, 35)
        XCTAssertEqual(Set(rows.map(\.domain)).count, 35)
        XCTAssertEqual(rows.reduce(Int64(0)) { $0 + $1.counters.flows }, 35)
    }

    func testAIRollupsKeepDistinctParentAndMCPAttribution() throws {
        let utc = TimeZone(identifier: "UTC")!
        let t0: Int64 = 1_700_000_000 - (1_700_000_000 % 86400)
        var first = key("node", "api.example", ip: "203.0.113.20")
        first.parentAgent = "agent.one"
        first.parentAgentName = "Agent One"
        first.mcpServer = "github"
        var second = first
        second.parentAgent = "agent.two"
        second.parentAgentName = "Agent Two"
        second.mcpServer = "filesystem"
        try db.insert([
            TrafficBatch(timestamp: t0, records: [
                TrafficRecord(key: first, counters: FlowCounters(bytesOut: 10, flows: 1)),
                TrafficRecord(key: second, counters: FlowCounters(bytesOut: 20, flows: 1))
            ])
        ])
        try db.rollup(now: Date(timeIntervalSince1970: TimeInterval(t0 + 3_700)), timeZone: utc)

        let from = Date(timeIntervalSince1970: TimeInterval(t0))
        for granularity in [Granularity.second, .minute, .hour, .day] {
            let to = granularity == .day
                ? Date(timeIntervalSince1970: TimeInterval(t0 + 86_400))
                : Date(timeIntervalSince1970: TimeInterval(t0 + 3_600))
            let rows = try db.aiVisualizationRows(granularity, from: from, to: to)
            XCTAssertEqual(rows.count, 2, "\(granularity) must preserve attribution identity")
            XCTAssertEqual(Set(rows.map(\.parentAgent)), ["agent.one", "agent.two"])
            XCTAssertEqual(Set(rows.map(\.mcpServer)), ["github", "filesystem"])
            XCTAssertEqual(rows.reduce(Int64(0)) { $0 + $1.counters.bytesOut }, 30)
        }
    }

    func testTreeBackfillsDomainsAndFilters() {
        func row(_ app: String, _ domain: String, _ ip: String, _ bytes: Int64, port: String = "443") -> BreakdownRow {
            BreakdownRow(bundleID: app, appName: app, appPath: "", domain: domain, remoteIP: ip, ports: port, protocols: "https",
                         counters: FlowCounters(bytesIn: bytes, bytesOut: 0, flows: 1))
        }
        let rows = [row("com.a", "", "1.1.1.1", 10), row("com.a", "one.one", "1.1.1.1", 90),
                    row("com.a", "", "9.9.9.9", 5, port: "8443"), row("com.b", "", "1.1.1.1", 7)]
        let tree = TrafficNode.tree(from: rows)
        let a = tree.first { $0.bundleID == "com.a" }!
        XCTAssertEqual(a.total, 105)
        let one = a.children!.first { $0.domain == "one.one" }!
        XCTAssertEqual(one.children?.count, 1, "unresolved rows merge into the resolved IP")
        XCTAssertEqual(one.total, 100)
        XCTAssertEqual(a.children!.first { $0.domain == "" }?.total, 5)
        XCTAssertEqual(tree.first { $0.bundleID == "com.b" }?.children?.first?.domain, "one.one", "domains are shared across apps")
        XCTAssertEqual(a.ports, "443, 8443")

        let filtered = TrafficNode.filter(tree, query: "9.9.9")
        XCTAssertEqual(filtered.count, 1)
        XCTAssertEqual(filtered[0].total, 5, "totals narrow to matching children")
        XCTAssertEqual(TrafficNode.filter(tree, query: "com.b").first?.total, 7)
    }

    private func groupingRows() -> [BreakdownRow] {
        func row(_ app: String, _ domain: String, _ ip: String, _ bytes: Int64, owner: String = "", asn: Int = 0) -> BreakdownRow {
            BreakdownRow(bundleID: app, appName: app.uppercased(), appPath: "/Applications/\(app).app/Contents/MacOS/x", domain: domain,
                         remoteIP: ip, ports: "443", protocols: "https", counters: FlowCounters(bytesIn: bytes, bytesOut: 0, flows: 1),
                         owner: owner, asn: asn)
        }
        return [row("chrome", "www.google.com", "142.250.1.1", 50), row("chrome", "mail.google.com", "142.250.1.2", 30),
                row("slack", "www.google.com", "142.250.1.1", 20), row("slack", "slack.com", "3.3.3.3", 40),
                row("zoom", "", "104.18.0.1", 5, owner: "Cloudflare, Inc.", asn: 13335)]
    }

    func testDestinationFirstGroupsAppsUnderDomains() {
        let tree = TrafficNode.tree(from: groupingRows(), grouping: .destination)
        XCTAssertEqual(Set(tree.map(\.title)), ["google.com", "slack.com", "Cloudflare, Inc. · AS13335"])
        let google = tree.first { $0.title == "google.com" }!
        XCTAssertEqual(google.kind, .domain)
        XCTAssertEqual(google.total, 100, "all google.com hostnames roll up")
        XCTAssertEqual(google.filter, TrafficFilter(domainSuffix: "google.com"))
        let apps = google.children!
        XCTAssertEqual(Set(apps.map(\.title)), ["CHROME", "SLACK"])
        let chrome = apps.first { $0.title == "CHROME" }!
        XCTAssertEqual(chrome.kind, .app)
        XCTAssertEqual(chrome.total, 80)
        XCTAssertEqual(chrome.filter, TrafficFilter(bundleID: "chrome", domainSuffix: "google.com"), "app rows keep the destination")
        let hosts = chrome.children!
        XCTAssertEqual(Set(hosts.map(\.detail)), ["www.google.com", "mail.google.com"])
        let leaf = hosts.first { $0.detail == "mail.google.com" }!
        XCTAssertEqual(leaf.title, "142.250.1.2")
        XCTAssertEqual(leaf.filter.remoteIP, "142.250.1.2")
        XCTAssertEqual(leaf.filter.domain, "mail.google.com")
        XCTAssertEqual(leaf.appName, "CHROME", "leaves know their app for 'Show only CHROME'")
        let cloudflare = tree.first { $0.kind == .owner }!
        XCTAssertEqual(cloudflare.filter.owner, "Cloudflare, Inc.")
        XCTAssertEqual(cloudflare.children?.first?.title, "ZOOM")
    }

    func testIPFirstGroupsAppsUnderAddresses() {
        let tree = TrafficNode.tree(from: groupingRows(), grouping: .ip)
        let shared = tree.first { $0.title == "142.250.1.1" }!
        XCTAssertEqual(shared.kind, .ip)
        XCTAssertEqual(shared.detail, "www.google.com", "IP rows show the hostname behind them")
        XCTAssertEqual(shared.total, 70)
        XCTAssertEqual(Set(shared.children!.map(\.title)), ["CHROME", "SLACK"])
        XCTAssertNil(shared.children!.first!.children, "apps are leaves in the IP grouping")
        XCTAssertEqual(tree.first { $0.title == "104.18.0.1" }?.detail, "Cloudflare, Inc.", "hostname-less IPs show their owner")
    }

    func testTreeNodesInheritReportFilterAndGroupingTotalsAgree() {
        let rows = groupingRows()
        let base = TrafficFilter(appProtocol: "https")
        let byApp = TrafficNode.tree(from: rows, grouping: .app, base: base)
        XCTAssertEqual(byApp.first { $0.title == "SLACK" }?.filter, TrafficFilter(bundleID: "slack", appProtocol: "https"))
        let totals = BreakdownGrouping.allCases.map { g in TrafficNode.tree(from: rows, grouping: g).reduce(Int64(0)) { $0 + $1.total } }
        XCTAssertEqual(Set(totals), [145], "every grouping accounts for the same bytes")
        XCTAssertEqual(BreakdownGrouping.destination.columnTitle, "Destination › App › IP")
    }

    func testAgentAttributionColumnsRoundTripAndMigrate() throws {
        var k = key("curl", "pastebin.example", ip: "203.0.113.7")
        k.parentAgent = "claude"; k.parentAgentName = "Claude Code"
        var m = key("node", "api.github.com", ip: "198.51.100.3")
        m.parentAgent = "claude"; m.parentAgentName = "Claude Code"; m.mcpServer = "github"
        let t0: Int64 = 1_700_000_040
        try db.insert([TrafficBatch(timestamp: t0, records: [TrafficRecord(key: k, counters: FlowCounters(bytesIn: 1, bytesOut: 5, flows: 1)),
                                                             TrafficRecord(key: m, counters: FlowCounters(bytesIn: 2, bytesOut: 3, flows: 1))])])
        try db.rollup(now: Date(timeIntervalSince1970: TimeInterval(t0 + 120)), timeZone: TimeZone(identifier: "UTC")!)
        let rows = try db.breakdown(.hour, from: Date(timeIntervalSince1970: TimeInterval(t0 - 7200)), to: Date(timeIntervalSince1970: TimeInterval(t0 + 7200)))
        let curl = rows.first { $0.bundleID == "curl" }!
        XCTAssertEqual(curl.parentAgent, "claude")
        XCTAssertEqual(curl.parentAgentName, "Claude Code", "attribution survives rollups")
        XCTAssertEqual(rows.first { $0.bundleID == "node" }?.mcpServer, "github")
        // Re-opening an existing database runs the migration without error.
        _ = try TrafficDatabase(url: db.url)
        // Older batches without the fields still decode.
        let legacy = #"[{"timestamp":1,"records":[{"key":{"pid":1,"bundleID":"a","appName":"a","appPath":"","remoteIP":"1.1.1.1","domain":"","port":443,"transport":"tcp","appProtocol":"https"},"counters":{"bytesIn":1,"bytesOut":1,"flows":0}}]}]"#
        let decoded = try JSONDecoder().decode([TrafficBatch].self, from: Data(legacy.utf8))
        XCTAssertNil(decoded[0].records[0].key.parentAgent)
        XCTAssertNil(decoded[0].records[0].key.launcherBundleID)
        XCTAssertNil(decoded[0].records[0].key.upstreamLauncherBundleID)
        XCTAssertNil(decoded[0].records[0].key.routeProxyBundleID)
    }

    func testVisualizationProvenanceRoundTripsThroughRollups() throws {
        let t0: Int64 = 1_700_000_000 - (1_700_000_000 % 3600)
        var routed = key("claude", "api.anthropic.com", ip: "203.0.113.8")
        routed.launcherBundleID = "herdr"
        routed.launcherName = "Herdr"
        routed.launcherPath = "/Users/x/.local/bin/herdr"
        routed.upstreamLauncherBundleID = "com.mitchellh.ghostty"
        routed.upstreamLauncherName = "Ghostty"
        routed.upstreamLauncherPath = "/Applications/Ghostty.app/Contents/MacOS/ghostty"
        routed.routeProxyBundleID = "com.flowlight.app"
        routed.routeProxyName = "Flowlight"
        routed.routeProxyPath = "/Applications/Flowlight.app"
        try db.insert([TrafficBatch(timestamp: t0, records: [
            TrafficRecord(key: routed, counters: FlowCounters(bytesIn: 10, bytesOut: 20, flows: 1))
        ])])
        try db.rollup(now: Date(timeIntervalSince1970: TimeInterval(t0 + 3_700)),
                      timeZone: TimeZone(secondsFromGMT: 0)!)

        for granularity in [Granularity.second, .minute, .hour] {
            let rows = try db.appDestinationRows(
                granularity,
                from: Date(timeIntervalSince1970: TimeInterval(t0)),
                to: Date(timeIntervalSince1970: TimeInterval(t0 + 3_600))
            )
            XCTAssertEqual(rows.first?.launcherBundleID, "herdr")
            XCTAssertEqual(rows.first?.upstreamLauncherBundleID, "com.mitchellh.ghostty")
            XCTAssertEqual(rows.first?.upstreamLauncherName, "Ghostty")
            XCTAssertEqual(rows.first?.routeProxyBundleID, "com.flowlight.app")
            XCTAssertEqual(rows.first?.counters, FlowCounters(bytesIn: 10, bytesOut: 20, flows: 1))
        }
    }

    func testUpstreamLauncherIsPartOfExactFlowIdentity() throws {
        let timestamp: Int64 = 1_700_000_100
        var ghostty = key("claude", "api.anthropic.com", ip: "203.0.113.8")
        ghostty.launcherBundleID = "herdr"
        ghostty.launcherName = "Herdr"
        ghostty.upstreamLauncherBundleID = "com.mitchellh.ghostty"
        ghostty.upstreamLauncherName = "Ghostty"
        var terminal = ghostty
        terminal.upstreamLauncherBundleID = "com.apple.Terminal"
        terminal.upstreamLauncherName = "Terminal"

        try db.insert([TrafficBatch(timestamp: timestamp, records: [
            TrafficRecord(key: ghostty, counters: FlowCounters(bytesOut: 10, flows: 1)),
            TrafficRecord(key: terminal, counters: FlowCounters(bytesOut: 20, flows: 1))
        ])])

        let rows = try db.raw(
            "SELECT upstream_launcher_bundle_id, bytes_out FROM flows_1s ORDER BY upstream_launcher_bundle_id"
        ) { ($0.text(0), $0.int(1)) }
        XCTAssertEqual(rows.map(\.0), ["com.apple.Terminal", "com.mitchellh.ghostty"])
        XCTAssertEqual(rows.map(\.1), [20, 10])
    }

    func testLegacyMergedAttributionIsUntrustedWithoutLosingTraffic() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("legacy-attribution-\(UUID()).sqlite")
        let legacy = try SQLiteConnection(path: url.path)
        try legacy.execute("""
            CREATE TABLE flows_1s (
                ts INTEGER NOT NULL, pid INTEGER NOT NULL, bundle_id TEXT NOT NULL, app_name TEXT NOT NULL,
                app_path TEXT NOT NULL, remote_ip TEXT NOT NULL, domain TEXT NOT NULL, port INTEGER NOT NULL,
                transport TEXT NOT NULL, protocol TEXT NOT NULL, bytes_in INTEGER NOT NULL DEFAULT 0,
                bytes_out INTEGER NOT NULL DEFAULT 0, flows INTEGER NOT NULL DEFAULT 0,
                agent_parent TEXT NOT NULL DEFAULT '', agent_parent_name TEXT NOT NULL DEFAULT '',
                mcp_server TEXT NOT NULL DEFAULT '', channel TEXT NOT NULL DEFAULT ''
            );
            CREATE UNIQUE INDEX flows_1s_key2 ON flows_1s(
                ts, pid, bundle_id, remote_ip, domain, port, transport, protocol, channel
            );
            INSERT INTO flows_1s VALUES(
                1700000000, 10, 'node', 'node', '/usr/bin/node', '203.0.113.9', 'api.github.com', 443,
                'tcp', 'https', 10, 20, 2, 'claude', 'Claude Code', 'github', ''
            );
            """)
        for table in ["agg_1m", "agg_1h", "agg_1d"] {
            try legacy.execute("CREATE TABLE \(table) AS SELECT * FROM flows_1s WHERE 0")
            try legacy.execute("CREATE UNIQUE INDEX \(table)_key2 ON \(table)(ts, pid, bundle_id, remote_ip, domain, port, transport, protocol, channel)")
        }

        let migrated = try TrafficDatabase(url: url)
        let rows = try migrated.raw(
            "SELECT bytes_in, bytes_out, flows, agent_parent, agent_parent_name, mcp_server FROM flows_1s"
        ) { ($0.int(0), $0.int(1), $0.int(2), $0.text(3), $0.text(4), $0.text(5)) }
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].0, 10)
        XCTAssertEqual(rows[0].1, 20)
        XCTAssertEqual(rows[0].2, 2)
        XCTAssertEqual(rows[0].3, "claude", "migration preserves historical fields and counters")
        XCTAssertEqual(rows[0].4, "Claude Code")
        XCTAssertEqual(rows[0].5, "github")
        let exact = try migrated.raw("SELECT attribution_exact FROM flows_1s") { $0.int(0) }
        XCTAssertEqual(exact, [0], "legacy merged attribution remains stored but cannot be used as lineage proof")
        let projected = try migrated.aiVisualizationRows(
            .second,
            from: Date(timeIntervalSince1970: 1_700_000_000),
            to: Date(timeIntervalSince1970: 1_700_000_001)
        )
        XCTAssertEqual(projected.count, 1)
        XCTAssertEqual(projected[0].counters, FlowCounters(bytesIn: 10, bytesOut: 20, flows: 2))
        XCTAssertEqual(projected[0].parentAgent, "")
        XCTAssertEqual(projected[0].parentAgentName, "")
        XCTAssertEqual(projected[0].mcpServer, "")
        XCTAssertTrue(AgentsModel.build(rows: projected, alerts: []).isEmpty,
                      "AI Agents must not infer a parent or tool from untrusted historical labels")
        let ordinary = try migrated.breakdown(
            .second,
            from: Date(timeIntervalSince1970: 1_700_000_000),
            to: Date(timeIntervalSince1970: 1_700_000_001)
        )
        XCTAssertEqual(ordinary.first?.parentAgent, "claude",
                       "ordinary Reports retain historical labels; AI screens must use the guarded projection")
    }

    func testPrereleaseExactKeyDoesNotPromoteUnknownProvenance() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("exact-attribution-\(UUID()).sqlite")
        let previous = try SQLiteConnection(path: url.path)
        try previous.execute("""
            CREATE TABLE flows_1s (
                ts INTEGER NOT NULL, pid INTEGER NOT NULL, bundle_id TEXT NOT NULL, app_name TEXT NOT NULL,
                app_path TEXT NOT NULL, remote_ip TEXT NOT NULL, domain TEXT NOT NULL, port INTEGER NOT NULL,
                transport TEXT NOT NULL, protocol TEXT NOT NULL, bytes_in INTEGER NOT NULL DEFAULT 0,
                bytes_out INTEGER NOT NULL DEFAULT 0, flows INTEGER NOT NULL DEFAULT 0,
                agent_parent TEXT NOT NULL DEFAULT '', agent_parent_name TEXT NOT NULL DEFAULT '',
                mcp_server TEXT NOT NULL DEFAULT '', channel TEXT NOT NULL DEFAULT ''
            );
            CREATE UNIQUE INDEX flows_1s_key3 ON flows_1s(
                ts, pid, bundle_id, remote_ip, domain, port, transport, protocol, channel,
                agent_parent, agent_parent_name, mcp_server
            );
            INSERT INTO flows_1s VALUES(
                1700000000, 10, 'node', 'node', '/usr/bin/node', '203.0.113.9', 'api.github.com', 443,
                'tcp', 'https', 10, 20, 2, 'claude', 'Claude Code', 'github', ''
            );
            """)
        for table in ["agg_1m", "agg_1h", "agg_1d"] {
            try previous.execute("CREATE TABLE \(table) AS SELECT * FROM flows_1s WHERE 0")
            try previous.execute("CREATE UNIQUE INDEX \(table)_key3 ON \(table)(ts, pid, bundle_id, remote_ip, domain, port, transport, protocol, channel, agent_parent, agent_parent_name, mcp_server)")
        }

        let migrated = try TrafficDatabase(url: url)
        XCTAssertEqual(try migrated.raw("SELECT attribution_exact FROM flows_1s") { $0.int(0) }, [0])
        let projected = try migrated.aiVisualizationRows(
            .second,
            from: Date(timeIntervalSince1970: 1_700_000_000),
            to: Date(timeIntervalSince1970: 1_700_000_001)
        )
        XCTAssertEqual(projected.first?.parentAgent, "")
        XCTAssertEqual(projected.first?.mcpServer, "")
    }

    func testPreviouslyPromotedKey4RowsStayQuarantinedAcrossReopen() throws {
        let url = try makePreviouslyPromotedKey4Database()
        let repaired = try TrafficDatabase(url: url)
        XCTAssertEqual(
            try repaired.raw("SELECT attribution_exact, attribution_epoch FROM flows_1s") {
                ($0.int(0), $0.int(1))
            }.map { "\($0.0):\($0.1)" },
            ["1:0"],
            "the bad candidate's bit is preserved but cannot satisfy the corrected provenance epoch"
        )
        XCTAssertEqual(
            try repaired.aiVisualizationRows(
                .second,
                from: Date(timeIntervalSince1970: 1_700_000_000),
                to: Date(timeIntervalSince1970: 1_700_000_001)
            ).first?.parentAgent,
            ""
        )
        XCTAssertEqual(
            try repaired.flowsForSimulation(since: Date(timeIntervalSince1970: 1_699_999_900)).first?.agentKey,
            "node",
            "rule simulation must not act on quarantined parent labels"
        )

        var fresh = key("node", "api.github.com", ip: "203.0.113.9")
        fresh.parentAgent = "claude"
        fresh.parentAgentName = "Claude Code"
        fresh.mcpServer = "github"
        try repaired.setRollupWatermarks(1_700_000_040)
        try repaired.insert([TrafficBatch(timestamp: 1_700_000_060, records: [
            TrafficRecord(key: fresh, counters: FlowCounters(bytesOut: 5, flows: 1))
        ])])
        try repaired.rollup(
            now: Date(timeIntervalSince1970: 1_700_000_186),
            timeZone: TimeZone(secondsFromGMT: 0)!
        )

        let reopened = try TrafficDatabase(url: url)
        XCTAssertEqual(
            try reopened.raw("SELECT attribution_exact, attribution_epoch FROM flows_1s ORDER BY ts") {
                ($0.int(0), $0.int(1))
            }.map { "\($0.0):\($0.1)" },
            ["1:0", "1:1"],
            "reopening must preserve both quarantined history and exact corrected writes"
        )
        XCTAssertEqual(
            Set(try reopened.flowsForSimulation(
                since: Date(timeIntervalSince1970: 1_699_999_900)
            ).map(\.agentKey)),
            ["node", "claude"],
            "corrected attribution remains actionable while quarantined history belongs to its observed process"
        )
    }

    func testUnacknowledgedCountAndReadOnlyConnection() throws {
        try db.addAlert(kind: "k", bundleID: "b", appName: "a", detail: "d", severity: 2)
        let second = try db.addAlert(kind: "k", bundleID: "b", appName: "a", detail: "d", severity: 1)
        XCTAssertEqual(try db.unacknowledgedAlertCount(), 2)
        try db.acknowledgeAlerts(ids: [second.id])
        let reader = try TrafficDatabase(url: db.url, readOnly: true)
        XCTAssertEqual(try reader.unacknowledgedAlertCount(), 1)
        XCTAssertThrowsError(try reader.acknowledgeAlerts(ids: nil))
    }

    func testBucketContributors() throws {
        let t0: Int64 = 1_700_000_000
        try db.insert([TrafficBatch(timestamp: t0, records: [
            TrafficRecord(key: key("com.big", "upload.example.com"), counters: FlowCounters(bytesIn: 10, bytesOut: 5_000_000, flows: 1)),
            TrafficRecord(key: key("com.big", "other.example.com", ip: "5.5.5.5"), counters: FlowCounters(bytesIn: 10, bytesOut: 100, flows: 1)),
            TrafficRecord(key: key("com.small", "", ip: "104.18.0.1"), counters: FlowCounters(bytesIn: 900, bytesOut: 100, flows: 1)),
        ])])
        try db.saveOwner(ip: "104.18.0.1", IPOwner(asn: 13335, name: "Cloudflare, Inc."))
        let bucket = try db.contributors(.second, from: Date(timeIntervalSince1970: TimeInterval(t0)), to: Date(timeIntervalSince1970: TimeInterval(t0 + 1)), limit: 1)
        XCTAssertEqual(bucket.top.map(\.bundleID), ["com.big"])
        XCTAssertEqual(bucket.remainingApps, 1)
        XCTAssertEqual(bucket.remaining.bytesIn, 900)
        let apps = try db.contributors(.second, from: Date(timeIntervalSince1970: TimeInterval(t0)), to: Date(timeIntervalSince1970: TimeInterval(t0 + 1))).top
        XCTAssertEqual(apps.map(\.bundleID), ["com.big", "com.small"])
        XCTAssertEqual(apps[0].counters.bytesOut, 5_000_100)
        XCTAssertEqual(apps[0].topDestination, "upload.example.com")
        XCTAssertEqual(apps[1].topDestination, "Cloudflare, Inc. · 104.18.0.1")
        XCTAssertTrue(try db.contributors(.second, from: Date(timeIntervalSince1970: TimeInterval(t0 + 5)), to: Date(timeIntervalSince1970: TimeInterval(t0 + 6))).top.isEmpty)
    }

    func testExactApplicationScopeCanMatchGlobalFocusThroughParentAttribution() throws {
        let t0: Int64 = 1_700_000_000
        var first = key("node", "one.example")
        first.parentAgent = "agent.one"
        first.parentAgentName = "Agent One"
        var second = key("node", "two.example")
        second.parentAgent = "agent.two"
        second.parentAgentName = "Agent Two"
        var unrelated = key("node", "unrelated.example")
        unrelated.parentAgent = "agent.three"
        unrelated.parentAgentName = "Agent Three"
        try db.insert([TrafficBatch(timestamp: t0, records: [
            TrafficRecord(key: first, counters: FlowCounters(bytesOut: 40, flows: 1)),
            TrafficRecord(key: second, counters: FlowCounters(bytesOut: 60, flows: 1)),
            TrafficRecord(key: unrelated, counters: FlowCounters(bytesOut: 100, flows: 1))
        ])])
        let filter = TrafficFilter(
            bundleID: "node",
            focusIncludesAttributedParents: true,
            focus: FocusScope(bundleIDs: ["agent.one", "agent.two"])
        )

        let total = try db.series(
            .second,
            from: Date(timeIntervalSince1970: TimeInterval(t0 - 1)),
            to: Date(timeIntervalSince1970: TimeInterval(t0 + 1)),
            filter: filter
        ).reduce(0) { $0 + $1.bytesOut }

        XCTAssertEqual(total, 100,
                       "parent-aware Focus must intersect the exact executable without widening to other children")
    }

    func testReportsContributorFilterIncludesFocusScope() {
        let filter = TrafficFilter(bundleID: "com.visible")
        let focus = FocusScope(hosts: ["example.com"])

        let scoped = ReportsView.effectiveFilter(filter, focus: focus)

        XCTAssertEqual(scoped.bundleID, "com.visible")
        XCTAssertEqual(scoped.focus, focus, "hover contributors must use the same Focus scope as the visible chart")
    }

    func testMergedApplicationAliasesComposeWithGlobalFocus() throws {
        let t0: Int64 = 1_700_000_000
        try db.insert([TrafficBatch(timestamp: t0, records: [
            TrafficRecord(key: key("claude", "api.anthropic.com"),
                          counters: FlowCounters(bytesIn: 0, bytesOut: 8, flows: 1)),
            TrafficRecord(key: key("claude-code", "api.anthropic.com"),
                          counters: FlowCounters(bytesIn: 0, bytesOut: 12, flows: 1)),
            TrafficRecord(key: key("other", "api.anthropic.com"),
                          counters: FlowCounters(bytesIn: 0, bytesOut: 100, flows: 1)),
            TrafficRecord(key: key("claude", "other.example"),
                          counters: FlowCounters(bytesIn: 0, bytesOut: 50, flows: 1))
        ])])
        let from = Date(timeIntervalSince1970: TimeInterval(t0 - 1))
        let to = Date(timeIntervalSince1970: TimeInterval(t0 + 1))
        let aliases = TrafficFilter(bundleIDs: ["claude", "claude-code"])

        XCTAssertEqual(try db.series(.second, from: from, to: to, filter: aliases)
            .reduce(0) { $0 + $1.bytesOut }, 70)

        let focused = ReportsView.effectiveFilter(
            aliases,
            focus: FocusScope(hosts: ["api.anthropic.com"])
        )
        XCTAssertEqual(focused.bundleIDs, ["claude", "claude-code"])
        XCTAssertEqual(focused.focus.hosts, ["api.anthropic.com"])
        XCTAssertEqual(try db.series(.second, from: from, to: to, filter: focused)
            .reduce(0) { $0 + $1.bytesOut }, 20,
                       "global Focus must narrow the intrinsic alias set without replacing it")
    }

    func testTrimLeadingEmptyBuckets() {
        let points = (0..<72).map { i in SeriesPoint(date: Date(timeIntervalSince1970: TimeInterval(i * 3600)), bytesIn: i >= 70 ? 5 : 0, bytesOut: 0, flows: 0) }
        XCTAssertEqual(ReportsView.trimLeadingEmpty(points).count, 12, "keeps a minimum span")
        let early = (0..<72).map { i in SeriesPoint(date: Date(timeIntervalSince1970: TimeInterval(i * 3600)), bytesIn: i >= 20 ? 5 : 0, bytesOut: 0, flows: 0) }
        XCTAssertEqual(ReportsView.trimLeadingEmpty(early).first?.date, early[19].date, "starts one bucket before the first data")
        let empty = points.map { SeriesPoint(date: $0.date, bytesIn: 0, bytesOut: 0, flows: 0) }
        XCTAssertEqual(ReportsView.trimLeadingEmpty(empty).count, 72)
    }

    func testWeekMonthYearBucketing() {
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(identifier: "UTC")!
        let jan1 = calendar.date(from: DateComponents(year: 2026, month: 1, day: 1))!
        let rows = (0..<60).map { d in
            SeriesPoint(date: calendar.date(byAdding: .day, value: d, to: jan1)!, bytesIn: 10, bytesOut: 1, flows: 1)
        }
        let months = TrafficDatabase.bucket(rows, granularity: .month, from: jan1,
                                            to: calendar.date(byAdding: .month, value: 3, to: jan1)!, calendar: calendar)
        XCTAssertEqual(months.map(\.bytesIn), [310, 280, 10])
        let years = TrafficDatabase.bucket(rows, granularity: .year, from: jan1, to: calendar.date(byAdding: .day, value: 60, to: jan1)!, calendar: calendar)
        XCTAssertEqual(years.first?.flows, 60)
    }

    func testBaselineAndSpike() throws {
        var b: TrafficDatabase.Baseline?
        for i in 0..<48 { b = AnomalyEngine.update(b, with: 1_000_000 + Double(i % 5) * 50_000) }
        XCTAssertEqual(b!.mean, 1_100_000, accuracy: 30_000)
        XCTAssertGreaterThan(AnomalyEngine.zScore(20_000_000, b!, floor: 64_000), 3)
        XCTAssertLessThan(AnomalyEngine.zScore(1_150_000, b!, floor: 64_000), 3)
    }

    func testOpenAlertCountsAreGroupedFilteredAndWindowedInSQL() throws {
        let start = Date(timeIntervalSince1970: 1_900_000_000)
        _ = try db.addAlert(kind: "test", bundleID: "claude", appName: "Claude Code",
                            detail: "new", severity: 2, at: start.addingTimeInterval(10))
        let investigating = try db.addAlert(kind: "test", bundleID: "claude", appName: "Claude Code",
                                            detail: "investigating", severity: 2,
                                            at: start.addingTimeInterval(20))
        try db.setAlertTriageState(.investigating, ids: [investigating.id])
        let resolved = try db.addAlert(kind: "test", bundleID: "claude", appName: "Claude Code",
                                      detail: "resolved", severity: 2, at: start.addingTimeInterval(30))
        try db.setAlertTriageState(.resolved, ids: [resolved.id])
        _ = try db.addAlert(kind: "test", bundleID: "codex", appName: "Codex",
                            detail: "other", severity: 2, at: start.addingTimeInterval(40))
        _ = try db.addAlert(kind: "test", bundleID: "claude", appName: "Claude Code",
                            detail: "old", severity: 2, at: start.addingTimeInterval(-10))

        XCTAssertEqual(try db.openAlertCounts(since: start), [
            AgentOpenAlertCount(bundleID: "claude", appName: "Claude Code", count: 2),
            AgentOpenAlertCount(bundleID: "codex", appName: "Codex", count: 1),
        ])
        XCTAssertEqual(try db.openAlertCounts(since: start, focus: FocusScope(bundleIDs: ["claude"])), [
            AgentOpenAlertCount(bundleID: "claude", appName: "Claude Code", count: 2),
        ])
    }

    func testFirstContactAndPortRules() throws {
        final class NoActivity: ActivitySnapshotting { func idleDuration(bundleID: String) -> TimeInterval? { nil } }
        let engine = AnomalyEngine(db: db, activity: NoActivity())
        var settings = AnomalySettings(); settings.learningPeriod = 60
        engine.settings = { settings }
        var fired: [AlertRecord] = []
        engine.onAlert = { fired += $0 }

        try engine.observe([TrafficBatch(timestamp: 1000, records: [TrafficRecord(key: key("com.a", "a.com"), counters: FlowCounters(bytesIn: 1, bytesOut: 1, flows: 1))])])
        XCTAssertTrue(fired.isEmpty, "learning period suppresses alerts")
        try engine.observe([TrafficBatch(timestamp: 2000, records: [
            TrafficRecord(key: key("com.a", "cdn.a.com"), counters: FlowCounters(bytesIn: 1, bytesOut: 1, flows: 1)), // same registrable domain
            TrafficRecord(key: key("com.a", "evil.example", port: 4444), counters: FlowCounters(bytesIn: 1, bytesOut: 1, flows: 1)),
        ])])
        XCTAssertEqual(Set(fired.map(\.kind)), [AnomalyEngine.Kind.firstContact.rawValue, AnomalyEngine.Kind.nonStandardPort.rawValue])
        XCTAssertEqual(try db.alerts().count, 2)
    }
}

final class DatabaseLocationTests: XCTestCase {
    private func makeDir() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("loc-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func testAlwaysUsesApplicationSupport() {
        let support = makeDir(), group = makeDir()
        defer { for d in [support, group] { try? FileManager.default.removeItem(at: d) } }
        let url = TrafficDatabase.resolveURL(appSupport: support, group: group)
        XCTAssertEqual(url, support.appendingPathComponent("Flowlight/traffic.sqlite"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: group.appendingPathComponent("traffic.sqlite").path))
    }

    func testAdoptsADatabaseLeftInTheGroupContainer() throws {
        let support = makeDir(), group = makeDir()
        defer { for d in [support, group] { try? FileManager.default.removeItem(at: d) } }
        for suffix in ["", "-wal"] {
            try Data("db\(suffix)".utf8).write(to: group.appendingPathComponent("traffic.sqlite\(suffix)"))
        }
        let url = TrafficDatabase.resolveURL(appSupport: support, group: group)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "db")
        XCTAssertEqual(try String(contentsOf: URL(fileURLWithPath: url.path + "-wal"), encoding: .utf8), "db-wal")
        XCTAssertFalse(FileManager.default.fileExists(atPath: group.appendingPathComponent("traffic.sqlite").path))
    }

    func testKeepsTheExistingDatabaseWhenBothExist() throws {
        let support = makeDir(), group = makeDir()
        defer { for d in [support, group] { try? FileManager.default.removeItem(at: d) } }
        try FileManager.default.createDirectory(at: support.appendingPathComponent("Flowlight"), withIntermediateDirectories: true)
        try Data("current".utf8).write(to: support.appendingPathComponent("Flowlight/traffic.sqlite"))
        try Data("older".utf8).write(to: group.appendingPathComponent("traffic.sqlite"))
        let url = TrafficDatabase.resolveURL(appSupport: support, group: group)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "current")
    }
}
