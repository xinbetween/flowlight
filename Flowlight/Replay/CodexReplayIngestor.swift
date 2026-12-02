import CryptoKit
import Foundation

/// All methods run on the service's serialized utility queue. Each pass bounds discovery,
/// validation and indexing separately, and never reads from a source without the active grant.
final class CodexReplayIngestor {
    struct Grant: Codable, Sendable {
        static let adapterVersion = 1
        let id: UUID
        let tokenKey: UUID
        let identity: CodexRolloutSource.Identity
        let bookmark: Data?
        let selectedAt: Date
        let backfill: Bool
        var paused: Bool
    }

    struct Snapshot: Sendable {
        var state: ReplaySourceState
        var coverage: ReplayCoverage = .init()
        var sessions: [ReplaySessionSummary] = []
    }

    private struct VisibleSource {
        let locator: CodexRolloutSource.Locator
        let checkpoint: ReplayIndex.Checkpoint
        let fileID: String
        let isActive: Bool
        var project: ReplaySessionProject? = nil
        var isPendingUpdate = false
    }

    private static let maximumEntries = 8_192
    private static let maximumFiles = 128
    private static let maximumGeminiFiles = 8
    private static let maximumGeminiBytes: UInt64 = 16 * 1024 * 1024
    private static let legacyEventLimit = 2_000
    private static let maximumEventRead = 2_000
    private static let maximumExportBytes: UInt64 = 256 * 1024 * 1024
    private static let filesPerPass = 6
    private static let bytesPerFile = 320 * 1024
    private static let linesPerFile = 512
    private let storageURL: URL
    private let adapter: ReplayRecordAdapter
    private let allowsFlatPiSessions: Bool
    private var layout: ReplaySourceKind { adapter.layout }
    private var index: ReplayIndex?
    private var selectedScope: UUID?
    private var nextFile = 0
    private var visible: [UUID: VisibleSource] = [:]
    private var activeRevisions: Set<UUID> = []
    private var lastAppend: [UUID: ContinuousClock.Instant] = [:]

    init(storageURL: URL, layout: ReplaySourceKind = .codex, allowsFlatPiSessions: Bool = false) {
        self.storageURL = storageURL
        self.adapter = ReplayRecordAdapter(layout: layout)
        self.allowsFlatPiSessions = allowsFlatPiSessions
    }

    private func fileID(_ locator: CodexRolloutSource.Locator, grant: Grant) -> String {
        if layout.usesExportFile {
            return Self.token([locator.identity.key], scope: "\(layout.rawValue)-export-file", grant: grant)
        }
        guard let native = layout.locatorIdentity(in: locator.components) else { return locator.identity.key }
        // A different locator identity needs fresh validation even when the inode is unchanged.
        let nameBinding = Self.token([native], scope: "\(layout.rawValue)-filename", grant: grant)
        return "\(locator.identity.key):\(nameBinding)"
    }

