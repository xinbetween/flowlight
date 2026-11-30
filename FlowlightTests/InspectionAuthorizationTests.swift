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
final class InspectionAuthorizationTests: XCTestCase {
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
}
