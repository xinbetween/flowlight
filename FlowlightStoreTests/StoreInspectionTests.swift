import Network
import Security
import SwiftUI
import XCTest
@testable import Flowlight

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int {
        lock.lock(); defer { lock.unlock() }
        return count
    }

    func increment() {
        lock.lock(); count += 1; lock.unlock()
    }
}

@MainActor
final class StoreInspectionTests: XCTestCase {
    func testApprovedMCPRootsUseBoundedFilesAndCanonicalOwners() throws {
        let project = try makeMCPProject()
        defer { try? FileManager.default.removeItem(at: project) }
        let config = project.appendingPathComponent(".cursor", isDirectory: true)
        try FileManager.default.createDirectory(at: config, withIntermediateDirectories: false)
        try Data(#"{"mcpServers":{"editor":{"command":"/opt/bin/local-mcp"}}}"#.utf8)
            .write(to: config.appendingPathComponent("mcp.json"))
        try Data(repeating: 0x20, count: ApprovedMCPConfigReader.maxFileBytes + 1)
            .write(to: config.appendingPathComponent("settings.json"))
        let outside = project.appendingPathComponent("unsupported.json")
        try Data(#"{"mcpServers":{"outside":{"command":"another-server"}}}"#.utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(at: config.appendingPathComponent("mcp_servers.json"),
                                                   withDestinationURL: outside)
        let direct = AgentWorkspaceScanner.scanApprovedMCP(roots: [config])
        XCTAssertEqual(direct.map(\.name), ["editor"])
        XCTAssertEqual(direct.first?.root, config.path)
        XCTAssertEqual(direct.first?.agentID, AgentCatalog.knownAgent(identity: "cursor")?.canonicalID)

        let projectServers = AgentWorkspaceScanner.scanApprovedMCP(roots: [project])
        XCTAssertEqual(Set(projectServers.map(\.name)), ["localDocs", "editor"])
        let remote = try XCTUnwrap(projectServers.first { $0.name == "localDocs" })
        XCTAssertEqual(remote.agentID, "claude")
        XCTAssertEqual(remote.endpoint?.host, "mcp.example.test")
        XCTAssertEqual(remote.endpoint?.port, 8443)
        XCTAssertNil(remote.command)
        XCTAssertTrue(AgentWorkspaceScanner.scanApprovedMCP(roots: [project], cancelled: { true }).isEmpty)
    }

    func testStoreCaptureMatchesOnlyVerifiedUnambiguousMCPEvidence() throws {
        let first = try makeMCPProject()
        let second = try makeMCPProject(name: "conflict")
        defer { try? FileManager.default.removeItem(at: first); try? FileManager.default.removeItem(at: second) }
        let attributor = AgentAttributor(processLookup: { _ in nil })
        var revision = attributor.beginApprovedMCPRefresh(invalidate: true)
        attributor.publishApprovedMCP(AgentWorkspaceScanner.scanApprovedMCP(roots: [first]), revision: revision)
        let key = FlowKey(pid: 42, bundleID: "claude", appName: "Claude Code", appPath: "/usr/local/bin/claude",
                          remoteIP: "192.0.2.12", domain: "MCP.Example.Test.", port: 8443,
                          transport: .tcp, appProtocol: "https")
        func label(_ key: FlowKey, verified: Bool = true) -> String? {
            let batch = TrafficBatch(timestamp: 1, records: [TrafficRecord(key: key, counters: FlowCounters(flows: 1))])
            return attributor.enrich([batch], verifiedCaptureOwners: verified).first?.records.first?.key.mcpServer
        }
        XCTAssertEqual(label(key), "localDocs")
        XCTAssertNil(label(key, verified: false))
        var changed = key
        changed.bundleID = "com.example.other"
        XCTAssertNil(label(changed), "a matching display name and destination do not identify the connection owner")
        changed = key
        changed.port = 443
        XCTAssertNil(label(changed))

        let config = first.appendingPathComponent(".claude", isDirectory: true)
        try FileManager.default.createDirectory(at: config, withIntermediateDirectories: false)
        try Data(#"{"mcpServers":{"localFiles":{"command":"/opt/bin/local-mcp","args":["--secret=ignored"]}}}"#.utf8)
            .write(to: config.appendingPathComponent("settings.json"))
        revision = attributor.beginApprovedMCPRefresh(invalidate: true)
        attributor.publishApprovedMCP(AgentWorkspaceScanner.scanApprovedMCP(roots: [first]), revision: revision)
        changed = key
        changed.domain = "files.example.test"
        changed.bundleID = "local-mcp"
        changed.appPath = "/opt/bin/local-mcp"
        XCTAssertNil(label(changed), "a command signature without verified agent lineage is insufficient")
        changed.parentAgent = "claude-code"
        XCTAssertEqual(label(changed), "localFiles")
        changed.appPath = "/other/bin/local-mcp"
        XCTAssertNil(label(changed), "an absolute configured command must match its verified path")
        changed.appPath = "/opt/bin/local-mcp-other"
        XCTAssertNil(label(changed), "prefixes are not executable evidence")

        revision = attributor.beginApprovedMCPRefresh(invalidate: true)
        attributor.publishApprovedMCP(AgentWorkspaceScanner.scanApprovedMCP(roots: [first, second]), revision: revision)
        XCTAssertNil(label(key), "disagreeing approved projects must never be selected by scan order")
    }

    func testApprovedMCPSnapshotRevocationRejectsLateWorkAndExpires() throws {
        let project = try makeMCPProject()
        defer { try? FileManager.default.removeItem(at: project) }
        let servers = AgentWorkspaceScanner.scanApprovedMCP(roots: [project])
        let attributor = AgentAttributor(processLookup: { _ in nil })
        let owner = ApprovedMCPOwner(bundleID: "claude", parentAgent: nil, executablePath: "/bin/claude")
        func label(now: TimeInterval) -> String? {
            attributor.approvedMCPLabel(owner: owner, host: "mcp.example.test", port: 8443, now: now)
        }
        let old = attributor.beginApprovedMCPRefresh(invalidate: true)
        attributor.publishApprovedMCP(servers, revision: old, now: 1)
        XCTAssertEqual(label(now: 2), "localDocs")
        XCTAssertNil(label(now: 31))

        let new = attributor.beginApprovedMCPRefresh(invalidate: true)
        XCTAssertNil(label(now: 3))
        attributor.publishApprovedMCP(servers, revision: old, now: 4)
        XCTAssertNil(label(now: 5))
        attributor.publishApprovedMCP(servers, revision: new, now: 5)
        XCTAssertEqual(label(now: 6), "localDocs")

        try FileManager.default.removeItem(at: project)
        let lostAccess = attributor.beginApprovedMCPRefresh(invalidate: false)
        attributor.publishApprovedMCP(AgentWorkspaceScanner.scanApprovedMCP(roots: [project]), revision: lostAccess, now: 7)
        XCTAssertNil(label(now: 8))

        let suite = "mcp-forget-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = AgentWorkspaceStore(defaults: defaults)
        store.startApprovedMCPAttribution(using: attributor)
        let beforeForget = attributor.beginApprovedMCPRefresh(invalidate: true)
        attributor.publishApprovedMCP(servers, revision: beforeForget, now: 8)
        XCTAssertEqual(label(now: 9), "localDocs")
        store.forget()
        attributor.publishApprovedMCP(servers, revision: beforeForget, now: 10)
        XCTAssertNil(label(now: 11))
    }

    func testInspectMCPLabelUsesVerifiedOwnerAndStaysOutOfPolicyOwner() async throws {
        let project = try makeMCPProject()
        defer { try? FileManager.default.removeItem(at: project) }
        let attributor = AgentAttributor(processLookup: { _ in nil })
        let revision = attributor.beginApprovedMCPRefresh(invalidate: true)
        attributor.publishApprovedMCP(AgentWorkspaceScanner.scanApprovedMCP(roots: [project]), revision: revision)
        let recorder = InspectionRecorder(mcpDisplayAttributor: attributor)
        let identity = ProxyClientIdentity(pid: 42, bundleID: "claude", name: "Claude Code", path: "/opt/bin/claude",
                                           agentBundleID: "claude", agentName: "Claude Code")
        let owner = recorder.owner(for: identity)
        XCTAssertEqual(owner.agent, "claude")
        XCTAssertNil(owner.mcpServer, "server-scoped policy must still receive only filter-supplied attribution")
        let request = Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"write"}}"#.utf8)
        let rules = [Guardrail(agent: "claude", server: "localDocs", tool: "write")]
        XCTAssertNil(GuardrailEngine.refuse(jsonrpc: request, guardrails: rules, agent: "claude", server: owner.mcpServer))
        XCTAssertNotNil(GuardrailEngine.refuse(jsonrpc: request, guardrails: rules, agent: "claude", server: "localDocs"))
        let emitted = expectation(description: "verified MCP exchange recorded")
        recorder.onExchange = { exchange in
            XCTAssertEqual(exchange.agent, "claude")
            XCTAssertEqual(exchange.mcpServer, "localDocs")
            XCTAssertEqual(exchange.via, "localDocs MCP")
            emitted.fulfill()
        }
        let flow = ProxyFlow(host: "mcp.example.test", port: 8443, clientAddress: "127.0.0.1", clientPort: 51515,
                             owner: owner, inspected: false, scheme: "https")
        recorder.flowStarted(flow)
        recorder.flowEnded(flow, note: "fixture")
        await fulfillment(of: [emitted], timeout: 2)
    }

    private func makeMCPProject(name: String = "localDocs") throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("mcp-approved-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let json = #"{"mcpServers":{"\#(name)":{"url":"https://user:secret@mcp.example.test:8443/mcp?token=secret"},"ignored":{"enabled":false,"url":"https://mcp.example.test:8443/mcp"}},"projects":{"/outside":{"mcpServers":{"ignored":{"url":"https://mcp.example.test:8443/mcp"}}}}}"#
        do { try Data(json.utf8).write(to: root.appendingPathComponent(".mcp.json")) }
        catch { try? FileManager.default.removeItem(at: root); throw error }
        return root
    }

