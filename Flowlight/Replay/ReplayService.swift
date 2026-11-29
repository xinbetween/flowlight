import Combine
import Foundation

@MainActor
final class ReplayService: ObservableObject {
    @Published private(set) var state: ReplaySourceState = .disabled
    @Published private(set) var coverage = ReplayCoverage()
    @Published private(set) var sessions: [ReplaySessionSummary] = []
    @Published private(set) var grantedRoot: URL?

    private static let grantKey = "replay.codex.grant.v1"
    private let worker: ReplayWorker
    private let defaults: UserDefaults?
    private var grant: CodexReplayIngestor.Grant?
    private var started = false
    private var changingGrant = false
    private var cancellation = TrafficReadCancellation()
    private var poll: Task<Void, Never>?
    private var isScanning = false

    convenience init(database: TrafficDatabase) {
        let name = database.url.deletingPathExtension().lastPathComponent + "-replay.sqlite"
        self.init(storageURL: database.url.deletingLastPathComponent().appendingPathComponent(name), persistGrant: true)
    }

    init(storageURL: URL, persistGrant: Bool = false) {
        worker = ReplayWorker(storageURL: storageURL)
        defaults = persistGrant ? .standard : nil
    }

    /// Construction itself performs no filesystem access. Startup resumes only a saved folder grant.
    func start() {
        guard !started else { return }
        started = true
        guard let data = defaults?.data(forKey: Self.grantKey),
              let stored = try? PropertyListDecoder().decode(CodexReplayIngestor.Grant.self, from: data),
              let bookmark = stored.bookmark else {
            defaults?.removeObject(forKey: Self.grantKey)
            enqueueCleanup()
            return
        }
        publish(state: .indexing)
        changingGrant = true
        let token = cancellation
        Task { [weak self] in
            guard let self else { return }
            do {
                let root = try await worker.restore(bookmark, grant: stored, cancellation: token)
                guard token === cancellation else { return }
                changingGrant = false
                grant = stored
                grantedRoot = root
                if stored.paused {
                    publish(state: .partial, issues: [.liveOnly, .paused])
                    enqueueCleanup()
                } else {
                    refresh()
                }
            } catch {
                guard token === cancellation else { return }
                loseGrant()
            }
        }
    }

    /// Called only after the user opts in to Replay. A readable Home folder alone must
    /// never start transcript indexing, and a sandboxed build may still need the picker.
    func grantDefaultCodexAccess(backfill: Bool, home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        guard grantedRoot == nil, !changingGrant else { return }
        let root = home.appendingPathComponent(".codex", isDirectory: true)
        approveCodexAccess(to: root, backfill: backfill, requireSessionDirectory: true)
    }

    func grantCodexAccess(to root: URL, backfill: Bool = false) {
        approveCodexAccess(to: root, backfill: backfill, requireSessionDirectory: false)
    }

    private func approveCodexAccess(to root: URL, backfill: Bool, requireSessionDirectory: Bool) {
        started = true
        resetAccess()
        enqueueCleanup()
        publish(state: .indexing)
        changingGrant = true
        let token = cancellation
        let selectedAt = Date()
        let persist = defaults != nil
        Task { [weak self] in
            guard let self else { return }
            do {
                let (root, approved) = try await worker.approve(root, selectedAt: selectedAt, backfill: backfill,
                                                               persist: persist, requireSessionDirectory: requireSessionDirectory,
                                                               cancellation: token)
                guard token === cancellation else { return }
                changingGrant = false
                try save(approved)
                grant = approved
                grantedRoot = root
                refresh()
            } catch {
                guard token === cancellation else { return }
                loseGrant()
            }
        }
    }

    func revokeCodexAccess() {
        resetAccess()
        publish(state: .disabled)
        enqueueCleanup()
    }

    /// Clear immediately hides prior pages and pauses indexing. An explicit refresh establishes
    /// a fresh live-only baseline and cannot reimport the history that was just cleared.
    func clearReplayData() {
        let oldGrant = grant
        let root = grantedRoot
        resetAccess()
        if let oldGrant, let root {
            let paused = CodexReplayIngestor.Grant(id: UUID(), tokenKey: UUID(), identity: oldGrant.identity,
                                                  bookmark: oldGrant.bookmark, selectedAt: Date(), backfill: false, paused: true)
            do {
                try save(paused)
                grant = paused
                grantedRoot = root
                publish(state: .partial, issues: [.liveOnly, .paused])
            } catch {
                publish(state: .storageError)
            }
        } else {
            publish(state: .disabled)
        }
        enqueueCleanup()
    }

    func refresh() {
        guard var current = grant, let root = grantedRoot, !changingGrant, !isScanning else { return }
        if current.paused {
            current = .init(id: current.id, tokenKey: current.tokenKey, identity: current.identity,
                            bookmark: current.bookmark, selectedAt: Date(), backfill: false, paused: false)
            do {
                try save(current)
                grant = current
            } catch {
                publish(state: .storageError)
                return
            }
        }
        schedule(root: root, grant: current, after: .zero)
    }

