import Combine
import SystemExtensions
import XCTest
@testable import Flowlight

@MainActor
final class StoreExtensionTests: XCTestCase {
    func testStoreHostEmbedsDiscoverableSystemFilter() throws {
        let contents = Bundle.main.bundleURL.appendingPathComponent("Contents")
        let filterURL = contents.appendingPathComponent(
            "Library/SystemExtensions/\(FlowlightConstants.extensionBundleIdentifier).systemextension"
        )
        let filter = try XCTUnwrap(Bundle(url: filterURL))
        XCTAssertEqual(filter.infoDictionary?["CFBundlePackageType"] as? String, "SYSX")
        XCTAssertNil(filter.infoDictionary?["NSExtension"])
        let usage = try XCTUnwrap(filter.infoDictionary?["NSSystemExtensionUsageDescription"] as? String)
        XCTAssertFalse(usage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        let network = try XCTUnwrap(filter.infoDictionary?["NetworkExtension"] as? [String: Any])
        let providers = try XCTUnwrap(network["NEProviderClasses"] as? [String: String])
        XCTAssertTrue(providers["com.apple.networkextension.filter-data"]?.hasSuffix(".FilterDataProvider") == true)
        XCTAssertEqual(network["NEMachServiceName"] as? String, FlowlightConstants.machServiceName)
        XCTAssertFalse(FileManager.default.fileExists(atPath:
            contents.appendingPathComponent("PlugIns/\(FlowlightConstants.extensionBundleIdentifier).appex").path))
        XCTAssertFalse(ExtensionManager.expectedExtensionVersion.isEmpty)
        XCTAssertEqual(ExtensionManager.expectedExtensionVersion,
                       ExtensionManager.extensionIdentity(filter.infoDictionary))
    }

    func testStoreCollectorPersistsExplicitModeAndLeavesSamplerRunningDuringFilterRecovery() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let suite = "StoreCollectorTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = AnomalySettings.Keys.captureMode
        // An older Developer edition preference was never a Store selection.
        defaults.set(CaptureMode.nettop.rawValue, forKey: "capture.mode")
        let monitor = TrafficMonitor(databaseURL: directory.appendingPathComponent("collector.sqlite"),
                                     captureDefaults: defaults)
        XCTAssertEqual(monitor.mode, .networkExtension)
        XCTAssertNil(defaults.persistentDomain(forName: suite)?[key])

        monitor.setMode(.networkExtension)
        XCTAssertEqual(defaults.string(forKey: key), CaptureMode.networkExtension.rawValue)
        monitor.setMode(.nettop)
        XCTAssertEqual(defaults.string(forKey: key), CaptureMode.nettop.rawValue)
        let restarted = TrafficMonitor(
            databaseURL: directory.appendingPathComponent("restarted.sqlite"),
            trafficSourceFactory: {
                guard defaults.string(forKey: key) == CaptureMode.nettop.rawValue else {
                    return UnavailableTrafficSource(message: "No signed filter in this test")
                }
                // Drive the real one-shot parser and heartbeat with deterministic quiet output. The native
                // NetworkStatistics process can hang independently of source selection on the test machine.
                let sampler = NettopTrafficSource()
                sampler.executable = "/usr/bin/printf"
                sampler.arguments = ["time,interface,bytes_in,bytes_out,\n"]
                return sampler
            },
            captureDefaults: defaults
        )
        XCTAssertEqual(restarted.mode, .nettop)
        XCTAssertEqual(restarted.coverageCapture, .unavailable, "selecting the sampler does not prove it is collecting")
        XCTAssertEqual(restarted.askEnvironment().captureSource, "nettop sampler")

        let standard = UserDefaults.standard
        let appDomain = standard.persistentDomain(forName: try XCTUnwrap(Bundle.main.bundleIdentifier))
        let disabledKeys = [AnomalySettings.Keys.notifications, AnomalySettings.Keys.ownerLookup, InspectionController.Keys.enabled]
        for key in disabledKeys { standard.set(false, forKey: key) }
        defer { for key in disabledKeys { standard.set(appDomain?[key], forKey: key) } }

        restarted.start()
        let receiving = expectation(description: "nettop produced a successful sample")
        let sampler = restarted.liveState.$snapshot.filter(\.isReceiving).first().sink { _ in receiving.fulfill() }
        defer { sampler.cancel() }
        await fulfillment(of: [receiving], timeout: 10)
        let sampling = L("Sampling with nettop every second")
        XCTAssertEqual(restarted.status, sampling)
        XCTAssertFalse(restarted.inspection.attributionReady)
        XCTAssertFalse(restarted.canBlock)
        XCTAssertFalse(restarted.extensionFellBack)
        XCTAssertEqual(restarted.captureState, .stopped)

        // These are the same entry points used by Filter Refresh, enablement, and reboot callbacks.
        restarted.reconnectSource()
        restarted.extensionRebootDeferred()
        XCTAssertEqual(restarted.status, sampling)
        XCTAssertEqual(restarted.mode, .nettop)
        XCTAssertEqual(defaults.string(forKey: key), CaptureMode.nettop.rawValue)
        XCTAssertTrue(restarted.isReceiving)
        XCTAssertEqual(restarted.coverageCapture, .sampler)

        restarted.inspection.setAttributionReady(true)
        restarted.setMode(.networkExtension)
        XCTAssertFalse(restarted.isReceiving)
        XCTAssertEqual(restarted.coverageCapture, .unavailable, "a selected filter isn't necessarily collecting")
        XCTAssertFalse(restarted.inspection.attributionReady)
        XCTAssertEqual(defaults.string(forKey: key), CaptureMode.networkExtension.rawValue)

        restarted.extensionRebootDeferred()
        XCTAssertTrue(restarted.extensionFellBack)
        XCTAssertEqual(restarted.coverageCapture, .unavailable, "a filter outage must not be shown as sampler fallback")
    }

