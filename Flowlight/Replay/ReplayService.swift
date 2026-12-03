import Combine
import Foundation

enum ReplayDefaultAccess: String, Codable {
    case unapproved, approved, revoked, needsFolder
}

struct ReplayFolderStatus: Identifiable, Equatable {
    let id: UUID
    let path: String
    let isDefault: Bool
    let state: ReplaySourceState
    let includesHistory: Bool
    let paused: Bool
}

@MainActor
final class ReplayService: ObservableObject {
    @Published private(set) var state: ReplaySourceState = .disabled
    @Published private(set) var coverage = ReplayCoverage()
    @Published private(set) var sessions: [ReplaySessionSummary] = []
    @Published private(set) var sources: [ReplayFolderStatus] = []
    @Published private(set) var defaultAccess: ReplayDefaultAccess = .unapproved
    @Published private(set) var isAddingFolder = false
    @Published private(set) var folderError: String?

    private typealias Grant = CodexReplayIngestor.Grant
    private typealias Snapshot = CodexReplayIngestor.Snapshot
    private static let legacyCodexKey = "replay.codex.grant.v1"
    private static let maximumCustomFolders = 4
    private static let queue = DispatchQueue(label: "flowlight.replay", qos: .utility)

    private var settingsKey: String {
        if layout == .codex { return "replay.codex.sources.v2" }
        return "replay.\(layout.rawValue).sources.v1"
    }

    private struct Storage: Hashable, Codable, Sendable {
        let id: UUID
        let legacy: Bool
    }

    private struct Source: Codable {
        let storage: Storage
        var path: String?
        var isDefault: Bool
        var grant: Grant
        var permissionLost = false
        var id: UUID { storage.id }
    }

    private struct Settings: Codable {
        var defaultAccess: ReplayDefaultAccess = .unapproved
        var sources: [Source] = []
        var pendingCleanup: Set<Storage> = []
    }

    private final class ActiveSource {
        let root: URL
        let worker: ReplayWorker
        let cancellation = TrafficReadCancellation()
        var snapshot: Snapshot
        var nextScan: ContinuousClock.Instant = .now

        init(root: URL, worker: ReplayWorker, paused: Bool) {
            self.root = root
            self.worker = worker
            snapshot = .init(state: paused ? .partial : .indexing)
        }
    }

    let layout: ReplaySourceKind
    let defaultFolder: URL
    var defaultFolderDisplayPath: String { "~/\(layout.defaultPath)" }
    private let storageURL: URL
    private let defaults: UserDefaults?
    private var settings = Settings()
    private var active: [UUID: ActiveSource] = [:]
    private var cleanupInFlight: Set<Storage> = []
    private var pendingApproval: TrafficReadCancellation?
    private var restored = false
    private var poll: Task<Void, Never>?
    private var pollID: UUID?
    private var isScanning = false
    private var demoLayoutRecording: DemoData.ReplayLayoutRecording?

    var hasDemoLayoutRecording: Bool { demoLayoutRecording != nil }

    var canAddFolder: Bool {
        settings.sources.filter { !$0.isDefault }.count < Self.maximumCustomFolders
    }

    convenience init(database: TrafficDatabase, layout: ReplaySourceKind = .codex, persistGrant: Bool = true) {
        let stem = database.url.deletingPathExtension().lastPathComponent
        let suffix = layout == .codex ? "-replay.sqlite" : "-replay-\(layout.rawValue).sqlite"
        let url = database.url.deletingLastPathComponent().appendingPathComponent(stem + suffix)
        self.init(storageURL: url, persistGrant: persistGrant, layout: layout)
    }

    convenience init(demoLayoutRecording: DemoData.ReplayLayoutRecording) {
        self.init(storageURL: demoLayoutRecording.root.appendingPathComponent("replay.sqlite"))
        self.demoLayoutRecording = demoLayoutRecording
        approve(demoLayoutRecording.root, isDefault: false, picked: false)
    }

    init(storageURL: URL, persistGrant: Bool = false,
         home: URL = FileManager.default.homeDirectory(forUser: NSUserName()) ?? FileManager.default.homeDirectoryForCurrentUser,
         defaults: UserDefaults = .standard, layout: ReplaySourceKind = .codex) {
        self.storageURL = storageURL
        self.defaults = persistGrant ? defaults : nil
        self.layout = layout
        defaultFolder = home.appendingPathComponent(layout.defaultPath, isDirectory: true).standardizedFileURL
        loadSettings()
    }

    deinit { poll?.cancel() }

