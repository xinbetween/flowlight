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
    }

    private let connection: SQLiteConnection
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

    /// The cursor, generation change and corresponding rows are committed together, including on retry.
    func commit(_ checkpoint: Checkpoint, fileID: String, replacing: Bool, replaceEvents: Bool = false,
                events: [ReplayEvent], firstAppendedSequence: Int64?, maximumEvents: Int,
                cancellation: TrafficReadCancellation) throws -> (checkpoint: Checkpoint, appended: Bool) {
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
            for event in events {
                try cancellation.check()
                try connection.run("INSERT OR IGNORE INTO replay_event VALUES (?, ?, ?, ?)",
                                   [key, .text(event.id), .int(event.sequence), .blob(try encoder.encode(event))])
                if connection.changes != 0 {
                    next.eventCount += 1
                    if let firstAppendedSequence, event.sequence >= firstAppendedSequence { appended = true }
                    if let time = event.timestamp {
                        next.first = next.first.map { min($0, time) } ?? time
                        next.last = next.last.map { max($0, time) } ?? time
                    }
                }
            }
            let excess = next.eventCount - maximumEvents
            if excess > 0 {
                try connection.run("""
                    DELETE FROM replay_event WHERE file_id = ? AND event_id IN (
                        SELECT event_id FROM replay_event WHERE file_id = ? ORDER BY sequence, event_id LIMIT ?
                    )
                    """, [key, key, .int(Int64(excess))])
                next.eventCount -= connection.changes
                next.discardedEventCount = (next.discardedEventCount ?? 0) + connection.changes
                next.issues.insert(.indexLimit)
            }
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

    private func hasRevision(_ revision: UUID, file: SQLValue, scope: UUID) throws -> Bool {
        let state = try connection.query("""
            SELECT state FROM replay_checkpoint
            WHERE file_id = ? AND EXISTS (SELECT 1 FROM replay_scope WHERE id = ?)
            """, [file, .text(scope.uuidString)], map: { $0.blob(0) }).first
        guard let state else { return false }
        struct Revision: Decodable { let revision: UUID }
        return try decoder.decode(Revision.self, from: state).revision == revision
    }

    func events(fileID: String, scope: UUID, revision: UUID, offset: Int, limit: Int,
                cancellation: TrafficReadCancellation) throws -> [ReplayEvent] {
        // Pin the checkpoint and rows to one SQLite snapshot, even across worker connections.
        try connection.readTransaction {
            let key = SQLValue.text(fileID)
            guard try hasRevision(revision, file: key, scope: scope) else { return [] }
            var result: [ReplayEvent] = []
            try connection.forEachRow("""
                SELECT metadata FROM replay_event WHERE file_id = ? ORDER BY sequence LIMIT ? OFFSET ?
                """, [key, .int(Int64(limit)), .int(Int64(offset))]) { row in
                try cancellation.check()
                result.append(try decoder.decode(ReplayEvent.self, from: row.blob(0)))
            }
            return result
        }
    }
}
