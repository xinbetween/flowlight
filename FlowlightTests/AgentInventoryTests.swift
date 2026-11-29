import XCTest
@testable import Flowlight

final class AgentInventoryTests: XCTestCase {
    private let healthyInspection = AgentInspectionDiagnostics(
        available: true, enabled: true, running: true, certificateTrusted: true, setupFailed: false
    )

    private func summary(
        id: String,
        name: String,
        known: Bool = true,
        path: String = "",
        provider: String = "Anthropic",
        otherHost: String? = nil
    ) -> AgentSummary {
        let ai = FlowCounters(bytesIn: 400, bytesOut: 100, flows: 1)
        var destinations = [
            AgentDestination(
                label: "api.provider.test", ip: "203.0.113.10", provider: provider,
                protocols: ["https"], ports: "443", counters: ai
            ),
        ]
        var egress = FlowCounters()
        if let otherHost {
            egress = FlowCounters(bytesIn: 20, bytesOut: 10, flows: 1)
            destinations.append(AgentDestination(
                label: otherHost, ip: "203.0.113.11", provider: nil,
                protocols: ["https"], ports: "443", counters: egress
            ))
        }
        return AgentSummary(
            bundleID: id,
            name: name,
            vendor: known ? "Vendor" : nil,
            isKnown: known,
            appPath: path,
            ai: ai,
            egress: egress,
            providers: [(provider, ai)],
            destinations: destinations,
            alerts: 0
        )
    }

    private func alert(
        bundleID: String,
        appName: String,
        state: AlertTriageState = .new,
        detail: String = "Review this activity"
    ) -> AlertRecord {
        AlertRecord(
            id: 1,
            timestamp: Date(timeIntervalSince1970: 1_000),
            kind: "agent-test",
            bundleID: bundleID,
            appName: appName,
            detail: detail,
            severity: 2,
            state: state
        )
    }

    func testInstalledRecognizedGUIAgentIsInactiveWithoutTraffic() {
        let cursor = InstalledApps.App(
            name: "Cursor", bundleID: "com.todesktop.230313mzl4w4u92", path: "/Applications/Cursor.app"
        )

        let item = AgentInventoryBuilder.build(AgentInventoryInput(installedApps: [cursor])).first

        XCTAssertEqual(item?.name, "Cursor")
        XCTAssertEqual(item?.health, .inactive)
        XCTAssertEqual(item?.reasons, ["Installed on this Mac, with no traffic in the selected window."])
    }

    func testUppercaseStableIdentifierStillResolvesKnownAgent() throws {
        let cursor = InstalledApps.App(
            name: "Cursor", bundleID: "COM.TODESKTOP.230313MZL4W4U92", path: "/Applications/Cursor.app"
        )
        let item = try XCTUnwrap(AgentInventoryBuilder.build(AgentInventoryInput(installedApps: [cursor])).first)
        XCTAssertEqual(item.name, "Cursor")
        XCTAssertEqual(item.health, .inactive)
    }

    func testActiveInstalledAgentMergesWithTrafficAndCanBeHealthy() throws {
        let cursor = InstalledApps.App(
            name: "Cursor", bundleID: "com.todesktop.230313mzl4w4u92", path: "/Applications/Cursor.app"
        )
        let traffic = summary(id: cursor.bundleID, name: "Cursor", path: cursor.path, provider: "Cursor")

        let items = AgentInventoryBuilder.build(AgentInventoryInput(
            installedApps: [cursor],
            traffic: [traffic],
            routes: [cursor.bundleID: .observed],
            inspection: healthyInspection
        ))

        let item = try XCTUnwrap(items.first)
        XCTAssertEqual(items.count, 1)
        XCTAssertTrue(item.installed)
        XCTAssertTrue(item.observed)
        XCTAssertEqual(item.health, .healthy)
    }

