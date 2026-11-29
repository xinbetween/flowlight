import Foundation

/// An app-private SQLite sidecar, separate from capture writes and traffic retention.
/// The replay worker owns its connection. Paths, transcript text, and wire IDs are omitted.
final class ReplayIndex {
    struct Checkpoint: Codable, Equatable {
        var revision = UUID()
        var offset: UInt64 = 0
        var snapshotSize: UInt64 = 0
        var modification: CodexRolloutSource.OpenFile.FileModification?
        var snapshotContentChange: CodexRolloutSource.OpenFile.FileModification?
        var prefixProof: Data?
        var discard: ReplayJSONLFramer.Discard?
        /// Historical Markdown has independent block boundaries and discard state.
        var aider: AiderReplayParser.Checkpoint?
        var gemini: GeminiReplayProjection.Checkpoint?
        var geminiGeneration: UUID?
        var geminiChange: CodexRolloutSource.OpenFile.FileModification?
        var piBranch: PiReplayParser.BranchState?
        var requiresPostConsentTimestamp = false
        var sessionID: UUID?
        /// A missing key denotes a legacy checkpoint. An empty value records that the
        /// header was already handled. Name index titles live only in memory.
        var sessionMetadata: ReplaySessionMetadata?
        var historyStartOrdinal: UInt64?
        var first: Date?
        var last: Date?
        var eventCount = 0
        /// Legacy checkpoints omit this value. The retained rows start at ordinal zero until the first eviction.
        var discardedEventCount: Int?
        var issues: Set<ReplayCoverageIssue> = []
        var unsupported = false

        var resumeOffset: UInt64 { aider?.offset ?? offset }

        var canPairCalls: Bool {
            !unsupported && piBranch == nil && resumeOffset == snapshotSize && (discardedEventCount ?? 0) == 0
                && !issues.contains(.indexLimit) && !issues.contains(.incompleteRecord)
        }
    }

    static let maximumCallPairKeys = 3 * ReplayTimelinePaging.pageSize

    private let connection: SQLiteConnection
    private var callIndexReady = false
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    init(url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        connection = try SQLiteConnection(path: url.path)
        try connection.execute("PRAGMA foreign_keys=ON; PRAGMA secure_delete=ON; PRAGMA busy_timeout=250")
        try connection.execute("""
            CREATE TABLE IF NOT EXISTS replay_scope (id TEXT PRIMARY KEY);
            CREATE TABLE IF NOT EXISTS replay_checkpoint (
                file_id TEXT PRIMARY KEY,
                state BLOB NOT NULL
            );
            CREATE TABLE IF NOT EXISTS replay_event (
                file_id TEXT NOT NULL REFERENCES replay_checkpoint ON DELETE CASCADE,
                event_id TEXT NOT NULL,
                sequence INTEGER NOT NULL,
                metadata BLOB NOT NULL,
                PRIMARY KEY (file_id, event_id)
            );
            CREATE INDEX IF NOT EXISTS replay_event_order ON replay_event (file_id, sequence);
            """)
    }

    func selectScope(_ scope: UUID) throws {
        let oldScope = try connection.query("SELECT id FROM replay_scope LIMIT 1", map: { $0.text(0) }).first
        guard oldScope != scope.uuidString else { return }
        try connection.transaction {
            try connection.run("DELETE FROM replay_checkpoint")
            try connection.run("DELETE FROM replay_scope")
            try connection.run("INSERT INTO replay_scope VALUES (?)", [.text(scope.uuidString)])
        }
        try truncateJournal()
    }

    func clear() throws {
        try connection.transaction {
            try connection.run("DELETE FROM replay_checkpoint")
            try connection.run("DELETE FROM replay_scope")
        }
        try truncateJournal()
    }

    private func truncateJournal() throws {
        try connection.execute("PRAGMA wal_checkpoint(TRUNCATE)")
    }

    func checkpoints() throws -> [String: Checkpoint] {
        var result: [String: Checkpoint] = [:]
        try connection.forEachRow("SELECT file_id, state FROM replay_checkpoint") { row in
            result[row.text(0)] = try decoder.decode(Checkpoint.self, from: row.blob(1))
        }
        return result
    }

    func remove(_ fileIDs: [String]) throws {
        guard !fileIDs.isEmpty else { return }
        try connection.transaction {
            for fileID in fileIDs { try connection.run("DELETE FROM replay_checkpoint WHERE file_id = ?", [.text(fileID)]) }
        }
    }

    private static func isOpaqueCallID(_ id: String) -> Bool {
        // JSONL adapters persist a canonical base64 HMAC. Gemini uses two grant-scoped
        // UUID aliases and an occurrence number within the projected message.
        if id.utf8.count == 44 {
            guard let bytes = Data(base64Encoded: id), bytes.count == 32 else { return false }
            return bytes.base64EncodedString() == id
        }
        guard id.utf8.count <= 105, id.hasPrefix("gemini:tool:") else { return false }
        let fields = id.split(separator: ":", omittingEmptySubsequences: false)
        func isGrantAlias(_ field: Substring) -> Bool {
            guard let alias = UUID(uuidString: String(field)), alias.uuidString == String(field) else { return false }
            return alias.uuid.6 & 0xf0 == 0x80 && alias.uuid.8 & 0xc0 == 0x80
        }
        guard fields.count == 5, isGrantAlias(fields[2]), isGrantAlias(fields[3]),
              let occurrence = Int(fields[4]), occurrence >= 0 else { return false }
        return String(occurrence) == String(fields[4])
    }