    /// Opening the dedicated Sessions route is the first opportunity to read session files.
    /// Navigation to other agent pages never enrolls the official location.
    func openSessions() {
        enqueuePendingCleanup()
        guard pendingApproval == nil else { return }
        if restored {
            tryApprovedDefault()
            return
        }
        restored = true
        let sources = settings.sources.filter { !$0.permissionLost }
        guard !sources.isEmpty else {
            tryApprovedDefault()
            return
        }
        runApproval(afterRestore: true) { service, token in
            for source in sources {
                guard service.pendingApproval === token else { return }
                if service.active[source.id] != nil { continue }
                let worker = service.worker(for: source.storage)
                guard let bookmark = source.grant.bookmark else {
                    service.loseAccess(to: source)
                    continue
                }
                do {
                    let root = try await worker.restore(bookmark, grant: source.grant, cancellation: token)
                    guard service.pendingApproval === token else { return }
                    var updated = source
                    updated.path = root.path
                    if service.layout.hasDefaultFolder, !updated.isDefault, service.samePath(root, service.defaultFolder),
                       service.defaultAccess == .unapproved {
                        updated.isDefault = true
                        service.settings.defaultAccess = .approved
                    }
                    // A moved official directory is still the same approved store. Never silently
                    // enroll a replacement at its old path.
                    service.replace(updated)
                    let reader = service.layout == .pi && !updated.isDefault
                        ? service.worker(for: source.storage, allowsFlatPiSessions: true) : worker
                    service.active[source.id] = ActiveSource(root: root, worker: reader, paused: updated.grant.paused)
                } catch {
                    guard service.pendingApproval === token else { return }
                    service.loseAccess(to: source)
                }
            }
            service.saveSettings()
        }
    }

    func approveDefaultFolder(_ pickerURL: URL? = nil) {
        guard layout.hasDefaultFolder, pendingApproval == nil,
              !settings.sources.contains(where: { $0.isDefault }) else { return }
        if let pickerURL, !samePath(pickerURL, defaultFolder) {
            folderError = layout == .codex ? L("Select the default Codex folder at ~/.codex.")
                : L("Select the default session folder at %@.", defaultFolderDisplayPath)
            return
        }
        settings.defaultAccess = .approved
        saveSettings()
        approve(pickerURL ?? defaultFolder, isDefault: true, picked: pickerURL != nil)
    }

    func addExport(_ url: URL) {
        guard layout.usesExportFile, pendingApproval == nil, canAddFolder, url.isFileURL,
              url.pathExtension.lowercased() == "json" else { return }
        approve(url, isDefault: false, picked: true)
    }

    func addFolder(_ url: URL) {
        guard !layout.usesExportFile, pendingApproval == nil, canAddFolder, url.isFileURL else { return }
        guard canonicalPath(url) != "/" else {
            folderError = layout == .codex ? L("Choose a Codex folder containing sessions or archived_sessions.")
                : L("Choose a session folder for %@.", layout.displayName)
            return
        }
        // Selecting the official directory in the additional-folder picker is an explicit
        // approval of the official source, so it cannot be registered twice.
        if layout.hasDefaultFolder && samePath(url, defaultFolder) { approveDefaultFolder(url) }
        else { approve(url, isDefault: false, picked: true) }
    }

    func retryDefaultFolder() { tryApprovedDefault() }

    private func tryApprovedDefault() {
        guard layout.hasDefaultFolder, pendingApproval == nil, defaultAccess == .approved,
              !settings.sources.contains(where: { $0.isDefault }) else { return }
        approve(defaultFolder, isDefault: true, picked: false)
    }