    func events(for sessionID: UUID, offset: Int = 0, limit: Int = 200,
                expectedSourceRevision: UUID? = nil) async -> [ReplayEvent] {
        guard let grant, !grant.paused, let root = grantedRoot,
              let session = sessions.first(where: { $0.id == sessionID }),
              expectedSourceRevision == nil || session.sourceRevision == expectedSourceRevision,
              offset >= 0, offset < session.eventCount, limit > 0 else { return [] }
        let token = cancellation
        let revision = session.sourceRevision
        let boundedLimit = min(limit, session.eventCount - offset)
        do {
            let events = try await worker.events(root: root, grant: grant, sessionID: sessionID, offset: offset,
                                                 limit: boundedLimit, expectedSourceRevision: revision, cancellation: token)
            guard token === cancellation, !Task.isCancelled,
                  sessions.contains(where: { $0.id == sessionID && $0.sourceRevision == revision }) else { return [] }
            return events
        } catch CodexRolloutSource.AccessError.permissionLost {
            if token === cancellation { loseGrant() }
        } catch is CodexRolloutSource.AccessError {
            if token === cancellation, sessions.contains(where: { $0.id == sessionID && $0.sourceRevision == revision }) {
                sessions.removeAll { $0.id == sessionID }
                refresh()
            }
        } catch {
            // A failed query cannot expose a stale page.
        }
        return []
    }

    func excerpts(for sessionID: UUID, revision: UUID, eventIDs: [String]) async -> [String: [ReplayExcerptSection]] {
        guard let grant, !grant.paused, let root = grantedRoot,
              sessions.contains(where: { $0.id == sessionID && $0.sourceRevision == revision }) else { return [:] }
        let grantToken = cancellation
        let readToken = TrafficReadCancellation()
        do {
            let excerpts = try await withTaskCancellationHandler {
                try await worker.excerpts(root: root, grant: grant, sessionID: sessionID, revision: revision,
                                          eventIDs: Array(eventIDs.prefix(2)), grantCancellation: grantToken,
                                          requestCancellation: readToken)
            } onCancel: {
                readToken.cancel()
            }
            guard grantToken === cancellation, !Task.isCancelled,
                  sessions.contains(where: { $0.id == sessionID && $0.sourceRevision == revision }) else { return [:] }
            return excerpts
        } catch CodexRolloutSource.AccessError.permissionLost {
            if grantToken === cancellation { loseGrant() }
        } catch {
            // A changed or unavailable source never supplies an excerpt for an indexed step.
        }
        return [:]
    }

    func matchingReplayHosts(_ candidates: [String], labels: Set<String>, sessionID: UUID,
                             revision: UUID) -> [String: String] {
        guard let grant, !grant.paused,
              sessions.contains(where: { $0.id == sessionID && $0.sourceRevision == revision }) else { return [:] }
        var matches: [String: String] = [:]
        var ambiguous: Set<String> = []
        for host in Set(candidates) {
            let alias = "Host \(CodexReplayIngestor.entityToken(.domain, identifier: host, grant: grant))"
            let label = labels.contains(host) ? host : alias
            guard labels.contains(label) else { continue }
            if let prior = matches[label], prior != host { ambiguous.insert(label) }
            matches[label] = host
        }
        return matches.filter { !ambiguous.contains($0.key) }
    }

    private func schedule(root: URL, grant: CodexReplayIngestor.Grant, after delay: Duration) {
        poll?.cancel()
        let token = cancellation
        poll = Task { [weak self] in
            if delay > .zero {
                do { try await Task.sleep(for: delay) } catch { return }
            }
            guard let self, !Task.isCancelled, token === cancellation else { return }
            isScanning = true
            do {
                let snapshot = try await worker.scan(root: root, grant: grant, cancellation: token)
                guard token === cancellation else { return }
                isScanning = false
                if state != snapshot.state { state = snapshot.state }
                if coverage != snapshot.coverage { coverage = snapshot.coverage }
                if sessions != snapshot.sessions { sessions = snapshot.sessions }
                schedule(root: root, grant: grant, after: snapshot.state == .indexing ? .milliseconds(250) : .seconds(3))
            } catch CodexRolloutSource.AccessError.permissionLost {
                guard token === cancellation else { return }
                loseGrant()
            } catch {
                guard token === cancellation else { return }
                isScanning = false
                publish(state: .storageError)
            }
        }
    }

    private func save(_ grant: CodexReplayIngestor.Grant) throws {
        if let defaults { defaults.set(try PropertyListEncoder().encode(grant), forKey: Self.grantKey) }
    }

    private func resetAccess() {
        cancellation.cancel()
        cancellation = TrafficReadCancellation()
        poll?.cancel()
        poll = nil
        isScanning = false
        changingGrant = false
        sessions = []
        grant = nil
        grantedRoot = nil
        defaults?.removeObject(forKey: Self.grantKey)
    }

    private func loseGrant() {
        resetAccess()
        publish(state: .unavailable, issues: [.permissionLost])
        enqueueCleanup()
    }

    private func publish(state: ReplaySourceState, issues: Set<ReplayCoverageIssue> = []) {
        self.state = state
        coverage = .init(issues: issues)
        sessions = []
    }

