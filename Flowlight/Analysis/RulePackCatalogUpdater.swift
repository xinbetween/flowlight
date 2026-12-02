import Foundation

@MainActor
final class RulePackCatalogUpdater: ObservableObject {
    enum Status: Equatable, Sendable {
        case idle
        case checking
        case current
        case stale
        case recovery(String)
        case failed(String, usingLastKnownGood: Bool)
    }

    enum UpdateError: Error, Equatable, CustomStringConvertible {
        case invalidResponse
        case wrongOrigin
        case badStatus(Int)
        case wrongMIME(String)
        case responseTooLarge
        case missingCache
        case rejectedCatalogInstall

        var description: String {
            switch self {
            case .invalidResponse: return "The official catalog returned an invalid response."
            case .wrongOrigin: return "The official catalog redirected outside its trusted HTTPS origin."
            case .badStatus(let code): return "The official catalog returned HTTP \(code)."
            case .wrongMIME(let value): return "The official catalog returned an unsupported content type: \(value)."
            case .responseTooLarge: return "The official catalog exceeded the 16 MiB size limit."
            case .missingCache: return "The server reported no change, but no verified cached catalog is available."
            case .rejectedCatalogInstall: return "The committed official catalog could not be installed."
            }
        }
    }

    nonisolated static let healthyInterval: TimeInterval = 24 * 60 * 60
    nonisolated static let startupDelay: TimeInterval = 8
    nonisolated static let failureBackoff: [TimeInterval] = [60 * 60, 6 * 60 * 60, 24 * 60 * 60]

    @Published private(set) var status: Status = .idle
    @Published private(set) var catalogState: RulePackCatalogState

    var automaticRefresh: Bool { catalogState.update.automaticRefresh }
    var receipt: RulePackCatalogReceipt? { catalogState.receipt }

    func isDownloadedUpdate(_ definition: RulePackDefinition) -> Bool {
        guard let builtIn = BuiltInRulePacks.all.first(where: { $0.id == definition.id }) else { return true }
        return builtIn != definition
    }

    private let db: TrafficDatabase
    private let store: RulePackStore
    private let currentAppVersion: String
    private let bundledCatalog: @Sendable () throws -> Data
    private let trustedSigners: [RulePackCatalogTrustedSigner]
    private let injectedTransport: HTTPDataTransport?
    private let now: @Sendable () -> Date
    private let sourceURL = URL(string: RulePackCatalogVerifier.sourceURL)!
    private let productionTransport: BoundedHTTPDataTransport
    private var timer: Timer?
    private(set) var networkingEnabled = false
    private var inFlight = false
    private var requestGeneration = 0
    private var recoveryNeeded = false

    init(db: TrafficDatabase,
         store: RulePackStore,
         currentAppVersion: String,
         bundledCatalog: @escaping @Sendable () throws -> Data,
         transport: HTTPDataTransport? = nil,
         trustedSigners: [RulePackCatalogTrustedSigner] = RulePackCatalogVerifier.productionTrustedSigners,
         now: @escaping @Sendable () -> Date = { Date() }) {
        self.db = db
        self.store = store
        self.currentAppVersion = currentAppVersion
        self.bundledCatalog = bundledCatalog
        self.injectedTransport = transport
        self.trustedSigners = trustedSigners
        self.now = now
        productionTransport = BoundedHTTPDataTransport(
            allowedOrigin: URL(string: RulePackCatalogVerifier.sourceURL)!,
            maximumBytes: RulePackCatalogVerifier.maximumDataBytes
        )
        catalogState = RulePackCatalogState(
            receipt: nil,
            cache: nil,
            update: RulePackCatalogUpdateState(catalogID: RulePackCatalogVerifier.catalogID)
        )
    }

    deinit { timer?.invalidate() }