    private func insertCallID(_ callID: String?, file: SQLValue, eventID: String, position: Int) throws {
        guard let callID, Self.isOpaqueCallID(callID) else { return }
        try connection.run("INSERT INTO replay_call_position VALUES (?, ?, ?, ?)",
                           [file, .text(eventID), .text(callID), .int(Int64(position))])
    }

    func prepareCallIndex(checkCancellation: () throws -> Void) throws {
        guard !callIndexReady else { return }
        func exists() throws -> Bool {
            try !connection.query("SELECT 1 FROM sqlite_master WHERE name = 'replay_call_position' AND type = 'table'",
                                  map: { $0.int(0) }).isEmpty
        }
        if try !exists() {
            try connection.transaction {
                // Another worker may have upgraded this sidecar while we acquired the lock.
                guard try !exists() else { return }
                try connection.execute("""
                    CREATE TABLE replay_call_position (
                        file_id TEXT NOT NULL,
                        event_id TEXT NOT NULL,
                        call_id TEXT NOT NULL,
                        position INTEGER NOT NULL,
                        PRIMARY KEY (file_id, event_id),
                        FOREIGN KEY (file_id, event_id) REFERENCES replay_event (file_id, event_id) ON DELETE CASCADE
                    );
                    CREATE INDEX replay_call_lookup ON replay_call_position (file_id, call_id, position);
                    """)
                // Existing derived BLOBs already contain the scoped tokens. Stream them in
                // timeline order without reopening source files or moving live-only cursors.
                struct CallIdentity: Decodable { let callID: String? }
                var previousFile: String?
                var position = 0
                try connection.forEachRow("""
                    SELECT file_id, event_id, metadata FROM replay_event ORDER BY file_id, sequence, event_id
                    """) { row in
                    try checkCancellation()
                    let file = row.text(0)
                    if file != previousFile {
                        previousFile = file
                        position = 0
                    }
                    let identity = try decoder.decode(CallIdentity.self, from: row.blob(2))
                    try insertCallID(identity.callID, file: .text(file), eventID: row.text(1), position: position)
                    position += 1
                }
                try checkCancellation()
            }
        }
        callIndexReady = true
    }

    typealias EventStream = (_ visit: (ReplayEvent) throws -> Void) throws -> Void

    /// The cursor, generation change and corresponding rows are committed together, including on retry.
    func commit(_ checkpoint: Checkpoint, fileID: String, replacing: Bool, replaceEvents: Bool = false,
                events: [ReplayEvent], streamedEvents: EventStream? = nil, firstAppendedSequence: Int64?,
                cancellation: TrafficReadCancellation) throws -> (checkpoint: Checkpoint, appended: Bool) {
        try prepareCallIndex(checkCancellation: cancellation.check)
        var next = checkpoint
        var appended = false
        let key = SQLValue.text(fileID)
        try connection.transaction {
            try cancellation.check()
            if replacing { try connection.run("DELETE FROM replay_checkpoint WHERE file_id = ?", [key]) }
            try connection.run("INSERT OR IGNORE INTO replay_checkpoint VALUES (?, X'')", [key])
            if replaceEvents {
                try connection.run("DELETE FROM replay_event WHERE file_id = ?", [key])
                next.eventCount = 0
            }
            func insert(_ event: ReplayEvent) throws {
                try cancellation.check()
                try connection.run("INSERT OR IGNORE INTO replay_event VALUES (?, ?, ?, ?)",
                                   [key, .text(event.id), .int(event.sequence), .blob(try encoder.encode(event))])
                if connection.changes != 0 {
                    // Readers stream newly projected rows in source order. A reorder replaces all rows.
                    try insertCallID(event.callID, file: key, eventID: event.id, position: next.eventCount)
                    next.eventCount += 1
                    if let firstAppendedSequence, event.sequence >= firstAppendedSequence { appended = true }
                    if let time = event.timestamp {
                        next.first = next.first.map { min($0, time) } ?? time
                        next.last = next.last.map { max($0, time) } ?? time
                    }
                }
            }
            for event in events { try insert(event) }
            try streamedEvents?(insert)
            try connection.run("UPDATE replay_checkpoint SET state = ? WHERE file_id = ?",
                               [.blob(try encoder.encode(next)), key])
            try cancellation.check()
        }
        return (next, appended)
    }

    func excerptEvent(fileID: String, scope: UUID, revision: UUID, eventID: String) throws -> ReplayEvent? {
        try connection.readTransaction {
            let key = SQLValue.text(fileID)
            guard try hasRevision(revision, file: key, scope: scope) else { return nil }
            let data = try connection.query("""
                SELECT metadata FROM replay_event WHERE file_id = ? AND event_id = ?
                """, [key, .text(eventID)], map: { $0.blob(0) }).first
            return try data.map { try decoder.decode(ReplayEvent.self, from: $0) }
        }
    }