    func testAutomaticSamplerRequiresVerifiedFilterAndAnEligibleOutage() {
        var fallback = ExtensionRecovery.StoreFallback()
        func eligible(_ exhausted: Bool = true, state: ExtensionManager.State? = .enabled,
                      entitled: Bool = true, blocked: Bool = false, update: Bool = false,
                      mode: CaptureMode = .networkExtension) -> Bool {
            fallback.allowsSampler(mode: mode, state: state, entitled: entitled, blocked: blocked,
                                   hasUpdateBarrier: update, exhausted: exhausted)
        }
        XCTAssertFalse(eligible(), "an initial setup failure must stay on the filter selection")
        fallback.verifiedHealthy()
        XCTAssertFalse(eligible(false))
        XCTAssertTrue(eligible())
        for state: ExtensionManager.State? in [nil, .unknown, .needsReboot, .disabled, .awaitingApproval, .installing] {
            XCTAssertFalse(eligible(state: state))
        }
        XCTAssertFalse(eligible(entitled: false))
        XCTAssertFalse(eligible(blocked: true))
        XCTAssertFalse(eligible(update: true))
        XCTAssertFalse(eligible(mode: .nettop))
        fallback.revoke()
        XCTAssertFalse(eligible(), "approval or version changes must invalidate prior health")
    }

    func testAutomaticSamplerCoverageAndCallbacksFollowVerifiedHandoff() {
        typealias Fallback = ExtensionRecovery.StoreFallback
        let oldFilter = UUID(), sampler = UUID(), verifyingFilter = UUID(), manualSampler = UUID()
        XCTAssertEqual(Fallback.coverage(mode: .networkExtension, filterHealthy: false,
                                         fallbackActive: true, isReceiving: false), .unavailable)
        XCTAssertEqual(Fallback.coverage(mode: .networkExtension, filterHealthy: false,
                                         fallbackActive: true, isReceiving: true), .fellBack)
        XCTAssertTrue(Fallback.acceptsLiveCapture(from: sampler, samplerRun: sampler,
                                                  sourceRun: verifyingFilter, selectedSourceReady: false))
        XCTAssertFalse(Fallback.acceptsLiveCapture(from: verifyingFilter, samplerRun: sampler,
                                                   sourceRun: verifyingFilter, selectedSourceReady: true))
        XCTAssertFalse(Fallback.acceptsLiveCapture(from: oldFilter, samplerRun: sampler,
                                                   sourceRun: verifyingFilter, selectedSourceReady: false))
        XCTAssertFalse(Fallback.acceptsLiveCapture(from: sampler, samplerRun: nil,
                                                   sourceRun: verifyingFilter, selectedSourceReady: true))
        XCTAssertTrue(Fallback.acceptsLiveCapture(from: verifyingFilter, samplerRun: nil,
                                                  sourceRun: verifyingFilter, selectedSourceReady: true))
        XCTAssertEqual(Fallback.coverage(mode: .networkExtension, filterHealthy: true,
                                         fallbackActive: false, isReceiving: false), .filter)
        XCTAssertFalse(Fallback.acceptsLiveCapture(from: verifyingFilter, samplerRun: nil,
                                                   sourceRun: manualSampler, selectedSourceReady: true))
    }