    /// Establishes local trust before normal rule-pack state is loaded. It never performs network I/O.
    @discardableResult
    func bootstrap(starterPacks: Bool = false) async -> Bool {
        do {
            let bootstrap = try await db.asyncResult {
                try $0.loadRulePackCatalogBootstrap(catalogID: RulePackCatalogVerifier.catalogID)
            }
            catalogState = bootstrap.state

            if let receipt = bootstrap.state.receipt {
                guard let cache = bootstrap.state.cache else {
                    enterRecovery("The accepted official catalog cache is missing.")
                    return false
                }
                do {
                    let composed = try await verifyAndCompose(
                        cache.rawEnvelope,
                        receipt: receipt,
                        allowExpiredLastKnownGood: true
                    )
                    let reconciled = try await db.asyncResult {
                        try $0.reconcileRulePackCatalogBootstrap(
                            bootstrap,
                            definitions: composed.definitions
                        )
                    }
                    store.installCommittedCatalog(composed, acceptance: reconciled)
                    recoveryNeeded = false
                    status = composed.stale ? .stale : .current
                    return true
                } catch {
                    enterRecovery("The accepted official catalog cache could not be verified: \(error)")
                    return false
                }
            }

            let loadBundledCatalog = bundledCatalog
            let bundledData = try await Task.detached(priority: .userInitiated) {
                try loadBundledCatalog()
            }.value
            let composed = try await verifyAndCompose(
                bundledData,
                receipt: nil,
                allowExpiredLastKnownGood: false
            )
            let checkedAt = now()
            let acceptance = try await db.asyncResult {
                try $0.acceptVerifiedRulePackCatalog(
                    composed.catalog,
                    checkedAt: checkedAt,
                    nextEligibleAt: checkedAt.addingTimeInterval(Self.healthyInterval),
                    seedStarterPacks: starterPacks
                )
            }
            catalogState = acceptance.state
            store.installCommittedCatalog(composed, acceptance: acceptance)
            recoveryNeeded = false
            status = composed.stale ? .stale : .current
            return true
        } catch {
            enterRecovery("The bundled official catalog could not be established: \(error)")
            return false
        }
    }

    func startScheduling(networkingEnabled: Bool) {
        self.networkingEnabled = networkingEnabled
        schedule()
    }

    func setAutomaticRefresh(_ enabled: Bool) async {
        do {
            try await db.asyncResult {
                try $0.setRulePackCatalogAutomaticRefresh(
                    catalogID: RulePackCatalogVerifier.catalogID,
                    enabled: enabled
                )
            }
            catalogState = try await db.asyncResult {
                try $0.loadRulePackCatalogState(catalogID: RulePackCatalogVerifier.catalogID)
            }
            schedule()
        } catch {
            status = .failed(String(describing: error), usingLastKnownGood: store.snapshot != nil)
        }
    }

    /// Manual checks bypass the persisted due time, but never any transport, signature, compatibility, or rollback gate.
    func checkNow() async {
        await check(manual: true)
    }

    func checkIfDue() async {
        await check(manual: false)
    }