    func testObservedKnownCLIAgentAppearsWithoutApplicationBundle() throws {
        let claude = summary(id: "claude", name: "Claude Code")

        let item = try XCTUnwrap(AgentInventoryBuilder.build(AgentInventoryInput(
            traffic: [claude],
            routes: ["claude": .observed],
            inspection: healthyInspection
        )).first)

        XCTAssertEqual(item.id, "claude")
        XCTAssertEqual(item.name, "Claude Code")
        XCTAssertFalse(item.installed)
        XCTAssertTrue(item.observed)
        XCTAssertEqual(item.health, .healthy)
    }

    func testKnownAliasesMergeAllTrafficEvidence() throws {
        let primary = summary(id: "claude", name: "Claude Code", provider: "Anthropic")
        let alias = summary(id: "claude-code", name: "Claude Code", provider: "OpenAI",
                            otherHost: "uploads.example")

        let item = try XCTUnwrap(AgentInventoryBuilder.build(AgentInventoryInput(
            traffic: [alias, primary],
            routes: ["claude-code": .observed],
            inspection: healthyInspection
        )).first)

        XCTAssertEqual(item.id, "claude")
        XCTAssertEqual(item.identities.first, "claude")
        XCTAssertTrue(item.identities.contains("claude-code"))
        XCTAssertTrue(item.identities.contains("Claude Code"))
        XCTAssertEqual(Set(item.trafficIdentities), ["claude", "claude-code"])
        XCTAssertFalse(item.trafficIdentities.contains("Claude Code"),
                       "display labels must not become exact traffic filters")
        XCTAssertEqual(item.summary?.total.total, primary.total.total + alias.total.total)
        XCTAssertEqual(Set(item.summary?.providers.map(\.name) ?? []), ["Anthropic", "OpenAI"])
        XCTAssertEqual(Set(item.summary?.destinations.map(\.label) ?? []),
                       ["api.provider.test", "uploads.example"])
        XCTAssertEqual(item.route, .observed)
    }

    func testPolicySelectionUsesStableIdentityPriority() throws {
        let primary = summary(id: "claude", name: "Claude Code", provider: "Anthropic")
        let alias = summary(id: "claude-code", name: "Claude Code", provider: "OpenAI",
                            otherHost: "uploads.example")
        let canonical = AgentPolicy(agentID: "claude", enabled: true,
                                    patterns: ["uploads.example"], enforce: true)
        let secondary = AgentPolicy(agentID: "claude-code", enabled: true, patterns: [], enforce: false)
        var forward: [String: AgentPolicy] = [:]
        forward[canonical.agentID] = canonical
        forward[secondary.agentID] = secondary
        var reverse: [String: AgentPolicy] = [:]
        reverse[secondary.agentID] = secondary
        reverse[canonical.agentID] = canonical

        let first = try XCTUnwrap(AgentInventoryBuilder.build(AgentInventoryInput(
            traffic: [primary, alias], policies: forward
        )).first)
        let second = try XCTUnwrap(AgentInventoryBuilder.build(AgentInventoryInput(
            traffic: [alias, primary], policies: reverse
        )).first)

        XCTAssertEqual(first.id, "claude")
        XCTAssertEqual(first.policy, second.policy)
        XCTAssertTrue(first.policy.enabled)
        XCTAssertTrue(first.policy.enforcing)
        XCTAssertEqual(first.policy.uncoveredDestinations, 0)
    }

    func testConfiguredKnownCLIAgentIsNotObserved() throws {
        let workspace = AgentWorkspace(agent: "codex", root: "~/.codex", isProject: false)

        let item = try XCTUnwrap(AgentInventoryBuilder.build(AgentInventoryInput(
            workspaces: [workspace],
            inspection: healthyInspection
        )).first)

        XCTAssertEqual(item.name, "Codex")
        XCTAssertTrue(item.configured)
        XCTAssertEqual(item.health, .notObserved)
        XCTAssertEqual(item.reasons.first,
                       "Configuration was found, but no traffic was observed in the selected window.")
    }