    func testStoreCapabilityBoundarySupportsInspectionWithoutDeveloperAutomation() {
        let capabilities = ProductCapabilities.current
        XCTAssertTrue(capabilities.proxyInspection)
        XCTAssertTrue(capabilities.manualCertificateTrust)
        XCTAssertTrue(capabilities.trustedProxyAttribution)
        XCTAssertTrue(capabilities.guardrails)
        XCTAssertTrue(capabilities.mocks)
        XCTAssertTrue(capabilities.requestRewrites)
        XCTAssertFalse(capabilities.automaticSystemProxy)
        XCTAssertFalse(capabilities.automaticExternalAppConfiguration)
        XCTAssertTrue(capabilities.responseTransforms)
        XCTAssertEqual(capabilities.responseTransformMode, .bodyReplacement)
        XCTAssertFalse(capabilities.scriptPlugins)
        XCTAssertTrue(capabilities.providerProfiles)
        XCTAssertEqual(InspectionController.defaultScope, .agents)
    }

    func testStorePluginSettingsOfferOnlyBuiltInRules() throws {
        let builtIns = PluginEngine.builtInManifests
        var disabled = try XCTUnwrap(builtIns.first)
        disabled.enabled = false
        let native = [disabled] + builtIns.dropFirst()
        let imported = PluginManifest(id: "test.imported", name: "Imported", version: "1.0", kind: .traffic,
                                      source: .installed, description: "Test package", privacySummary: "Metadata only")
        var thirdPartyScript = imported
        thirdPartyScript.id = "test.script"
        thirdPartyScript.publisher = .thirdParty
        thirdPartyScript.script = "function evaluate() { return []; }"

        XCTAssertEqual(PluginSettingsView.manageableManifests(native + [imported, thirdPartyScript]), native)
    }

    func testStoreProviderProfilesScopeLiveAndBackfilledAdvisoryFindings() throws {
        let suite = "flowlight-store-provider-profiles-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let db = try TrafficDatabase(url: directory.appendingPathComponent("capture.sqlite"))
        let store = ProviderProfileStore(defaults: defaults)
        store.installRuntimeSink { profiles in db.async { $0.replaceProviderProfiles(profiles) } }
        let scopedPlugin = "traffic.risky-method"
        let defaultPlugin = "traffic.large-upload"
        let imported = PluginManifest(id: "test.imported", name: "Imported", version: "1", kind: .traffic,
                                      source: .installed, description: "", privacySummary: "",
                                      script: "function evaluate() { return [{title: 'Must not run', summary: 'Fixture', severity: 'high'}]; }")
        try db.sync { try $0.savePluginManifest(imported) }

        func insert(host: String = "api.example.test", path: String = "/v1/items", port: Int = 443,
                    started: Date = Date()) throws -> Int64 {
            try db.sync { db in
                try db.insertExchange(HTTPExchange(
                    started: started, duration: 0.1, scheme: "https", host: host, port: port, method: "DELETE", path: path,
                    status: 200, requestHeaders: [], requestBody: Data(), requestSize: 700_000, requestTruncated: false,
                    responseHeaders: [], responseBody: Data(), responseSize: 0, responseTruncated: false,
                    contentType: "", pid: 42, bundleID: "com.example.client", appName: "Client", toolCalls: []
                ))
            }
        }

        func findings(_ id: Int64) throws -> Set<String> {
            try db.sync { Set(try $0.pluginFindings(exchangeIDs: [id], visibleOnly: false)[id, default: []].map(\.pluginID)) }
        }

        let before = try insert(host: "outside.example.test")
        let older = try insert(host: "outside.example.test", started: Date().addingTimeInterval(-30 * 86_400))
        XCTAssertEqual(try findings(before), [scopedPlugin, defaultPlugin])
        XCTAssertEqual(try findings(older), [scopedPlugin, defaultPlugin])
        var first = ProviderProfile(name: "Example API", provider: .flowlight,
                                    endpoint: "https://API.example.test/v1/items", pluginIDs: [scopedPlugin])
        let second = ProviderProfile(name: "Other allowed origin", provider: .flowlight,
                                     endpoint: "https://allowed.example.test:8443", pluginIDs: [scopedPlugin])
        try store.save(first)
        try store.save(second)
        XCTAssertEqual(ProviderProfileStore(defaults: defaults).profiles, [first, second])

        let match = try insert(path: "/v1/items?view=summary")
        let secondMatch = try insert(host: "allowed.example.test", path: "/anything", port: 8443)
        let wrongHost = try insert(host: "api.example.test.other.test")
        let wrongPath = try insert(path: "/v1/items-extra")
        let wrongPort = try insert(port: 8443)
        for id in [match, secondMatch] { XCTAssertEqual(try findings(id), [scopedPlugin, defaultPlugin]) }
        for id in [wrongHost, wrongPath, wrongPort] { XCTAssertEqual(try findings(id), [defaultPlugin]) }

        XCTAssertEqual(try findings(before), [scopedPlugin, defaultPlugin])
        XCTAssertEqual(try db.sync { try $0.backfillPluginFindings() }, 8)
        XCTAssertEqual(try findings(before), [defaultPlugin])
        XCTAssertEqual(try findings(older), [scopedPlugin, defaultPlugin])
        for id in [match, secondMatch] { XCTAssertEqual(try findings(id), [scopedPlugin, defaultPlugin]) }
        for id in [wrongHost, wrongPath, wrongPort] { XCTAssertEqual(try findings(id), [defaultPlugin]) }
        XCTAssertEqual(try db.sync { try $0.exchanges(since: .distantPast, limit: 20).count }, 7)

        first.enabled = false
        try store.save(first)
        let disabled = try insert()
        XCTAssertEqual(try findings(disabled), [defaultPlugin])
        try store.remove(id: second.id)
        let unscoped = try insert()
        XCTAssertEqual(try findings(unscoped), [scopedPlugin, defaultPlugin])
    }

    func testStoreProviderProfileSaveRejectsUnsupportedFields() throws {
        let suite = "flowlight-store-profile-validation-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ProviderProfileStore(defaults: defaults)
        var profile = ProviderProfile(name: "Local", provider: .flowlight, endpoint: "http://[::1]:8080",
                                      pluginIDs: ["traffic.risky-method"])
        try store.save(profile)
        let saved = profile
        for endpoint in [nil, "http://remote.example.test", "https://example.test:0", "https://example.test:65536",
                         "https://user@example.test", "https://example.test/?search=foo", "https://example.test/#anchor"] {
            profile.endpoint = endpoint
            XCTAssertThrowsError(try store.save(profile), "invalid endpoint \(endpoint ?? "nil")")
        }
        profile = saved
        profile.pluginIDs = ["test.imported"]
        XCTAssertThrowsError(try store.save(profile))
        profile.pluginIDs = []
        XCTAssertThrowsError(try store.save(profile))
        profile = saved
        profile.provider = .custom
        XCTAssertThrowsError(try store.save(profile))
        profile = saved
        profile.configuration = ["policy": "strict"]
        XCTAssertThrowsError(try store.save(profile))
        profile.configuration = [:]
        profile.credentialReference = "keychain:fixture/account"
        XCTAssertThrowsError(try store.save(profile))
        XCTAssertEqual(store.profiles, [saved])
        XCTAssertEqual(ProviderProfileStore(defaults: defaults).profiles, [saved])
    }

    func testStoreGuidanceIncludesBothCaptureSourcesAndAppStoreUpdates() throws {
        let capture = try XCTUnwrap(FeatureGuide.all.first { $0.id == "capture" }).searchText
        XCTAssertTrue(capture.contains("network extension"))
        XCTAssertTrue(capture.contains("nettop sampler"))
        let updates = try XCTUnwrap(FeatureGuide.all.first { $0.id == "updates" }).searchText
        XCTAssertTrue(updates.contains("app store"))
        XCTAssertFalse(updates.contains("homebrew"))
    }

    func testStoreHostnameGuideUsesTheContentFilterInsteadOfDeveloperPacketSetup() throws {
        let guide = try XCTUnwrap(FeatureGuide.all.first { $0.id == "hostnames" })
        let guidance = guide.searchText

        XCTAssertTrue(guidance.contains("content filter"), guidance)
        XCTAssertTrue(guidance.contains("reverse dns"), guidance)
        for developerOnlyTerm in ["packet-capture", "helper permission", "read hostnames from the network"] {
            XCTAssertFalse(guidance.contains(developerOnlyTerm), guidance)
        }
    }

    func testStoreDataGuideUsesSandboxedDeletionGuidance() throws {
        let guide = try XCTUnwrap(FeatureGuide.all.first { $0.id == "data" })
        let guidance = guide.searchText

        XCTAssertTrue(guidance.contains("sandboxed application support container"), guidance)
        XCTAssertTrue(guidance.contains("keeping policies and settings"), guidance)
        XCTAssertTrue(guidance.contains("remove certificate & recorded data"), guidance)
        XCTAssertTrue(guidance.contains("does not remove policies"), guidance)
        XCTAssertFalse(guidance.contains("delete everything flowlight stores"), guidance)
        XCTAssertFalse(guidance.contains("~/library/application support/flowlight"), guidance)
    }

    func testInspectionCannotEnableBeforePolicyStateIsReady() {
        let defaults = UserDefaults.standard
        let priorEnabled = defaults.object(forKey: InspectionController.Keys.enabled)
        let priorPort = defaults.object(forKey: InspectionController.Keys.port)
        let priorMigration = defaults.object(forKey: InspectionController.Keys.storeMigration)
        let priorSession = defaults.object(forKey: InspectionController.Keys.sessionStarted)
        func restore(_ value: Any?, key: String) {
            if let value { defaults.set(value, forKey: key) }
            else { defaults.removeObject(forKey: key) }
        }
        defaults.set(true, forKey: InspectionController.Keys.storeMigration)
        defaults.set(false, forKey: InspectionController.Keys.enabled)
        defaults.set(63_000, forKey: InspectionController.Keys.port)

        let controller = InspectionController()
        defer {
            controller.setEnabled(false)
            restore(priorEnabled, key: InspectionController.Keys.enabled)
            restore(priorPort, key: InspectionController.Keys.port)
            restore(priorMigration, key: InspectionController.Keys.storeMigration)
            restore(priorSession, key: InspectionController.Keys.sessionStarted)
        }

        XCTAssertFalse(controller.policyStateReady)
        defaults.set(true, forKey: InspectionController.Keys.enabled)
        controller.setEnabled(false)
        XCTAssertFalse(controller.enabled, "turning inspection off must remain available while policy state loads")

        controller.setEnabled(true)
        XCTAssertTrue(controller.enabled, "the user's enabled intent must persist while policy publication is pending")
        XCTAssertFalse(controller.policyStateReady)
        XCTAssertFalse(controller.running, "the proxy must remain stopped until the complete policy publication is ready")
    }