    private func check(manual: Bool) async {
        guard networkingEnabled, !inFlight else { return }
        let attempt = now()
        if !manual {
            guard catalogState.update.automaticRefresh else { return }
            if let next = catalogState.update.nextEligibleAttempt, next > attempt { schedule(); return }
        }

        inFlight = true
        requestGeneration += 1
        let generation = requestGeneration
        status = .checking
        defer {
            if generation == requestGeneration { inFlight = false; schedule() }
        }

        do {
            let request = makeRequest(useValidators: !recoveryNeeded)
            let (data, response) = try await transport(request)
            try Task.checkCancellation()
            guard generation == requestGeneration else { return }
            guard let http = response as? HTTPURLResponse, let finalURL = http.url else {
                throw UpdateError.invalidResponse
            }
            guard sameOrigin(finalURL) else { throw UpdateError.wrongOrigin }

            switch http.statusCode {
            case 200:
                try validateJSONResponse(http, data: data)
                let prior = catalogState.receipt
                let composed = try await verifyAndCompose(
                    data,
                    receipt: prior,
                    allowExpiredLastKnownGood: false
                )
                let storeRevision = store.catalogInstallRevision
                var acceptance = try await db.asyncResult {
                    try $0.acceptVerifiedRulePackCatalog(
                        composed.catalog,
                        etag: http.value(forHTTPHeaderField: "ETag"),
                        lastModified: http.value(forHTTPHeaderField: "Last-Modified"),
                        checkedAt: attempt,
                        nextEligibleAt: attempt.addingTimeInterval(Self.healthyInterval)
                    )
                }
                guard generation == requestGeneration,
                      let installed = try await installCommittedCatalog(
                          composed,
                          acceptance: acceptance,
                          expectedRevision: storeRevision,
                          generation: generation
                      ) else { return }
                acceptance = installed
                catalogState = acceptance.state
                recoveryNeeded = false
                status = .current

            case 304:
                guard !recoveryNeeded,
                      let receipt = catalogState.receipt,
                      let cache = catalogState.cache else { throw UpdateError.missingCache }
                let composed = try await verifyAndCompose(
                    cache.rawEnvelope,
                    receipt: receipt,
                    allowExpiredLastKnownGood: true
                )
                let storeRevision = store.catalogInstallRevision
                try await db.asyncResult {
                    try $0.recordRulePackCatalogNotModified(
                        catalogID: RulePackCatalogVerifier.catalogID,
                        expectedSequence: receipt.sequence,
                        expectedDigest: receipt.digest,
                        checkedAt: attempt,
                        nextEligibleAt: attempt.addingTimeInterval(Self.healthyInterval)
                    )
                }
                guard generation == requestGeneration else { return }
                let acceptance = try await db.asyncResult {
                    try $0.loadRulePackCatalogBootstrap(catalogID: RulePackCatalogVerifier.catalogID)
                }
                guard generation == requestGeneration,
                      let installed = try await installCommittedCatalog(
                          composed,
                          acceptance: acceptance,
                          expectedRevision: storeRevision,
                          generation: generation
                      ) else { return }
                catalogState = installed.state
                status = composed.stale ? .stale : .current

            default:
                throw UpdateError.badStatus(http.statusCode)
            }
        } catch is CancellationError {
            return
        } catch {
            guard generation == requestGeneration else { return }
            await recordFailure(error, attemptedAt: attempt)
        }
    }

    private func installCommittedCatalog(
        _ catalog: ValidatedRulePackCatalog,
        acceptance initialAcceptance: RulePackCatalogAcceptance,
        expectedRevision initialRevision: Int,
        generation: Int
    ) async throws -> RulePackCatalogAcceptance? {
        var acceptance = initialAcceptance
        var expectedRevision = initialRevision
        while generation == requestGeneration {
            switch store.installCommittedCatalog(
                catalog,
                acceptance: acceptance,
                expectedRevision: expectedRevision
            ) {
            case .installed:
                return acceptance
            case .rejected:
                throw UpdateError.rejectedCatalogInstall
            case .staleRevision:
                expectedRevision = store.catalogInstallRevision
                acceptance = try await db.asyncResult {
                    try $0.loadRulePackCatalogBootstrap(catalogID: RulePackCatalogVerifier.catalogID)
                }
            }
        }
        return nil
    }