    func testSuspendingFilterEnforcementRejectsAnInFlightPolicyPublication() {
        let live = LiveAgentPolicies()
        let policy = AgentPolicy(agentID: "test-sampler-policy", enabled: true, enforce: true)
        live.replace([policy])
        XCTAssertNotNil(live.resolve(identities: [policy.agentID]))
        live.setSuspended(true)
        live.replace([policy])
        XCTAssertNil(live.resolve(identities: [policy.agentID]))
        live.setSuspended(false)
        XCTAssertNotNil(live.resolve(identities: [policy.agentID]))
    }

    func testSuccessfulProcessWithoutNettopHeaderDoesNotReportSampleHealth() async {
        let source = NettopTrafficSource()
        source.executable = "/usr/bin/printf"
        source.arguments = ["permission unavailable\n"]
        let rejected = expectation(description: "unreadable sample rejected")
        let beat = expectation(description: "no heartbeat")
        beat.isInverted = true
        source.start(sink: { _ in beat.fulfill() }, status: { message in
            if message == L("nettop returned no readable sample.") { rejected.fulfill() }
        })
        defer { source.stop() }
        await fulfillment(of: [rejected, beat], timeout: 1)
    }

    func testExplicitRebootDeferralOutranksEarlierAndLaterPreferenceAndPropertiesReads() {
        var lifecycle = ExtensionManager.Lifecycle()
        let beforeOperation = lifecycle.revision
        lifecycle.applyPreferences(.enabled, startedAt: beforeOperation)
        lifecycle.begin()
        let duringOperation = lifecycle.revision
        lifecycle.finish(.awaitingApproval)
        lifecycle.applyPreferences(.enabled, startedAt: beforeOperation)
        XCTAssertEqual(lifecycle.state, .awaitingApproval)
        XCTAssertFalse(lifecycle.acceptsRead(startedAt: duringOperation))

        lifecycle.finish(.needsReboot)
        for revision in [beforeOperation, duringOperation, lifecycle.revision] {
            XCTAssertFalse(lifecycle.acceptsRead(startedAt: revision), "Properties cannot resolve the deferral")
            for preference: ExtensionManager.State in [.enabled, .disabled, .notInstalled, .failed("read failed")] {
                lifecycle.applyPreferences(preference, startedAt: revision)
                XCTAssertEqual(lifecycle.state, .needsReboot)
            }
        }
        XCTAssertFalse(lifecycle.state.allowsFilterChanges)
    }

    func testLifecycleRejectsStalePropertiesAndPreferencesEvenAfterSuccessfulChange() {
        var lifecycle = ExtensionManager.Lifecycle()
        let beforeChange = lifecycle.revision
        lifecycle.begin()
        lifecycle.finish(.disabled)
        XCTAssertFalse(lifecycle.acceptsRead(startedAt: beforeChange))
        lifecycle.applyPreferences(.enabled, startedAt: beforeChange)
        XCTAssertEqual(lifecycle.state, .disabled)
        XCTAssertTrue(lifecycle.acceptsRead(startedAt: lifecycle.revision))
        lifecycle.applyPreferences(.enabled, startedAt: lifecycle.revision)
        XCTAssertEqual(lifecycle.state, .enabled)
    }

    func testPreferenceReadFailurePreservesKnownStoreFilterState() {
        for state: ExtensionManager.State in [.enabled, .disabled, .notInstalled] {
            var lifecycle = ExtensionManager.Lifecycle()
            let revision = lifecycle.revision
            lifecycle.applyPreferences(state, startedAt: revision)
            lifecycle.applyPreferences(.failed("read failed"), startedAt: revision)
            XCTAssertEqual(lifecycle.state, state)
        }

        var lifecycle = ExtensionManager.Lifecycle()
        let initialRevision = lifecycle.revision
        lifecycle.applyPreferences(.failed("initial read failed"), startedAt: initialRevision)
        XCTAssertEqual(lifecycle.state, .failed("initial read failed"))
        lifecycle.applyPreferences(.enabled, startedAt: initialRevision)
        XCTAssertEqual(lifecycle.state, .enabled)

        lifecycle.begin()
        lifecycle.finish(.failed("disable failed"))
        XCTAssertEqual(lifecycle.state, .failed("disable failed"))
        lifecycle.applyPreferences(.failed("later read failed"), startedAt: lifecycle.revision)
        XCTAssertEqual(lifecycle.state, .failed("disable failed"))
    }