    private func checkpointState(file: SQLValue, scope: UUID) throws -> Data? {
        try connection.query("""
            SELECT state FROM replay_checkpoint
            WHERE file_id = ? AND EXISTS (SELECT 1 FROM replay_scope WHERE id = ?)
            """, [file, .text(scope.uuidString)], map: { $0.blob(0) }).first
    }

    private func hasRevision(_ revision: UUID, file: SQLValue, scope: UUID) throws -> Bool {
        guard let state = try checkpointState(file: file, scope: scope) else { return false }
        struct Revision: Decodable { let revision: UUID }
        return try decoder.decode(Revision.self, from: state).revision == revision
    }

    func callPairs(fileID: String, scope: UUID, revision: UUID, expectedEventCount: Int, callIDs: [String],
                   checkCancellation: () throws -> Void) throws -> [String: ReplayIndexedCallPair] {
        try checkCancellation()
        let keys = Set(callIDs.prefix(Self.maximumCallPairKeys).filter(Self.isOpaqueCallID))
        guard callIndexReady, !keys.isEmpty else { return [:] }
        return try connection.readTransaction {
            struct Snapshot: Decodable {
                let revision: UUID
                let offset: UInt64
                let snapshotSize: UInt64
                let eventCount: Int
                let discardedEventCount: Int?
                let issues: Set<ReplayCoverageIssue>
                let unsupported: Bool
            }
            let file = SQLValue.text(fileID)
            guard let state = try checkpointState(file: file, scope: scope) else { return [:] }
            let snapshot = try decoder.decode(Snapshot.self, from: state)
            guard snapshot.revision == revision, snapshot.eventCount == expectedEventCount,
                  snapshot.offset == snapshot.snapshotSize, !snapshot.unsupported,
                  (snapshot.discardedEventCount ?? 0) == 0, !snapshot.issues.contains(.indexLimit),
                  !snapshot.issues.contains(.incompleteRecord) else { return [:] }

            var pairs: [String: ReplayIndexedCallPair] = [:]
            for key in keys {
                try checkCancellation()
                // The third row rejects ambiguity even if its endpoint is outside the loaded pages.
                let rows = try connection.query("""
                    SELECT p.position, p.event_id, e.sequence, e.metadata FROM replay_call_position p
                    JOIN replay_event e ON e.file_id = p.file_id AND e.event_id = p.event_id
                    WHERE p.file_id = ? AND p.call_id = ? ORDER BY p.position LIMIT 3
                    """, [file, .text(key)]) { row in
                        (position: Int(row.int(0)), id: row.text(1), sequence: row.int(2), metadata: row.blob(3))
                    }
                guard rows.count == 2, rows[0].position >= 0, rows[0].position < rows[1].position,
                      rows[1].position < expectedEventCount, rows[0].sequence < rows[1].sequence else { continue }
                let call = try decoder.decode(ReplayEvent.self, from: rows[0].metadata)
                let result = try decoder.decode(ReplayEvent.self, from: rows[1].metadata)
                guard call.id == rows[0].id, result.id == rows[1].id,
                      call.sequence == rows[0].sequence, result.sequence == rows[1].sequence,
                      call.callID == key, result.callID == key,
                      call.kind == .toolCall, result.kind == .toolResult else { continue }
                pairs[key] = .init(call: call, result: result, callPosition: rows[0].position, resultPosition: rows[1].position)
            }
            try checkCancellation()
            return pairs
        }
    }

    func eventOffset(fileID: String, scope: UUID, revision: UUID, eventID: String,
                     cancellation: TrafficReadCancellation) throws -> Int? {
        try connection.readTransaction {
            let key = SQLValue.text(fileID)
            guard try hasRevision(revision, file: key, scope: scope) else { return nil }
            try cancellation.check()
            let offset = try connection.query("""
                SELECT (SELECT count(*) FROM replay_event
                        WHERE file_id = selected.file_id AND (sequence, event_id) < (selected.sequence, selected.event_id))
                FROM replay_event selected WHERE file_id = ? AND event_id = ?
                """, [key, .text(eventID)], map: { Int($0.int(0)) }).first
            try cancellation.check()
            return offset
        }
    }

    func events(fileID: String, scope: UUID, revision: UUID, offset: Int, limit: Int,
                cancellation: TrafficReadCancellation) throws -> [ReplayEvent] {
        // Pin the checkpoint and rows to one SQLite snapshot, even across worker connections.
        try connection.readTransaction {
            let key = SQLValue.text(fileID)
            guard try hasRevision(revision, file: key, scope: scope) else { return [] }
            var result: [ReplayEvent] = []
            try connection.forEachRow("""
                SELECT metadata FROM replay_event WHERE file_id = ? ORDER BY sequence, event_id LIMIT ? OFFSET ?
                """, [key, .int(Int64(limit)), .int(Int64(offset))]) { row in
                try cancellation.check()
                result.append(try decoder.decode(ReplayEvent.self, from: row.blob(0)))
            }
            return result
        }
    }
}