    private func approve(_ url: URL, isDefault: Bool, picked: Bool) {
        let storage = Storage(id: UUID(), legacy: false)
        let worker = worker(for: storage, allowsFlatPiSessions: layout == .pi && !isDefault)
        runApproval { service, token in
            do {
                let (root, grant) = try await worker.approve(url, selectedAt: Date(), backfill: true,
                                                            persist: service.defaults != nil, requireSessionDirectory: true,
                                                            cancellation: token)
                guard service.pendingApproval === token else { return }
                if let existing = service.settings.sources.first(where: { $0.grant.identity == grant.identity }) {
                    if isDefault, !existing.permissionLost {
                        var official = existing
                        official.isDefault = true
                        service.replace(official)
                        if service.layout == .pi, let current = service.active[existing.id] {
                            // Promotion must narrow an existing Pi reader to grouped layout immediately.
                            _ = service.deactivate(existing.id)
                            let grouped = service.worker(for: official.storage)
                            service.active[official.id] = ActiveSource(root: current.root, worker: grouped,
                                                                        paused: official.grant.paused)
                        }
                        service.saveSettings()
                    } else {
                        service.folderError = service.layout.usesExportFile ? L("This session export is already connected.")
                            : L("This session folder is already configured.")
                    }
                    return
                }
                guard !service.settings.sources.contains(where: {
                    guard let path = $0.path else { return false }
                    return service.pathsOverlap(root, URL(fileURLWithPath: path))
                }) else {
                    service.folderError = L("Choose a session folder that does not overlap an existing source.")
                    if isDefault { service.settings.defaultAccess = .needsFolder; service.saveSettings() }
                    return
                }
                service.settings.sources.append(.init(storage: storage, path: root.path, isDefault: isDefault, grant: grant))
                service.active[storage.id] = ActiveSource(root: root, worker: worker, paused: false)
                service.saveSettings()
            } catch {
                guard service.pendingApproval === token else { return }
                if isDefault {
                    // A missing folder can appear after Codex is first used. A denied or previously
                    // lost scope needs explicit approval before the app may use it again.
                    if picked || FileManager.default.fileExists(atPath: url.path) {
                        service.settings.defaultAccess = .needsFolder
                        service.saveSettings()
                    }
                    service.folderError = service.layout == .codex ? L("The default Codex session folder is unavailable.")
                        : L("The default session folder is unavailable.")
                } else {
                    if service.layout.usesExportFile {
                        service.folderError = L("Choose a readable %@ session export.", service.layout.displayName)
                    } else {
                        service.folderError = service.layout == .codex ? L("Choose a Codex folder containing sessions or archived_sessions.")
                            : L("Choose a session folder for %@.", service.layout.displayName)
                    }
                }
            }
        }
    }

    private func runApproval(afterRestore: Bool = false,
                             _ operation: @escaping @MainActor (ReplayService, TrafficReadCancellation) async -> Void) {
        let token = TrafficReadCancellation()
        pendingApproval = token
        isAddingFolder = true
        folderError = nil
        publish()
        Task { [weak self] in
            guard let self else { return }
            await operation(self, token)
            guard pendingApproval === token else { return }
            pendingApproval = nil
            isAddingFolder = false
            publish()
            schedulePoll()
            // After restoration, try a default that was approved before its folder existed.
            // An unsuccessful attempt waits for the next visit or an explicit user action.
            if afterRestore { tryApprovedDefault() }
        }
    }

    func removeFolder(_ id: UUID) {
        guard pendingApproval == nil, let source = settings.sources.first(where: { $0.id == id }) else { return }
        let worker = deactivate(id)
        settings.sources.removeAll { $0.id == id }
        if source.isDefault { settings.defaultAccess = .revoked }
        settings.pendingCleanup.insert(source.storage)
        saveSettings()
        enqueuePendingCleanup(preferred: worker, for: source.storage)
        publish()
    }

    func clearReplayData(for id: UUID) {
        guard pendingApproval == nil, let source = settings.sources.first(where: { $0.id == id }) else { return }
        resetIndex(source, paused: true, backfill: false)
        publish()
    }

    /// The application-wide data reset also covers approvals that have not been restored yet.
    func clearReplayData() {
        pendingApproval?.cancel()
        pendingApproval = nil
        isAddingFolder = false
        for source in settings.sources { resetIndex(source, paused: true, backfill: false) }
        if !settings.sources.contains(where: { $0.isDefault }), settings.defaultAccess == .approved {
            settings.defaultAccess = .revoked
            saveSettings()
        }
        restored = settings.sources.allSatisfy { $0.permissionLost || active[$0.id] != nil }
        enqueuePendingCleanup()
        publish()
    }

    func refresh(_ id: UUID) {
        guard pendingApproval == nil, let source = settings.sources.first(where: { $0.id == id }),
              let current = active[id] else { return }
        enqueuePendingCleanup(preferred: current.worker, for: source.storage)
        folderError = nil
        if source.grant.paused {
            guard !layout.requiresHistoricalApproval else { return }
            resetIndex(source, paused: false, backfill: false)
        } else {
            current.nextScan = .now
        }
        publish()
        schedulePoll()
    }

    func includeHistory(for id: UUID) {
        guard pendingApproval == nil, let source = settings.sources.first(where: { $0.id == id }),
              active[id] != nil, !source.grant.backfill else { return }
        resetIndex(source, paused: false, backfill: true)
        publish()
        schedulePoll()
    }