    private static func sessionAlias(_ native: String, layout: ReplaySourceKind, grant: Grant) -> UUID {
        let key = SymmetricKey(data: Data("replay-\(layout.rawValue)-session:\(grant.tokenKey.uuidString)".utf8))
        var bytes = Array(HMAC<SHA256>.authenticationCode(for: Data(native.utf8), using: key).prefix(16))
        bytes[6] = (bytes[6] & 0x0f) | 0x80 // RFC 9562 custom UUID.
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    private func sessionProject(_ locator: CodexRolloutSource.Locator, grant: Grant) -> ReplaySessionProject? {
        guard layout == .claudeCode, let folder = locator.components.first,
              let identity = locator.parentIdentities.first else { return nil }
        // Discovery already validates the folder name and captures its no-follow descriptor identity.
        // The encoded name is a display label, never a path to decode or probe.
        let folderID = Self.token([identity.key], scope: "claude-project", grant: grant)
        return .init(route: .init(sourceID: grant.id, folderID: folderID), folderName: folder)
    }

    func clear() throws {
        resetObservations()
        selectedScope = nil
        nextFile = 0
        // Starting while disabled must not create an index or open a replay source.
        if index != nil || FileManager.default.fileExists(atPath: storageURL.path) {
            try openIndex().clear()
        }
    }

    private func resetObservations() {
        visible.removeAll()
        activeRevisions.removeAll()
        lastAppend.removeAll()
    }

    func scan(root: URL, grant: Grant, cancellation: TrafficReadCancellation,
              now: ContinuousClock.Instant = .now) throws -> Snapshot {
        try cancellation.check()
        if layout.requiresHistoricalApproval {
            guard !grant.paused else {
                resetObservations()
                return .init(state: .partial, coverage: .init(issues: [.paused]))
            }
            guard grant.backfill else {
                resetObservations()
                return .init(state: .unsupported, coverage: .init(issues: [.liveOnly, .unsupportedFormat]))
            }
        }
        let source = try CodexRolloutSource(root: root, expectedIdentity: grant.identity, layout: layout,
                                            allowsFlatPiSessions: allowsFlatPiSessions, checkCancellation: cancellation.check)
        let index = try openIndex()
        if selectedScope != grant.id {
            resetObservations()
            nextFile = 0
            try index.selectScope(grant.id)
            selectedScope = grant.id
        }
        try index.prepareCallIndex(checkCancellation: cancellation.check)
        let maximumFiles = layout == .geminiCLI ? Self.maximumGeminiFiles : Self.maximumFiles
        let inventory = try source.discover(maximumEntries: Self.maximumEntries, maximumFiles: maximumFiles,
                                            cancellation: cancellation)
        let locations = inventory.files
        var issues = inventory.issues
        if !inventory.foundStore { issues.insert(.missingStore) }
        if inventory.foundStore && locations.isEmpty { issues.insert(.noRollouts) }
        if !grant.backfill { issues.insert(.liveOnly) }

        var checkpoints = try index.checkpoints()
        let keys = Set(locations.map { fileID($0, grant: grant) })
        let stale = checkpoints.keys.filter { !keys.contains($0) }
        // If a file cannot be rediscovered within scope, drop its indexed metadata. A
        // later rediscovery starts from a fresh checkpoint rather than exposing stale data.
        try index.remove(stale)
        for key in stale { checkpoints.removeValue(forKey: key) }

        var candidates: [UUID: [VisibleSource]] = [:]
        var conflictingSessions: Set<UUID> = []
        var appendedRevisions: Set<UUID> = []
        var backlog = false
        var existingCount = checkpoints.count
        let start = locations.isEmpty ? 0 : nextFile % locations.count
        let budget = min(locations.count, Self.filesPerPass)
        for step in locations.indices {
            try cancellation.check()
            let locator = locations[(start + step) % locations.count]
            let key = fileID(locator, grant: grant)
            let old = checkpoints[key]
            let shouldRead = step < budget
            guard old != nil || shouldRead else { backlog = true; continue }
            do {
                let result = try source.withFile(locator, checkCancellation: cancellation.check) { file -> ReadResult in
                    // Older indexes either stopped keeping new rows at 2,000 or evicted the
                    // oldest rows. Restore both using the ordinary batch reader when history is approved.
                    let needsFullReplay = grant.backfill && old.map {
                        ($0.discardedEventCount ?? 0) > 0 ||
                        ($0.eventCount == Self.legacyEventLimit && $0.issues.contains(.indexLimit))
                    } == true
                    if layout == .geminiCLI && !shouldRead {
                        guard let old, matchesGeminiMetadata(old, file: file) else {
                            return .current(nil, pending: true)
                        }
                        return .current(old, pending: old.offset < file.size && !old.unsupported && !old.issues.contains(.incompleteRecord))
                    }
                    let matches = needsFullReplay ? false : try old.map { try matchesSnapshot($0, file: file, grant: grant) } ?? false
                    if let old, matches {
                        let unchanged = file.size == old.snapshotSize && file.modification == old.modification
                        let pending = old.resumeOffset < file.size && !old.issues.contains(.incompleteRecord) && !old.unsupported
                        let needsHeaderMetadata = old.sessionID != nil && old.sessionMetadata == nil && !old.unsupported
                        let needsUntimedBaseline = !grant.backfill && layout.recordsWithoutTimestamps
                            && old.sessionID != nil && old.requiresPostConsentTimestamp && !old.unsupported
                        if unchanged && !pending && !needsHeaderMetadata && !needsUntimedBaseline {
                            return .current(old, pending: false)
                        }
                        if !shouldRead { return .current(old, pending: true) }
                    } else if !shouldRead {
                        return .current(nil, pending: true)
                    }
                    // Keep storage capped even when an incomplete inventory changes across passes.
                    if old == nil && existingCount >= maximumFiles {
                        issues.insert(.indexLimit)
                        return .current(nil, pending: false)
                    }
                    let batch = try Self.read(file, starting: matches ? old : nil, locator: locator,
                                              adapter: adapter, grant: grant, cancellation: cancellation)
                    return .batch(batch, replacing: old != nil && (!matches || batch.checkpoint.unsupported))
                }
                let committed: ReplayIndex.Checkpoint?
                switch result {
                case .current(let checkpoint, let pending):
                    committed = checkpoint
                    backlog = backlog || pending
                case .batch(let batch, let replacing):
                    // withFile has revalidated the path by the time metadata can reach SQLite.
                    let result = try index.commit(batch.checkpoint, fileID: key, replacing: replacing,
                                                  replaceEvents: batch.replaceEvents, events: batch.events,
                                                  streamedEvents: batch.streamedEvents,
                                                  firstAppendedSequence: batch.firstAppendedSequence,
                                                  cancellation: cancellation)
                    committed = result.checkpoint
                    if result.appended && !replacing { appendedRevisions.insert(result.checkpoint.revision) }
                    if old == nil { existingCount += 1 }
                    backlog = backlog || batch.pending
                }
                if let committed {
                    issues.formUnion(committed.issues)
                    if let indexedID = committed.sessionID {
                        // Scope the visible route to the project without changing checkpoint or event IDs.
                        let project = sessionProject(locator, grant: grant)
                        let sessionID = project.map {
                            Self.sessionAlias("\($0.route.folderID):\(indexedID.uuidString)", layout: layout, grant: grant)
                        } ?? indexedID
                        if committed.issues.contains(.conflictingSource) { conflictingSessions.insert(sessionID) }
                        if !committed.unsupported && (layout != .geminiCLI || committed.offset == committed.snapshotSize) {
                            let isActive = layout.supportsLivePlayback
                                && (layout.usesLocatorIdentity || locator.components.first == "sessions")
                            candidates[sessionID, default: []].append(.init(locator: locator, checkpoint: committed,
                                                                           fileID: key, isActive: isActive, project: project))
                        } else if layout == .geminiCLI, !committed.unsupported,
                                  var previous = visible[sessionID], previous.fileID == key {
                            previous.isPendingUpdate = true
                            candidates[sessionID, default: []].append(previous)
                        }
                    }
                } else if layout == .geminiCLI, let sessionID = old?.sessionID,
                          var previous = visible[sessionID], previous.fileID == key {
                    // This file is outside this poll's read budget. Keep its route while validation waits.
                    previous.isPendingUpdate = true
                    candidates[sessionID, default: []].append(previous)
                }
            } catch CodexRolloutSource.AccessError.permissionLost {
                throw CodexRolloutSource.AccessError.permissionLost
            } catch is CodexRolloutSource.AccessError {
                issues.insert(.inaccessibleSource)
            }
        }
        nextFile = start + budget
        var nextVisible: [UUID: VisibleSource] = [:]
        var nextActiveRevisions: Set<UUID> = []
        var nextLastAppend: [UUID: ContinuousClock.Instant] = [:]
        var summaries: [ReplaySessionSummary] = []
        for (sessionID, matching) in candidates {
            // Files with conflicting histories are kept separate. Pick one source deterministically,
            // never attach a second file's events merely because a bare native ID matches.
            guard let best = matching.sorted(by: Self.precedes).first else { continue }
            var sessionIssues = best.checkpoint.issues
            if !grant.backfill { sessionIssues.insert(.liveOnly) }
            if matching.count > 1 {
                sessionIssues.insert(.conflictingSource)
                issues.insert(.conflictingSource)
            }
            let revision = best.checkpoint.revision
            // Only a previously observed, unambiguous active generation can become live.
            if best.isActive && matching.count == 1 && !conflictingSessions.contains(sessionID) {
                nextActiveRevisions.insert(revision)
                if activeRevisions.contains(revision), appendedRevisions.contains(revision) {
                    nextLastAppend[revision] = now
                } else if let last = lastAppend[revision], best.isPendingUpdate || now - last < .seconds(30) {
                    nextLastAppend[revision] = last
                }
            }
            // A live-only baseline is internal until the first post-consent replay event.
            guard grant.backfill || best.checkpoint.eventCount > 0 else { continue }
            nextVisible[sessionID] = best
            summaries.append(.init(id: sessionID, sourceRevision: revision,
                                   firstObservedAt: best.checkpoint.first, lastObservedAt: best.checkpoint.last,
                                   eventCount: best.checkpoint.eventCount,
                                   coverage: .init(issues: sessionIssues),
                                   metadata: best.checkpoint.sessionMetadata?.ifPresent,
                                   isLive: nextLastAppend[revision] != nil, sourceID: grant.id,
                                   eventWindowStart: best.checkpoint.discardedEventCount ?? 0,
                                   isPendingUpdate: best.isPendingUpdate, canPairCalls: best.checkpoint.canPairCalls,
                                   project: best.project))
        }
        let unambiguousIDs = Set(summaries.filter { candidates[$0.id]?.count == 1 }.map(\.id))
        let titles = try Self.titles(in: source, for: unambiguousIDs, grant: grant, cancellation: cancellation)
        for i in summaries.indices {
            guard let title = titles[summaries[i].id] else { continue }
            var metadata = summaries[i].metadata ?? ReplaySessionMetadata()
            metadata.title = title
            summaries[i].metadata = metadata
        }
        summaries.sort {
            let lhs = $0.lastObservedAt ?? .distantPast, rhs = $1.lastObservedAt ?? .distantPast
            return lhs == rhs ? $0.id.uuidString < $1.id.uuidString : lhs > rhs
        }
        let state: ReplaySourceState
        if issues.contains(.missingStore) || (summaries.isEmpty && issues.contains(.inaccessibleSource)) {
            state = .unavailable
        } else if backlog {
            state = .indexing
        } else if summaries.isEmpty && issues.contains(.unsupportedFormat) {
            state = .unsupported
        } else if issues.subtracting([.liveOnly, .noRollouts]).isEmpty {
            state = .ready
        } else {
            state = .partial
        }
        try cancellation.check()
        try source.validate()
        visible = nextVisible
        activeRevisions = nextActiveRevisions
        lastAppend = nextLastAppend
        return .init(state: state, coverage: .init(issues: issues), sessions: summaries)
    }

    private static func titles(in source: CodexRolloutSource, for ids: Set<UUID>, grant: Grant,
                               cancellation: TrafficReadCancellation) throws -> [UUID: String] {
        guard !ids.isEmpty else { return [:] }
        try cancellation.check()
        let tail: (bytes: Data, startsAtBeginning: Bool)?
        do {
            tail = try source.sessionIndexTail()
        } catch CodexRolloutSource.AccessError.permissionLost {
            throw CodexRolloutSource.AccessError.permissionLost
        } catch is CodexRolloutSource.AccessError {
            return [:]
        }
        guard let (bytes, startsAtBeginning) = tail,
              let firstLF = bytes.firstIndex(of: 0x0A), let lastLF = bytes.lastIndex(of: 0x0A) else { return [:] }
        let start = startsAtBeginning ? bytes.startIndex : firstLF + 1
        guard start <= lastLF else { return [:] }
        var remaining = ids
        var result: [UUID: String] = [:]
        // The index is append-ordered. Ignore partial boundary rows and never revive an older
        // name when the latest complete update is empty, unsafe, or outside live-only consent.
        for line in bytes[start...lastLF].split(separator: 0x0A).suffix(512).reversed() {
            try cancellation.check()
            guard let row = CodexRolloutParser.sessionTitle(line), remaining.remove(row.id) != nil else { continue }
            if let title = row.title, grant.backfill || (row.updatedAt.map { $0 >= grant.selectedAt } ?? false) {
                result[row.id] = title
            }
            if remaining.isEmpty { break }
        }
        return result
    }

    private struct Batch {
        let checkpoint: ReplayIndex.Checkpoint
        let pending: Bool
        let events: [ReplayEvent]
        var firstAppendedSequence: Int64?
        var replaceEvents = false
        var streamedEvents: ReplayIndex.EventStream? = nil
    }

    private enum ReadResult {
        case current(ReplayIndex.Checkpoint?, pending: Bool)
        case batch(Batch, replacing: Bool)
    }

    func events(root: URL, grant: Grant, sessionID: UUID, offset: Int, limit: Int,
                expectedSourceRevision: UUID? = nil, expectedWindowStart: Int? = nil,
                cancellation: TrafficReadCancellation) throws -> [ReplayEvent] {
        try cancellation.check()
        guard !grant.paused, !layout.requiresHistoricalApproval || grant.backfill,
              selectedScope == grant.id, let visible = visible[sessionID],
              expectedSourceRevision == nil || visible.checkpoint.revision == expectedSourceRevision,
              expectedWindowStart == nil || (visible.checkpoint.discardedEventCount ?? 0) == expectedWindowStart,
              offset >= 0, offset < visible.checkpoint.eventCount, limit > 0 else { return [] }
        let source = try CodexRolloutSource(root: root, expectedIdentity: grant.identity, layout: layout,
                                            allowsFlatPiSessions: allowsFlatPiSessions, checkCancellation: cancellation.check)
        let index = try openIndex()
        return try source.withFile(visible.locator, checkCancellation: cancellation.check) { file in
            guard !visible.isPendingUpdate, try matchesVisibleSnapshot(visible.checkpoint, file: file, grant: grant) else {
                throw CodexRolloutSource.AccessError.changed
            }
            let events = try index.events(fileID: visible.fileID, scope: grant.id,
                                          revision: visible.checkpoint.revision, offset: offset,
                                          limit: min(limit, visible.checkpoint.eventCount - offset, Self.maximumEventRead),
                                          cancellation: cancellation)
            try cancellation.check()
            return events
        }
    }

    func eventOffset(root: URL, grant: Grant, sessionID: UUID, revision: UUID, eventID: String,
                     expectedWindowStart: Int, cancellation: TrafficReadCancellation) throws -> Int? {
        try cancellation.check()
        guard !grant.paused, !layout.requiresHistoricalApproval || grant.backfill,
              selectedScope == grant.id, let visible = visible[sessionID],
              visible.checkpoint.revision == revision,
              (visible.checkpoint.discardedEventCount ?? 0) == expectedWindowStart else { return nil }
        let source = try CodexRolloutSource(root: root, expectedIdentity: grant.identity, layout: layout,
                                            allowsFlatPiSessions: allowsFlatPiSessions, checkCancellation: cancellation.check)
        let index = try openIndex()
        return try source.withFile(visible.locator, checkCancellation: cancellation.check) { file in
            guard !visible.isPendingUpdate, try matchesVisibleSnapshot(visible.checkpoint, file: file, grant: grant)
            else { throw CodexRolloutSource.AccessError.changed }
            return try index.eventOffset(fileID: visible.fileID, scope: grant.id, revision: revision,
                                         eventID: eventID, cancellation: cancellation)
        }
    }

    func callPairs(root: URL, grant: Grant, sessionID: UUID, revision: UUID, expectedEventCount: Int,
                   callIDs: [String], grantCancellation: TrafficReadCancellation,
                   requestCancellation: TrafficReadCancellation) throws -> [String: ReplayIndexedCallPair] {
        func checkCancellation() throws {
            try grantCancellation.check()
            try requestCancellation.check()
        }
        try checkCancellation()
        guard !grant.paused, !layout.requiresHistoricalApproval || grant.backfill,
              selectedScope == grant.id, let visible = visible[sessionID],
              visible.checkpoint.revision == revision, visible.checkpoint.eventCount == expectedEventCount,
              visible.checkpoint.canPairCalls, !visible.isPendingUpdate else { return [:] }
        let source = try CodexRolloutSource(root: root, expectedIdentity: grant.identity, layout: layout,
                                            allowsFlatPiSessions: allowsFlatPiSessions, checkCancellation: checkCancellation)
        let index = try openIndex()
        return try source.withFile(visible.locator, allowAppend: false, checkCancellation: checkCancellation) { file in
            guard file.size == visible.checkpoint.snapshotSize,
                  try matchesVisibleSnapshot(visible.checkpoint, file: file, grant: grant) else {
                throw CodexRolloutSource.AccessError.changed
            }
            return try index.callPairs(fileID: visible.fileID, scope: grant.id, revision: revision,
                                       expectedEventCount: expectedEventCount, callIDs: callIDs,
                                       checkCancellation: checkCancellation)
        }
    }

    func excerpts(root: URL, grant: Grant, sessionID: UUID, revision: UUID, eventIDs: [String],
                  cancellation grantCancellation: TrafficReadCancellation,
                  requestCancellation: TrafficReadCancellation? = nil) throws -> [String: [ReplayExcerptSection]] {
        try readExcerpts(root: root, grant: grant, sessionID: sessionID, revision: revision,
                         eventIDs: Array(eventIDs.prefix(2)), grantCancellation: grantCancellation,
                         requestCancellation: requestCancellation)
    }

    func searchMatches(root: URL, grant: Grant, sessionID: UUID, revision: UUID, query: String,
                       entries: [(id: String, metadata: ReplayStepSearch.Entry)],
                       grantCancellation: TrafficReadCancellation, requestCancellation: TrafficReadCancellation)
        throws -> [(position: Int, rank: Int)] {
        let batch = entries.prefix(ReplayStepSearch.batchSize)
        let excerpts = try readExcerpts(root: root, grant: grant, sessionID: sessionID, revision: revision,
                                       eventIDs: batch.map(\.id), grantCancellation: grantCancellation,
                                       requestCancellation: requestCancellation)
        let searchable = try batch.map { entry in
            try grantCancellation.check()
            try requestCancellation.check()
            var metadata = entry.metadata
            metadata.include(excerpts[entry.id] ?? [])
            return metadata
        }
        return try ReplayStepSearch.rankedMatches(query, in: searchable) {
            try grantCancellation.check()
            try requestCancellation.check()
        }
    }

    private func readExcerpts(root: URL, grant: Grant, sessionID: UUID, revision: UUID, eventIDs: [String],
                              grantCancellation: TrafficReadCancellation, requestCancellation: TrafficReadCancellation?)
        throws -> [String: [ReplayExcerptSection]] {
        func checkCancellation() throws {
            try requestCancellation?.check()
            try grantCancellation.check()
        }
        try checkCancellation()
        guard !grant.paused, !layout.requiresHistoricalApproval || grant.backfill,
              selectedScope == grant.id, let visible = visible[sessionID],
              visible.checkpoint.revision == revision else { return [:] }
        let source = try CodexRolloutSource(root: root, expectedIdentity: grant.identity, layout: layout,
                                            allowsFlatPiSessions: allowsFlatPiSessions, checkCancellation: checkCancellation)
        let index = try openIndex()
        return try source.withFile(visible.locator, checkCancellation: checkCancellation) { file in
            guard !visible.isPendingUpdate, try matchesVisibleSnapshot(visible.checkpoint, file: file, grant: grant) else {
                throw CodexRolloutSource.AccessError.changed
            }
            if layout == .geminiCLI {
                return try geminiExcerpts(file, visible: visible, index: index, grant: grant,
                                          eventIDs: eventIDs, checkCancellation: checkCancellation)
            }
            var sections: [String: [ReplayExcerptSection]] = [:]
            let maximumExcerptBytes: Int = switch layout {
            case .aider: AiderReplayParser.maximumBlockBytes
            case .openCode, .goose: ReplayJSONExportReader.maximumObjectBytes
            case .pi: ReplayJSONLFramer.defaultMaximumLineBytes + 2
            default: ReplayJSONLFramer.defaultMaximumLineBytes + 1
            }
            for id in eventIDs {
                try checkCancellation()
                guard let event = try index.excerptEvent(fileID: visible.fileID, scope: grant.id,
                                                         revision: revision, eventID: id),
                      let bytes = try verifiedExcerptBytes(for: event, file: file, revision: revision, grant: grant,
                                                           resumeOffset: visible.checkpoint.resumeOffset,
                                                           maximumBytes: maximumExcerptBytes) else { continue }
                if layout.usesExportFile {
                    sections[id] = ReplayExportAdapter.sections(layout, from: bytes, expectedKind: event.kind) {
                        Self.sessionAlias($0, layout: layout, grant: grant) == sessionID
                    }
                    continue
                }
                sections[id] = adapter.sections(bytes, expectedNativeSessionID: layout.nativeSessionID(in: visible.locator.components),
                                                kind: event.kind)
            }
            try checkCancellation()
            return sections
        }
    }

    func modelReference(root: URL, grant: Grant, sessionID: UUID, revision: UUID, eventID: String,
                        grantCancellation: TrafficReadCancellation,
                        requestCancellation: TrafficReadCancellation) throws -> ReplayModelReference? {
        func checkCancellation() throws {
            try requestCancellation.check()
            try grantCancellation.check()
        }
        try checkCancellation()
        guard adapter.supportsModelReference || layout == .geminiCLI,
              !grant.paused, !layout.requiresHistoricalApproval || grant.backfill, selectedScope == grant.id,
              let visible = visible[sessionID], visible.checkpoint.revision == revision else { return nil }
        let source = try CodexRolloutSource(root: root, expectedIdentity: grant.identity, layout: layout,
                                            allowsFlatPiSessions: allowsFlatPiSessions, checkCancellation: checkCancellation)
        let index = try openIndex()
        return try source.withFile(visible.locator, checkCancellation: checkCancellation) { file in
            guard !visible.isPendingUpdate, try matchesVisibleSnapshot(visible.checkpoint, file: file, grant: grant),
                  let event = try index.excerptEvent(fileID: visible.fileID, scope: grant.id, revision: revision, eventID: eventID),
                  event.kind == .toolCall || event.kind == .toolResult else { return nil }
            if layout == .geminiCLI {
                let checkpoint = visible.checkpoint
                guard let state = checkpoint.gemini, let generation = checkpoint.geminiGeneration,
                      let location = GeminiReplayLocation(components: visible.locator.components) else { return nil }
                let reader = try GeminiReplayProjection.Reader(historicalApproval: grant.backfill, resuming: state,
                                                               expectedSessionID: checkpoint.sessionID, location: location)
                guard let range = reader.excerpt(for: eventID)?.range, range.upperBound <= checkpoint.offset else { return nil }
                let line = try file.read(at: range.lowerBound, count: Int(range.upperBound - range.lowerBound))
                try checkCancellation()
                return reader.modelReference(for: eventID, exactLine: line) { offset, bytes in
                    Self.snapshotExcerptProof(bytes, at: offset, revision: generation, layout: .geminiCLI, grant: grant)
                }
            }
            guard let bytes = try verifiedExcerptBytes(for: event, file: file, revision: revision, grant: grant,
                                                       resumeOffset: visible.checkpoint.resumeOffset,
                                                       maximumBytes: ReplayJSONLFramer.defaultMaximumLineBytes + 1) else { return nil }
            let reference = adapter.modelReference(bytes, expectedNativeSessionID: layout.nativeSessionID(in: visible.locator.components),
                                                   kind: event.kind)
            try checkCancellation()
            return reference
        }
    }

    private func verifiedExcerptBytes(for event: ReplayEvent, file: CodexRolloutSource.OpenFile, revision: UUID,
                                      grant: Grant, resumeOffset: UInt64, maximumBytes: Int) throws -> Data? {
        guard let locator = event.excerptLocator, event.sequence >= 0,
              (1...maximumBytes).contains(locator.byteCount) else { return nil }
        let start = UInt64(event.sequence)
        guard start + UInt64(locator.byteCount) <= resumeOffset else { return nil }
        var bytes = try file.read(at: start, count: locator.byteCount)
        guard bytes.count == locator.byteCount else { return nil }
        // A file identity and prefix samples cannot detect a rewrite at an arbitrary record offset.
        if layout.usesExportFile || layout == .aider {
            guard event.source == .transcript, layout.usesExportFile || event.kind == .transcriptBlock,
                  layout.usesExportFile || bytes.last == 0x0A,
                  locator.proof == Self.snapshotExcerptProof(bytes, at: start, revision: revision, layout: layout, grant: grant)
            else { return nil }
        } else {
            guard bytes.last == 0x0A else { return nil }
            bytes.removeLast()
            if bytes.last == 0x0D { bytes.removeLast() }
            let proof = layout == .pi
                ? Self.snapshotExcerptProof(bytes, at: start, revision: revision, layout: .pi, grant: grant)
                : Self.excerptProof(bytes, grant: grant)
            guard locator.proof == proof else { return nil }
        }
        return bytes
    }

    private static func excerptProof(_ bytes: Data, grant: Grant) -> Data {
        let key = SymmetricKey(data: Data("replay-excerpt:\(grant.tokenKey.uuidString)".utf8))
        return Data(HMAC<SHA256>.authenticationCode(for: bytes, using: key))
    }

    private static func snapshotExcerptProof(_ bytes: Data, at offset: UInt64, revision: UUID,
                                             layout: ReplaySourceKind, grant: Grant) -> Data {
        let key = SymmetricKey(data: Data("replay-\(layout.rawValue)-excerpt:\(grant.tokenKey.uuidString)".utf8))
        var mac = HMAC<SHA256>(key: key)
        mac.update(data: Data("\(revision.uuidString):\(offset):\(bytes.count):".utf8))
        mac.update(data: bytes)
        return Data(mac.finalize())
    }

    private func openIndex() throws -> ReplayIndex {
        if let index { return index }
        let opened = try ReplayIndex(url: storageURL)
        index = opened
        return opened
    }

    private static func precedes(_ lhs: VisibleSource, _ rhs: VisibleSource) -> Bool {
        if lhs.checkpoint.eventCount != rhs.checkpoint.eventCount {
            return lhs.checkpoint.eventCount > rhs.checkpoint.eventCount
        }
        return lhs.locator.identity.key < rhs.locator.identity.key
    }

    private func matchesSnapshot(_ checkpoint: ReplayIndex.Checkpoint, file: CodexRolloutSource.OpenFile,
                                 grant: Grant) throws -> Bool {
        if layout == .geminiCLI {
            guard file.size >= checkpoint.snapshotSize else { return false }
            if file.size == checkpoint.snapshotSize { return matchesGeminiMetadata(checkpoint, file: file) }
            guard !checkpoint.unsupported, file.size <= Self.maximumGeminiBytes,
                  let prefix = checkpoint.prefixProof else { return false }
            return try prefix == Self.geminiPrefixProof(of: checkpoint.offset, in: file, grant: grant)
        }
        if !layout.supportsLivePlayback {
            guard file.size == checkpoint.snapshotSize, file.modification == checkpoint.modification,
                  file.contentChange == checkpoint.snapshotContentChange,
                  checkpoint.resumeOffset <= file.size else { return false }
            return try checkpoint.prefixProof == Self.proof(of: file.size, in: file)
        }
        guard file.size >= checkpoint.snapshotSize, file.size >= checkpoint.offset else { return false }
        if file.size == checkpoint.snapshotSize {
            guard file.modification == checkpoint.modification,
                  layout != .pi || file.contentChange == checkpoint.snapshotContentChange else { return false }
        }
        return try checkpoint.prefixProof == Self.proof(of: min(checkpoint.snapshotSize, checkpoint.offset), in: file)
    }

    private func matchesVisibleSnapshot(_ checkpoint: ReplayIndex.Checkpoint, file: CodexRolloutSource.OpenFile,
                                        grant: Grant) throws -> Bool {
        if layout == .geminiCLI {
            return file.size == checkpoint.offset && matchesGeminiMetadata(checkpoint, file: file)
        }
        return try matchesSnapshot(checkpoint, file: file, grant: grant)
    }

    private func matchesGeminiMetadata(_ checkpoint: ReplayIndex.Checkpoint, file: CodexRolloutSource.OpenFile) -> Bool {
        file.size == checkpoint.snapshotSize && file.modification == checkpoint.modification &&
            file.contentChange == checkpoint.geminiChange
    }

    /// Fixed-size prefix samples detect common rewrites and truncate/regrow cases without rereading a rollout.
    private static func proof(of length: UInt64, in file: CodexRolloutSource.OpenFile) throws -> Data {
        let window: UInt64 = 512
        let starts = [0, length > 2 * window ? length / 2 : 0, length > window ? length - window : 0]
        var hash = SHA256()
        for start in Set(starts).sorted() {
            hash.update(data: try file.read(at: start, count: Int(min(window, length - start))))
        }
        return Data(hash.finalize())
    }

    private static func read(_ file: CodexRolloutSource.OpenFile, starting old: ReplayIndex.Checkpoint?,
                             locator: CodexRolloutSource.Locator, adapter: ReplayRecordAdapter, grant: Grant,
                             cancellation: TrafficReadCancellation) throws -> Batch {
        if adapter.layout == .geminiCLI {
            return try readGemini(file, starting: old, locator: locator, grant: grant, cancellation: cancellation)
        }
        if adapter.layout.usesExportFile {
            return try readExport(file, layout: adapter.layout, grant: grant, cancellation: cancellation)
        }
        if adapter.layout == .aider {
            return try readAider(file, starting: old, grant: grant, cancellation: cancellation)
        }
        var checkpoint = old ?? ReplayIndex.Checkpoint()
        checkpoint.snapshotSize = file.size
        checkpoint.modification = file.modification
        if adapter.layout == .pi { checkpoint.snapshotContentChange = file.contentChange }
        checkpoint.issues.remove(.incompleteRecord)
        // A live-only grant reads only the first record for verified identity and takes an EOF baseline
        // for older files, skipping any record that had already started at that boundary.
        let existingLiveFile = !grant.backfill && !(locator.identity.birthDate.map { $0 > grant.selectedAt } ?? false)
        if adapter.layout == .codex && checkpoint.sessionID == nil && !checkpoint.unsupported {
            let header = try file.read(at: 0, count: 65_536)
            if let lf = header.firstIndex(of: 0x0A) {
                if case .record(let record) = CodexRolloutParser.parse(header[..<lf]), case .session(let session) = record.content {
                    checkpoint.sessionID = session.threadID
                    checkpoint.historyStartOrdinal = session.subagentHistoryStartOrdinal
                    checkpoint.sessionMetadata = displayMetadata(for: session, record: record, grant: grant,
                                                                 existingLiveFile: existingLiveFile)
                    checkpoint.offset = UInt64(lf + 1)
                    if grant.backfill {
                        checkpoint.first = session.createdAt?.date ?? record.writtenAt?.date
                        checkpoint.last = checkpoint.first
                    } else if existingLiveFile && file.size > checkpoint.offset {
                        checkpoint.offset = file.size
                        let last = try file.read(at: file.size - 1, count: 1)
                        checkpoint.discard = last.first == 0x0A ? nil : .preConsent
                    } else if !existingLiveFile {
                        // A newly created file can be an older copied rollout. Its file identity
                        // alone cannot establish consent for the history it contains.
                        checkpoint.requiresPostConsentTimestamp = true
                    }
                } else {
                    checkpoint.unsupported = true
                    checkpoint.issues.insert(.unsupportedFormat)
                }
            } else if header.count == 65_536 {
                checkpoint.unsupported = true
                checkpoint.issues.formUnion([.unsupportedFormat, .oversizedRecords])
            } else {
                checkpoint.issues.insert(.incompleteRecord)
            }
        }
        guard !checkpoint.unsupported, adapter.layout != .codex || checkpoint.sessionID != nil else {
            checkpoint.prefixProof = try proof(of: min(file.size, checkpoint.offset), in: file)
            return Batch(checkpoint: checkpoint, pending: false, events: [])
        }
        if adapter.layout == .codex, let sessionID = checkpoint.sessionID, checkpoint.sessionMetadata == nil {
            // Upgrade legacy checkpoints in place. The existing cursor and revision stay authoritative.
            checkpoint.sessionMetadata = ReplaySessionMetadata()
            if grant.backfill || (!existingLiveFile && checkpoint.requiresPostConsentTimestamp) {
                let header = try file.read(at: 0, count: 65_536)
                if let lf = header.firstIndex(of: 0x0A),
                   case .record(let record) = CodexRolloutParser.parse(header[..<lf]),
                   case .session(let session) = record.content, session.threadID == sessionID {
                    checkpoint.sessionMetadata = displayMetadata(for: session, record: record, grant: grant,
                                                                 existingLiveFile: existingLiveFile)
                }
            }
        }

        let nativeSessionID = adapter.layout.nativeSessionID(in: locator.components)
        let locatorIdentity = adapter.layout.locatorIdentity(in: locator.components)
        let untimedLiveOnly = !grant.backfill && adapter.layout.recordsWithoutTimestamps
        if locatorIdentity != nil && !grant.backfill && !untimedLiveOnly && !existingLiveFile && checkpoint.sessionID == nil {
            // A newly arrived file can be a copy of an older recording. Require an actual
            // recorder timestamp until there is an independently established consent boundary.
            checkpoint.requiresPostConsentTimestamp = true
        }
        func baselineAtEOF() throws -> Batch {
            checkpoint.offset = file.size
            checkpoint.requiresPostConsentTimestamp = false
            checkpoint.discard = try file.size > 0 && file.read(at: file.size - 1, count: 1).first != 0x0A ? .preConsent : nil
            if checkpoint.discard == .preConsent { checkpoint.issues.insert(.incompleteRecord) }
            checkpoint.prefixProof = try proof(of: checkpoint.offset, in: file)
            return Batch(checkpoint: checkpoint, pending: false, events: [])
        }
        if adapter.layout == .pi, checkpoint.sessionID == nil, !checkpoint.unsupported, let locatorIdentity {
            // Only the first complete record can establish a Pi session. The filename is a locator, not evidence.
            let headerLimit = 65_536
            let header = try file.read(at: 0, count: headerLimit)
            if let lf = header.firstIndex(of: 0x0A) {
                var line = header[..<lf]
                if line.last == 0x0D { line.removeLast() }
                switch PiReplayParser.header(line, expectedID: locatorIdentity) {
                case .valid(let time):
                    checkpoint.sessionID = sessionAlias(locatorIdentity, layout: .pi, grant: grant)
                    checkpoint.sessionMetadata = ReplaySessionMetadata()
                    checkpoint.piBranch = PiReplayParser.BranchState()
                    checkpoint.offset = UInt64(lf + 1)
                    if grant.backfill {
                        checkpoint.first = time.date
                        checkpoint.last = time.date
                    } else if existingLiveFile && file.size > checkpoint.offset {
                        return try baselineAtEOF()
                    }
                case .conflict:
                    checkpoint.sessionID = sessionAlias(locatorIdentity, layout: .pi, grant: grant)
                    checkpoint.issues.insert(.conflictingSource)
                    checkpoint.unsupported = true
                case .unsupported:
                    checkpoint.unsupported = true
                }
            } else if header.count == headerLimit {
                checkpoint.issues.insert(.oversizedRecords)
                checkpoint.unsupported = true
            } else {
                checkpoint.issues.insert(.incompleteRecord)
            }
        }
        if adapter.layout == .pi && (checkpoint.sessionID == nil || checkpoint.unsupported) {
            if checkpoint.unsupported { checkpoint.issues.insert(.unsupportedFormat) }
            checkpoint.prefixProof = try proof(of: checkpoint.offset, in: file)
            return Batch(checkpoint: checkpoint, pending: false, events: [])
        }
        if untimedLiveOnly && checkpoint.sessionID != nil && checkpoint.requiresPostConsentTimestamp {
            return try baselineAtEOF()
        }
        var events: [ReplayEvent] = []
        var firstAppendedSequence: Int64?
        var needsConsentBaseline = false
        func invalidateSession() {
            checkpoint.issues.formUnion([.conflictingSource, .unsupportedFormat])
            checkpoint.unsupported = true
            checkpoint.eventCount = 0
            events.removeAll()
        }

        let startOffset = checkpoint.offset
        let startDiscard = checkpoint.discard
        let cursor = try ReplayStreamReader.read(snapshotSize: file.size, offset: startOffset, discard: startDiscard,
                                                 maximumBytes: bytesPerFile, maximumLines: linesPerFile,
                                                 cancellation: cancellation, readAt: file.read(at:count:)) { line, range in
            switch line {
            case .record(let data):
                let parsed: ReplayRecordAdapter.Parsed
                var piTransition: ReplayPiBranchTransition?
                if adapter.layout == .pi, let sessionID = checkpoint.sessionID {
                    switch PiReplayParser.row(data) {
                    case .unexpectedHeader: parsed = .conflictingSession
                    case .malformed:
                        checkpoint.piBranch?.gap()
                        parsed = .record(.malformed)
                    case .entry(let entry):
                        guard grant.backfill || entry.timestamp.date >= grant.selectedAt else {
                            checkpoint.piBranch?.gap()
                            return true
                        }
                        checkpoint.piBranch?.observe(entry) {
                            token([sessionID.uuidString, $0], scope: "pi-entry", grant: grant)
                        }
                        if entry.omittedFields { checkpoint.issues.insert(.unknownRecords) }
                        let projection = entry.record
                        if case .record = projection { piTransition = checkpoint.piBranch?.takeTransition() }
                        parsed = .record(projection)
                    }
                } else {
                    parsed = adapter.parse(data, expectedNativeSessionID: nativeSessionID)
                }
                switch parsed {
                case .conflictingSession:
                    if checkpoint.sessionID == nil, let locatorIdentity {
                        // A tombstone associates the conflict with other copies without exposing the wire ID.
                        checkpoint.sessionID = sessionAlias(locatorIdentity, layout: adapter.layout, grant: grant)
                    }
                    invalidateSession()
                case .record(let parsed, let confirmsSession):
                    let locatorHasSupportedRecord: Bool
                    if adapter.layout.acceptsLocatorWithSupportedRecord, case .record = parsed {
                        locatorHasSupportedRecord = true
                    } else {
                        locatorHasSupportedRecord = false
                    }
                    if confirmsSession || locatorHasSupportedRecord, checkpoint.sessionID == nil, let locatorIdentity {
                        checkpoint.sessionID = sessionAlias(locatorIdentity, layout: adapter.layout, grant: grant)
                        checkpoint.sessionMetadata = ReplaySessionMetadata()
                        checkpoint.issues.remove(.unsupportedFormat)
                        if existingLiveFile || untimedLiveOnly {
                            needsConsentBaseline = true
                            return false
                        }
                    }
                    switch parsed {
                    case .record(let record):
                        guard let sessionID = checkpoint.sessionID else { break }
                        switch record.content {
                        case .session(let metadata):
                            if metadata.threadID != sessionID { invalidateSession() }
                        case .event(let event):
                            if let thread = event.threadID, thread != sessionID {
                                checkpoint.issues.insert(.conflictingSource)
                            } else if !grant.backfill && !isPostConsent(record, checkpoint: checkpoint, grant: grant) {
                                break
                            } else if checkpoint.historyStartOrdinal != nil && record.ordinal == nil {
                                checkpoint.issues.insert(.unknownRecords)
                            } else if checkpoint.historyStartOrdinal.map({ (record.ordinal ?? 0) >= $0 }) ?? true {
                                let sequence = Int64(range.lowerBound)
                                // A partial line becomes a new event when its terminator passes the prior EOF.
                                if firstAppendedSequence == nil, let old, range.upperBound > old.snapshotSize {
                                    firstAppendedSequence = sequence
                                }
                                var projected = project(event, record: record, sequence: sequence,
                                                        grant: grant, sessionID: sessionID, layout: adapter.layout,
                                                        piTransition: piTransition)
                                if adapter.layout == .pi {
                                    projected.excerptLocator = .init(byteCount: Int(range.upperBound - range.lowerBound),
                                        proof: snapshotExcerptProof(data, at: range.lowerBound, revision: checkpoint.revision,
                                                                    layout: .pi, grant: grant))
                                } else {
                                    switch projected.kind {
                                    case .userMessage, .assistantMessage, .toolCall, .toolResult:
                                        projected.excerptLocator = .init(byteCount: Int(range.upperBound - range.lowerBound),
                                                                         proof: excerptProof(data, grant: grant))
                                    case .turnStarted, .turnCompleted, .turnAborted, .transcriptBlock:
                                        break
                                    }
                                }
                                events.append(projected)
                            }
                        }
                    case .unknown: checkpoint.issues.insert(.unknownRecords)
                    case .malformed: checkpoint.issues.insert(.malformedRecords)
                    case .tooBig: checkpoint.issues.insert(.oversizedRecords)
                    case .ignored: break
                    }
                }
            case .oversized:
                checkpoint.issues.insert(.oversizedRecords)
                checkpoint.piBranch?.gap()
            case .skippedPrefix: break
            }
            return !checkpoint.unsupported
        }
        // A newly discovered untimed file may be a copy. Trust only complete records
        // appended after this observation, including when the prior EOF split a record.
        if needsConsentBaseline { return try baselineAtEOF() }
        checkpoint.discard = cursor.discard
        if cursor.discard == .oversized { checkpoint.issues.insert(.oversizedRecords) }
        checkpoint.offset = cursor.offset
        if cursor.hasPartialTail { checkpoint.issues.insert(.incompleteRecord) }
        if locatorIdentity != nil, checkpoint.sessionID == nil, !cursor.hasBacklog, !cursor.hasPartialTail, file.size > 0 {
            checkpoint.issues.insert(.unsupportedFormat)
        }
        checkpoint.prefixProof = try proof(of: checkpoint.offset, in: file)
        return Batch(checkpoint: checkpoint, pending: !checkpoint.unsupported && cursor.hasBacklog,
                     events: events, firstAppendedSequence: firstAppendedSequence)
    }

    private static func geminiAliases(session starting: UUID?, grant: Grant) -> GeminiReplayParser.Alias {
        var session = starting
        return { domain, native in
            if domain == .session {
                let alias = sessionAlias(native, layout: .geminiCLI, grant: grant)
                if session == nil { session = alias }
                return alias
            }
            guard let session else { throw GeminiReplayParser.Failure.missingHeader }
            let scoped = token([session.uuidString, domain.rawValue, native], scope: "gemini-identity", grant: grant)
            return sessionAlias(scoped, layout: .geminiCLI, grant: grant)
        }
    }

    private static func geminiPrefixProof(of length: UInt64, in file: CodexRolloutSource.OpenFile,
                                          grant: Grant) throws -> Data {
        let key = SymmetricKey(data: Data("replay-gemini-prefix:\(grant.tokenKey.uuidString)".utf8))
        var mac = HMAC<SHA256>(key: key)
        var offset: UInt64 = 0
        while offset < length {
            let count = Int(min(length - offset, 65_536))
            let bytes = try file.read(at: offset, count: count)
            guard bytes.count == count else { throw CodexRolloutSource.AccessError.changed }
            mac.update(data: bytes)
            offset += UInt64(count)
        }
        return Data(mac.finalize())
    }

    private static func readGemini(_ file: CodexRolloutSource.OpenFile, starting old: ReplayIndex.Checkpoint?,
                                   locator: CodexRolloutSource.Locator, grant: Grant,
                                   cancellation: TrafficReadCancellation) throws -> Batch {
        var checkpoint = old ?? ReplayIndex.Checkpoint()
        checkpoint.snapshotSize = file.size
        checkpoint.modification = file.modification
        checkpoint.issues.remove(.incompleteRecord)
        checkpoint.geminiChange = file.contentChange
        func reject(_ issue: ReplayCoverageIssue) -> Batch {
            checkpoint.unsupported = true
            checkpoint.issues.formUnion([.unsupportedFormat, issue])
            checkpoint.eventCount = 0
            checkpoint.gemini = nil
            checkpoint.geminiGeneration = nil
            checkpoint.revision = UUID()
            return Batch(checkpoint: checkpoint, pending: false, events: [], replaceEvents: true)
        }
        guard file.size <= maximumGeminiBytes else { return reject(.oversizedRecords) }
        guard let location = GeminiReplayLocation(components: locator.components) else { return reject(.unsupportedFormat) }
        let generation = checkpoint.geminiGeneration ?? UUID()
        let batch: GeminiReplayProjection.Batch
        do {
            var reader = try GeminiReplayProjection.Reader(historicalApproval: grant.backfill, resuming: checkpoint.gemini,
                                                           expectedSessionID: checkpoint.sessionID, location: location)
            batch = try reader.readBatch(snapshotSize: file.size, maximumBytes: bytesPerFile, maximumLines: linesPerFile,
                                         cancellation: cancellation, readAt: file.read(at:count:),
                                         alias: geminiAliases(session: checkpoint.sessionID, grant: grant)) { offset, bytes in
                snapshotExcerptProof(bytes, at: offset, revision: generation, layout: .geminiCLI, grant: grant)
            }
        } catch GeminiReplayParser.Failure.conflictingSession {
            return reject(.conflictingSource)
        } catch GeminiReplayParser.Failure.oversized {
            return reject(.oversizedRecords)
        } catch GeminiReplayParser.Failure.stateLimit {
            return reject(.indexLimit)
        } catch GeminiReplayParser.Failure.unsupported {
            return reject(.unknownRecords)
        } catch is GeminiReplayParser.Failure, is GeminiReplayProjection.Failure {
            return reject(.malformedRecords)
        }
        let commit = batch.commit
        checkpoint.gemini = commit.checkpoint
        checkpoint.geminiGeneration = generation
        checkpoint.offset = commit.checkpoint.offset
        checkpoint.sessionID = commit.checkpoint.sessionID
        if checkpoint.sessionID != nil { checkpoint.sessionMetadata = ReplaySessionMetadata() }
        checkpoint.prefixProof = try geminiPrefixProof(of: checkpoint.offset, in: file, grant: grant)
        if batch.hasPartialTail { checkpoint.issues.insert(.incompleteRecord) }
        if commit.requiresNewRevision { checkpoint.revision = UUID() }
        let replaceEvents = commit.replacement != nil && !commit.isPureAppend
        if replaceEvents, let replacement = commit.replacement {
            checkpoint.discardedEventCount = replacement.start
            if replacement.start > 0 { checkpoint.issues.insert(.indexLimit) }
            else { checkpoint.issues.remove(.indexLimit) }
            checkpoint.first = commit.checkpoint.startTime
            checkpoint.last = commit.checkpoint.lastUpdated
        } else {
            if let start = commit.checkpoint.startTime { checkpoint.first = checkpoint.first.map { min($0, start) } ?? start }
            if let end = commit.checkpoint.lastUpdated { checkpoint.last = checkpoint.last.map { max($0, end) } ?? end }
        }
        var rows = commit.replacement?.rows.map(\.event) ?? []
        if let first = commit.firstAppendedSequence { rows.removeAll { $0.sequence < first } }
        return Batch(checkpoint: checkpoint, pending: batch.hasBacklog, events: rows,
                     firstAppendedSequence: commit.firstAppendedSequence, replaceEvents: replaceEvents)
    }

    private func geminiExcerpts(_ file: CodexRolloutSource.OpenFile, visible: VisibleSource, index: ReplayIndex,
                                grant: Grant, eventIDs: [String],
                                checkCancellation: () throws -> Void) throws -> [String: [ReplayExcerptSection]] {
        let checkpoint = visible.checkpoint
        guard let state = checkpoint.gemini, let generation = checkpoint.geminiGeneration,
              let location = GeminiReplayLocation(components: visible.locator.components) else { return [:] }
        let reader = try GeminiReplayProjection.Reader(historicalApproval: grant.backfill, resuming: state,
                                                       expectedSessionID: checkpoint.sessionID, location: location)
        var sections: [String: [ReplayExcerptSection]] = [:]
        for id in eventIDs {
            try checkCancellation()
            guard try index.excerptEvent(fileID: visible.fileID, scope: grant.id,
                                         revision: checkpoint.revision, eventID: id) != nil,
                  let range = reader.excerpt(for: id)?.range, range.upperBound <= checkpoint.offset else { continue }
            let line = try file.read(at: range.lowerBound, count: Int(range.upperBound - range.lowerBound))
            sections[id] = reader.sections(for: id, exactLine: line,
                                           alias: Self.geminiAliases(session: checkpoint.sessionID, grant: grant)) { offset, bytes in
                Self.snapshotExcerptProof(bytes, at: offset, revision: generation, layout: .geminiCLI, grant: grant)
            }
        }
        try checkCancellation()
        return sections
    }

    private struct InvalidExportMessage: Error {}

    private static func readExport(_ file: CodexRolloutSource.OpenFile, layout: ReplaySourceKind, grant: Grant,
                                   cancellation: TrafficReadCancellation) throws -> Batch {
        var checkpoint = ReplayIndex.Checkpoint()
        checkpoint.snapshotSize = file.size
        checkpoint.modification = file.modification
        checkpoint.snapshotContentChange = file.contentChange
        checkpoint.prefixProof = try proof(of: file.size, in: file)
        // A file grant is a snapshot. An unsupported file stays unsupported until it changes.
        checkpoint.offset = file.size
        func reject(_ issue: ReplayCoverageIssue) -> Batch {
            checkpoint.unsupported = true
            checkpoint.issues.formUnion([.unsupportedFormat, issue])
            return Batch(checkpoint: checkpoint, pending: false, events: [])
        }
        guard file.size <= maximumExportBytes else { return reject(.oversizedRecords) }
        struct Staged: Codable {
            let kind: ReplayEventKind
            let timestamp: Date
            let precision: ReplayTimestampPrecision
            let metadata: ReplayStepMetadata
            let excerpt: ReplayExcerptLocator
        }
        // An empty SQLite filename creates a private temporary database that is deleted on close.
        // Keep a small page cache and stage only derived metadata and excerpt proofs.
        let staging = try SQLiteConnection(path: "")
        try staging.execute("""
            PRAGMA temp_store=FILE;
            PRAGMA cache_size=-1024;
            CREATE TABLE export_event (sequence INTEGER PRIMARY KEY, metadata BLOB NOT NULL);
            """)
        let encoder = JSONEncoder()
        let revision = checkpoint.revision
        var projectedCount = 0
        var first: Date?
        var last: Date?
        var nativeSessionID: String?
        do {
            try staging.transaction {
                nativeSessionID = try ReplayExportAdapter.read(layout, snapshotSize: file.size, cancellation: cancellation,
                                                              readAt: file.read(at:count:)) { frame, projection in
                    switch projection {
                    case .limited(.malformedRecords):
                        throw InvalidExportMessage()
                    case .limited(let issue):
                        checkpoint.issues.insert(issue)
                    case .message(let message):
                        checkpoint.issues.formUnion(message.coverage)
                        first = first.map { min($0, message.timestamp) } ?? message.timestamp
                        last = last.map { max($0, message.timestamp) } ?? message.timestamp
                        let start = frame.range.lowerBound
                        let row = Staged(kind: message.kind, timestamp: message.timestamp,
                                         precision: message.precision, metadata: message.metadata,
                                         excerpt: .init(byteCount: frame.bytes.count,
                            proof: snapshotExcerptProof(frame.bytes, at: start, revision: revision, layout: layout, grant: grant)))
                        try staging.run("INSERT INTO export_event VALUES (?, ?)",
                                        [.int(Int64(start)), .blob(try encoder.encode(row))])
                        projectedCount += 1
                    }
                }
            }
        } catch ReplayJSONExportReader.ReadError.shortRead {
            throw CodexRolloutSource.AccessError.changed
        } catch ReplayJSONExportReader.ReadError.objectTooLarge, ReplayJSONExportReader.ReadError.nestingTooDeep {
            return reject(.oversizedRecords)
        } catch ReplayJSONExportReader.ReadError.unsupportedSchema {
            return reject(.unsupportedFormat)
        } catch ReplayJSONExportReader.ReadError.invalidJSON, is InvalidExportMessage {
            return reject(.malformedRecords)
        }
        guard try checkpoint.prefixProof == proof(of: file.size, in: file) else {
            throw CodexRolloutSource.AccessError.changed
        }
        guard let nativeSessionID else { return reject(.unsupportedFormat) }
        let sessionID = sessionAlias(nativeSessionID, layout: layout, grant: grant)
        checkpoint.sessionID = sessionID
        checkpoint.sessionMetadata = ReplaySessionMetadata()
        checkpoint.first = first
        checkpoint.last = last
        if projectedCount == 0 && checkpoint.issues.isEmpty { checkpoint.issues.insert(.noRollouts) }
        let eventScope = layout == .openCode ? "opencode-export-event" : "\(layout.rawValue)-export-event"
        let stream: ReplayIndex.EventStream = { visit in
            let decoder = JSONDecoder()
            try staging.forEachRow("SELECT sequence, metadata FROM export_event ORDER BY sequence") { entry in
                try cancellation.check()
                let sequence = entry.int(0)
                let row = try decoder.decode(Staged.self, from: entry.blob(1))
                let id = token([sessionID.uuidString, revision.uuidString, String(sequence)], scope: eventScope, grant: grant)
                try visit(.init(id: id, kind: row.kind, source: .transcript, sequence: sequence, timestamp: row.timestamp,
                                timestampPrecision: row.precision, toolFamily: nil, outcome: nil, turnID: nil, callID: nil,
                                stepMetadata: row.metadata, excerptLocator: row.excerpt))
            }
        }
        return Batch(checkpoint: checkpoint, pending: false, events: [], streamedEvents: stream)
    }

    private static func readAider(_ file: CodexRolloutSource.OpenFile, starting old: ReplayIndex.Checkpoint?,
                                  grant: Grant, cancellation: TrafficReadCancellation) throws -> Batch {
        var checkpoint = old ?? ReplayIndex.Checkpoint()
        checkpoint.snapshotSize = file.size
        checkpoint.modification = file.modification
        checkpoint.snapshotContentChange = file.contentChange
        checkpoint.prefixProof = try old?.prefixProof ?? proof(of: file.size, in: file)
        if file.size == 0 {
            checkpoint.issues.insert(.noRollouts)
            return Batch(checkpoint: checkpoint, pending: false, events: [])
        }

        // Recognize Aider's initial heading. Its clock is local and the format has no session IDs.
        let prefix = String(decoding: try file.read(at: 0, count: 64), as: UTF8.self)
        let heading = #"\A\r?\n# aider chat started at [0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2}\r?\n\r?\n"#
        guard let header = prefix.range(of: heading, options: .regularExpression) else {
            checkpoint.unsupported = true
            checkpoint.issues.insert(.unsupportedFormat)
            return Batch(checkpoint: checkpoint, pending: false, events: [])
        }
        let firstBlockOffset = UInt64(prefix[header].utf8.count)
        var reader = try AiderReplayParser.Reader(snapshotSize: file.size, resuming: checkpoint.aider)
        var events: [ReplayEvent] = []
        let sessionID = Self.sessionAlias(AiderReplayParser.filename, layout: .aider, grant: grant)
        try reader.read(maximumBytes: bytesPerFile, maximumBlocks: linesPerFile, checkCancellation: cancellation.check,
                        readAt: file.read(at:count:)) { block, range in
            guard range.lowerBound >= firstBlockOffset else { return }
            switch block {
            case .transcript(let raw):
                guard raw.contains(where: { $0 != 0x20 && $0 != 0x09 && $0 != 0x0D && $0 != 0x0A }) else { return }
                checkpoint.sessionID = sessionID
                checkpoint.sessionMetadata = ReplaySessionMetadata()
                let id = token([checkpoint.revision.uuidString, String(range.lowerBound)], scope: "aider-block", grant: grant)
                var event = ReplayEvent(id: id, kind: .transcriptBlock, source: .transcript,
                                        sequence: Int64(range.lowerBound), timestamp: nil, timestampPrecision: nil,
                                        toolFamily: nil, outcome: nil, turnID: nil, callID: nil, stepMetadata: nil)
                event.excerptLocator = .init(byteCount: raw.count,
                    proof: snapshotExcerptProof(raw, at: range.lowerBound, revision: checkpoint.revision, layout: .aider, grant: grant))
                events.append(event)
            case .malformed: checkpoint.issues.insert(.malformedRecords)
            case .oversized: checkpoint.issues.insert(.oversizedRecords)
            case .incomplete: checkpoint.issues.insert(.incompleteRecord)
            }
        }
        checkpoint.aider = reader.checkpoint
        if reader.isFinished && checkpoint.sessionID == nil && checkpoint.issues.isEmpty {
            checkpoint.issues.insert(.noRollouts)
        }
        guard try checkpoint.prefixProof == proof(of: file.size, in: file) else {
            throw CodexRolloutSource.AccessError.changed
        }
        return Batch(checkpoint: checkpoint, pending: !reader.isFinished, events: events)
    }

    private static func displayMetadata(for session: CodexSessionMetadata, record: CodexRolloutRecord,
                                        grant: Grant, existingLiveFile: Bool) -> ReplaySessionMetadata {
        let headerDate = session.createdAt?.date ?? record.writtenAt?.date
        let postConsent = !existingLiveFile && (headerDate.map { $0 >= grant.selectedAt } ?? false)
        guard grant.backfill || postConsent else { return ReplaySessionMetadata() }
        return session.displayMetadata ?? ReplaySessionMetadata()
    }

    private static func isPostConsent(_ record: CodexRolloutRecord, checkpoint: ReplayIndex.Checkpoint, grant: Grant) -> Bool {
        if let recorded = record.writtenAt?.date { return recorded >= grant.selectedAt }
        // A verified append to a previously baselined file is also evidence of new activity.
        return !checkpoint.requiresPostConsentTimestamp
    }

    private static func token(_ parts: [String], scope: String, grant: Grant) -> String {
        // Length prefixes preserve the boundaries between fields and the scope.
        let bytes = Data(([scope] + parts).flatMap { Array("\($0.utf8.count):".utf8) + Array($0.utf8) })
        let key = SymmetricKey(data: Data(grant.tokenKey.uuidString.utf8))
        return Data(HMAC<SHA256>.authenticationCode(for: bytes, using: key)).base64EncodedString()
    }

    static func entityToken(_ kind: ReplayStepEntity.Kind, identifier: String, grant: Grant) -> Substring {
        token(["entity", kind.rawValue, identifier], scope: "grant-entities", grant: grant).prefix(10)
    }

    private static func project(_ metadata: CodexEventMetadata, record: CodexRolloutRecord, sequence: Int64,
                                grant: Grant, sessionID: UUID, layout: ReplaySourceKind,
                                piTransition: ReplayPiBranchTransition?) -> ReplayEvent {
        func scopedToken(_ parts: [String]) -> String { token(parts, scope: sessionID.uuidString, grant: grant) }
        let kind = ReplayEventKind(rawValue: metadata.kind.rawValue) ?? .assistantMessage
        let turn = metadata.turnID.map { scopedToken(["turn", $0.rawValue]) }
        let call = metadata.callID.flatMap { call in
            if layout == .claudeCode || layout == .copilot { return scopedToken(["\(layout.rawValue)-tool-use", call.rawValue]) }
            return turn.map { scopedToken(["call", $0, metadata.toolFamily?.rawValue ?? "", call.rawValue]) }
        }
        let identity = metadata.itemID.map {
            ["item", metadata.source.rawValue, kind.rawValue, turn ?? "", $0.rawValue]
        } ?? ["line", String(sequence)]
        let time = metadata.occurredAt ?? record.writtenAt
        var step = metadata.step.metadata
        step.piBranchTransition = piTransition
        var entities = step.entities ?? []
        if let tool = step.builtInTool {
            entities.insert(.init(kind: .tool, label: tool.rawValue), at: 0)
        }
        for entity in metadata.step.privateEntities {
            let prefix: String
            switch entity.kind {
            case .tool: prefix = "Tool"
            case .mcpServer: prefix = "MCP"
            case .application: prefix = "App"
            case .domain: prefix = "Host"
            }
            let suffix = entityToken(entity.kind, identifier: entity.identifier, grant: grant)
            entities.append(.init(kind: entity.kind, label: "\(prefix) \(suffix)"))
        }
        if !entities.isEmpty { step.entities = entities }
        return ReplayEvent(id: scopedToken(identity), kind: kind,
                           source: ReplayEventSource(rawValue: metadata.source.rawValue) ?? .eventMessage,
                           sequence: sequence, timestamp: time?.date,
                           timestampPrecision: time.map {
                               .init(origin: metadata.occurredAt == nil ? .recorder : .event, fractionalDigits: $0.fractionalDigits)
                           },
                           toolFamily: metadata.toolFamily.flatMap { ReplayToolFamily(rawValue: $0.rawValue) },
                           outcome: metadata.reportedOutcome.flatMap { ReplayOutcome(rawValue: $0.rawValue) },
                           turnID: turn, callID: call, stepMetadata: step.ifPresent)
    }
}
