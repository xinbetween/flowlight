import CryptoKit
import XCTest
@testable import Flowlight

final class RulePackCatalogUpdaterTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let productionAppVersion = "0.18.6"

    @MainActor
    func testBootstrapAcceptsBundledCatalogWithoutNetwork() async throws {
        let fixture = try productionFixture()
        let db = try database("bootstrap")
        let store = RulePackStore()
        final class Counter: @unchecked Sendable { var calls = 0 }
        let counter = Counter()
        let updater = RulePackCatalogUpdater(
            db: db, store: store, currentAppVersion: productionAppVersion,
            bundledCatalog: { fixture },
            transport: { _ in counter.calls += 1; throw URLError(.badServerResponse) },
            now: { self.now }
        )

        await updater.bootstrap()

        XCTAssertEqual(counter.calls, 0)
        XCTAssertEqual(updater.receipt?.sequence, 4)
        XCTAssertEqual(updater.status, .current)
        XCTAssertEqual(store.definitions.map(\.id), BuiltInRulePacks.all.map(\.id).sorted())
        XCTAssertEqual(store.definitions.reduce(0) { $0 + $1.entries.count }, 84_895)
        let balanced = try XCTUnwrap(
            store.definitions.first { $0.id == AdvertisingPackTierPolicy.balancedID }
        )
        XCTAssertEqual(balanced.entries.count, 42_385)
        XCTAssertTrue(updater.isDownloadedUpdate(balanced))
        XCTAssertNotNil(store.reviewReceipt(for: balanced))
    }

    @MainActor
    func testFreshInstallSeedsOnlyReviewedStarterPacks() async throws {
        let fixture = try productionFixture()
        let db = try database("starter-packs")
        let store = RulePackStore()
        let updater = RulePackCatalogUpdater(
            db: db, store: store, currentAppVersion: productionAppVersion,
            bundledCatalog: { fixture }, now: { self.now }
        )

        let resolved = await updater.bootstrap(starterPacks: true)
        XCTAssertTrue(resolved)
        let saved = try db.loadRulePackCatalogBootstrap(catalogID: RulePackCatalogVerifier.catalogID).configurations
        XCTAssertEqual(Set(saved.filter(\.enabled).map(\.packID)), [
            "official.advertising", "official.telemetry", "official.tracking"
        ])
        XCTAssertEqual(saved.first { $0.packID == "official.advertising-aggressive" }?.enabled, false)
        for config in saved where config.enabled {
            let definition = try XCTUnwrap(store.definitions.first { $0.id == config.packID })
            XCTAssertEqual(config.scope, .allApps)
            XCTAssertTrue(config.apps.isEmpty)
            XCTAssertTrue(config.isConsented(to: definition))
            XCTAssertTrue(store.configuration(for: config.packID).enabled)
        }
        try db.clearAll()
        let receipt = try db.raw("SELECT policy FROM rule_pack_starter_receipts", []) { $0.text(0) }
        XCTAssertEqual(receipt, ["0.19.7"])
    }

    @MainActor
    func testStarterPacksAndCatalogRollbackTogetherAndRetry() async throws {
        let fixture = try productionFixture()
        let db = try database("starter-pack-retry")
        let updater = RulePackCatalogUpdater(
            db: db, store: RulePackStore(), currentAppVersion: productionAppVersion,
            bundledCatalog: { fixture }, now: { self.now }
        )
        _ = try db.raw("""
            CREATE TRIGGER reject_starter BEFORE INSERT ON rule_packs WHEN NEW.pack_id = 'official.telemetry'
            BEGIN SELECT RAISE(ABORT, 'injected starter write failure'); END
            """, []) { _ in 0 }
        let failed = await updater.bootstrap(starterPacks: true)
        XCTAssertFalse(failed)
        let state = try db.loadRulePackCatalogBootstrap(catalogID: RulePackCatalogVerifier.catalogID)
        XCTAssertNil(state.state.receipt)
        XCTAssertTrue(state.configurations.isEmpty)
        _ = try db.raw("DROP TRIGGER reject_starter", []) { _ in 0 }
        let retried = await updater.bootstrap(starterPacks: true)
        XCTAssertTrue(retried)
        XCTAssertEqual(try db.loadRulePackCatalogBootstrap(catalogID: RulePackCatalogVerifier.catalogID)
            .configurations.filter(\.enabled).count, 3)
    }

    @MainActor
    func testPendingStarterOfferDoesNotChangeAcceptedCatalogOrSavedChoices() async throws {
        let fixture = try productionFixture()
        let db = try database("existing-starter-packs")
        let store = RulePackStore()
        let updater = RulePackCatalogUpdater(
            db: db, store: store, currentAppVersion: productionAppVersion,
            bundledCatalog: { fixture }, now: { self.now }
        )
        await updater.bootstrap() // A prior version accepted the catalog, but the user chose no packs.
        await updater.bootstrap(starterPacks: true)
        let catalogID = RulePackCatalogVerifier.catalogID
        XCTAssertTrue(try db.loadRulePackCatalogBootstrap(catalogID: catalogID).configurations.isEmpty)

        let savedOff = RulePackConfiguration(packID: "official.advertising", scope: .selectedApps, apps: ["com.example.app"])
        try db.saveRulePackConfiguration(savedOff, reviewed: nil)
        let definition = try XCTUnwrap(store.definitions.first { $0.id == AdvertisingPackTierPolicy.aggressiveID })
        let aggressive = RulePackConfiguration(packID: definition.id, enabled: true, scope: .selectedApps,
                                              apps: ["com.example.app"], consentedVersion: definition.manifest.version,
                                              consentedContentSHA256: definition.manifest.contentSHA256)
        let review = try XCTUnwrap(store.reviewReceipt(for: definition))
        try db.saveRulePackConfiguration(aggressive, reviewed: review)
        let exception = RulePackOverride(packID: aggressive.packID, app: "com.example.app", host: "example.com")
        try db.saveRulePackOverride(exception)
        await updater.bootstrap(starterPacks: true)
        let saved = try db.loadRulePackCatalogBootstrap(catalogID: catalogID)
        XCTAssertEqual(saved.configurations, [savedOff, aggressive])
        XCTAssertEqual(saved.overrides, [exception])
    }

    @MainActor
    func testStarterOfferDoesNotApproveADifferentSignedCatalog() async throws {
        let key = P256.Signing.PrivateKey()
        let catalog = try signedCatalog(key: key, sequence: 4, definitions: [newDefinition()])
        let db = try database("different-starter-catalog")
        let updater = RulePackCatalogUpdater(
            db: db, store: RulePackStore(), currentAppVersion: productionAppVersion,
            bundledCatalog: { catalog }, trustedSigners: [signer(key)], now: { self.now }
        )
        let resolved = await updater.bootstrap(starterPacks: true)
        XCTAssertTrue(resolved)
        XCTAssertTrue(try db.loadRulePackCatalogBootstrap(catalogID: RulePackCatalogVerifier.catalogID).configurations.isEmpty)
    }

    @MainActor
    func testConditional304ReverifiesCacheAndAdvancesSchedule() async throws {
        let fixture = try productionFixture()
        let db = try database("not-modified")
        let store = RulePackStore()
        final class Capture: @unchecked Sendable { var request: URLRequest? }
        let capture = Capture()
        let response = HTTPURLResponse(
            url: try XCTUnwrap(URL(string: RulePackCatalogVerifier.sourceURL)),
            statusCode: 304, httpVersion: nil, headerFields: nil
        )!
        let updater = RulePackCatalogUpdater(
            db: db, store: store, currentAppVersion: productionAppVersion,
            bundledCatalog: { fixture },
            transport: { request in capture.request = request; return (Data(), response) },
            now: { self.now }
        )
        await updater.bootstrap()
        _ = try db.raw("UPDATE rule_pack_catalog_cache SET etag = ?, last_modified = ?",
                       [.text(#""catalog-1""#), .text("Mon, 19 Oct 2026 00:00:00 GMT")]) { _ in 0 }
        await updater.bootstrap()
        updater.startScheduling(networkingEnabled: true)

        await updater.checkNow()

        XCTAssertEqual(capture.request?.value(forHTTPHeaderField: "If-None-Match"), #""catalog-1""#)
        XCTAssertEqual(capture.request?.value(forHTTPHeaderField: "If-Modified-Since"),
                       "Mon, 19 Oct 2026 00:00:00 GMT")
        XCTAssertEqual(capture.request?.value(forHTTPHeaderField: "User-Agent"), "Flowlight/0.18.6")
        XCTAssertEqual(updater.status, .current)
        XCTAssertEqual(updater.catalogState.update.lastStatus, "not-modified")
        XCTAssertEqual(updater.catalogState.update.nextEligibleAttempt,
                       now.addingTimeInterval(RulePackCatalogUpdater.healthyInterval))
    }

    @MainActor
    func testVerified200PersistsValidatorsAndInstallsNewPackDefaultOff() async throws {
        let key = P256.Signing.PrivateKey()
        var compatible = newDefinition()
        compatible.manifest.minimumAppVersion = "0.15.4"
        let data = try signedCatalog(key: key, sequence: 2, definitions: [compatible])
        let db = try database("accepted-200")
        let store = RulePackStore(currentAppVersion: "0.15.4")
        let response = HTTPURLResponse(
            url: try XCTUnwrap(URL(string: RulePackCatalogVerifier.sourceURL)),
            statusCode: 200, httpVersion: nil,
            headerFields: ["Content-Type": "application/json; charset=utf-8",
                           "ETag": #""catalog-2""#, "Last-Modified": "Tue, 20 Oct 2026 00:00:00 GMT"]
        )!
        let updater = RulePackCatalogUpdater(
            db: db, store: store, currentAppVersion: "0.15.4",
            bundledCatalog: { data }, transport: { _ in (data, response) },
            trustedSigners: [signer(key)], now: { self.now }
        )
        await updater.bootstrap()
        updater.startScheduling(networkingEnabled: true)

        await updater.checkNow()

        XCTAssertEqual(updater.receipt?.sequence, 2)
        XCTAssertEqual(updater.catalogState.cache?.etag, #""catalog-2""#)
        XCTAssertEqual(updater.catalogState.cache?.lastModified, "Tue, 20 Oct 2026 00:00:00 GMT")
        let downloaded = try XCTUnwrap(store.definitions.first { $0.id == "official.new" })
        XCTAssertTrue(updater.isDownloadedUpdate(downloaded))
        XCTAssertFalse(store.configuration(for: "official.new").enabled)
        XCTAssertNil(store.snapshot)
    }

    @MainActor
    func testWrongMIMELeavesLastKnownGoodAndPersistsBackoff() async throws {
        let fixture = try productionFixture()
        let db = try database("mime-failure")
        let store = RulePackStore()
        let response = HTTPURLResponse(
            url: try XCTUnwrap(URL(string: RulePackCatalogVerifier.sourceURL)),
            statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "text/html"]
        )!
        let updater = RulePackCatalogUpdater(
            db: db, store: store, currentAppVersion: productionAppVersion,
            bundledCatalog: { fixture }, transport: { _ in (fixture, response) },
            now: { self.now }
        )
        await updater.bootstrap()
        let prior = updater.receipt
        updater.startScheduling(networkingEnabled: true)

        await updater.checkNow()

        XCTAssertEqual(updater.receipt, prior)
        XCTAssertEqual(updater.catalogState.update.failureCount, 1)
        XCTAssertEqual(updater.catalogState.update.nextEligibleAttempt,
                       now.addingTimeInterval(RulePackCatalogUpdater.failureBackoff[0]))
        guard case .failed(_, let usingLastKnownGood) = updater.status else {
            return XCTFail("wrong MIME should be a visible refresh failure")
        }
        XCTAssertTrue(usingLastKnownGood)
    }

    @MainActor
    func testHigherWatermarkWithMissingCacheEntersRecoveryAndOmitsValidators() async throws {
        let key = P256.Signing.PrivateKey()
        let sequenceTwo = try signedCatalog(key: key, sequence: 2, definitions: [newDefinition()])
        let verified = try RulePackCatalogVerifier.verify(
            data: sequenceTwo, trustedSigners: [signer(key)], now: Int64(now.timeIntervalSince1970),
            currentAppVersion: "0.15.4"
        )
        let composed = try RulePackCatalogComposition.compose(verified, currentAppVersion: "0.15.4")
        let db = try database("missing-cache")
        _ = try db.acceptVerifiedRulePackCatalog(
            composed, etag: "stale-validator", checkedAt: now,
            nextEligibleAt: now.addingTimeInterval(60)
        )
        _ = try db.raw("DELETE FROM rule_pack_catalog_cache") { _ in 0 }
        let store = RulePackStore()
        final class Capture: @unchecked Sendable { var request: URLRequest? }
        let capture = Capture()
        let response = HTTPURLResponse(
            url: try XCTUnwrap(URL(string: RulePackCatalogVerifier.sourceURL)),
            statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"]
        )!
        let updater = RulePackCatalogUpdater(
            db: db, store: store, currentAppVersion: "0.15.4",
            bundledCatalog: { try self.productionFixture() },
            transport: { request in capture.request = request; return (sequenceTwo, response) },
            trustedSigners: [signer(key)], now: { self.now }
        )

        await updater.bootstrap()
        XCTAssertTrue(store.definitions.isEmpty)
        XCTAssertTrue(store.isRecoveringCatalog)
        XCTAssertTrue(store.hasPackNavigation)
        XCTAssertEqual(store.pendingReviewCount, 0)
        XCTAssertTrue(store.unavailableReviewConfigurations.isEmpty)
        XCTAssertNil(store.snapshot)
        guard case .recovery = updater.status else { return XCTFail("missing cache must require recovery") }
        updater.startScheduling(networkingEnabled: true)
        await updater.checkNow()

        XCTAssertNil(capture.request?.value(forHTTPHeaderField: "If-None-Match"))
        XCTAssertNil(capture.request?.value(forHTTPHeaderField: "If-Modified-Since"))
        XCTAssertEqual(updater.receipt?.sequence, 2)
        XCTAssertEqual(updater.status, .current)
        XCTAssertFalse(store.definitions.isEmpty)
        XCTAssertFalse(store.isRecoveringCatalog)
    }

    @MainActor
    func testManualCheckBypassesScheduleAndFailureBackoffProgresses() async throws {
        let fixture = try productionFixture()
        let db = try database("manual-backoff")
        let store = RulePackStore()
        final class Clock: @unchecked Sendable { var date: Date; init(_ date: Date) { self.date = date } }
        final class Counter: @unchecked Sendable { var calls = 0 }
        let clock = Clock(now)
        let counter = Counter()
        let updater = RulePackCatalogUpdater(
            db: db, store: store, currentAppVersion: productionAppVersion,
            bundledCatalog: { fixture },
            transport: { _ in counter.calls += 1; throw URLError(.notConnectedToInternet) },
            now: { clock.date }
        )
        await updater.bootstrap()
        updater.startScheduling(networkingEnabled: true)

        for (index, delay) in RulePackCatalogUpdater.failureBackoff.enumerated() {
            await updater.checkNow()
            XCTAssertEqual(counter.calls, index + 1, "manual checks must bypass the future due time")
            XCTAssertEqual(updater.catalogState.update.failureCount, index + 1)
            XCTAssertEqual(updater.catalogState.update.nextEligibleAttempt,
                           clock.date.addingTimeInterval(delay))
            clock.date = clock.date.addingTimeInterval(10)
        }
        await updater.checkNow()
        XCTAssertEqual(counter.calls, 4)
        XCTAssertEqual(updater.catalogState.update.failureCount, 4)
        XCTAssertEqual(updater.catalogState.update.nextEligibleAttempt,
                       clock.date.addingTimeInterval(RulePackCatalogUpdater.failureBackoff[2]))
    }

    @MainActor
    func testConcurrentManualChecksShareOneInFlightRequest() async throws {
        let fixture = try productionFixture()
        let db = try database("one-in-flight")
        let store = RulePackStore()
        actor RequestCounter {
            private(set) var calls = 0

            func recordRequest() -> Bool {
                calls += 1
                return calls == 1
            }
        }
        let counter = RequestCounter()
        let started = expectation(description: "first catalog request started")
        let (responseGate, releaseResponse) = AsyncStream<Void>.makeStream()
        let response = HTTPURLResponse(
            url: try XCTUnwrap(URL(string: RulePackCatalogVerifier.sourceURL)),
            statusCode: 304, httpVersion: nil, headerFields: nil
        )!
        let updater = RulePackCatalogUpdater(
            db: db, store: store, currentAppVersion: productionAppVersion,
            bundledCatalog: { fixture }, transport: { _ in
                // A duplicate request must reach the assertion without blocking on the gate.
                if await counter.recordRequest() {
                    started.fulfill()
                    var responses = responseGate.makeAsyncIterator()
                    _ = await responses.next()
                }
                return (Data(), response)
            }, now: { self.now }
        )
        await updater.bootstrap()
        updater.startScheduling(networkingEnabled: true)

        async let first: Void = updater.checkNow()
        await fulfillment(of: [started], timeout: 5)
        guard await counter.calls > 0 else {
            releaseResponse.finish()
            await first
            return
        }
        await updater.checkNow()
        let requestCount = await counter.calls
        XCTAssertEqual(requestCount, 1)
        releaseResponse.finish()
        await first
        XCTAssertEqual(updater.status, .current)
    }

    @MainActor
    func testAutomaticRefreshPreferencePersistsAcrossUpdaterInstances() async throws {
        let fixture = try productionFixture()
        let db = try database("refresh-preference")
        let store = RulePackStore()
        let updater = RulePackCatalogUpdater(
            db: db, store: store, currentAppVersion: productionAppVersion,
            bundledCatalog: { fixture }, now: { self.now }
        )
        await updater.bootstrap()

        await updater.setAutomaticRefresh(false)

        XCTAssertFalse(updater.automaticRefresh)
        let reloaded = RulePackCatalogUpdater(
            db: db, store: RulePackStore(), currentAppVersion: productionAppVersion,
            bundledCatalog: { fixture }, now: { self.now }
        )
        await reloaded.bootstrap()
        XCTAssertFalse(reloaded.automaticRefresh)
    }

    @MainActor
    func testNetworkingDisabledNeverInvokesTransport() async throws {
        let fixture = try productionFixture()
        let db = try database("disabled-network")
        let store = RulePackStore()
        final class Counter: @unchecked Sendable { var calls = 0 }
        let counter = Counter()
        let updater = RulePackCatalogUpdater(
            db: db, store: store, currentAppVersion: productionAppVersion,
            bundledCatalog: { fixture },
            transport: { _ in counter.calls += 1; throw URLError(.notConnectedToInternet) },
            now: { self.now }
        )
        await updater.bootstrap()
        updater.startScheduling(networkingEnabled: false)

        await updater.checkNow()

        XCTAssertEqual(counter.calls, 0)
        XCTAssertEqual(updater.status, .current)
    }

    @MainActor
    func testAcceptedExpiredCatalogLoadsAsStaleLastKnownGood() async throws {
        let key = P256.Signing.PrivateKey()
        let acceptedAt = now.addingTimeInterval(-7_200)
        let data = try signedCatalog(
            key: key, sequence: 2, definitions: [newDefinition()],
            issuedAt: Int64(acceptedAt.timeIntervalSince1970) - 100,
            expiresAt: Int64(acceptedAt.timeIntervalSince1970) + 3_600
        )
        let verified = try RulePackCatalogVerifier.verify(
            data: data, trustedSigners: [signer(key)],
            now: Int64(acceptedAt.timeIntervalSince1970), currentAppVersion: "0.15.4"
        )
        let db = try database("expired-lkg")
        _ = try db.acceptVerifiedRulePackCatalog(
            try RulePackCatalogComposition.compose(verified, currentAppVersion: "0.15.4"), checkedAt: acceptedAt,
            nextEligibleAt: acceptedAt.addingTimeInterval(60)
        )
        let store = RulePackStore()
        let updater = RulePackCatalogUpdater(
            db: db, store: store, currentAppVersion: "0.15.4",
            bundledCatalog: { data }, trustedSigners: [signer(key)], now: { self.now }
        )

        await updater.bootstrap()

        XCTAssertEqual(updater.status, .stale)
        XCTAssertFalse(store.definitions.isEmpty)
    }

    @MainActor
    func testNeverAcceptedExpiredCatalogEntersRecovery() async throws {
        let key = P256.Signing.PrivateKey()
        let data = try signedCatalog(
            key: key, sequence: 2, definitions: [newDefinition()],
            issuedAt: Int64(now.timeIntervalSince1970) - 7_200,
            expiresAt: Int64(now.timeIntervalSince1970) - 3_600
        )
        let store = RulePackStore()
        let updater = RulePackCatalogUpdater(
            db: try database("expired-cold"), store: store, currentAppVersion: "0.15.4",
            bundledCatalog: { data }, trustedSigners: [signer(key)], now: { self.now }
        )

        await updater.bootstrap()

        guard case .recovery = updater.status else { return XCTFail("expired unaccepted content must fail closed") }
        XCTAssertTrue(store.definitions.isEmpty)
        XCTAssertNil(store.snapshot)
    }

    @MainActor
    func testRevokedSignerForAcceptedCacheEntersRecovery() async throws {
        let key = P256.Signing.PrivateKey()
        let data = try signedCatalog(key: key, sequence: 2, definitions: [newDefinition()])
        let db = try database("revoked-cache")
        let verified = try RulePackCatalogVerifier.verify(
            data: data, trustedSigners: [signer(key)], now: Int64(now.timeIntervalSince1970),
            currentAppVersion: "0.15.4"
        )
        _ = try db.acceptVerifiedRulePackCatalog(
            try RulePackCatalogComposition.compose(verified, currentAppVersion: "0.15.4"), checkedAt: now,
            nextEligibleAt: now.addingTimeInterval(60)
        )
        var revoked = signer(key)
        revoked.revoked = true
        let store = RulePackStore()
        let updater = RulePackCatalogUpdater(
            db: db, store: store, currentAppVersion: "0.15.4",
            bundledCatalog: { data }, trustedSigners: [revoked], now: { self.now }
        )

        await updater.bootstrap()

        guard case .recovery = updater.status else { return XCTFail("revoked cached signer must fail closed") }
        XCTAssertTrue(store.definitions.isEmpty)
        XCTAssertNil(store.snapshot)
    }

    @MainActor
    func testPersistenceFailureDoesNotPublishCandidateDefinitions() async throws {
        let key = P256.Signing.PrivateKey()
        let baseline = try signedCatalog(key: key, sequence: 1, definitions: [newDefinition()])
        var changed = newDefinition()
        changed.manifest.version = "2"
        let candidate = try signedCatalog(key: key, sequence: 2, definitions: [changed])
        let db = try database("failed-publication")
        let store = RulePackStore()
        let response = HTTPURLResponse(
            url: try XCTUnwrap(URL(string: RulePackCatalogVerifier.sourceURL)),
            statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"]
        )!
        let updater = RulePackCatalogUpdater(
            db: db, store: store, currentAppVersion: "0.15.4",
            bundledCatalog: { baseline }, transport: { _ in (candidate, response) },
            trustedSigners: [signer(key)], now: { self.now }
        )
        await updater.bootstrap()
        let before = store.definitions
        _ = try db.raw("DROP TABLE rule_pack_catalog_cache") { _ in 0 }
        updater.startScheduling(networkingEnabled: true)

        await updater.checkNow()

        XCTAssertEqual(store.definitions, before)
        XCTAssertEqual(updater.receipt?.sequence, 1)
        guard case .failed(_, let usingLastKnownGood) = updater.status else {
            return XCTFail("persistence failure should be visible")
        }
        XCTAssertTrue(usingLastKnownGood)
    }

    private func productionFixture() throws -> Data {
        let url = try XCTUnwrap(Bundle.main.url(forResource: "official", withExtension: "json"))
        return try Data(contentsOf: url)
    }

    private func database(_ name: String) throws -> TrafficDatabase {
        try TrafficDatabase(url: FileManager.default.temporaryDirectory
            .appendingPathComponent("flowlight-updater-\(name)-\(UUID().uuidString).sqlite"))
    }

    private func signer(_ key: P256.Signing.PrivateKey) -> RulePackCatalogTrustedSigner {
        RulePackCatalogTrustedSigner(
            keyID: "test-key", publisher: RulePackCatalogVerifier.publisher,
            catalogID: RulePackCatalogVerifier.catalogID, packIDPrefix: "official.",
            publicKeyPEM: key.publicKey.pemRepresentation,
            validFrom: Int64(now.timeIntervalSince1970) - 10_000,
            validUntil: Int64(now.timeIntervalSince1970) + 10_000,
            revoked: false
        )
    }

    private func newDefinition() -> RulePackDefinition {
        let entries = [RulePackEntry(id: 1, host: "new.example", category: .advertising)]
        return RulePackDefinition(
            manifest: RulePackManifest(
                id: "official.new", version: "1", generatedAt: now.addingTimeInterval(-100),
                entryCount: entries.count, contentSHA256: RulePackValidator.digest(entries),
                titleKey: "pack.new.title", summaryKey: "pack.new.summary", caveatKey: "pack.new.caveat",
                source: "test", license: "MIT"
            ),
            entries: entries
        )
    }

    private func signedCatalog(key: P256.Signing.PrivateKey, sequence: Int64,
                               definitions: [RulePackDefinition],
                               issuedAt: Int64? = nil, expiresAt: Int64? = nil) throws -> Data {
        let packs = definitions.sorted { $0.id < $1.id }.map { definition in
            RulePackCatalogWirePack(
                manifest: RulePackCatalogWireManifest(
                    id: definition.id, version: definition.manifest.version,
                    generatedAt: Int64(definition.manifest.generatedAt.timeIntervalSince1970),
                    entryCount: UInt32(definition.entries.count),
                    contentSHA256: definition.manifest.contentSHA256,
                    minimumAppVersion: definition.manifest.minimumAppVersion,
                    minimumExtensionProtocol: definition.manifest.minimumExtensionProtocol,
                    titleKey: definition.manifest.titleKey, summaryKey: definition.manifest.summaryKey,
                    caveatKey: definition.manifest.caveatKey, source: definition.manifest.source,
                    license: definition.manifest.license, format: definition.manifest.format
                ),
                entries: definition.entries
            )
        }
        var envelope = RulePackCatalogEnvelope(
            format: RulePackCatalogVerifier.catalogFormat,
            payload: RulePackCatalogPayload(
                catalogID: RulePackCatalogVerifier.catalogID,
                channel: RulePackCatalogVerifier.channel,
                sourceURL: RulePackCatalogVerifier.sourceURL,
                sequence: sequence,
                issuedAt: issuedAt ?? Int64(now.timeIntervalSince1970) - 100,
                expiresAt: expiresAt ?? Int64(now.timeIntervalSince1970) + 3_600,
                publisher: RulePackCatalogVerifier.publisher,
                packs: packs
            ),
            signatures: []
        )
        let signature = try key.signature(for: RulePackCatalogVerifier.canonicalPayload(for: envelope))
        envelope.signatures = [RulePackCatalogSignature(
            algorithm: RulePackCatalogVerifier.signatureAlgorithm,
            keyID: "test-key",
            value: Data(signature.derRepresentation).base64EncodedString()
        )]
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(envelope)
    }
}