    private func enqueueCleanup() {
        let token = cancellation
        // Enqueue synchronously so a subsequent grant or scan cannot race ahead of cleanup.
        worker.enqueueClear { [weak self] in
            Task { @MainActor in
                guard let self, token === self.cancellation else { return }
                self.publish(state: .storageError)
            }
        }
    }
}

/// Serialize SQLite and filesystem reads away from the UI and proxy queues. The active scope stays
/// open only around bounded source operations, and the app invalidates callbacks synchronously.
final class ReplayWorker: @unchecked Sendable {
    private let queue: DispatchQueue
    private let ingestor: CodexReplayIngestor

    init(storageURL: URL, queue: DispatchQueue = DispatchQueue(label: "flowlight.replay", qos: .utility)) {
        self.queue = queue
        ingestor = CodexReplayIngestor(storageURL: storageURL)
    }

    func enqueueClear(onError: @escaping @Sendable () -> Void) {
        queue.async { [self] in
            do { try ingestor.clear() } catch { onError() }
        }
    }

    func approve(_ input: URL, selectedAt: Date, backfill: Bool, persist: Bool,
                 requireSessionDirectory: Bool, cancellation: TrafficReadCancellation) async throws -> (URL, CodexReplayIngestor.Grant) {
        try await run {
            try cancellation.check()
            return try Self.withAccess(input) {
                let root = try CodexRolloutSource(root: input, checkCancellation: cancellation.check)
                if requireSessionDirectory {
                    try root.validateSessionDirectory(checkCancellation: cancellation.check)
                }
                let bookmark: Data?
                if persist {
                    #if APP_STORE
                    bookmark = try input.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess])
                    #else
                    bookmark = try input.bookmarkData(options: [.minimalBookmark])
                    #endif
                } else {
                    bookmark = nil
                }
                // Use the original picker URL here to preserve its sandbox extension.
                return (input, .init(id: UUID(), tokenKey: UUID(), identity: root.identity,
                                     bookmark: bookmark, selectedAt: selectedAt, backfill: backfill, paused: false))
            }
        }
    }

    func restore(_ bookmark: Data, grant: CodexReplayIngestor.Grant,
                 cancellation: TrafficReadCancellation) async throws -> URL {
        try await run {
            try cancellation.check()
            var stale = false
            #if APP_STORE
            let options: URL.BookmarkResolutionOptions = [.withSecurityScope, .withoutUI, .withoutMounting]
            #else
            let options: URL.BookmarkResolutionOptions = [.withoutUI, .withoutMounting]
            #endif
            let root = try URL(resolvingBookmarkData: bookmark, options: options, relativeTo: nil, bookmarkDataIsStale: &stale)
            return try Self.withAccess(root) {
                // Even a moved bookmark must still point at the approved directory identity.
                _ = try CodexRolloutSource(root: root, expectedIdentity: grant.identity)
                return root
            }
        }
    }

    func scan(root: URL, grant: CodexReplayIngestor.Grant,
              cancellation: TrafficReadCancellation) async throws -> CodexReplayIngestor.Snapshot {
        try await run { [self] in
            try cancellation.check()
            return try Self.withAccess(root) { try ingestor.scan(root: root, grant: grant, cancellation: cancellation) }
        }
    }

    func events(root: URL, grant: CodexReplayIngestor.Grant, sessionID: UUID, offset: Int, limit: Int,
                expectedSourceRevision: UUID, cancellation: TrafficReadCancellation) async throws -> [ReplayEvent] {
        try await run { [self] in
            try cancellation.check()
            return try Self.withAccess(root) {
                try ingestor.events(root: root, grant: grant, sessionID: sessionID, offset: offset, limit: limit,
                                    expectedSourceRevision: expectedSourceRevision, cancellation: cancellation)
            }
        }
    }

    func excerpts(root: URL, grant: CodexReplayIngestor.Grant, sessionID: UUID, revision: UUID,
                  eventIDs: [String], grantCancellation: TrafficReadCancellation,
                  requestCancellation: TrafficReadCancellation) async throws -> [String: [ReplayExcerptSection]] {
        try await run { [self] in
            // Revocation is synchronous on the main actor. Queue cleanup may still be behind this request.
            try requestCancellation.check()
            try grantCancellation.check()
            return try Self.withAccess(root) {
                try ingestor.excerpts(root: root, grant: grant, sessionID: sessionID, revision: revision,
                                      eventIDs: eventIDs, cancellation: grantCancellation,
                                      requestCancellation: requestCancellation)
            }
        }
    }

    private func run<T: Sendable>(_ operation: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result(catching: operation)) }
        }
    }

    private static func withAccess<T>(_ root: URL, _ operation: () throws -> T) throws -> T {
        let accessed = root.startAccessingSecurityScopedResource()
        defer { if accessed { root.stopAccessingSecurityScopedResource() } }
        // Direct builds and the Store demo's app-owned fixtures may already have access.
        // Descriptor operations must still succeed and validate the approved identity.
        return try operation()
    }
}