    @MainActor
    func testArchivedCodexSessionsOpenWithoutAnInventoryRow() async throws {
        let files = FileManager.default
        let fixture = files.temporaryDirectory.appendingPathComponent("agents-archive-\(UUID())", isDirectory: true)
        let root = fixture.appendingPathComponent("export", isDirectory: true)
        let archive = root.appendingPathComponent("archived_sessions", isDirectory: true)
        try files.createDirectory(at: archive, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: fixture) }

        let sessionID = UUID()
        let rollout = """
        {"type":"session_meta","timestamp":"2026-01-01T00:00:00.000Z","payload":{"id":"\(sessionID)"}}
        {"type":"event_msg","timestamp":"2026-01-01T00:00:01.000Z","payload":{"type":"user_message","message":"synthetic"}}

        """
        try rollout.write(to: archive.appendingPathComponent("rollout-test.jsonl"), atomically: true, encoding: .utf8)

        let replay = ReplayService(storageURL: fixture.appendingPathComponent("replay.sqlite"))
        defer { if replay.grantedRoot != nil { replay.revokeCodexAccess() } }
        let inventory = AgentInventoryBuilder.build(AgentInventoryInput())
        let navigation = AppNavigation()
        navigation.show(.agents)
        func shortcut() -> (@MainActor () -> Void)? {
            AgentSessionsShortcut.openAction(hasFolderAccess: replay.grantedRoot != nil, inventory: inventory,
                                             navigation: navigation)
        }
        XCTAssertTrue(inventory.isEmpty)
        XCTAssertNil(shortcut())

        replay.grantCodexAccess(to: root, backfill: true)
        for _ in 0..<250 where replay.sessions.isEmpty {
            try await Task.sleep(for: .milliseconds(20))
        }
        let indexed = try XCTUnwrap(replay.sessions.first)
        XCTAssertEqual(indexed.id, sessionID)
        XCTAssertEqual(indexed.eventCount, 1)

        try XCTUnwrap(shortcut())()
        XCTAssertEqual(navigation.agentDetailPath, ["codex"])
        XCTAssertEqual(navigation.agentDetailTab, .sessions)
        navigation.openAgentSession(indexed.id)
        XCTAssertEqual(navigation.replaySessionID, sessionID)

        navigation.goBackInAgents()
        XCTAssertNil(navigation.replaySessionID)
        XCTAssertEqual(navigation.agentDetailTab, .sessions)
        navigation.goBackInAgents()
        XCTAssertTrue(navigation.agentDetailPath.isEmpty)