    func testOnlyConfirmedPropertiesEvidenceOffersReinstallDuringAnOutage() {
        let expected = "0.19.2/100"
        XCTAssertNil(ExtensionManager.VersionCheck(expectedVersion: expected).recoveryIncident)
        XCTAssertNil(ExtensionManager.VersionCheck(installed: [expected], expectedVersion: expected).recoveryIncident)
        XCTAssertNil(ExtensionManager.VersionCheck(installed: [expected], expectedVersion: expected,
                                                   awaitingReboot: ["0.19.2"]).recoveryIncident)
        XCTAssertEqual(ExtensionManager.VersionCheck(installed: [expected], expectedVersion: expected,
                                                     awaitingReboot: ["0.19.1/99"]).recoveryIncident?.kind, .heldCopies)
        let mismatch = ExtensionManager.VersionCheck(installed: ["0.19.2/99"], expectedVersion: expected)
        XCTAssertEqual(mismatch.recoveryIncident, .init(kind: .identityMismatch, actual: "0.19.2/99", expected: expected))
    }

    func testDirectReplacementRequiresOneStrictlyOlderNumericIdentityForThisEmbeddedBuild() {
        let expected = "0.19.3/102"
        func eligible(_ actual: String?, expectedByIncident: String = "0.19.3/102",
                      kind: ExtensionUpdateIncident.Kind = .identityMismatch) -> Bool {
            ExtensionManager.canReplaceOlderStoreFilter(
                .init(kind: kind, actual: actual, expected: expectedByIncident), embeddedIdentity: expected
            )
        }
        XCTAssertTrue(eligible("0.19.3/101"))
        XCTAssertTrue(eligible("0.19.2/99"))
        for actual in [nil, "", "0.19.3/102", "0.19.3/103", "0.19.2/102", "0.19.2/103", "0.20.0/100",
                       "0.19.2", "0.19.2/", "0.19.3/101beta", "0.19rc.2/99", "0.19..2/99", "0.19.2/99, 0.19.3/101"] {
            XCTAssertFalse(eligible(actual), "unexpected replacement eligibility for \(actual ?? "nil")")
        }
        XCTAssertFalse(eligible("0.19.3/101", expectedByIncident: "0.19.3/103"))
        XCTAssertFalse(eligible("0.19.3/101", kind: .heldCopies))
        XCTAssertFalse(ExtensionManager.canReplaceOlderStoreFilter(nil, embeddedIdentity: expected))
        XCTAssertFalse(ExtensionManager.canReplaceOlderStoreFilter(
            .init(kind: .identityMismatch, actual: "0.19.3/101", expected: "0.19.3/102beta"),
            embeddedIdentity: "0.19.3/102beta"
        ))
    }

    func testReinstallReplacesOlderFilterWithoutDisablingAndPreservesApprovalAndCompletion() throws {
        let system = StubFilterSystem()
        let manager = system.makeManager()
        var approvals = 0
        var results: [ExtensionManager.ReinstallResult] = []
        manager.reinstall(using: try olderFilterIncident(), approvalRequired: { approvals += 1 }) { results.append($0) }

        XCTAssertEqual(manager.state, .installing)
        XCTAssertEqual(system.requests.count, 1)
        XCTAssertEqual(system.preferenceChanges, [], "replacement must not disable the current filter")
        let activation = try XCTUnwrap(system.requests.first)
        manager.requestNeedsUserApproval(activation)
        XCTAssertEqual(approvals, 1)
        XCTAssertEqual(manager.state, .awaitingApproval)
        XCTAssertTrue(results.isEmpty)

        manager.request(activation, didFinishWithResult: .completed)
        XCTAssertEqual(system.requests.count, 1, "completion must not submit another activation")
        XCTAssertEqual(system.preferenceChanges, [true])
        XCTAssertEqual(manager.state, .enabled)
        XCTAssertEqual(results, [.started])
    }