    private func resetIndex(_ source: Source, paused: Bool, backfill: Bool) {
        let current = active[source.id]
        let worker = deactivate(source.id)
        var updated = source
        updated.grant = Grant(id: UUID(), tokenKey: UUID(), identity: source.grant.identity,
                              bookmark: source.grant.bookmark, selectedAt: Date(), backfill: backfill, paused: paused)
        replace(updated)
        settings.pendingCleanup.insert(source.storage)
        saveSettings()
        enqueuePendingCleanup(preferred: worker, for: source.storage)
        if let current {
            active[source.id] = ActiveSource(root: current.root, worker: current.worker, paused: paused)
        }
    }

    func events(for route: ReplaySessionRoute, offset: Int = 0, limit: Int = 200,
                expectedSourceRevision: UUID? = nil, expectedWindowStart: Int? = nil) async -> [ReplayEvent] {
        guard let (source, current, session) = context(for: route, revision: expectedSourceRevision),
              expectedWindowStart == nil || session.eventWindowStart == expectedWindowStart,
              offset >= 0, offset < session.eventCount, limit > 0 else { return [] }
        let revision = session.sourceRevision
        let windowStart = session.eventWindowStart
        do {
            let events = try await current.worker.events(root: current.root, grant: source.grant, sessionID: route.sessionID,
                                                         offset: offset, limit: min(limit, session.eventCount - offset),
                                                         expectedSourceRevision: revision, expectedWindowStart: windowStart,
                                                         cancellation: current.cancellation)
            guard active[route.sourceID] === current, !Task.isCancelled,
                  context(for: route, revision: revision)?.2.eventWindowStart == windowStart else { return [] }
            return events
        } catch CodexRolloutSource.AccessError.permissionLost {
            if active[route.sourceID] === current { loseAccess(to: source) }
        } catch is CodexRolloutSource.AccessError {
            if active[route.sourceID] === current {
                current.snapshot.sessions.removeAll { $0.id == route.sessionID && $0.sourceRevision == revision }
                current.nextScan = .now
                publish()
                schedulePoll()
            }
        } catch {
            // A failed query cannot expose a stale page.
        }
        return []
    }

    func eventOffset(for route: ReplaySessionRoute, revision: UUID, eventID: String, expectedWindowStart: Int) async -> Int? {
        guard let (source, current, session) = context(for: route, revision: revision),
              session.eventWindowStart == expectedWindowStart else { return nil }
        let token = TrafficReadCancellation()
        do {
            let offset = try await withTaskCancellationHandler {
                try await current.worker.eventOffset(root: current.root, grant: source.grant, sessionID: route.sessionID,
                                                     revision: revision, eventID: eventID,
                                                     expectedWindowStart: expectedWindowStart,
                                                     grantCancellation: current.cancellation, requestCancellation: token)
            } onCancel: { token.cancel() }
            guard active[route.sourceID] === current, !Task.isCancelled,
                  context(for: route, revision: revision)?.2.eventWindowStart == expectedWindowStart else { return nil }
            return offset
        } catch CodexRolloutSource.AccessError.permissionLost {
            if active[route.sourceID] === current { loseAccess(to: source) }
        } catch {
            // A changed recording cannot supply a page anchor for its previous revision.
        }
        return nil
    }

    func callPairs(for route: ReplaySessionRoute, revision: UUID, expectedEventCount: Int,
                   expectedWindowStart: Int, callIDs: [String]) async -> [String: ReplayIndexedCallPair] {
        func matches(_ session: ReplaySessionSummary) -> Bool {
            session.eventCount == expectedEventCount && session.eventWindowStart == expectedWindowStart
                && expectedWindowStart == 0 && session.canPairCalls && !session.isPendingUpdate
        }
        guard !callIDs.isEmpty, let (source, current, session) = context(for: route, revision: revision),
              matches(session) else { return [:] }
        let token = TrafficReadCancellation()
        do {
            let pairs = try await withTaskCancellationHandler {
                try await current.worker.callPairs(root: current.root, grant: source.grant, sessionID: route.sessionID,
                                                   revision: revision, expectedEventCount: expectedEventCount,
                                                   callIDs: Array(callIDs.prefix(ReplayIndex.maximumCallPairKeys)),
                                                   grantCancellation: current.cancellation, requestCancellation: token)
            } onCancel: { token.cancel() }
            guard active[route.sourceID] === current, !Task.isCancelled,
                  let latest = context(for: route, revision: revision)?.2, matches(latest) else { return [:] }
            return pairs
        } catch CodexRolloutSource.AccessError.permissionLost {
            if active[route.sourceID] === current { loseAccess(to: source) }
        } catch {
            // A changed, incomplete or cancelled source cannot prove an unambiguous pair.
        }
        return [:]
    }

