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
        var isActive: Bool { locator.components.first == "sessions" }
    }

    private static let maximumEntries = 8_192
    private static let maximumFiles = 128
    private static let maximumEventsPerFile = 2_000
    private static let filesPerPass = 6
    private static let bytesPerFile = 320 * 1024
    private static let linesPerFile = 512
    private let storageURL: URL
    private var index: ReplayIndex?
    private var selectedScope: UUID?
    private var nextFile = 0
    private var visible: [UUID: VisibleSource] = [:]
    private var activeRevisions: Set<UUID> = []
    private var lastAppend: [UUID: ContinuousClock.Instant] = [:]

    init(storageURL: URL) { self.storageURL = storageURL }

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
        let source = try CodexRolloutSource(root: root, expectedIdentity: grant.identity)
        let index = try openIndex()
        if selectedScope != grant.id {
            resetObservations()
            nextFile = 0
            try index.selectScope(grant.id)
            selectedScope = grant.id
        }
        let inventory = try source.discover(maximumEntries: Self.maximumEntries, maximumFiles: Self.maximumFiles,
                                            cancellation: cancellation)
        let locations = inventory.files
        var issues = inventory.issues
        if !inventory.foundStore { issues.insert(.missingStore) }
        if inventory.foundStore && locations.isEmpty { issues.insert(.noRollouts) }
        if !grant.backfill { issues.insert(.liveOnly) }

        var checkpoints = try index.checkpoints()
        let keys = Set(locations.map { $0.identity.key })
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
            let key = locator.identity.key
            let old = checkpoints[key]
            let shouldRead = step < budget
            guard old != nil || shouldRead else { backlog = true; continue }
            do {
                let result = try source.withFile(locator) { file -> ReadResult in
                    let matches = try old.map { try Self.matches($0, file: file) } ?? false
                    if let old, matches {
                        let unchanged = file.size == old.snapshotSize && file.modification == old.modification
                        let pending = old.offset < file.size && !old.issues.contains(.incompleteRecord) && !old.unsupported
                        let needsHeaderMetadata = old.sessionID != nil && old.sessionMetadata == nil && !old.unsupported
                        if unchanged && !pending && !needsHeaderMetadata { return .current(old, pending: false) }
                        if !shouldRead { return .current(old, pending: true) }
                    } else if !shouldRead {
                        return .current(nil, pending: true)
                    }
                    // Keep storage capped even when an incomplete inventory changes across passes.
                    if old == nil && existingCount >= Self.maximumFiles {
                        issues.insert(.indexLimit)
                        return .current(nil, pending: false)
                    }
                    let batch = try Self.read(file, starting: matches ? old : nil, locator: locator,
                                              grant: grant, cancellation: cancellation)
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
                                                  events: batch.events, firstAppendedSequence: batch.firstAppendedSequence,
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
                        if !committed.unsupported {
                            candidates[sessionID, default: []].append(.init(locator: locator, checkpoint: committed))
                        }
                    }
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
                } else if let last = lastAppend[revision], now - last < .seconds(30) {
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
                                   isLive: nextLastAppend[revision] != nil, sourceID: grant.id))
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
    }

    private enum ReadResult {
        case current(ReplayIndex.Checkpoint?, pending: Bool)
        case batch(Batch, replacing: Bool)
    }

    func events(root: URL, grant: Grant, sessionID: UUID, offset: Int, limit: Int,
                expectedSourceRevision: UUID? = nil, cancellation: TrafficReadCancellation) throws -> [ReplayEvent] {
        try cancellation.check()
        guard !grant.paused, selectedScope == grant.id, let visible = visible[sessionID],
              expectedSourceRevision == nil || visible.checkpoint.revision == expectedSourceRevision,
              offset >= 0, offset < Self.maximumEventsPerFile, limit > 0 else { return [] }
        let source = try CodexRolloutSource(root: root, expectedIdentity: grant.identity)
        let index = try openIndex()
        return try source.withFile(visible.locator) { file in
            guard try Self.matches(visible.checkpoint, file: file) else { throw CodexRolloutSource.AccessError.changed }
            let events = try index.events(fileID: visible.locator.identity.key, scope: grant.id,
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
        guard !grant.paused, selectedScope == grant.id, let visible = visible[sessionID],
              visible.checkpoint.revision == revision else { return [:] }
        let source = try CodexRolloutSource(root: root, expectedIdentity: grant.identity, checkCancellation: checkCancellation)
        let index = try openIndex()
        return try source.withFile(visible.locator, checkCancellation: checkCancellation) { file in
            guard try Self.matches(visible.checkpoint, file: file) else { throw CodexRolloutSource.AccessError.changed }
            var sections: [String: [ReplayExcerptSection]] = [:]
            for id in eventIDs.prefix(2) {
                try checkCancellation()
                guard let event = try index.excerptEvent(fileID: visible.locator.identity.key, scope: grant.id,
                                                         revision: revision, eventID: id),
                      let locator = event.excerptLocator, event.sequence >= 0,
                      (1...ReplayJSONLFramer.defaultMaximumLineBytes + 1).contains(locator.byteCount) else { continue }
                let start = UInt64(event.sequence)
                let end = start + UInt64(locator.byteCount)
                guard end <= visible.checkpoint.offset else { continue }
                var bytes = try file.read(at: start, count: locator.byteCount)
                guard bytes.count == locator.byteCount, bytes.last == 0x0A else { continue }
                bytes.removeLast()
                if bytes.last == 0x0D { bytes.removeLast() }
                // Prefix samples alone cannot detect a rewrite at an arbitrary event offset.
                guard locator.proof == Self.excerptProof(bytes, grant: grant) else { continue }
                sections[id] = CodexReplayExcerpt.sections(from: bytes)
            }
            try checkCancellation()
            return sections
        }
    }

    private static func excerptProof(_ bytes: Data, grant: Grant) -> Data {
        let key = SymmetricKey(data: Data("replay-excerpt:\(grant.tokenKey.uuidString)".utf8))
        return Data(HMAC<SHA256>.authenticationCode(for: bytes, using: key))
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

    private static func matches(_ checkpoint: ReplayIndex.Checkpoint, file: CodexRolloutSource.OpenFile) throws -> Bool {
        guard file.size >= checkpoint.snapshotSize, file.size >= checkpoint.offset else { return false }
        if file.size == checkpoint.snapshotSize && file.modification != checkpoint.modification { return false }
        return try checkpoint.prefixProof == proof(of: min(checkpoint.snapshotSize, checkpoint.offset), in: file)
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
                             locator: CodexRolloutSource.Locator, grant: Grant,
                             cancellation: TrafficReadCancellation) throws -> Batch {
        var checkpoint = old ?? ReplayIndex.Checkpoint()
        checkpoint.snapshotSize = file.size
        checkpoint.modification = file.modification
        checkpoint.issues.remove(.incompleteRecord)
        // A live-only grant reads only the first record for verified identity and takes an EOF baseline
        // for older files, skipping any record that had already started at that boundary.
        let existingLiveFile = !grant.backfill && !(locator.identity.birthDate.map { $0 > grant.selectedAt } ?? false)
        if checkpoint.sessionID == nil && !checkpoint.unsupported {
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
        guard let sessionID = checkpoint.sessionID, !checkpoint.unsupported else {
            checkpoint.prefixProof = try proof(of: min(file.size, checkpoint.offset), in: file)
            return Batch(checkpoint: checkpoint, pending: false, events: [])
        }
        if checkpoint.sessionMetadata == nil {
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

        var framer = ReplayJSONLFramer(offset: checkpoint.offset, discard: checkpoint.discard)
        var events: [ReplayEvent] = []
        var firstAppendedSequence: Int64?
        var lines = 0
        let end = min(file.size, checkpoint.offset + UInt64(bytesPerFile))
        while framer.offset < end && lines < linesPerFile {
            try cancellation.check()
            let bytes = try file.read(at: framer.offset, count: Int(min(16_384, end - framer.offset)))
            framer.consume(bytes) { line, range in
                lines += 1
                switch line {
                case .record(let data):
                    switch CodexRolloutParser.parse(data) {
                    case .record(let record):
                        switch record.content {
                        case .session(let metadata):
                            if metadata.threadID != sessionID {
                                checkpoint.issues.formUnion([.conflictingSource, .unsupportedFormat])
                                checkpoint.unsupported = true
                                checkpoint.eventCount = 0
                                events.removeAll()
                            }
                        case .event(let event):
                            if let thread = event.threadID, thread != sessionID {
                                checkpoint.issues.insert(.conflictingSource)
                            } else if !grant.backfill && !isPostConsent(record, checkpoint: checkpoint, grant: grant) {
                                break
                            } else if checkpoint.historyStartOrdinal != nil && record.ordinal == nil {
                                checkpoint.issues.insert(.unknownRecords)
                            } else if checkpoint.historyStartOrdinal.map({ (record.ordinal ?? 0) >= $0 }) ?? true {
                                let sequence = Int64(range.lowerBound)
                                // A partial line can begin at or before the prior EOF. It becomes a new
                                // event only when this batch reads a terminator beyond that boundary.
                                if firstAppendedSequence == nil, let old, range.upperBound > old.snapshotSize {
                                    firstAppendedSequence = sequence
                                }
                                var projected = project(event, record: record, sequence: sequence,
                                                        grant: grant, sessionID: sessionID)
                                switch projected.kind {
                                case .userMessage, .assistantMessage, .toolCall, .toolResult:
                                    projected.excerptLocator = .init(byteCount: Int(range.upperBound - range.lowerBound),
                                                                     proof: excerptProof(data, grant: grant))
                                case .turnStarted, .turnCompleted, .turnAborted:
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
                case .oversized: checkpoint.issues.insert(.oversizedRecords)
                case .skippedPrefix: break
                }
                return lines < linesPerFile && !cancellation.isCancelled && !checkpoint.unsupported
            }
            if checkpoint.unsupported { break }
        }
        try cancellation.check()
        checkpoint.discard = framer.discard
        if framer.discard == .oversized { checkpoint.issues.insert(.oversizedRecords) }
        checkpoint.offset = framer.discard == nil ? framer.completedOffset : framer.offset
        if framer.offset == file.size && (framer.offset != framer.completedOffset || framer.discard != nil) {
            checkpoint.issues.insert(.incompleteRecord)
        }
        checkpoint.prefixProof = try proof(of: checkpoint.offset, in: file)
        return Batch(checkpoint: checkpoint, pending: !checkpoint.unsupported && framer.offset < file.size,
                     events: events, firstAppendedSequence: firstAppendedSequence)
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
                                grant: Grant, sessionID: UUID) -> ReplayEvent {
        func scopedToken(_ parts: [String]) -> String { token(parts, scope: sessionID.uuidString, grant: grant) }
        let kind = ReplayEventKind(rawValue: metadata.kind.rawValue) ?? .assistantMessage
        let turn = metadata.turnID.map { scopedToken(["turn", $0.rawValue]) }
        let call = metadata.callID.flatMap { call in
            turn.map { scopedToken(["call", $0, metadata.toolFamily?.rawValue ?? "", call.rawValue]) }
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