    func testStoreReadinessRequiresTheCompleteAttributionHandshake() {
        var gate = StoreAttributionGate()
        XCTAssertFalse(gate.isReady)

        gate.protocolAccepted = true
        XCTAssertFalse(gate.isReady)
        XCTAssertFalse(gate.captureHealthy)
        gate.updateFilterState(running: true, generation: 1)
        XCTAssertFalse(gate.isReady)
        XCTAssertTrue(gate.captureHealthy)
        gate.publishedProxyPort = InspectionController.storeDefaultPort
        XCTAssertTrue(gate.isReady)

        gate.updateFilterState(running: false, generation: 2)
        XCTAssertFalse(gate.isReady)
        XCTAssertFalse(gate.captureHealthy, "a connected but stopped filter must not emit healthy capture heartbeats")
        gate.updateFilterState(running: true, generation: 3)
        XCTAssertTrue(gate.isReady)
        gate.reset()
        XCTAssertFalse(gate.isReady)
    }

    func testStoreReadinessRejectsAStaleStartReplyAfterStop() {
        var gate = StoreAttributionGate()
        gate.protocolAccepted = true
        gate.publishedProxyPort = InspectionController.storeDefaultPort
        gate.updateFilterState(running: true, generation: 4)
        XCTAssertTrue(gate.isReady)

        gate.updateFilterState(running: false, generation: 5)
        XCTAssertFalse(gate.isReady)
        gate.updateFilterState(running: true, generation: 4)
        XCTAssertFalse(gate.isReady, "a delayed pre-stop reply must not restore attribution readiness")

        gate.updateFilterState(running: true, generation: 6)
        XCTAssertTrue(gate.isReady)
    }

    func testStoreIdentityReplyMustMatchTheCurrentFilterGeneration() {
        let identity = ProxyClientIdentity(pid: 42, bundleID: "com.example.client", name: "Client", path: "/client")
        var gate = StoreAttributionGate()
        gate.protocolAccepted = true
        gate.publishedProxyPort = InspectionController.storeDefaultPort
        gate.updateFilterState(running: true, generation: 7)

        XCTAssertTrue(gate.acceptsIdentityReply(
            ProxyClientIdentityReply(identity: identity, filterGeneration: 7),
            proxyPort: InspectionController.storeDefaultPort
        ))
        XCTAssertFalse(gate.acceptsIdentityReply(
            ProxyClientIdentityReply(identity: identity, filterGeneration: 6),
            proxyPort: InspectionController.storeDefaultPort
        ), "a reply completed across a filter restart must fail open")

        gate.updateFilterState(running: false, generation: 8)
        XCTAssertFalse(gate.acceptsIdentityReply(
            ProxyClientIdentityReply(identity: identity, filterGeneration: 7),
            proxyPort: InspectionController.storeDefaultPort
        ))
    }

    func testFirstStoreLaunchNeutralizesOnlyStoreInspectionOnce() throws {
        let suite = "flowlight-store-migration-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: InspectionController.Keys.enabled)
        defaults.set(Date(), forKey: InspectionController.Keys.sessionStarted)
        defaults.set(8_877, forKey: InspectionController.Keys.port)
        defaults.set(true, forKey: InspectionController.Keys.systemProxy)
        defaults.set(["Claude Code"], forKey: InspectionController.Keys.monitoredAgents)

        InspectionController.migrateStoreDefaults(defaults)

        XCTAssertFalse(defaults.bool(forKey: InspectionController.Keys.enabled))
        XCTAssertNil(defaults.object(forKey: InspectionController.Keys.sessionStarted))
        XCTAssertEqual(defaults.integer(forKey: InspectionController.Keys.port), 8_878)
        XCTAssertTrue(defaults.bool(forKey: InspectionController.Keys.systemProxy),
                      "Store launch must preserve the Developer product's ability to undo its macOS route")
        XCTAssertEqual(defaults.stringArray(forKey: InspectionController.Keys.monitoredAgents), ["Claude Code"],
                       "Store launch must not discard Developer-managed agent routing metadata")

        defaults.set(true, forKey: InspectionController.Keys.enabled)
        defaults.set(9_999, forKey: InspectionController.Keys.port)
        InspectionController.migrateStoreDefaults(defaults)
        XCTAssertTrue(defaults.bool(forKey: InspectionController.Keys.enabled),
                      "the one-time migration must not disable a later Store opt-in")
        XCTAssertEqual(defaults.integer(forKey: InspectionController.Keys.port), 9_999)
    }

    func testAgentRoutingLinkOpensGeneralInspectSetup() {
        let navigation = AppNavigation()
        navigation.show(.agents)
        navigation.showInspectionSetup()
        XCTAssertEqual(navigation.selection, .inspect)
        XCTAssertEqual(navigation.inspectRequest?.opensSetup, true)
        XCTAssertNil(navigation.inspectRequest?.policySection)
        navigation.goBack()
        XCTAssertEqual(navigation.selection, .agents)
    }

    func testStoreDetectsInheritedDeveloperProxyWithoutMutatingIt() {
        let inheritedPAC: [String: Any] = [
            "ProxyAutoConfigEnable": 1,
            "ProxyAutoConfigURLString": "http://127.0.0.1:8877/proxy.pac",
        ]
        XCTAssertEqual(
            StoreProxyConfiguration.inheritedRoute(in: inheritedPAC, storePort: 8_878),
            .flowlightPAC
        )

        let staleExplicit: [String: Any] = [
            "HTTPEnable": 1, "HTTPProxy": "localhost", "HTTPPort": 8_877,
        ]
        XCTAssertEqual(
            StoreProxyConfiguration.inheritedRoute(in: staleExplicit, storePort: 8_878),
            .staleExplicitProxy(port: 8_877)
        )

        let currentStoreRoute: [String: Any] = [
            "HTTPEnable": 1, "HTTPProxy": "127.0.0.1", "HTTPPort": 8_878,
            "HTTPSEnable": 1, "HTTPSProxy": "127.0.0.1", "HTTPSPort": 8_878,
        ]
        XCTAssertNil(StoreProxyConfiguration.inheritedRoute(in: currentStoreRoute, storePort: 8_878))

        let unrelatedLocalProxy: [String: Any] = [
            "HTTPEnable": 1, "HTTPProxy": "localhost", "HTTPPort": 8_888,
        ]
        XCTAssertNil(StoreProxyConfiguration.inheritedRoute(in: unrelatedLocalProxy, storePort: 8_878),
                     "Charles, mitmproxy, and other localhost proxies must not be presented as stale Flowlight routing")

        let unrelatedPAC: [String: Any] = [
            "ProxyAutoConfigEnable": 1,
            "ProxyAutoConfigURLString": "http://127.0.0.1:9999/proxy.pac",
        ]
        XCTAssertNil(StoreProxyConfiguration.inheritedRoute(in: unrelatedPAC, storePort: 8_878))
    }

    func testStoreNavigationAndPoliciesExposeOnlySupportedInspectionFeatures() {
        XCTAssertTrue(SidebarItem.availableCases.contains(.inspect))
        XCTAssertEqual(SidebarItem.inspect.shortcut, KeyEquivalent("7"))
        XCTAssertEqual(SidebarItem.rules.shortcut, KeyEquivalent("8"))
        XCTAssertEqual(SidebarItem.sources.shortcut, KeyEquivalent("9"))

        let capabilities = PolicyInventoryCapabilities.current
        XCTAssertTrue(capabilities.inspectionPolicies)
        XCTAssertTrue(capabilities.responseTransforms)
        let visible = PolicyInventoryKind.allCases.filter { kind in
            PolicyInventoryItem(
                kind: kind,
                sourceID: kind.rawValue,
                title: kind.rawValue,
                detail: "",
                isEnabled: true,
                effect: .effective,
                reason: nil,
                destination: .managedPack(nil)
            ).isVisible(in: capabilities)
        }
        XCTAssertEqual(visible, [
            .networkRule, .agentAllowlist, .managedPack, .guardrail, .mock, .requestRewrite, .responseTransform
        ])
    }