    func excerpts(for route: ReplaySessionRoute, revision: UUID, eventIDs: [String]) async -> [String: [ReplayExcerptSection]] {
        guard let (source, current, _) = context(for: route, revision: revision) else { return [:] }
        let readToken = TrafficReadCancellation()
        do {
            let excerpts = try await withTaskCancellationHandler {
                try await current.worker.excerpts(root: current.root, grant: source.grant, sessionID: route.sessionID,
                                                    revision: revision, eventIDs: Array(eventIDs.prefix(2)),
                                                    grantCancellation: current.cancellation, requestCancellation: readToken)
            } onCancel: {
                readToken.cancel()
            }
            guard active[route.sourceID] === current, !Task.isCancelled,
                  context(for: route, revision: revision) != nil else { return [:] }
            return excerpts
        } catch CodexRolloutSource.AccessError.permissionLost {
            if active[route.sourceID] === current { loseAccess(to: source) }
        } catch {
            // A changed or unavailable source never supplies an excerpt for an indexed step.
        }
        return [:]
    }

    func searchMatches(for route: ReplaySessionRoute, revision: UUID, expectedWindowStart: Int, query: String,
                       entries: [(id: String, metadata: ReplayStepSearch.Entry)]) async -> [(position: Int, rank: Int)]? {
        guard let (source, current, session) = context(for: route, revision: revision),
              !session.isPendingUpdate, session.eventWindowStart == expectedWindowStart else { return nil }
        let token = TrafficReadCancellation()
        do {
            let result = try await withTaskCancellationHandler {
                try await current.worker.searchMatches(root: current.root, grant: source.grant, sessionID: route.sessionID,
                                                       revision: revision, query: query, entries: entries,
                                                       grantCancellation: current.cancellation, requestCancellation: token)
            } onCancel: { token.cancel() }
            guard !Task.isCancelled, active[route.sourceID] === current,
                  let latest = context(for: route, revision: revision)?.2, !latest.isPendingUpdate,
                  latest.eventWindowStart == expectedWindowStart else { return nil }
            return result
        } catch CodexRolloutSource.AccessError.permissionLost {
            if active[route.sourceID] === current { loseAccess(to: source) }
        } catch {
            // A failed, changed, or cancelled read cannot produce complete search results.
        }
        return nil
    }

    func modelExchange(for route: ReplaySessionRoute, revision: UUID, stepID: String, stepTime: Date,
                       scope: ReplayModelExchangeScope, database: TrafficDatabase) async -> ReplayModelExchangeMatch? {
        guard let (source, current, _) = context(for: route, revision: revision) else { return nil }
        let token = TrafficReadCancellation()
        do {
            let match = try await withTaskCancellationHandler {
                guard let reference = try await current.worker.modelReference(
                    root: current.root, grant: source.grant, sessionID: route.sessionID, revision: revision,
                    eventID: stepID, grantCancellation: current.cancellation, requestCancellation: token
                ) else { return nil as ReplayModelExchangeMatch? }
                return try await database.asyncResult { db in
                    try db.readSnapshot(cancellation: token) {
                        try scope.exact(in: db, reference: reference, stepTime: stepTime)
                    }
                }
            } onCancel: { token.cancel() }
            guard active[route.sourceID] === current, !Task.isCancelled,
                  context(for: route, revision: revision) != nil else { return nil }
            return match
        } catch CodexRolloutSource.AccessError.permissionLost {
            if active[route.sourceID] === current { loseAccess(to: source) }
        } catch {
            // An inaccessible, changed or cancelled source cannot prove a link.
        }
        return nil
    }

    func isCurrentSession(_ route: ReplaySessionRoute, revision: UUID) -> Bool {
        context(for: route, revision: revision) != nil
    }

    func matchingReplayHosts(_ candidates: [String], labels: Set<String>, sessionID: ReplaySessionRoute,
                             revision: UUID) -> [String: String] {
        guard let (source, _, _) = context(for: sessionID, revision: revision) else { return [:] }
        var matches: [String: String] = [:]
        var ambiguous: Set<String> = []
        for host in Set(candidates) {
            let alias = "Host \(CodexReplayIngestor.entityToken(.domain, identifier: host, grant: source.grant))"
            let label = labels.contains(host) ? host : alias
            guard labels.contains(label) else { continue }
            if let prior = matches[label], prior != host { ambiguous.insert(label) }
            matches[label] = host
        }
        return matches.filter { !ambiguous.contains($0.key) }
    }