    func testRebootDeferredDuringReplacementDoesNotWritePreferencesOrSubmitAnotherRequest() throws {
        let system = StubFilterSystem()
        let manager = system.makeManager()
        let incident = try olderFilterIncident()
        var deferrals = 0
        manager.onRebootDeferred = { deferrals += 1 }
        var results: [ExtensionManager.ReinstallResult] = []
        manager.reinstall(using: incident, completion: { results.append($0) })
        manager.request(try XCTUnwrap(system.requests.first), didFinishWithResult: .willCompleteAfterReboot)

        XCTAssertEqual(manager.state, .needsReboot)
        XCTAssertEqual(deferrals, 1)
        XCTAssertEqual(results, [.rebootRequired])
        manager.reinstall(using: incident, completion: { results.append($0) })
        XCTAssertEqual(results, [.rebootRequired, .rebootRequired])
        XCTAssertEqual(system.requests.count, 1)
        XCTAssertTrue(system.preferenceChanges.isEmpty)
    }

    func testSameBuildReinstallAndUninstallStillDeactivateFirst() throws {
        let sameBuild = ExtensionManager.expectedExtensionVersion
        let system = StubFilterSystem()
        let manager = system.makeManager()
        var results: [ExtensionManager.ReinstallResult] = []
        manager.reinstall(using: .init(kind: .identityMismatch, actual: sameBuild, expected: sameBuild),
                          completion: { results.append($0) })
        XCTAssertEqual(system.preferenceChanges, [false])
        XCTAssertEqual(system.requests.count, 1)
        manager.request(try XCTUnwrap(system.requests.first), didFinishWithResult: .completed)
        XCTAssertEqual(system.requests.count, 2)
        XCTAssertTrue(results.isEmpty)
        manager.request(try XCTUnwrap(system.requests.last), didFinishWithResult: .completed)
        XCTAssertEqual(system.preferenceChanges, [false, true])
        XCTAssertEqual(results, [.started])

        manager.deactivate()
        XCTAssertEqual(system.preferenceChanges, [false, true, false])
        XCTAssertEqual(system.requests.count, 3)
        XCTAssertEqual(results, [.started])
    }

    private func olderFilterIncident() throws -> ExtensionUpdateIncident {
        let embedded = ExtensionManager.expectedExtensionVersion
        let parts = embedded.split(separator: "/")
        let version = try XCTUnwrap(parts.first)
        let build = try XCTUnwrap(parts.last.flatMap { Int($0) })
        let check = ExtensionManager.VersionCheck(installed: ["\(version)/\(build - 1)"], expectedVersion: embedded)
        return try XCTUnwrap(check.recoveryIncident)
    }

    private final class StubFilterSystem {
        var requests: [OSSystemExtensionRequest] = []
        var preferenceChanges: [Bool] = []

        @MainActor func makeManager() -> ExtensionManager {
            ExtensionManager(storeSystemOperations: .init(
                submit: { self.requests.append($0) },
                savePreference: { enabled, complete in
                    self.preferenceChanges.append(enabled)
                    complete(.succeeded)
                }
            ))
        }
    }

    func testStoreOuterRetriesBackOffAndRespectFilterLifecycle() {
        typealias Retry = ExtensionRecovery.StoreRetry
        XCTAssertEqual((0..<6).map(ExtensionRecovery.outerRetryDelay), [20, 60, 180, 600, 600, 600])
        XCTAssertEqual(Retry.afterOutage(state: .enabled, blocked: false, hasUpdateIncident: false), .reconnect)
        for state: ExtensionManager.State in [.unknown, .installing, .awaitingApproval] {
            XCTAssertEqual(Retry.afterOutage(state: state, blocked: false, hasUpdateIncident: false), .wait)
        }
        for state: ExtensionManager.State in [.needsReboot, .disabled, .notInstalled, .failed("read failed")] {
            XCTAssertEqual(Retry.afterOutage(state: state, blocked: false, hasUpdateIncident: false), .stop)
        }
        XCTAssertEqual(Retry.afterOutage(state: .enabled, blocked: true, hasUpdateIncident: false), .stop)
        XCTAssertEqual(Retry.afterOutage(state: .enabled, blocked: false, hasUpdateIncident: true), .stop)
    }

    func testStoreReconnectRequestsOneVersionProbeBeforeGivingUp() {
        var recovery = ExtensionRecovery()
        var probes = 0
        for _ in 0..<ExtensionRecovery.maxAttempts {
            if case .repairVersion = recovery.next() { probes += 1 }
        }
        XCTAssertEqual(probes, 1)
        XCTAssertTrue(recovery.gaveUp)
        XCTAssertEqual(recovery.next(), .fallBack)
    }
}