    private func makeRequest(useValidators: Bool) -> URLRequest {
        var request = URLRequest(url: sourceURL)
        request.httpMethod = "GET"
        request.timeoutInterval = 20
        request.setValue("Flowlight/\(currentAppVersion)", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if useValidators {
            if let etag = catalogState.cache?.etag {
                request.setValue(etag, forHTTPHeaderField: "If-None-Match")
            }
            if let modified = catalogState.cache?.lastModified {
                request.setValue(modified, forHTTPHeaderField: "If-Modified-Since")
            }
        }
        return request
    }

    private func validateJSONResponse(_ response: HTTPURLResponse, data: Data) throws {
        guard data.count <= RulePackCatalogVerifier.maximumDataBytes else {
            throw UpdateError.responseTooLarge
        }
        if let length = response.value(forHTTPHeaderField: "Content-Length"),
           let count = Int64(length), count > Int64(RulePackCatalogVerifier.maximumDataBytes) {
            throw UpdateError.responseTooLarge
        }
        let mime = response.mimeType?.lowercased() ?? ""
        guard mime == "application/json" else { throw UpdateError.wrongMIME(mime) }
    }

    private func verifyAndCompose(_ data: Data, receipt: RulePackCatalogReceipt?,
                                  allowExpiredLastKnownGood: Bool) async throws -> ValidatedRulePackCatalog {
        let signers = trustedSigners
        let timestamp = Int64(now().timeIntervalSince1970)
        let appVersion = currentAppVersion
        let priorSequence = receipt?.sequence
        let priorDigest = receipt?.digest
        return try await Task.detached(priority: .userInitiated) {
            let verified = try RulePackCatalogVerifier.verify(
                data: data,
                trustedSigners: signers,
                now: timestamp,
                currentAppVersion: appVersion,
                priorSequence: priorSequence,
                priorDigest: priorDigest,
                allowExpiredLastKnownGood: allowExpiredLastKnownGood
            )
            return try RulePackCatalogComposition.composeVerified(
                verified,
                currentAppVersion: appVersion
            )
        }.value
    }

    private func transport(_ request: URLRequest) async throws -> (Data, URLResponse) {
        if let injectedTransport { return try await injectedTransport(request) }
        return try await productionTransport.data(for: request)
    }

    private func recordFailure(_ error: Error, attemptedAt: Date) async {
        let failures = min(catalogState.update.failureCount + 1, Int.max)
        let delay = Self.failureBackoff[min(failures - 1, Self.failureBackoff.count - 1)]
        let failureStatus = recoveryNeeded ? "recovery-failed" : "failed"
        let failureDescription = String(describing: error)
        do {
            try await db.asyncResult {
                try $0.recordRulePackCatalogFailure(
                    catalogID: RulePackCatalogVerifier.catalogID,
                    attemptedAt: attemptedAt,
                    failureCount: failures,
                    nextEligibleAt: attemptedAt.addingTimeInterval(delay),
                    status: failureStatus,
                    error: failureDescription
                )
            }
            catalogState = try await db.asyncResult {
                try $0.loadRulePackCatalogState(catalogID: RulePackCatalogVerifier.catalogID)
            }
        } catch {
            // The catalog and active snapshot remain unchanged if even failure bookkeeping cannot commit.
        }
        status = recoveryNeeded
            ? .recovery(String(describing: error))
            : .failed(String(describing: error), usingLastKnownGood: catalogState.receipt != nil)
    }

    private func enterRecovery(_ message: String) {
        recoveryNeeded = true
        store.enterCatalogRecovery()
        status = .recovery(message)
    }

    private func schedule() {
        timer?.invalidate()
        timer = nil
        guard networkingEnabled, catalogState.update.automaticRefresh, !inFlight else { return }
        let delay: TimeInterval
        if let next = catalogState.update.nextEligibleAttempt {
            delay = max(0, next.timeIntervalSince(now()))
        } else {
            delay = Self.startupDelay
        }
        timer = Timer.scheduledTimer(withTimeInterval: max(0.1, delay), repeats: false) { [weak self] _ in
            Task { @MainActor in await self?.checkIfDue() }
        }
    }

    private func sameOrigin(_ candidate: URL) -> Bool {
        candidate.scheme?.lowercased() == sourceURL.scheme?.lowercased()
            && candidate.host?.lowercased() == sourceURL.host?.lowercased()
            && effectivePort(candidate) == effectivePort(sourceURL)
    }

    private func effectivePort(_ url: URL) -> Int? {
        url.port ?? (url.scheme?.lowercased() == "https" ? 443 : url.scheme?.lowercased() == "http" ? 80 : nil)
    }
}