    private func context(for route: ReplaySessionRoute, revision: UUID?) -> (Source, ActiveSource, ReplaySessionSummary)? {
        guard let source = settings.sources.first(where: { $0.id == route.sourceID }), !source.grant.paused,
              let current = active[source.id],
              let session = current.snapshot.sessions.first(where: { $0.id == route.sessionID }),
              revision == nil || revision == session.sourceRevision else { return nil }
        return (source, current, session)
    }

    private func schedulePoll() {
        guard !isScanning else { return }
        poll?.cancel()
        poll = nil
        pollID = nil
        let eligible = settings.sources.filter { !$0.grant.paused && !settings.pendingCleanup.contains($0.storage) }
        guard let next = eligible.compactMap({ source in active[source.id].map { (source, $0) } })
            .min(by: { $0.1.nextScan < $1.1.nextScan }) else { return }
        let (source, current) = next
        let id = UUID()
        pollID = id
        let deadline = current.nextScan
        poll = Task { [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            guard let self, pollID == id, active[source.id] === current, !Task.isCancelled else { return }
            isScanning = true
            do {
                let snapshot = try await current.worker.scan(root: current.root, grant: source.grant,
                                                             cancellation: current.cancellation)
                if active[source.id] === current {
                    current.snapshot = snapshot
                    current.nextScan = .now + (snapshot.state == .indexing ? .milliseconds(250) : .seconds(3))
                }
            } catch CodexRolloutSource.AccessError.permissionLost {
                if active[source.id] === current { loseAccess(to: source) }
            } catch {
                if active[source.id] === current {
                    current.snapshot = .init(state: .storageError)
                    current.nextScan = .now + .seconds(10)
                }
            }
            isScanning = false
            publish()
            schedulePoll()
        }
    }

    private func loadSettings() {
        guard let defaults else { return }
        if let data = defaults.data(forKey: settingsKey) {
            if let saved = try? PropertyListDecoder().decode(Settings.self, from: data) { settings = saved }
        } else if layout == .codex, let data = defaults.data(forKey: Self.legacyCodexKey),
                  let grant = try? PropertyListDecoder().decode(Grant.self, from: data), grant.bookmark != nil {
            settings.sources = [.init(storage: .init(id: grant.id, legacy: true), path: nil, isDefault: false, grant: grant)]
            saveSettings()
        }
        publish()
    }

    private func saveSettings() {
        guard let defaults, let data = try? PropertyListEncoder().encode(settings) else { return }
        defaults.set(data, forKey: settingsKey)
        if layout == .codex { defaults.removeObject(forKey: Self.legacyCodexKey) }
    }

    private func replace(_ source: Source) {
        if let index = settings.sources.firstIndex(where: { $0.id == source.id }) { settings.sources[index] = source }
    }

    private func deactivate(_ id: UUID) -> ReplayWorker? {
        let current = active.removeValue(forKey: id)
        current?.cancellation.cancel()
        return current?.worker
    }

    private func loseAccess(to source: Source) {
        let worker = deactivate(source.id)
        if source.isDefault {
            settings.defaultAccess = .needsFolder
            settings.sources.removeAll { $0.id == source.id }
        } else {
            var lost = source
            lost.permissionLost = true
            lost.grant = Grant(id: source.grant.id, tokenKey: source.grant.tokenKey, identity: source.grant.identity,
                               bookmark: nil, selectedAt: source.grant.selectedAt, backfill: source.grant.backfill,
                               paused: source.grant.paused)
            replace(lost)
        }
        settings.pendingCleanup.insert(source.storage)
        saveSettings()
        enqueuePendingCleanup(preferred: worker, for: source.storage)
        publish()
    }

    private func worker(for storage: Storage, allowsFlatPiSessions: Bool = false) -> ReplayWorker {
        let url = storage.legacy ? storageURL : storageURL.deletingPathExtension()
            .appendingPathExtension(storage.id.uuidString).appendingPathExtension("sqlite")
        return ReplayWorker(storageURL: url, queue: Self.queue, layout: layout, allowsFlatPiSessions: allowsFlatPiSessions)
    }

    private func enqueuePendingCleanup(preferred: ReplayWorker? = nil, for preferredStorage: Storage? = nil) {
        for storage in settings.pendingCleanup where cleanupInFlight.insert(storage).inserted {
            let worker = (storage == preferredStorage ? preferred : nil) ?? worker(for: storage)
            worker.enqueueClear { [weak self] succeeded in
                Task { @MainActor in
                    guard let self else { return }
                    self.cleanupInFlight.remove(storage)
                    if succeeded {
                        self.settings.pendingCleanup.remove(storage)
                        self.saveSettings()
                    } else {
                        self.active[storage.id]?.snapshot = .init(state: .storageError)
                        self.folderError = L("Could not clear the local replay index. Try refreshing again.")
                    }
                    self.publish()
                    self.schedulePoll()
                }
            }
        }
    }

    private func publish() {
        if defaultAccess != settings.defaultAccess { defaultAccess = settings.defaultAccess }
        let folders = settings.sources.sorted { $0.isDefault && !$1.isDefault }
        let statuses = folders.map { source in
            let sourceState: ReplaySourceState = source.permissionLost ? .unavailable
                : active[source.id]?.snapshot.state ?? (source.grant.paused ? .partial : .indexing)
            return ReplayFolderStatus(id: source.id, path: source.path ?? L("Previously approved folder"),
                                      isDefault: source.isDefault, state: sourceState,
                                      includesHistory: source.grant.backfill, paused: source.grant.paused)
        }
        if sources != statuses { sources = statuses }
        let issues = folders.reduce(into: Set<ReplayCoverageIssue>()) { issues, source in
            if source.permissionLost { issues.insert(.permissionLost) }
            if source.grant.paused {
                issues.insert(.paused)
                if !layout.requiresHistoricalApproval { issues.insert(.liveOnly) }
            }
            if let snapshot = active[source.id]?.snapshot { issues.formUnion(snapshot.coverage.issues) }
        }
        let updatedCoverage = ReplayCoverage(issues: issues)
        if coverage != updatedCoverage { coverage = updatedCoverage }
        let summaries = folders.flatMap { source -> [ReplaySessionSummary] in
            let name = source.isDefault ? defaultFolderDisplayPath : source.path ?? L("Previously approved folder")
            return active[source.id]?.snapshot.sessions.map { session in
                var session = session
                session.sourceID = source.id
                session.sourceName = name
                if let project = session.project {
                    session.project = .init(route: .init(sourceID: source.id, folderID: project.route.folderID),
                                            folderName: project.folderName)
                }
                return session
            } ?? []
        }
        let updatedSessions = summaries.sorted { left, right in
            let lhs = left.lastObservedAt ?? .distantPast
            let rhs = right.lastObservedAt ?? .distantPast
            if lhs != rhs { return lhs > rhs }
            if left.sourceID != right.sourceID { return left.sourceID.uuidString < right.sourceID.uuidString }
            return left.id.uuidString < right.id.uuidString
        }
        if sessions != updatedSessions { sessions = updatedSessions }
        let updatedState: ReplaySourceState
        if isAddingFolder || statuses.contains(where: { $0.state == .indexing }) { updatedState = .indexing }
        else if statuses.isEmpty { updatedState = folderError == nil && defaultAccess != .needsFolder ? .disabled : .unavailable }
        else if statuses.contains(where: { $0.state == .ready }) {
            updatedState = statuses.allSatisfy { $0.state == .ready } ? .ready : .partial
        } else if statuses.contains(where: { $0.state == .partial }) { updatedState = .partial }
        else { updatedState = statuses[0].state }
        if state != updatedState { state = updatedState }
    }

    private func canonicalPath(_ url: URL) -> String { url.resolvingSymlinksInPath().standardizedFileURL.path }
    private func samePath(_ lhs: URL, _ rhs: URL) -> Bool { canonicalPath(lhs) == canonicalPath(rhs) }
    private func pathsOverlap(_ lhs: URL, _ rhs: URL) -> Bool {
        let a = canonicalPath(lhs), b = canonicalPath(rhs)
        return a == b || a.hasPrefix(b + "/") || b.hasPrefix(a + "/")
    }
}

/// Serialize SQLite and filesystem reads away from the UI and proxy queues. The active scope stays
/// open only around bounded source operations, and the app invalidates callbacks synchronously.
final class ReplayWorker: @unchecked Sendable {
    private let queue: DispatchQueue
    private let ingestor: CodexReplayIngestor
    private let layout: ReplaySourceKind

