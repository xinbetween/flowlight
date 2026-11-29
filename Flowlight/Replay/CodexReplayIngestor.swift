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
        var isPendingUpdate = false
    }

    private static let maximumEntries = 8_192
    private static let maximumFiles = 128
    private static let maximumGeminiFiles = 8
    private static let maximumGeminiBytes: UInt64 = 16 * 1024 * 1024
    private static let maximumEventsPerFile = 2_000
    private static let maximumExportBytes: UInt64 = 256 * 1024 * 1024
    private static let filesPerPass = 6
    private static let bytesPerFile = 320 * 1024
    private static let linesPerFile = 512
    private let storageURL: URL
    private let adapter: ReplayRecordAdapter
    private var layout: ReplaySourceKind { adapter.layout }
    private var index: ReplayIndex?
    private var selectedScope: UUID?
    private var nextFile = 0
    private var visible: [UUID: VisibleSource] = [:]
    private var activeRevisions: Set<UUID> = []
    private var lastAppend: [UUID: ContinuousClock.Instant] = [:]

    init(storageURL: URL, layout: ReplaySourceKind = .codex) {
        self.storageURL = storageURL
        self.adapter = ReplayRecordAdapter(layout: layout)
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
                                            checkCancellation: cancellation.check)
        let index = try openIndex()
        if selectedScope != grant.id {
            resetObservations()
            nextFile = 0
            try index.selectScope(grant.id)
            selectedScope = grant.id
        }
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
                    // 0.19.1 advanced the cursor after reaching the first 2,000 events. Reindex
                    // truncated history once for approvals that already allow backfill. A live-only
                    // approval keeps its established boundary and starts rolling on the next append.
                    let needsRollingWindow = layout == .codex && grant.backfill && old.map {
                        $0.discardedEventCount == nil && $0.eventCount == Self.maximumEventsPerFile
                            && $0.issues.contains(.indexLimit)
                    } == true
                    if layout == .geminiCLI && !shouldRead {
                        guard let old, matchesGeminiMetadata(old, file: file) else {
                            return .current(nil, pending: true)
                        }
                        return .current(old, pending: old.offset < file.size && !old.unsupported && !old.issues.contains(.incompleteRecord))
                    }
                    let matches = needsRollingWindow ? false : try old.map { try matchesSnapshot($0, file: file, grant: grant) } ?? false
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
                                                  firstAppendedSequence: batch.firstAppendedSequence,
                                                  maximumEvents: Self.maximumEventsPerFile, cancellation: cancellation)
                    committed = result.checkpoint
                    if result.appended && !replacing { appendedRevisions.insert(result.checkpoint.revision) }
                    if old == nil { existingCount += 1 }
                    backlog = backlog || batch.pending
                }
                if let committed {
                    issues.formUnion(committed.issues)
                    if let sessionID = committed.sessionID {
                        if committed.issues.contains(.conflictingSource) { conflictingSessions.insert(sessionID) }
                        if !committed.unsupported && (layout != .geminiCLI || committed.offset == committed.snapshotSize) {
                            let isActive = layout.supportsLivePlayback
                                && (layout.usesLocatorIdentity || locator.components.first == "sessions")
                            candidates[sessionID, default: []].append(.init(locator: locator, checkpoint: committed,
                                                                           fileID: key, isActive: isActive))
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
                                   isPendingUpdate: best.isPendingUpdate))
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
              offset >= 0, offset < Self.maximumEventsPerFile, limit > 0 else { return [] }
        let source = try CodexRolloutSource(root: root, expectedIdentity: grant.identity, layout: layout,
                                            checkCancellation: cancellation.check)
        let index = try openIndex()
        return try source.withFile(visible.locator, checkCancellation: cancellation.check) { file in
            guard !visible.isPendingUpdate, try matchesVisibleSnapshot(visible.checkpoint, file: file, grant: grant) else {
                throw CodexRolloutSource.AccessError.changed
            }
            let events = try index.events(fileID: visible.fileID, scope: grant.id,
                                          revision: visible.checkpoint.revision, offset: offset,
                                          limit: min(limit, max(0, visible.checkpoint.eventCount - offset), Self.maximumEventsPerFile),
                                          cancellation: cancellation)
            try cancellation.check()
            return events
        }
    }

    func excerpts(root: URL, grant: Grant, sessionID: UUID, revision: UUID, eventIDs: [String],
                  cancellation grantCancellation: TrafficReadCancellation,
                  requestCancellation: TrafficReadCancellation? = nil) throws -> [String: [ReplayExcerptSection]] {
        func checkCancellation() throws {
            try requestCancellation?.check()
            try grantCancellation.check()
        }
        try checkCancellation()
        guard !grant.paused, !layout.requiresHistoricalApproval || grant.backfill,
              selectedScope == grant.id, let visible = visible[sessionID],
              visible.checkpoint.revision == revision else { return [:] }
        let source = try CodexRolloutSource(root: root, expectedIdentity: grant.identity, layout: layout,
                                            checkCancellation: checkCancellation)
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
            default: ReplayJSONLFramer.defaultMaximumLineBytes + 1
            }
            for id in eventIDs.prefix(2) {
                try checkCancellation()
                guard let event = try index.excerptEvent(fileID: visible.fileID, scope: grant.id,
                                                         revision: revision, eventID: id),
                      let locator = event.excerptLocator, event.sequence >= 0,
                      (1...maximumExcerptBytes).contains(locator.byteCount) else { continue }
                let start = UInt64(event.sequence)
                let end = start + UInt64(locator.byteCount)
                guard end <= visible.checkpoint.resumeOffset else { continue }
                var bytes = try file.read(at: start, count: locator.byteCount)
                guard bytes.count == locator.byteCount else { continue }
                // Prefix samples alone cannot detect a rewrite at an arbitrary event offset.
                if layout.usesExportFile {
                    guard event.source == .transcript,
                          locator.proof == Self.snapshotExcerptProof(bytes, at: start, revision: revision, layout: layout, grant: grant)
                    else { continue }
                    sections[id] = ReplayExportAdapter.sections(layout, from: bytes, expectedKind: event.kind) {
                        Self.sessionAlias($0, layout: layout, grant: grant) == sessionID
                    }
                    continue
                }
                guard bytes.last == 0x0A else { continue }
                if layout == .aider {
                    guard event.kind == .transcriptBlock, event.source == .transcript,
                          locator.proof == Self.snapshotExcerptProof(bytes, at: start, revision: revision, layout: layout, grant: grant)
                    else { continue }
                } else {
                    bytes.removeLast()
                    if bytes.last == 0x0D { bytes.removeLast() }
                    guard locator.proof == Self.excerptProof(bytes, grant: grant) else { continue }
                }
                sections[id] = adapter.sections(bytes, expectedNativeSessionID: layout.nativeSessionID(in: visible.locator.components),
                                                kind: event.kind)
            }
            try checkCancellation()
            return sections
        }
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
        if file.size == checkpoint.snapshotSize && file.modification != checkpoint.modification { return false }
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
                switch adapter.parse(data, expectedNativeSessionID: nativeSessionID) {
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
                                                        grant: grant, sessionID: sessionID, layout: adapter.layout)
                                switch projected.kind {
                                case .userMessage, .assistantMessage, .toolCall, .toolResult:
                                    projected.excerptLocator = .init(byteCount: Int(range.upperBound - range.lowerBound),
                                                                     proof: excerptProof(data, grant: grant))
                                case .turnStarted, .turnCompleted, .turnAborted, .transcriptBlock:
                                    break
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
            case .oversized: checkpoint.issues.insert(.oversizedRecords)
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
        for id in eventIDs.prefix(2) {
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
        struct Staged {
            let kind: ReplayEventKind
            let timestamp: Date
            let precision: ReplayTimestampPrecision
            let metadata: ReplayStepMetadata
            let sequence: Int64
            let excerpt: ReplayExcerptLocator
        }
        let revision = checkpoint.revision
        var staged: [Staged] = []
        var projectedCount = 0
        var first: Date?
        var last: Date?
        let nativeSessionID: String
        do {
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
                                     sequence: Int64(start), excerpt: .init(byteCount: frame.bytes.count,
                        proof: snapshotExcerptProof(frame.bytes, at: start, revision: revision, layout: layout, grant: grant)))
                    if staged.count < maximumEventsPerFile { staged.append(row) }
                    else { staged[projectedCount % maximumEventsPerFile] = row }
                    projectedCount += 1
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
        let sessionID = sessionAlias(nativeSessionID, layout: layout, grant: grant)
        checkpoint.sessionID = sessionID
        checkpoint.sessionMetadata = ReplaySessionMetadata()
        checkpoint.first = first
        checkpoint.last = last
        if projectedCount > staged.count {
            checkpoint.discardedEventCount = projectedCount - staged.count
            checkpoint.issues.insert(.indexLimit)
        } else if staged.isEmpty && checkpoint.issues.isEmpty {
            checkpoint.issues.insert(.noRollouts)
        }
        let eventScope = layout == .openCode ? "opencode-export-event" : "\(layout.rawValue)-export-event"
        let events = staged.map { row in
            let id = token([sessionID.uuidString, revision.uuidString, String(row.sequence)], scope: eventScope, grant: grant)
            return ReplayEvent(id: id, kind: row.kind, source: .transcript, sequence: row.sequence, timestamp: row.timestamp,
                               timestampPrecision: row.precision, toolFamily: nil, outcome: nil, turnID: nil, callID: nil,
                               stepMetadata: row.metadata, excerptLocator: row.excerpt)
        }
        return Batch(checkpoint: checkpoint, pending: false, events: events)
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
                                grant: Grant, sessionID: UUID, layout: ReplaySourceKind) -> ReplayEvent {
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