        replay.revokeCodexAccess()
        XCTAssertNil(shortcut())
    }

    @MainActor
    func testExistingCodexInventoryRouteSuppressesStandaloneSessionsShortcut() {
        let navigation = AppNavigation()
        let cursor = InstalledApps.App(
            name: "Cursor", bundleID: "com.todesktop.230313mzl4w4u92", path: "/Applications/Cursor.app"
        )
        let unrelated = AgentInventoryBuilder.build(AgentInventoryInput(installedApps: [cursor]))
        XCTAssertNotNil(AgentSessionsShortcut.openAction(hasFolderAccess: true, inventory: unrelated,
                                                         navigation: navigation))

        let codex = summary(id: "CODEX", name: "Codex", provider: "OpenAI")
        let withCodex = AgentInventoryBuilder.build(AgentInventoryInput(installedApps: [cursor], traffic: [codex]))
        XCTAssertTrue(AgentSessionsShortcut.supportsReplay(for: [codex.bundleID]))
        XCTAssertNil(AgentSessionsShortcut.openAction(hasFolderAccess: true, inventory: withCodex,
                                                      navigation: navigation))
    }

    func testAutoDiscoversNonBrowserProviderClient() throws {
        let script = summary(id: "python3", name: "Research worker", known: false, provider: "OpenAI")

        let item = try XCTUnwrap(AgentInventoryBuilder.build(AgentInventoryInput(
            traffic: [script], inspection: .unavailable
        )).first)

        XCTAssertEqual(item.id, "python3")
        XCTAssertTrue(item.autoDiscovered)
        XCTAssertEqual(item.health, .limitedVisibility)
    }

    func testSavedPolicyKeepsQuietAgentVisibleWithStableCatalogID() throws {
        let policy = AgentPolicy(agentID: "claude-code", patterns: ["github.com"])
        let quiet = try XCTUnwrap(AgentInventoryBuilder.build(AgentInventoryInput(
            policies: [policy.agentID: policy]
        )).first)
        XCTAssertEqual(quiet.id, "claude")
        XCTAssertEqual(quiet.name, "Claude Code")
        XCTAssertTrue(quiet.policy.enabled)

        let observed = try XCTUnwrap(AgentInventoryBuilder.build(AgentInventoryInput(
            traffic: [summary(id: "claude-code", name: "Claude Code")],
            policies: [policy.agentID: policy]
        )).first)
        XCTAssertEqual(observed.id, quiet.id, "catalog row identity must not change with the observed alias")
    }

    func testAgentScopedGuardrailKeepsQuietAgentVisibleForDeepLinks() throws {
        let item = try XCTUnwrap(AgentInventoryBuilder.build(AgentInventoryInput(
            guardrailAgentIDs: ["quiet-worker"]
        )).first)

        XCTAssertEqual(item.id, "quiet-worker")
        XCTAssertTrue(item.identities.contains("quiet-worker"))
        XCTAssertEqual(item.trafficIdentities, ["quiet-worker"])
        XCTAssertFalse(item.observed)
    }

    func testUnknownObservedAgentAndSavedPolicyMergeIntoOneRow() throws {
        let policy = AgentPolicy(agentID: "custom-worker", enabled: true, patterns: ["api.example"])
        let items = AgentInventoryBuilder.build(AgentInventoryInput(
            traffic: [summary(id: "custom-worker", name: "Custom worker", known: false)],
            policies: [policy.agentID: policy]
        ))

        let item = try XCTUnwrap(items.first)
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(item.id, "custom-worker")
        XCTAssertTrue(item.policy.enabled)
    }

    func testBrowserProviderTrafficIsExcluded() {
        let browser = summary(
            id: "com.google.Chrome", name: "Chrome", known: false, provider: "OpenAI"
        )
        let installed = InstalledApps.App(
            name: "Safari", bundleID: "com.apple.Safari", path: "/System/Applications/Safari.app"
        )

        XCTAssertTrue(AgentInventoryBuilder.build(AgentInventoryInput(
            installedApps: [installed], traffic: [browser]
        )).isEmpty)
    }

    func testStaleAndFailedRoutesNeedAttention() throws {
        let claude = summary(id: "claude", name: "Claude Code")
        let stale = try XCTUnwrap(AgentInventoryBuilder.build(AgentInventoryInput(
            traffic: [claude], routes: ["claude": .stale], inspection: healthyInspection
        )).first)
        let failed = try XCTUnwrap(AgentInventoryBuilder.build(AgentInventoryInput(
            traffic: [claude], routes: ["Claude Code": .failed], inspection: healthyInspection
        )).first)

        XCTAssertEqual(stale.health, .attention)
        XCTAssertTrue(stale.reasons.contains("The saved Flowlight route was not observed in this window."))
        XCTAssertEqual(failed.health, .attention)
        XCTAssertTrue(failed.reasons.contains("Flowlight could not establish the requested route."))
    }

    func testMissingCertificateTrustNeedsSetup() throws {
        let inspection = AgentInspectionDiagnostics(
            available: true, enabled: true, running: true, certificateTrusted: false, setupFailed: false
        )
        let item = try XCTUnwrap(AgentInventoryBuilder.build(AgentInventoryInput(
            traffic: [summary(id: "claude", name: "Claude Code")],
            routes: ["claude": .observed],
            inspection: inspection
        )).first)

        XCTAssertEqual(item.health, .needsSetup)
        XCTAssertTrue(item.reasons.contains("The HTTPS inspection certificate is not trusted."))
    }

    func testPolicyCoverageAndUnresolvedAlertsNeedAttention() throws {
        let traffic = summary(id: "claude", name: "Claude Code", otherHost: "uploads.example")
        let policy = AgentPolicy(agentID: "claude", enabled: true, patterns: ["github.com"], enforce: true)
        let item = try XCTUnwrap(AgentInventoryBuilder.build(AgentInventoryInput(
            traffic: [traffic],
            routes: ["claude": .observed],
            inspection: healthyInspection,
            policies: ["claude": policy],
            alerts: [
                alert(bundleID: "claude", appName: "Claude Code"),
                alert(bundleID: "claude", appName: "Claude Code", state: .investigating),
                alert(bundleID: "claude", appName: "Claude Code", state: .resolved),
            ]
        )).first)

        XCTAssertEqual(item.policy.uncoveredDestinations, 1)
        XCTAssertEqual(item.unresolvedAlerts, 2, "new and investigating alerts remain open; resolved alerts do not")
        XCTAssertEqual(item.health, .attention)
        XCTAssertTrue(item.reasons.contains("One observed destination is outside its policy."))
        XCTAssertTrue(item.reasons.contains("2 unresolved alerts need review."))
    }

    func testGroupedAlertCountsMatchAliasesWithoutDoubleCounting() throws {
        let item = try XCTUnwrap(AgentInventoryBuilder.build(AgentInventoryInput(
            traffic: [summary(id: "claude", name: "Claude Code")],
            routes: ["claude": .observed],
            inspection: healthyInspection,
            openAlertCounts: [
                AgentOpenAlertCount(bundleID: "claude", appName: "Claude Code", count: 3),
            ]
        )).first)

        XCTAssertEqual(item.unresolvedAlerts, 3,
                       "one grouped row matching both process and display aliases must only be counted once")
    }

    func testClaudeDesktopAndCodeKeepDistinctInventoryEvidence() throws {
        let items = AgentInventoryBuilder.build(AgentInventoryInput(
            traffic: [
                summary(id: "com.anthropic.claudefordesktop", name: "Claude"),
                summary(id: "claude", name: "Claude Code"),
            ],
            routes: ["Claude": .stale, "claude": .observed],
            openAlertCounts: [
                AgentOpenAlertCount(bundleID: "com.anthropic.claudefordesktop", appName: "Claude", count: 2),
            ]
        ))

        let desktop = try XCTUnwrap(items.first { $0.name == "Claude" })
        let code = try XCTUnwrap(items.first { $0.name == "Claude Code" })
        XCTAssertEqual(desktop.unresolvedAlerts, 2)
        XCTAssertEqual(desktop.route, .stale)
        XCTAssertEqual(code.unresolvedAlerts, 0)
        XCTAssertEqual(code.route, .observed)
        XCTAssertNotEqual(AgentCatalog.identityComparisonKey("Claude"),
                          AgentCatalog.identityComparisonKey("claude"))
    }

    func testDisabledProviderExemptionCountsProviderOutsidePolicy() throws {
        let traffic = summary(id: "claude", name: "Claude Code")
        let policy = AgentPolicy(agentID: "claude", enabled: true, allowAIProviders: false,
                                 patterns: [], enforce: true)
        let item = try XCTUnwrap(AgentInventoryBuilder.build(AgentInventoryInput(
            traffic: [traffic], routes: ["claude": .observed], inspection: healthyInspection,
            policies: ["claude": policy]
        )).first)

        XCTAssertEqual(item.policy.uncoveredDestinations, 1)
        XCTAssertEqual(item.health, .attention)
    }

    func testGroupedDestinationCoverageUsesEveryIPAndProviderClassificationAcrossAliases() throws {
        let outside = "203.0.113.1"
        func row(_ identity: String, _ host: String, _ ip: String, owner: String = "") -> BreakdownRow {
            BreakdownRow(bundleID: identity, appName: "Claude Code", appPath: "", domain: host, remoteIP: ip,
                         ports: "443", protocols: "https", counters: .init(bytesOut: 1, flows: 1), owner: owner)
        }
        let traffic = AgentsModel.build(rows: [
            row("claude", "shared.example", "192.0.2.1"),
            row("claude", "shared.example", outside),
            row("claude-code", "shared.example", "192.0.2.2"),
        ], alerts: [])
        // Inject competing owner evidence for the same hostless IP from each alias. The display label and primary
        // provider are presentation fields and cannot exempt the other endpoint.
        var summaries = traffic
        for index in summaries.indices {
            let isProvider = summaries[index].bundleID == "claude"
            summaries[index].destinations.append(.init(
                label: isProvider ? "OpenAI" : "Carrier", ip: "203.0.113.2", provider: isProvider ? "OpenAI" : nil,
                protocols: ["https"], ports: "443", counters: .init(bytesOut: 1, flows: 1), hasHostname: false
            ))
        }
        let policy = AgentPolicy(agentID: "claude-code", patterns: ["192.0.2.0/24"])
        let item = try XCTUnwrap(AgentInventoryBuilder.build(.init(traffic: summaries, policies: [policy.agentID: policy])).first)
        let destinations = try XCTUnwrap(item.summary).destinations
        XCTAssertEqual(destinations.count, 2)
        let shared = try XCTUnwrap(destinations.first { $0.label == "shared.example" })
        XCTAssertEqual(Set(shared.representedEndpoints.map(\.ip)), ["192.0.2.1", "192.0.2.2", outside])
        XCTAssertEqual(shared.counters.bytesOut, 3)
        XCTAssertEqual(item.policy.status(for: shared), .mixed)
        let hostless = try XCTUnwrap(destinations.first(where: \.isUnnamed))
        XCTAssertEqual(hostless.allowPattern, "203.0.113.2")
        XCTAssertEqual(Set(hostless.representedEndpoints.map(\.isProvider)), [true, false])
        XCTAssertEqual(item.policy.status(for: hostless), .mixed)
        XCTAssertEqual(item.policy.uncoveredDestinations, 2)
    }

    func testFullSQLitePolicyEvidenceClassifiesVisibleGroupsAndCountsOmittedDestinations() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("policy-projection-\(UUID()).sqlite")
        let db = try TrafficDatabase(url: url)
        let timestamp: Int64 = 1_800_000_000
        let from = Date(timeIntervalSince1970: Double(timestamp))
        func record(_ agent: String, _ host: String, _ ip: String, bytes: Int64) -> (Int64, FlowKey, FlowCounters) {
            (timestamp, FlowKey(pid: 1, bundleID: agent, appName: "Claude Code", appPath: "", remoteIP: ip,
                                domain: host, port: 443, transport: .tcp, appProtocol: "https"),
             FlowCounters(bytesOut: bytes, flows: 1))
        }
        try db.insertAggregates("agg_1m", [
            record("claude", "shared.example", "192.0.2.1", bytes: 900),
            record("claude", "shared.example", "203.0.113.1", bytes: 1),
            record("claude", "hidden.example", "203.0.113.2", bytes: 1),
            record("claude-code", "shared.example", "192.0.2.2", bytes: 700),
            record("claude-code", "shared.example", "203.0.113.3", bytes: 1),
            record("claude-code", "api.anthropic.com", "203.0.113.4", bytes: 10),
        ])
        let projection = try db.agentTrafficProjection(.minute, from: from, to: from.addingTimeInterval(60), limit: 1)
        let traffic = try AgentsModel.build(projection: projection, cancellation: TrafficReadCancellation())
        let policy = AgentPolicy(agentID: "claude-code", allowAIProviders: false, patterns: ["192.0.2.0/24"])
        var input = AgentInventoryInput(traffic: traffic, policies: [policy.agentID: policy],
                                        policyEndpoints: projection.policyEndpoints)
        let item = try XCTUnwrap(AgentInventoryBuilder.build(input).first)
        let merged = try XCTUnwrap(item.summary)
        XCTAssertEqual(merged.total.bytesOut, 1613)
        XCTAssertEqual(merged.omittedRelationships, 4)
        XCTAssertEqual(merged.destinations.map(\.label), ["shared.example"])
        let visible = try XCTUnwrap(merged.destinations.first)
        XCTAssertEqual(item.policy.status(for: visible), .mixed)
        XCTAssertEqual(item.policy.uncoveredKeys, ["shared.example", "hidden.example", "api.anthropic.com"])
        XCTAssertEqual(item.policy.uncoveredDestinations, 3)
        XCTAssertFalse(item.policy.isPartial)

        input.policyEndpoints = nil
        let partial = try XCTUnwrap(AgentInventoryBuilder.build(input).first).policy
        XCTAssertEqual(partial.status(for: visible), .allowed)
        XCTAssertEqual(partial.uncoveredDestinations, 0)
        XCTAssertTrue(partial.isPartial)
    }

    func testReasonsHaveStableEvidenceRouteInspectionPolicyAlertOrder() throws {
        let traffic = summary(id: "claude", name: "Claude Code", otherHost: "uploads.example")
        let policy = AgentPolicy(agentID: "claude", enabled: true, patterns: [], enforce: false)
        let item = try XCTUnwrap(AgentInventoryBuilder.build(AgentInventoryInput(
            traffic: [traffic],
            routes: ["claude": .stale],
            inspection: healthyInspection,
            policies: ["claude": policy],
            alerts: [alert(bundleID: "claude", appName: "Claude Code")]
        )).first)

        XCTAssertEqual(item.reasons, [
            "Traffic was observed in the selected window.",
            "The saved Flowlight route was not observed in this window.",
            "No inspected requests were observed in this window.",
            "One observed destination is outside its policy.",
            "One unresolved alert needs review.",
        ])
    }

    func testDisplayTextRedactsPathsEndpointsSecretsAndAlertDetails() throws {
        let secretPath = "/Users/alice/private/token-123/.claude"
        let gateway = AgentGatewayConfig(
            agent: "claude",
            endpoint: AgentGatewayConfig.Endpoint(scheme: "https", host: "secret.internal", port: 9443),
            source: secretPath + "/settings.json",
            sourceKey: "env.ANTHROPIC_BASE_URL"
        )
        let workspace = AgentWorkspace(
            agent: "claude", root: secretPath, isProject: false, gateways: [gateway]
        )
        let item = try XCTUnwrap(AgentInventoryBuilder.build(AgentInventoryInput(
            traffic: [summary(id: "claude", name: "Claude Code", path: secretPath + "/claude")],
            workspaces: [workspace],
            routes: ["claude": .failed],
            inspection: healthyInspection,
            alerts: [alert(
                bundleID: "claude", appName: "Claude Code",
                detail: "Bearer sk-secret-value at \(secretPath) via https://secret.internal:9443"
            )]
        )).first)

        for secret in [secretPath, "token-123", "secret.internal", "9443", "sk-secret-value", "Bearer"] {
            XCTAssertFalse(item.displayText.contains(secret), "display text leaked \(secret)")
        }
        XCTAssertTrue(item.displayText.contains("Attention"))
        XCTAssertEqual(item.appPath, secretPath + "/claude", "the path remains available only for icon loading")
    }
}