    func testStoreResponseReplacementUsesCompleteEligibleRepliesOnly() throws {
        let host = "fixture.test"
        let json = ResponseTransformRule(host: host, path: "/item", method: "GET",
                                         bodyReplacement: .init(text: #"{"store":true}"#))
        let text = ResponseTransformRule(host: host, path: "/item", method: "GET",
                                         bodyReplacement: .init(representation: .text, text: "café"))
        let flow = ProxyFlow(host: host, port: 443, clientAddress: "127.0.0.1", clientPort: 1,
                             inspected: true, scheme: "https")
        let intervention = try XCTUnwrap(ResponseTransformRules.intervention([json, text], flow: flow))
        func gate(_ target: String = "/item", method: String = "GET") -> ResponseGate {
            let gate = ResponseGate(transform: intervention.transform, shouldTransform: intervention.shouldTransform,
                                    acceptsResponseHead: intervention.acceptsResponseHead)
            gate.clientSent(Data("\(method) \(target) HTTP/1.1\r\nHost: \(host)\r\n\r\n".utf8))
            return gate
        }

        let matching = gate()
        let first = "HTTP/1.1 200 OK\r\nContent-Type: application/problem+json\r\nContent-Length: 2\r\n\r\n{"
        XCTAssertTrue(matching.serverSent(Data(first.utf8)).isEmpty)
        let output = try XCTUnwrap(matching.serverSent(Data("}".utf8)).first)
        XCTAssertEqual(String(decoding: output.0, as: UTF8.self),
                       "HTTP/1.1 200 OK\r\nContent-Type: application/problem+json\r\nContent-Length: 14\r\n\r\n{\"store\":true}")
        XCTAssertEqual(output.1.flatMap(InspectionPolicyReference.decode)?.map(\.id), [json.id])

        let utf8 = gate().serverSent(Data("HTTP/1.1 200 OK\r\nContent-Type: text/plain; charset=UTF-8\r\nContent-Length: 2\r\n\r\nok".utf8))
        XCTAssertTrue(String(decoding: utf8.flatMap(\.0), as: UTF8.self).hasSuffix("Content-Length: 5\r\n\r\ncafé"))
        XCTAssertEqual(utf8.first?.1.flatMap(InspectionPolicyReference.decode)?.map(\.id), [text.id])

        let fixed = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 2\r\n\r\n{}"
        let cases: [(ResponseGate, String)] = [
            (gate("/other"), fixed), (gate(method: "POST"), fixed),
            (gate(), fixed.replacingOccurrences(of: "Content-Length: 2", with: "Content-Length: 2\r\nContent-Encoding: gzip")),
            (gate(), fixed.replacingOccurrences(of: "Content-Length: 2", with: "Content-Length: \(ResponseGate.holdLimit + 1)")),
            (gate(), "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\n\r\n2\r\n{}\r\n0\r\n\r\n"),
            (gate(), fixed.replacingOccurrences(of: "application/json", with: "application/octet-stream")),
            (gate(), fixed.replacingOccurrences(of: "application/json", with: "text/event-stream")),
            (gate(), fixed.replacingOccurrences(of: "application/json", with: "text/plain; charset=iso-8859-1")),
            (gate(), fixed.replacingOccurrences(of: "{}", with: "no")),
            (gate(), fixed.replacingOccurrences(of: "200 OK", with: "206 Partial Content")),
        ]
        for (gate, wire) in cases {
            let actions = gate.serverSent(Data(wire.utf8))
            XCTAssertEqual(String(decoding: actions.flatMap(\.0), as: UTF8.self), wire)
            XCTAssertTrue(actions.allSatisfy { $0.1 == nil })
        }
        let eventStreamHead = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: 100\r\n\r\n"
        XCTAssertEqual(gate().serverSent(Data(eventStreamHead.utf8)).first?.0, Data(eventStreamHead.utf8))
        XCTAssertNil(ResponseBodyReplacement(text: "malformed").bytes)
        XCTAssertNil(ResponseBodyReplacement(representation: .text,
                                              text: String(repeating: "x", count: ResponseGate.holdLimit + 1)).bytes)
    }

    func testStoreResponseReplacementProxyReachesOriginAndRecordsPolicy() async throws {
        let host = "127.0.0.1"
        let key = InspectionController.Keys.responseTransformRules
        let defaults = UserDefaults.standard
        let previousRules = defaults.object(forKey: key)
        defer {
            if let previousRules { defaults.set(previousRules, forKey: key) } else { defaults.removeObject(forKey: key) }
        }
        XCTAssertNotEqual(key, "inspection.responseTransformRules")
        let proxy = InspectionProxy()
        let controller = InspectionController(proxy: proxy)
        let json = ResponseTransformRule(name: "Fixture JSON replacement", host: host, path: "/item", method: "GET",
                                         bodyReplacement: .init(text: #"{"replacement":1}"#))
        let script = ResponseTransformRule(name: "Script fixture", host: host, path: "/item", method: "GET",
                                           script: "function modifyResponse() { return {script: true}; }")
        var mixed = script
        mixed.bodyReplacement = json.bodyReplacement
        let saved = try JSONEncoder().encode([mixed, script, json])
        defaults.set(saved, forKey: key)
        XCTAssertEqual(controller.responseTransformRules, [json])
        controller.responseTransformRules = [mixed, script, json]
        let stored = try XCTUnwrap(defaults.data(forKey: key))
        XCTAssertEqual(try JSONDecoder().decode([ResponseTransformRule].self, from: stored), [json])

        let queue = DispatchQueue(label: "store-response-body-fixture")
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: .init(host), port: .any)
        let origin = try NWListener(using: params)
        let upstreamReady = expectation(description: "loopback origin ready")
        let requestReachedOrigin = expectation(description: "loopback origin received request")
        origin.stateUpdateHandler = { if case .ready = $0 { upstreamReady.fulfill() } }
        origin.newConnectionHandler = { connection in
            connection.start(queue: queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { request, _, _, _ in
                XCTAssertTrue(String(decoding: request ?? Data(), as: UTF8.self).hasPrefix("GET /item HTTP/1.1\r\n"))
                requestReachedOrigin.fulfill()
                let original = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 2\r\n\r\n{}"
                connection.send(content: Data(original.utf8), completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        origin.start(queue: queue)
        defer { origin.cancel() }
        await fulfillment(of: [upstreamReady], timeout: 5)
        let originPort = try XCTUnwrap(origin.port?.rawValue)

        let recorder = InspectionRecorder()
        let recorded = expectation(description: "Store recorder received transformed response")
        recorder.onExchange = { exchange in
            XCTAssertEqual(exchange.responseBody, Data(#"{"replacement":1}"#.utf8))
            XCTAssertEqual(exchange.responseTransform.flatMap(InspectionPolicyReference.decode),
                           [InspectionPolicyReference.Entry(id: json.id, title: json.title)])
            XCTAssertNil(exchange.mockRule)
            XCTAssertNil(exchange.guardrail)
            recorded.fulfill()
        }
        proxy.observer = recorder
        let proxyReady = expectation(description: "loopback proxy ready")
        proxy.onStateChange = { _ in if proxy.port != nil { proxyReady.fulfill() } }
        proxy.start(port: 0)
        defer { proxy.stop() }
        await fulfillment(of: [proxyReady], timeout: 5)
        let proxyPort = try XCTUnwrap(proxy.port)
        let client = Process()
        client.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        client.arguments = ["-q", "--silent", "--show-error", "--fail", "--max-time", "5", "--noproxy", "",
                            "--proxy", "http://\(host):\(proxyPort)", "http://\(host):\(originPort)/item"]
        client.environment = [:]
        let output = Pipe()
        client.standardOutput = output
        try client.run()
        let body = output.fileHandleForReading.readDataToEndOfFile()
        client.waitUntilExit()
        XCTAssertEqual(client.terminationStatus, 0)
        XCTAssertEqual(body, Data(#"{"replacement":1}"#.utf8))
        await fulfillment(of: [requestReachedOrigin, recorded], timeout: 5)
        withExtendedLifetime(controller) {}
    }

    func testCustomEnforcingPolicyAttributesTheNearestAncestor() {
        let child = InspectionAgentLineageIdentity(
            bundleID: "com.example.helper",
            name: "helper"
        )
        let customAncestor = InspectionAgentLineageIdentity(
            bundleID: "com.example.custom-agent",
            name: "Custom Agent"
        )
        let fartherBuiltInAncestor = InspectionAgentLineageIdentity(
            bundleID: "com.anthropic.claudefordesktop",
            name: "Claude"
        )
        let policy = AgentPolicy(
            agentID: "com.example.custom-agent",
            enabled: true,
            patterns: ["api.example"],
            enforce: true
        )

        XCTAssertEqual(
            InspectionAgentContextResolver.resolve(
                lineage: [child, customAncestor, fartherBuiltInAncestor],
                policies: [policy]
            ),
            InspectionAgentContext(bundleID: "com.example.custom-agent", name: "Custom Agent")
        )
    }

    func testNonEnforcingCustomPolicyCannotOverrideBuiltInLineage() {
        let known = InspectionAgentLineageIdentity(
            bundleID: "com.anthropic.claudefordesktop",
            name: "Claude"
        )
        let advisory = AgentPolicy(
            agentID: "com.anthropic.claudefordesktop",
            enabled: true,
            patterns: [],
            enforce: false
        )

        XCTAssertEqual(
            InspectionAgentContextResolver.resolve(lineage: [known], policies: [advisory]),
            InspectionAgentContext(bundleID: known.bundleID, name: "Claude")
        )
    }

    func testPiProxyContextUsesCanonicalPackageEvidence() {
        let pi = AgentCatalog.pi
        let plain = InspectionAgentLineageIdentity(bundleID: "pi", name: "pi")
        let helper = InspectionAgentLineageIdentity(bundleID: "curl", name: "curl")
        let resolved = InspectionAgentLineageIdentity(bundleID: pi.canonicalID, name: pi.name)
        XCTAssertNil(InspectionAgentContextResolver.resolve(lineage: [helper, plain], policies: []))
        XCTAssertEqual(InspectionAgentContextResolver.resolve(lineage: [helper, resolved], policies: []),
                       InspectionAgentContext(bundleID: pi.canonicalID, name: pi.name))
    }

    func testProxyIdentityRequiresTheExactLiveLoopbackPortPair() {
        let identity = ProxyClientIdentity(
            pid: 42,
            bundleID: "com.example.client",
            name: "Client",
            path: "/Applications/Client.app/Contents/MacOS/Client"
        )
        let candidate = ProxyClientFlowCandidate(
            localIP: "127.0.0.1",
            localPort: 50_001,
            remoteIP: "127.0.0.1",
            remotePort: 8_877,
            isTCP: true,
            identity: identity
        )

        XCTAssertEqual(
            ProxyClientIdentityResolver.resolve(
                candidates: [candidate],
                clientIP: "127.0.0.1",
                clientPort: 50_001,
                proxyPort: 8_877
            ),
            identity
        )
        XCTAssertNil(ProxyClientIdentityResolver.resolve(
            candidates: [candidate], clientIP: "127.0.0.1", clientPort: 50_002, proxyPort: 8_877
        ))
        XCTAssertNil(ProxyClientIdentityResolver.resolve(
            candidates: [candidate], clientIP: "127.0.0.1", clientPort: 50_001, proxyPort: 8_878
        ))
        XCTAssertNil(ProxyClientIdentityResolver.resolve(
            candidates: [candidate], clientIP: "192.168.1.152", clientPort: 50_001, proxyPort: 8_877
        ), "the same source port on another local address is a different client tuple")
        XCTAssertNil(ProxyClientIdentityResolver.resolve(
            candidates: [ProxyClientFlowCandidate(
                localIP: "127.0.0.1",
                localPort: 50_001,
                remoteIP: "192.0.2.10",
                remotePort: 8_877,
                isTCP: true,
                identity: identity
            )],
            clientIP: "127.0.0.1",
            clientPort: 50_001,
            proxyPort: 8_877
        ))
    }

    func testProxyIdentityFailsOpenForUnknownOrAmbiguousFlows() {
        let valid = ProxyClientIdentity(
            pid: 42,
            bundleID: "com.example.client",
            name: "Client",
            path: "/Applications/Client.app/Contents/MacOS/Client"
        )
        let exact = ProxyClientFlowCandidate(
            localIP: "::1",
            localPort: 50_001,
            remoteIP: "::1",
            remotePort: 8_877,
            isTCP: true,
            identity: valid
        )
        var unknown = exact
        unknown.identity = ProxyClientIdentity(pid: 0, bundleID: "unknown", name: "", path: "")
        var conflicting = exact
        conflicting.identity = ProxyClientIdentity(
            pid: 84,
            bundleID: "com.example.other",
            name: "Other",
            path: "/Applications/Other.app/Contents/MacOS/Other"
        )

        XCTAssertNil(ProxyClientIdentityResolver.resolve(
            candidates: [unknown], clientIP: "::1", clientPort: 50_001, proxyPort: 8_877
        ))
        XCTAssertEqual(ProxyClientIdentityResolver.resolve(
            candidates: [exact, exact], clientIP: "::1", clientPort: 50_001, proxyPort: 8_877
        ), valid, "a stale duplicate with the same audit identity remains unambiguous")
        XCTAssertNil(ProxyClientIdentityResolver.resolve(
            candidates: [exact, conflicting], clientIP: "::1", clientPort: 50_001, proxyPort: 8_877
        ), "a reused full tuple must never choose between different app identities")
        XCTAssertNil(ProxyClientIdentityResolver.resolve(
            candidates: [], clientIP: "::1", clientPort: 50_001, proxyPort: 8_877
        ))
    }

    func testProxyIdentityIsIsolatedAcrossFilterStopAndSourcePortReuse() {
        let first = ProxyClientIdentity(pid: 42, bundleID: "com.example.first", name: "First", path: "/first")
        let second = ProxyClientIdentity(pid: 84, bundleID: "com.example.second", name: "Second", path: "/second")
        let old = ProxyClientFlowCandidate(localIP: "127.0.0.1", localPort: 50_001,
                                           remoteIP: "127.0.0.1", remotePort: 8_878,
                                           isTCP: true, identity: first, filterGeneration: 7)
        let reused = ProxyClientFlowCandidate(localIP: "127.0.0.1", localPort: 50_001,
                                              remoteIP: "127.0.0.1", remotePort: 8_878,
                                              isTCP: true, identity: second, filterGeneration: 9)

        XCTAssertEqual(ProxyClientIdentityResolver.resolve(
            candidates: [old], clientIP: "127.0.0.1", clientPort: 50_001,
            proxyPort: 8_878, filterGeneration: 7
        ), first)
        XCTAssertNil(ProxyClientIdentityResolver.resolve(
            candidates: [old], clientIP: "127.0.0.1", clientPort: 50_001,
            proxyPort: 8_878, filterGeneration: nil
        ), "a stopped filter has no authoritative identity generation")
        XCTAssertNil(ProxyClientIdentityResolver.resolve(
            candidates: [old], clientIP: "127.0.0.1", clientPort: 50_001,
            proxyPort: 8_878, filterGeneration: 9
        ), "a source port reused after restart must not inherit the prior generation")
        XCTAssertEqual(ProxyClientIdentityResolver.resolve(
            candidates: [old, reused], clientIP: "127.0.0.1", clientPort: 50_001,
            proxyPort: 8_878, filterGeneration: 9
        ), second)
    }

    func testProxyIdentityMissClearsAReusedSourcePortOwner() {
        let recorder = InspectionRecorder()
        let port: UInt16 = 50_001
        recorder.remember(
            owner: InspectionRecorder.Owner(
                pid: 42,
                bundleID: "com.example.first",
                appName: "First",
                appPath: "/Applications/First.app/Contents/MacOS/First"
            ),
            clientAddress: "127.0.0.1",
            clientPort: port
        )
        XCTAssertEqual(
            recorder.owner(clientAddress: "127.0.0.1", clientPort: port, proxyPort: nil).bundleID,
            "com.example.first"
        )
        XCTAssertTrue(
            recorder.owner(clientAddress: "192.168.1.152", clientPort: port, proxyPort: nil).bundleID.isEmpty
        )

        recorder.remember(owner: InspectionRecorder.Owner(), clientAddress: "127.0.0.1", clientPort: port)

        let missing = recorder.owner(clientAddress: "127.0.0.1", clientPort: port, proxyPort: nil)
        XCTAssertTrue(missing.bundleID.isEmpty)
        XCTAssertEqual(missing.pid, 0)
    }

    func testProxyFlowKeepsTheAuthorizedOwnerWhenEndpointCacheChanges() {
        let authorized = InspectionRecorder.Owner(
            pid: 42,
            bundleID: "com.example.authorized",
            appName: "Authorized"
        )
        let flow = ProxyFlow(
            host: "example.com",
            port: 443,
            clientAddress: "127.0.0.1",
            clientPort: 50_002,
            owner: authorized,
            inspected: true,
            scheme: "https"
        )
        let recorder = InspectionRecorder()
        recorder.remember(
            owner: InspectionRecorder.Owner(pid: 99, bundleID: "com.example.reused", appName: "Reused"),
            clientAddress: flow.clientAddress,
            clientPort: flow.clientPort
        )

        XCTAssertEqual(flow.owner.bundleID, "com.example.authorized")
        XCTAssertEqual(flow.owner.pid, 42)
    }

    func testProxyFlowEndClearsItsCachedOwner() {
        let recorder = InspectionRecorder()
        let flow = ProxyFlow(
            host: "example.com",
            port: 443,
            clientAddress: "127.0.0.1",
            clientPort: 50_002,
            inspected: true,
            scheme: "https"
        )
        recorder.remember(
            owner: InspectionRecorder.Owner(
                pid: 42,
                bundleID: "com.example.first",
                appName: "First",
                appPath: "/Applications/First.app/Contents/MacOS/First"
            ),
            clientAddress: flow.clientAddress,
            clientPort: flow.clientPort
        )
        recorder.flowStarted(flow)

        recorder.flowEnded(flow, note: nil)

        XCTAssertTrue(
            recorder.owner(
                clientAddress: flow.clientAddress,
                clientPort: flow.clientPort,
                proxyPort: nil
            ).bundleID.isEmpty
        )
    }

    func testMissingProxyIdentityStillAppliesIdentityIndependentPolicy() async {
        let controller = InspectionController()
        let owner = InspectionRecorder.Owner()
        let destinationBlock = Rule(action: .block, destination: "blocked.example")
        controller.onRuleRefusal = { _, completion in completion(true) }
        controller.flowRuleDecision = { facts in
            LiveFlowRuleDecision(
                paused: false,
                decision: RuleBook.decide(facts, rules: [destinationBlock]),
                externalClaim: nil
            )
        }

        let destinationAllowed = await authorize(
            controller,
            host: "blocked.example",
            owner: owner
        )
        XCTAssertFalse(destinationAllowed, "global destination policy must not be bypassed by an attribution miss")

        let appBlock = Rule(
            action: .block,
            app: "com.example.client",
            destination: "blocked.example"
        )
        controller.flowRuleDecision = { facts in
            LiveFlowRuleDecision(
                paused: false,
                decision: RuleBook.decide(facts, rules: [appBlock]),
                externalClaim: nil
            )
        }

        let appScopedAllowed = await authorize(
            controller,
            host: "blocked.example",
            owner: owner
        )
        XCTAssertTrue(appScopedAllowed, "app-scoped policy must fail open when trusted identity is unavailable")
    }

    func testCertificatePinningBypassIsScopedToTheRejectingApp() {
        let proxy = InspectionProxy()
        let rejecting = InspectionRecorder.Owner(bundleID: "com.example.rejecting", appName: "Rejecting")
        let other = InspectionRecorder.Owner(bundleID: "com.example.other", appName: "Other")

        proxy.markInspectionUnavailable(
            host: "API.Example.com",
            owner: rejecting,
            until: Date().addingTimeInterval(60)
        )

        XCTAssertFalse(proxy.isInspectionAvailable(host: "api.example.com", owner: rejecting))
        XCTAssertTrue(proxy.isInspectionAvailable(host: "api.example.com", owner: other),
                      "one app's certificate pinning must not disable inspection for another app")
    }

    func testUnknownOwnerCertificateFailureIsPinnedWithoutAffectingKnownApps() {
        let proxy = InspectionProxy()
        let unknown = InspectionRecorder.Owner()
        let known = InspectionRecorder.Owner(bundleID: "com.example.known", appName: "Known")

        proxy.markInspectionUnavailable(
            host: "api.example.com",
            owner: unknown,
            until: Date().addingTimeInterval(60)
        )

        XCTAssertFalse(proxy.isInspectionAvailable(host: "api.example.com", owner: unknown))
        XCTAssertTrue(proxy.isInspectionAvailable(host: "api.example.com", owner: known))
    }

    func testResolvedProxyAddressEnforcesCIDRBeforeForwardingBytes() async {
        let controller = InspectionController()
        let owner = InspectionRecorder.Owner(
            pid: 42,
            bundleID: "com.example.client",
            appName: "Client",
            appPath: "/Applications/Client.app/Contents/MacOS/Client"
        )
        let block = Rule(action: .block, destination: "203.0.113.0/24")
        let decide: @Sendable (FlowFacts) -> LiveFlowRuleDecision = { facts in
            LiveFlowRuleDecision(
                paused: false,
                decision: RuleBook.decide(facts, rules: [block]),
                externalClaim: nil
            )
        }
        controller.flowRuleDecision = decide
        controller.previewFlowRuleDecision = decide
        controller.onRuleRefusal = { event, completion in
            XCTAssertEqual(event.host, "api.example.com")
            XCTAssertEqual(event.ip, "203.0.113.42")
            completion(true)
        }

        let initiallyAllowed = await authorize(controller, host: "api.example.com", owner: owner)
        XCTAssertTrue(initiallyAllowed, "a CIDR cannot be decided until the upstream address is known")

        let resolvedAllowed = await authorizeResolved(
            controller,
            host: "api.example.com",
            remoteIP: "203.0.113.42",
            owner: owner
        )
        XCTAssertFalse(resolvedAllowed, "the exact address must be authorized before any client bytes are forwarded")
    }

    func testHostnameAllowlistDenialWaitsForResolvedAddress() async {
        let controller = InspectionController()
        let owner = InspectionRecorder.Owner(
            pid: 42,
            bundleID: "com.example.tool",
            appName: "Tool",
            agent: "claude",
            agentName: "Claude"
        )
        controller.agentPolicy = { _ in
            AgentPolicy(agentID: "claude", enabled: true, allowAIProviders: false,
                        patterns: ["203.0.113.0/24"], enforce: true)
        }
        let refusals = LockedCounter()
        controller.onAllowlistRefusal = { _, completion in
            refusals.increment()
            completion(true)
        }

        let allowedBeforeFirstResolution = await authorize(controller, host: "api.example.com", owner: owner)
        let allowedCIDR = await authorizeResolved(controller, host: "api.example.com",
                                                  remoteIP: "203.0.113.42", owner: owner)
        XCTAssertTrue(allowedBeforeFirstResolution,
                      "a hostname cannot be refused before its exact address is known")
        XCTAssertTrue(allowedCIDR)
        XCTAssertEqual(refusals.value, 0)

        let allowedBeforeSecondResolution = await authorize(controller, host: "other.example.com", owner: owner)
        let deniedResolvedAddress = await authorizeResolved(controller, host: "other.example.com",
                                                            remoteIP: "198.51.100.10", owner: owner)
        XCTAssertTrue(allowedBeforeSecondResolution)
        XCTAssertFalse(deniedResolvedAddress)
        XCTAssertEqual(refusals.value, 1)
    }

    func testResolvedProxyAddressDoesNotCommitTheSameHostnameAllowanceTwice() async {
        let controller = InspectionController()
        let owner = InspectionRecorder.Owner(bundleID: "com.example.client", appName: "Client")
        let allow = Rule(action: .allow, destination: "api.example.com", destinationMatch: .exact)
        let cidrBlock = Rule(action: .block, destination: "203.0.113.0/24")
        let rules = [allow, cidrBlock]
        controller.flowRuleDecision = { facts in
            LiveFlowRuleDecision(
                paused: false,
                decision: RuleBook.decide(facts, rules: rules),
                externalClaim: nil
            )
        }
        controller.previewFlowRuleDecision = { facts in
            LiveFlowRuleDecision(
                paused: false,
                decision: RuleBook.decide(facts, rules: rules),
                externalClaim: nil
            )
        }
        let eventCount = LockedCounter()
        controller.onRuleRefusal = { _, completion in
            eventCount.increment()
            completion(true)
        }

        let initiallyAllowed = await authorize(controller, host: "api.example.com", owner: owner)
        let resolvedAllowed = await authorizeResolved(
            controller,
            host: "api.example.com",
            remoteIP: "203.0.113.42",
            owner: owner,
            authorizedRuleID: allow.id
        )
        XCTAssertTrue(initiallyAllowed)
        XCTAssertTrue(resolvedAllowed)
        XCTAssertEqual(eventCount.value, 1)
    }

    func testProxyEnforcesAgentAllowlistAfterRulesAndPacks() async {
        let controller = InspectionController()
        let owner = InspectionRecorder.Owner(
            pid: 42,
            bundleID: "com.example.tool",
            appName: "Tool",
            appPath: "/Applications/Tool.app/Contents/MacOS/Tool",
            agent: "claude",
            agentName: "Claude"
        )
        let policy = AgentPolicy(
            agentID: "claude",
            enabled: true,
            allowAIProviders: false,
            patterns: ["github.com"],
            enforce: true
        )
        controller.agentPolicy = { _ in policy }
        controller.flowRuleDecision = { _ in
            LiveFlowRuleDecision(
                paused: false,
                decision: RuleDecision(verdict: .allow, rule: nil),
                externalClaim: nil
            )
        }
        controller.onAllowlistRefusal = { event, completion in
            XCTAssertEqual(event.agentKey, "claude")
            XCTAssertEqual(event.bundleID, "com.example.tool")
            XCTAssertEqual(event.host, "evil.example")
            completion(true)
        }

        let provisional = await authorize(controller, host: "evil.example", owner: owner)
        XCTAssertTrue(provisional, "hostname allowlist denial waits for the selected upstream address")
        let blocked = await authorizeResolved(controller, host: "evil.example",
                                              remoteIP: "198.51.100.10", owner: owner)
        XCTAssertFalse(blocked)
        let allowlisted = await authorize(controller, host: "api.github.com", owner: owner)
        let resolvedAllowlisted = await authorizeResolved(controller, host: "api.github.com",
                                                          remoteIP: "198.51.100.11", owner: owner)
        XCTAssertTrue(allowlisted)
        XCTAssertTrue(resolvedAllowlisted)

        controller.onAllowlistRefusal = { _, completion in completion(false) }
        let unrecorded = await authorizeResolved(controller, host: "evil.example",
                                                 remoteIP: "198.51.100.10", owner: owner)
        XCTAssertTrue(unrecorded, "an allowlist refusal whose durable alert cannot commit must fail open")

        let explicitAllow = Rule(action: .allow, app: "claude", destination: "evil.example")
        let explicitDecision: @Sendable (FlowFacts) -> LiveFlowRuleDecision = { facts in
            LiveFlowRuleDecision(
                paused: false,
                decision: RuleBook.decide(facts, rules: [explicitAllow]),
                externalClaim: nil
            )
        }
        controller.flowRuleDecision = explicitDecision
        controller.previewFlowRuleDecision = explicitDecision
        let explicitlyAllowed = await authorizeResolved(controller, host: "evil.example",
                                                        remoteIP: "198.51.100.10", owner: owner,
                                                        authorizedRuleID: explicitAllow.id)
        XCTAssertTrue(explicitlyAllowed, "an explicit ordinary allow rule must retain precedence over the agent allowlist")
    }

    func testGuardrailRefusalUsesDurableAuthorizationInsteadOfOrdinaryRuleLookup() async {
        let controller = InspectionController()
        let guardrail = Guardrail(agent: "claude", tool: "bash")
        controller.guardrails = { [guardrail] }
        let persisted = LockedCounter()
        let hit = LockedCounter()
        controller.onRuleRefusal = { event, completion in
            XCTAssertEqual(event.ruleID, guardrail.id)
            XCTAssertEqual(event.engine, .guardrail)
            XCTAssertEqual(event.path, "bash")
            persisted.increment()
            completion(true)
        }
        controller.onGuardrailHit = { event in
            XCTAssertEqual(event.ruleID, guardrail.id)
            hit.increment()
        }
        let flow = ProxyFlow(host: "mcp.example.com", port: 443, clientAddress: "127.0.0.1",
                             clientPort: 50_000,
                             owner: .init(bundleID: "com.example.tool", appName: "Tool",
                                          agent: "claude", agentName: "Claude"),
                             inspected: true, scheme: "https")
        let refusal = MockRule(id: guardrail.id, name: guardrail.title, host: flow.host,
                               path: "bash", status: 200, body: "refused", blocked: true)
        let allowed = await withCheckedContinuation { continuation in
            controller.authorizeProxyAnswer(rule: refusal, flow: flow,
                                            head: ProxyRequestHead(method: "POST", target: "/mcp",
                                                                   version: "HTTP/1.1", headers: [])) {
                continuation.resume(returning: $0)
            }
        }

        XCTAssertTrue(allowed)
        XCTAssertEqual(persisted.value, 1)
        XCTAssertEqual(hit.value, 1)
    }

    func testStoreCertificateTrustRequiresEffectiveUnrestrictedSSLTrust() {
        let result = kSecTrustSettingsResult as String
        let policy = kSecTrustSettingsPolicy as String
        let policyString = kSecTrustSettingsPolicyString as String
        let trustRoot = NSNumber(value: SecTrustSettingsResult.trustRoot.rawValue)
        let deny = NSNumber(value: SecTrustSettingsResult.deny.rawValue)
        let unspecified = NSNumber(value: SecTrustSettingsResult.unspecified.rawValue)

        XCTAssertEqual(CertificateAuthority.sslTrustDecision([]), .trusted)
        XCTAssertEqual(CertificateAuthority.sslTrustDecision([[result: trustRoot]]), .trusted)
        XCTAssertEqual(CertificateAuthority.sslTrustDecision([[result: deny]]), .denied)
        XCTAssertEqual(CertificateAuthority.sslTrustDecision([[result: unspecified]]), .noDecision)
        XCTAssertEqual(
            CertificateAuthority.sslTrustDecision([[result: trustRoot, policy: SecPolicyCreateBasicX509()]]),
            .noDecision,
            "trust for a non-SSL policy must not make HTTPS setup green"
        )
        XCTAssertEqual(
            CertificateAuthority.sslTrustDecision([
                [result: trustRoot, policy: SecPolicyCreateSSL(true, nil), policyString: "one.example"]
            ]),
            .noDecision,
            "host-restricted trust is not product-wide server trust"
        )
        XCTAssertFalse(CertificateAuthority.isTrustedForSSL(decisions: [.denied, .trusted]),
                       "a user denial must override administrator trust")
        XCTAssertTrue(CertificateAuthority.isTrustedForSSL(decisions: [.noDecision, .trusted]))
    }

    func testNativeCertificateAuthorityCreatesValidDNSAndIPIdentities() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("flowlight-store-ca-\(UUID().uuidString)", isDirectory: true)
        let authority = CertificateAuthority(directory: directory)
        defer { try? authority.remove() }

        try authority.ensure()
        XCTAssertTrue(authority.exists)
        XCTAssertTrue(FileManager.default.fileExists(atPath: authority.caCertificateURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: authority.bundleURL.path))

        let root = try XCTUnwrap(authority.caCertificate())
        try await assertTrustedIdentity(authority.identity(for: "api.example.com"), host: "api.example.com", root: root)
        try await assertTrustedIdentity(authority.identity(for: "127.0.0.1"), host: "127.0.0.1", root: root)
        let first = try authority.identity(for: "api.example.com")
        let second = try authority.identity(for: "api.example.com")
        XCTAssertTrue(first === second, "a host identity should be reused for the app session")
    }

    func testNativeCertificateAuthorityRebuildsAMissingBundleWithoutRotatingTheCA() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("flowlight-store-ca-bundle-\(UUID().uuidString)", isDirectory: true)
        let authority = CertificateAuthority(directory: directory)
        defer { try? authority.remove() }

        try authority.ensure()
        let originalRoot = SecCertificateCopyData(try XCTUnwrap(authority.caCertificate())) as Data
        try FileManager.default.removeItem(at: authority.bundleURL)

        XCTAssertFalse(authority.exists, "a missing SSL_CERT_FILE target is incomplete installation state")
        try authority.ensure()

        XCTAssertTrue(authority.exists)
        XCTAssertEqual(SecCertificateCopyData(try XCTUnwrap(authority.caCertificate())) as Data, originalRoot,
                       "repairing only the bundle must preserve the user-trusted CA identity")
        var bundle = try String(contentsOf: authority.bundleURL, encoding: .utf8)
        let rootPEM = try String(contentsOf: authority.caCertificateURL, encoding: .utf8)
        XCTAssertTrue(bundle.contains(rootPEM))

        try rootPEM.write(to: authority.bundleURL, atomically: true, encoding: .utf8)
        XCTAssertFalse(authority.exists, "a root-only bundle omits the system trust store")
        try authority.ensure()
        bundle = try String(contentsOf: authority.bundleURL, encoding: .utf8)
        XCTAssertTrue(bundle.hasPrefix(try String(contentsOfFile: "/etc/ssl/cert.pem", encoding: .utf8)))
        XCTAssertTrue(bundle.hasSuffix(rootPEM))
    }

    func testNativeCertificateAuthorityInvalidatesBundleCacheWhenContentChangesWithSameSizeAndMTime() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("flowlight-store-ca-bundle-stamp-\(UUID().uuidString)", isDirectory: true)
        let authority = CertificateAuthority(directory: directory)
        defer { try? authority.remove() }

        try authority.ensure()
        XCTAssertTrue(authority.exists, "prime the validated bundle stamp")
        let attributes = try FileManager.default.attributesOfItem(atPath: authority.bundleURL.path)
        let modified = try XCTUnwrap(attributes[.modificationDate] as? Date)
        var corrupted = try Data(contentsOf: authority.bundleURL)
        corrupted[corrupted.startIndex] ^= 0x01
        let handle = try FileHandle(forWritingTo: authority.bundleURL)
        try handle.write(contentsOf: corrupted)
        try handle.synchronize()
        try handle.close()
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: authority.bundleURL.path)

        XCTAssertFalse(authority.exists,
                       "ctime and inode metadata must invalidate same-size replacements with a restored mtime")
        try authority.ensure()
        XCTAssertTrue(authority.exists)
    }

    func testNativeCertificateAuthorityPrunesPersistedLeavesAcrossLaunches() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("flowlight-store-ca-leaves-\(UUID().uuidString)", isDirectory: true)
        var firstLaunch: CertificateAuthority? = CertificateAuthority(directory: directory)
        try firstLaunch?.remove()
        defer { try? CertificateAuthority(directory: directory).remove() }

        try firstLaunch?.ensure()
        _ = try XCTUnwrap(firstLaunch).identity(for: "first.example")
        let firstReferences = try XCTUnwrap(firstLaunch).generatedLeafPersistentReferences
        XCTAssertEqual(firstReferences.count, 1)
        XCTAssertTrue(firstReferences.allSatisfy { keychainContains(persistentReference: $0) })
        firstLaunch = nil

        let secondLaunch = CertificateAuthority(directory: directory)
        try secondLaunch.ensure()
        XCTAssertTrue(firstReferences.allSatisfy { !keychainContains(persistentReference: $0) },
                      "a fresh process must prune generated leaves retained by the previous process")
        _ = try secondLaunch.identity(for: "second.example")
        XCTAssertEqual(secondLaunch.generatedLeafPersistentReferences.count, 1)
    }

    func testNativeCertificateAuthorityPrunesLeavesCreatedBeforeTheOwnershipManifest() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("flowlight-store-ca-legacy-leaves-\(UUID().uuidString)", isDirectory: true)
        var firstLaunch: CertificateAuthority? = CertificateAuthority(directory: directory)
        try firstLaunch?.remove()
        defer { try? CertificateAuthority(directory: directory).remove() }

        try firstLaunch?.ensure()
        _ = try XCTUnwrap(firstLaunch).identity(for: "legacy.example")
        let references = try XCTUnwrap(firstLaunch).generatedLeafPersistentReferences
        let reference = try XCTUnwrap(references.first)
        try FileManager.default.removeItem(at: directory.appendingPathComponent("leaf-certificates.plist"))
        firstLaunch = nil

        try CertificateAuthority(directory: directory).ensure()

        XCTAssertFalse(keychainContains(persistentReference: reference),
                       "an upgrade must prune only legacy leaves matching Flowlight's exact label and leaf key")
    }

    func testNativeCertificateAuthorityRetainsLegacyOwnershipEvidenceWhenTheCAFileIsMissing() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("flowlight-store-ca-missing-legacy-ca-\(UUID().uuidString)", isDirectory: true)
        var firstLaunch: CertificateAuthority? = CertificateAuthority(directory: directory)
        try firstLaunch?.remove()
        defer { try? CertificateAuthority(directory: directory).remove() }

        try firstLaunch?.ensure()
        _ = try XCTUnwrap(firstLaunch).identity(for: "legacy-missing-ca.example")
        let reference = try XCTUnwrap(firstLaunch?.generatedLeafPersistentReferences.first)
        let authorityPEM = try Data(contentsOf: XCTUnwrap(firstLaunch).caCertificateURL)
        try FileManager.default.removeItem(at: directory.appendingPathComponent("leaf-certificates.plist"))
        try FileManager.default.removeItem(at: XCTUnwrap(firstLaunch).caCertificateURL)
        firstLaunch = nil

        let recovery = CertificateAuthority(directory: directory)
        XCTAssertThrowsError(try recovery.ensure(),
                             "without the original CA, Flowlight must retain the leaf key needed for later cleanup")
        XCTAssertTrue(keychainContains(persistentReference: reference))

        try authorityPEM.write(to: recovery.caCertificateURL, options: .atomic)
        try recovery.ensure()
        XCTAssertFalse(keychainContains(persistentReference: reference),
                       "restoring the original CA must make the retained cryptographic cleanup boundary usable")
        XCTAssertTrue(recovery.exists)
    }

    func testNativeCertificateAuthorityPrunesALeafImportedBeforeItsReferenceWasRecorded() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("flowlight-store-ca-interrupted-leaf-\(UUID().uuidString)", isDirectory: true)
        var firstLaunch: CertificateAuthority? = CertificateAuthority(directory: directory)
        try firstLaunch?.remove()
        defer { try? CertificateAuthority(directory: directory).remove() }

        try firstLaunch?.ensure()
        _ = try XCTUnwrap(firstLaunch).identity(for: "interrupted.example")
        let references = try XCTUnwrap(firstLaunch).generatedLeafPersistentReferences
        let reference = try XCTUnwrap(references.first)
        let manifestURL = directory.appendingPathComponent("leaf-certificates.plist")
        let data = try Data(contentsOf: manifestURL)
        var records = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: data, format: nil) as? [[String: Any]]
        )
        records[0].removeValue(forKey: "persistentReference")
        try PropertyListSerialization.data(fromPropertyList: records, format: .binary, options: 0)
            .write(to: manifestURL, options: .atomic)
        firstLaunch = nil

        try CertificateAuthority(directory: directory).ensure()

        XCTAssertFalse(keychainContains(persistentReference: reference),
                       "DER-only crash recovery must remove the exact imported certificate")
    }

    func testNativeCertificateAuthorityRemovesImportedLeafWhenManifestWriteFails() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("flowlight-store-ca-manifest-failure-\(UUID().uuidString)", isDirectory: true)
        let authority = CertificateAuthority(directory: directory)
        defer { try? authority.remove() }

        try authority.ensure()
        let before = keychainCertificateDERs()
        authority.leafManifestWriter = { _, _ in
            throw NSError(domain: "StoreInspectionTests", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "synthetic manifest failure"])
        }