    init(storageURL: URL, queue: DispatchQueue, layout: ReplaySourceKind = .codex, allowsFlatPiSessions: Bool = false) {
        self.queue = queue
        self.layout = layout
        ingestor = CodexReplayIngestor(storageURL: storageURL, layout: layout, allowsFlatPiSessions: allowsFlatPiSessions)
    }

    func enqueueClear(completion: @escaping @Sendable (Bool) -> Void) {
        queue.async { [self] in
            do { try ingestor.clear(); completion(true) } catch { completion(false) }
        }
    }

    func approve(_ input: URL, selectedAt: Date, backfill: Bool, persist: Bool,
                 requireSessionDirectory: Bool, cancellation: TrafficReadCancellation) async throws -> (URL, CodexReplayIngestor.Grant) {
        try await run { [layout] in
            try cancellation.check()
            return try Self.withAccess(input) {
                let root = try CodexRolloutSource(root: input, layout: layout, checkCancellation: cancellation.check)
                if requireSessionDirectory {
                    try root.validateSessionDirectory(checkCancellation: cancellation.check)
                }
                let bookmark: Data?
                if persist {
                    bookmark = try input.bookmarkData(options: [.minimalBookmark])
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
        try await run { [layout] in
            try cancellation.check()
            var stale = false
            let options: URL.BookmarkResolutionOptions = [.withoutUI, .withoutMounting]
            let root = try URL(resolvingBookmarkData: bookmark, options: options, relativeTo: nil, bookmarkDataIsStale: &stale)
            return try Self.withAccess(root) {
                // Even a moved bookmark must still point at the approved directory identity.
                _ = try CodexRolloutSource(root: root, expectedIdentity: grant.identity,
                                           layout: layout, checkCancellation: cancellation.check)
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
                expectedSourceRevision: UUID, expectedWindowStart: Int? = nil,
                cancellation: TrafficReadCancellation) async throws -> [ReplayEvent] {
        try await run { [self] in
            try cancellation.check()
            return try Self.withAccess(root) {
                try ingestor.events(root: root, grant: grant, sessionID: sessionID, offset: offset, limit: limit,
                                    expectedSourceRevision: expectedSourceRevision, expectedWindowStart: expectedWindowStart,
                                    cancellation: cancellation)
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

    func searchMatches(root: URL, grant: CodexReplayIngestor.Grant, sessionID: UUID, revision: UUID,
                       query: String, entries: [(id: String, metadata: ReplayStepSearch.Entry)],
                       grantCancellation: TrafficReadCancellation, requestCancellation: TrafficReadCancellation)
        async throws -> [(position: Int, rank: Int)] {
        try await run { [self] in
            try requestCancellation.check()
            try grantCancellation.check()
            return try Self.withAccess(root) {
                try ingestor.searchMatches(root: root, grant: grant, sessionID: sessionID, revision: revision,
                                           query: query, entries: entries, grantCancellation: grantCancellation,
                                           requestCancellation: requestCancellation)
            }
        }
    }

    func eventOffset(root: URL, grant: CodexReplayIngestor.Grant, sessionID: UUID, revision: UUID,
                     eventID: String, expectedWindowStart: Int, grantCancellation: TrafficReadCancellation,
                     requestCancellation: TrafficReadCancellation) async throws -> Int? {
        try await run { [self] in
            try requestCancellation.check()
            try grantCancellation.check()
            return try Self.withAccess(root) {
                try ingestor.eventOffset(root: root, grant: grant, sessionID: sessionID, revision: revision,
                                         eventID: eventID, expectedWindowStart: expectedWindowStart,
                                         cancellation: requestCancellation)
            }
        }
    }

    func callPairs(root: URL, grant: CodexReplayIngestor.Grant, sessionID: UUID, revision: UUID,
                   expectedEventCount: Int, callIDs: [String], grantCancellation: TrafficReadCancellation,
                   requestCancellation: TrafficReadCancellation) async throws -> [String: ReplayIndexedCallPair] {
        try await run { [self] in
            try requestCancellation.check()
            try grantCancellation.check()
            return try Self.withAccess(root) {
                try ingestor.callPairs(root: root, grant: grant, sessionID: sessionID, revision: revision,
                                       expectedEventCount: expectedEventCount, callIDs: callIDs,
                                       grantCancellation: grantCancellation, requestCancellation: requestCancellation)
            }
        }
    }

    func modelReference(root: URL, grant: CodexReplayIngestor.Grant, sessionID: UUID, revision: UUID,
                        eventID: String, grantCancellation: TrafficReadCancellation,
                        requestCancellation: TrafficReadCancellation) async throws -> ReplayModelReference? {
        try await run { [self] in
            try requestCancellation.check()
            try grantCancellation.check()
            return try Self.withAccess(root) {
                try ingestor.modelReference(root: root, grant: grant, sessionID: sessionID, revision: revision,
                                            eventID: eventID, grantCancellation: grantCancellation,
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
        // Direct builds and app-owned fixtures may already have access. Descriptor operations
        // must still succeed and validate the approved identity.
        return try operation()
    }
}