        XCTAssertThrowsError(try authority.identity(for: "manifest-failure.example"))
        XCTAssertEqual(keychainCertificateDERs(), before,
                       "a failed ownership write must immediately remove the just-imported leaf")

        authority.leafManifestWriter = { data, url in try data.write(to: url, options: .atomic) }
        _ = try authority.identity(for: "manifest-recovered.example")
        XCTAssertEqual(authority.generatedLeafPersistentReferences.count, 1)
    }

    func testNativeCertificateAuthoritySweepsImportedLeafWhenReferenceLookupFails() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("flowlight-store-ca-reference-failure-\(UUID().uuidString)", isDirectory: true)
        let authority = CertificateAuthority(directory: directory)
        defer { try? authority.remove() }

        try authority.ensure()
        let before = keychainCertificateDERs()
        authority.importedLeafReferenceProvider = { _ in (errSecInteractionNotAllowed, nil) }

        XCTAssertThrowsError(try authority.identity(for: "reference-failure.example"))
        XCTAssertEqual(keychainCertificateDERs(), before,
                       "reference lookup failure must cryptographically sweep the untracked import")
        XCTAssertTrue(authority.generatedLeafPersistentReferences.isEmpty)
    }

    func testNativeCertificateAuthoritySweepsImportedLeafWhenIdentityPairingFails() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("flowlight-store-ca-pairing-failure-\(UUID().uuidString)", isDirectory: true)
        let authority = CertificateAuthority(directory: directory)
        defer { try? authority.remove() }

        try authority.ensure()
        let before = keychainCertificateDERs()
        authority.leafIdentityProvider = { _ in (errSecInteractionNotAllowed, nil) }

        XCTAssertThrowsError(try authority.identity(for: "pairing-failure.example"))
        XCTAssertEqual(keychainCertificateDERs(), before,
                       "identity pairing failure must remove the imported and manifested certificate")
        XCTAssertTrue(authority.generatedLeafPersistentReferences.isEmpty)
    }

    func testNativeCertificateAuthorityRejectsAReferenceToDifferentCertificateAndFallsBackToDER() throws {
        let container = FileManager.default.temporaryDirectory
            .appendingPathComponent("flowlight-store-ca-stale-reference-\(UUID().uuidString)", isDirectory: true)
        let ownedDirectory = container.appendingPathComponent("owned", isDirectory: true)
        let foreignDirectory = container.appendingPathComponent("foreign", isDirectory: true)
        var owned: CertificateAuthority? = CertificateAuthority(directory: ownedDirectory)
        let foreign = CertificateAuthority(directory: foreignDirectory)
        defer {
            try? CertificateAuthority(directory: ownedDirectory).remove()
            try? foreign.remove()
            try? FileManager.default.removeItem(at: container)
        }

        try owned?.ensure()
        try foreign.ensure()
        _ = try XCTUnwrap(owned).identity(for: "owned.example")
        _ = try foreign.identity(for: "foreign.example")
        let ownedReference = try XCTUnwrap(owned?.generatedLeafPersistentReferences.first)
        let foreignReference = try XCTUnwrap(foreign.generatedLeafPersistentReferences.first)
        let manifestURL = ownedDirectory.appendingPathComponent("leaf-certificates.plist")
        let data = try Data(contentsOf: manifestURL)
        var records = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: data, format: nil) as? [[String: Any]]
        )
        records[0]["persistentReference"] = foreignReference
        try PropertyListSerialization.data(fromPropertyList: records, format: .binary, options: 0)
            .write(to: manifestURL, options: .atomic)
        owned = nil

        try CertificateAuthority(directory: ownedDirectory).ensure()

        XCTAssertFalse(keychainContains(persistentReference: ownedReference),
                       "a migrated reference must fall back to the manifest's exact DER")
        XCTAssertTrue(keychainContains(persistentReference: foreignReference),
                      "a stale reference must never delete a different certificate")
    }

    func testNativeCertificateAuthorityRecoversAMalformedLeafManifestCryptographically() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("flowlight-store-ca-corrupt-leaves-\(UUID().uuidString)", isDirectory: true)
        var firstLaunch: CertificateAuthority? = CertificateAuthority(directory: directory)
        try firstLaunch?.remove()
        let manifestURL = directory.appendingPathComponent("leaf-certificates.plist")
        defer { try? CertificateAuthority(directory: directory).remove() }

        try firstLaunch?.ensure()
        _ = try XCTUnwrap(firstLaunch).identity(for: "corrupt.example")
        let reference = try XCTUnwrap(firstLaunch?.generatedLeafPersistentReferences.first)
        try Data("not a property list".utf8).write(to: manifestURL, options: .atomic)
        firstLaunch = nil

        let secondLaunch = CertificateAuthority(directory: directory)
        try secondLaunch.ensure()
        XCTAssertTrue(secondLaunch.exists)
        XCTAssertFalse(keychainContains(persistentReference: reference))
        XCTAssertFalse(FileManager.default.fileExists(atPath: manifestURL.path),
                       "unusable public metadata is removed only after cryptographic leaf cleanup succeeds")
    }

    func testStoreCertificateAuthorityUsesAProductSpecificDirectory() {
        let applicationSupport = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        )[0]
        let developerDirectory = applicationSupport.appendingPathComponent(
            "Flowlight/Inspection",
            isDirectory: true
        )

        XCTAssertEqual(
            CertificateAuthority.defaultDirectory.standardizedFileURL,
            applicationSupport.appendingPathComponent("Flowlight/StoreInspection", isDirectory: true)
                .standardizedFileURL
        )
        XCTAssertNotEqual(
            CertificateAuthority.defaultDirectory.standardizedFileURL,
            developerDirectory.standardizedFileURL
        )
    }

    func testNativeCertificateAuthorityRepairsMismatchedCertificateAndKeyState() async throws {
        let container = FileManager.default.temporaryDirectory
            .appendingPathComponent("flowlight-store-ca-mismatch-\(UUID().uuidString)", isDirectory: true)
        let authority = CertificateAuthority(directory: container.appendingPathComponent("owned", isDirectory: true))
        let foreign = CertificateAuthority(directory: container.appendingPathComponent("foreign", isDirectory: true))
        defer {
            try? authority.remove()
            try? foreign.remove()
            try? FileManager.default.removeItem(at: container)
        }

        try authority.ensure()
        try foreign.ensure()
        let foreignPEM = try Data(contentsOf: foreign.caCertificateURL)
        try foreignPEM.write(to: authority.caCertificateURL, options: .atomic)

        XCTAssertFalse(
            authority.exists,
            "a certificate whose public key does not match the app-owned CA key must not be accepted"
        )

        try authority.ensure()
        XCTAssertTrue(authority.exists)
        let repairedRoot = try XCTUnwrap(authority.caCertificate())
        let foreignRoot = try XCTUnwrap(foreign.caCertificate())
        XCTAssertNotEqual(
            SecCertificateCopyData(repairedRoot) as Data,
            SecCertificateCopyData(foreignRoot) as Data
        )
        try await assertTrustedIdentity(
            authority.identity(for: "api.example.com"),
            host: "api.example.com",
            root: repairedRoot
        )
    }

    func testNativeCertificateAuthorityRemovalPreservesAnImportedRootCertificate() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("flowlight-store-ca-imported-\(UUID().uuidString)", isDirectory: true)
        let authority = CertificateAuthority(directory: directory)
        var importedRoot: SecCertificate?
        defer {
            if let importedRoot {
                SecItemDelete([
                    kSecClass as String: kSecClassCertificate,
                    kSecValueRef as String: importedRoot,
                ] as CFDictionary)
            }
            try? authority.remove()
        }

        try authority.ensure()
        let root = try XCTUnwrap(authority.caCertificate())
        let add: [String: Any] = [
            kSecClass as String: kSecClassCertificate,
            kSecValueRef as String: root,
        ]
        XCTAssertEqual(SecItemAdd(add as CFDictionary, nil), errSecSuccess)
        importedRoot = root

        try? authority.remove()

        var retained: CFTypeRef?
        let lookup: [String: Any] = [
            kSecClass as String: kSecClassCertificate,
            kSecValueRef as String: root,
            kSecReturnRef as String: true,
        ]
        XCTAssertEqual(
            SecItemCopyMatching(lookup as CFDictionary, &retained),
            errSecSuccess,
            "removing app-owned CA state must leave a certificate the user imported into Keychain"
        )
        XCTAssertNotNil(retained)
    }

    func testNativeCertificateAuthorityRejectsUnsafeHostMaterial() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("flowlight-store-ca-invalid-\(UUID().uuidString)", isDirectory: true)
        let authority = CertificateAuthority(directory: directory)
        defer { try? authority.remove() }

        XCTAssertThrowsError(try authority.identity(for: "example.com\nsubjectAltName=DNS:attacker.example"))
    }

    private func keychainCertificateDERs() -> Set<Data> {
        var result: CFTypeRef?
        let status = SecItemCopyMatching([
            kSecClass as String: kSecClassCertificate,
            kSecMatchLimit as String: kSecMatchLimitAll,
            kSecReturnRef as String: true,
        ] as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let certificates = result as? [SecCertificate] else { return [] }
        return Set(certificates.map { SecCertificateCopyData($0) as Data })
    }

    private func keychainContains(persistentReference: Data) -> Bool {
        var result: CFTypeRef?
        let status = SecItemCopyMatching([
            kSecValuePersistentRef as String: persistentReference,
            kSecReturnRef as String: true,
        ] as CFDictionary, &result)
        return status == errSecSuccess && result != nil
    }

    private func authorize(
        _ controller: InspectionController,
        host: String,
        owner: InspectionRecorder.Owner
    ) async -> Bool {
        await withCheckedContinuation { continuation in
            controller.authorizeProxyConnection(host: host, port: 443, owner: owner) { allowed in
                continuation.resume(returning: allowed)
            }
        }
    }

    private func authorizeResolved(
        _ controller: InspectionController,
        host: String,
        remoteIP: String,
        owner: InspectionRecorder.Owner,
        authorizedRuleID: UUID? = nil
    ) async -> Bool {
        await withCheckedContinuation { continuation in
            controller.authorizeResolvedProxyConnection(
                host: host,
                remoteIP: remoteIP,
                port: 443,
                owner: owner,
                authorizedRuleID: authorizedRuleID
            ) { allowed in
                continuation.resume(returning: allowed)
            }
        }
    }

    private func assertTrustedIdentity(_ identity: SecIdentity, host: String, root: SecCertificate) async throws {
        var leaf: SecCertificate?
        XCTAssertEqual(SecIdentityCopyCertificate(identity, &leaf), errSecSuccess)
        let certificate = try XCTUnwrap(leaf)
        let policy = SecPolicyCreateSSL(true, host as CFString)
        var trust: SecTrust?
        XCTAssertEqual(SecTrustCreateWithCertificates([certificate, root] as CFArray, policy, &trust), errSecSuccess)
        let evaluated = try XCTUnwrap(trust)
        XCTAssertEqual(SecTrustSetAnchorCertificates(evaluated, [root] as CFArray), errSecSuccess)
        XCTAssertEqual(SecTrustSetAnchorCertificatesOnly(evaluated, true), errSecSuccess)
        let result = await Task.detached(priority: .userInitiated) {
            var error: CFError?
            let trusted = SecTrustEvaluateWithError(evaluated, &error)
            return (trusted: trusted, error: error.map(String.init(describing:)))
        }.value
        XCTAssertTrue(result.trusted, result.error ?? "trust failed")
    }
}
