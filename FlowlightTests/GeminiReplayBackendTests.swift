import Foundation
import XCTest
@testable import Flowlight

final class GeminiReplayBackendTests: XCTestCase {
    private typealias Projection = GeminiReplayProjection
    private typealias Keys = GeminiReplayFixtureKeys
    private let session = "a95e1d32-4713-443e-818d-bf7bf7bcc141"
    private let components = ["demo-project-2", "chats", "session-2026-01-01T00-00-a95e1d32.jsonl"]

    private func header(_ id: String? = nil, kind: String = "main") -> String {
        #"{"sessionId":"\#(id ?? session)","projectHash":"fixture-project","kind":"\#(kind)"}"#
    }

    private func message(_ id: String, _ text: String = "fixture prompt") -> String {
        #"{"id":"\#(id)","type":"user","timestamp":"2026-01-01T00:00:00.000Z","content":"\#(text)"}"#
    }

    private func bind(_ line: String, location: GeminiReplayLocation) throws -> UUID {
        let data = Data(line.utf8)
        return try location.sessionAlias(in: data, range: 0..<UInt64(data.count + 1), alias: Keys.alias)
    }

    private func poll(_ reader: inout Projection.Reader, _ bytes: Data, generation: UUID,
                      maximumLines: Int = 32) throws -> Projection.Batch {
        try reader.readBatch(snapshotSize: UInt64(bytes.count), maximumBytes: 512 * 1024, maximumLines: maximumLines,
                             cancellation: .init(), readAt: { offset, count in
            Data(bytes[Int(offset)..<(Int(offset) + count)])
        }, alias: Keys.alias, proofAt: { offset, line in
            self.proof(generation: generation, offset: offset, line: line)
        })
    }

    private func proof(generation: UUID, offset: UInt64, line: Data) -> Data {
        Keys.proof(Data("\(generation.uuidString):\(offset):".utf8) + line)
    }

    private func reveal(_ id: String, reader: Projection.Reader, bytes: Data, generation: UUID) -> [String] {
        guard let range = reader.excerpt(for: id)?.range else { return [] }
        let line = Data(bytes[Int(range.lowerBound)..<Int(range.upperBound)])
        return reader.sections(for: id, exactLine: line, alias: Keys.alias, proofAt: { offset, line in
            self.proof(generation: generation, offset: offset, line: line)
        }).map(\.text)
    }

    func testStrictCanonicalDiscoveryAndFullHeaderBinding() throws {
        XCTAssertEqual(GeminiReplayLocation.defaultRootPath, ".gemini/tmp")
        XCTAssertEqual(GeminiReplayLocation.seatbeltRootPath, ".cache/.gemini/tmp")
        XCTAssertTrue(GeminiReplayLocation.allowsDirectory(["demo-project-2"]))
        XCTAssertTrue(GeminiReplayLocation.allowsDirectory([String(repeating: "c", count: 64), "chats"]))
        XCTAssertFalse(GeminiReplayLocation.allowsDirectory(["demo-project-2", "chats", session]))
        let location = try XCTUnwrap(GeminiReplayLocation(components: components))
        XCTAssertNotNil(GeminiReplayLocation(components: [components[0], "chats", "session-2026-01-01T00-00-2-A95E1D32.jsonl"]))
        for path in [["..", "chats", components[2]], ["demo/other", "chats", components[2]],
                     [components[0], "not-chats", components[2]], [components[0], "chats", session, "\(session).jsonl"],
                     [components[0], "chats", "session-2026-01-01T00-00-a95e1d32.json"],
                     [components[0], "chats", "session-2026-02-31T00-00-a95e1d32.jsonl"],
                     [components[0], "chats", "session-2026-01-01T00-00-0-a95e1d32.jsonl"],
                     [components[0], "chats", "session-2026-01-01T00-00-a95e1d3.jsonl"]] {
            XCTAssertNil(GeminiReplayLocation(components: path), path.joined(separator: "/"))
        }
        XCTAssertEqual(try bind(header(session.uppercased()), location: location), Keys.alias(.session, session))
        XCTAssertThrowsError(try bind(header("ffffffff-4713-443e-818d-bf7bf7bcc141"), location: location)) {
            XCTAssertEqual($0 as? GeminiReplayParser.Failure, .conflictingSession)
        }
        XCTAssertThrowsError(try bind(header("a95e1d32"), location: location)) {
            XCTAssertEqual($0 as? GeminiReplayParser.Failure, .malformed)
        }
        XCTAssertThrowsError(try bind(header(kind: "subagent"), location: location)) {
            XCTAssertEqual($0 as? GeminiReplayParser.Failure, .unsupported)
        }
        // A colliding filename prefix does not make two full session IDs interchangeable.
        let generation = UUID()
        var reader = try Projection.Reader(historicalApproval: true, location: location)
        let commit = try poll(&reader, Data((header() + "\n").utf8), generation: generation).commit
        let collision = try bind(header("a95e1d32-ffff-443e-818d-bf7bf7bcc141"), location: location)
        XCTAssertThrowsError(try Projection.Reader(historicalApproval: true, resuming: commit.checkpoint,
                                                    expectedSessionID: collision, location: location)) {
            XCTAssertEqual($0 as? GeminiReplayParser.Failure, .conflictingSession)
        }
    }

    func testPollRestartAppendRewindAndRejectStaleProofs() throws {
        let location = try XCTUnwrap(GeminiReplayLocation(components: components))
        let alias = try bind(header(), location: location)
        let generation = UUID()
        let firstRevision = UUID()
        var revision = firstRevision
        let pending = "\(header())\n\(message("first", "first text"))\r\n\(message("second", "second text"))"
        var bytes = Data(pending.utf8)
        var reader = try Projection.Reader(historicalApproval: true, expectedSessionID: alias, location: location)
        let initial = try poll(&reader, bytes, generation: generation)
        XCTAssertTrue(initial.hasPartialTail)
        let old = try XCTUnwrap(initial.commit.replacement?.rows.first)
        XCTAssertEqual(initial.commit.replacement?.rows.count, 1)
        XCTAssertEqual(reveal(old.event.id, reader: reader, bytes: bytes, generation: generation), ["first text"])
        let checkpoint = try JSONDecoder().decode(Projection.Checkpoint.self, from: JSONEncoder().encode(initial.commit.checkpoint))
        reader = try Projection.Reader(historicalApproval: true, resuming: checkpoint, expectedSessionID: alias, location: location)
        bytes.append(0x0A)
        let appended = try poll(&reader, bytes, generation: generation)
        XCTAssertTrue(appended.commit.isPureAppend)
        XCTAssertFalse(appended.commit.requiresNewRevision)
        XCTAssertEqual(appended.commit.replacement?.rows.first, old)
        let second = try XCTUnwrap(appended.commit.replacement?.rows.last)
        XCTAssertEqual(reveal(second.event.id, reader: reader, bytes: bytes, generation: generation), ["second text"])
        reader = try Projection.Reader(historicalApproval: true, resuming: appended.commit.checkpoint, expectedSessionID: alias, location: location)
        bytes.append(contentsOf: (#"{"$rewindTo":"second"}"# + "\n" + message("third", "third text") + "\n").utf8)
        let rewritten = try poll(&reader, bytes, generation: generation)
        XCTAssertTrue(rewritten.commit.requiresNewRevision)
        XCTAssertFalse(rewritten.commit.isPureAppend)
        if rewritten.commit.requiresNewRevision { revision = UUID() }
        XCTAssertNotEqual(revision, firstRevision)
        XCTAssertEqual(rewritten.commit.replacement?.rows.first, old)
        XCTAssertTrue(reveal(second.event.id, reader: reader, bytes: bytes, generation: generation).isEmpty)
        XCTAssertEqual(reveal(old.event.id, reader: reader, bytes: bytes, generation: generation), ["first text"])
        XCTAssertTrue(reveal(old.event.id, reader: reader, bytes: bytes, generation: UUID()).isEmpty)
        var changed = bytes
        let range = try XCTUnwrap(old.excerpt?.range)
        changed[Int(range.upperBound) - 2] = 0x20  // Replace the CR without changing the line length.
        XCTAssertTrue(reveal(old.event.id, reader: reader, bytes: changed, generation: generation).isEmpty)
    }

    func testIngestorRestoresAllHistoryFromLegacyRollingIndex() throws {
        let manager = FileManager.default
        let fixture = manager.temporaryDirectory.appendingPathComponent("gemini-full-history-\(UUID())", isDirectory: true)
        defer { try? manager.removeItem(at: fixture) }
        let root = fixture.appendingPathComponent(GeminiReplayLocation.defaultRootPath, isDirectory: true)
        let chats = root.appendingPathComponent("\(components[0])/chats", isDirectory: true)
        try manager.createDirectory(at: chats, withIntermediateDirectories: true)
        let transcript = chats.appendingPathComponent(components[2])
        let database = fixture.appendingPathComponent("replay.sqlite")
        let count = 2_005
        let lines = [header()] + (0..<count).map { message("native-\($0)", "Fixture \($0)") }
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: transcript)
        let identity = try CodexRolloutSource(root: root, layout: .geminiCLI).identity
        let grant = CodexReplayIngestor.Grant(id: UUID(), tokenKey: UUID(), identity: identity,
                                             bookmark: nil, selectedAt: .now, backfill: true, paused: false)
        let cancellation = TrafficReadCancellation()
        func scanFull(_ ingestor: CodexReplayIngestor) throws -> ReplaySessionSummary {
            for _ in 0..<32 {
                let scan = try ingestor.scan(root: root, grant: grant, cancellation: cancellation)
                if let session = scan.sessions.first { return session }
            }
            return try XCTUnwrap(nil as ReplaySessionSummary?, "Snapshot never finished indexing")
        }
        let initial = try scanFull(CodexReplayIngestor(storageURL: database, layout: .geminiCLI))
        XCTAssertEqual(initial.eventCount, count)
        let index = try ReplayIndex(url: database)
        let (fileID, stored) = try XCTUnwrap(index.checkpoints().first)
        let removed = count - 2_000
        let legacyRows = try index.events(fileID: fileID, scope: grant.id, revision: stored.revision,
                                          offset: removed, limit: 2_000, cancellation: cancellation)
        var legacy = stored
        legacy.discardedEventCount = removed
        legacy.issues.insert(.indexLimit)
        _ = try index.commit(legacy, fileID: fileID, replacing: false, replaceEvents: true, events: legacyRows,
                             firstAppendedSequence: nil, cancellation: cancellation)

        let reopened = CodexReplayIngestor(storageURL: database, layout: .geminiCLI)
        let restored = try scanFull(reopened)
        XCTAssertEqual(restored.eventCount, count)
        XCTAssertEqual(restored.eventWindowStart, 0)
        XCTAssertNotEqual(restored.sourceRevision, initial.sourceRevision)
        func page(_ offset: Int) throws -> [ReplayEvent] {
            try reopened.events(root: root, grant: grant, sessionID: restored.id, offset: offset, limit: 10,
                                expectedSourceRevision: restored.sourceRevision, cancellation: cancellation)
        }
        let first = try XCTUnwrap(page(0).first)
        let tail = try page(2_000)
        XCTAssertEqual(tail.count, 5)
        let last = try XCTUnwrap(tail.last)
        let excerpts = try reopened.excerpts(root: root, grant: grant, sessionID: restored.id, revision: restored.sourceRevision,
                                             eventIDs: [first.id, last.id], cancellation: cancellation)
        XCTAssertEqual(excerpts[first.id]?.map(\.text), ["Fixture 0"])
        XCTAssertEqual(excerpts[last.id]?.map(\.text), ["Fixture 2004"])
    }

    func testIngestorBindsDiscoveryRestartsAndInvalidatesExcerptRevisions() throws {
        let manager = FileManager.default
        let fixture = URL(fileURLWithPath: "/private/tmp/gemini-replay-backend-\(UUID())", isDirectory: true)
        defer { try? manager.removeItem(at: fixture) }
        let root = fixture.appendingPathComponent(GeminiReplayLocation.defaultRootPath, isDirectory: true)
        let chats = root.appendingPathComponent("\(components[0])/chats", isDirectory: true)
        try manager.createDirectory(at: chats, withIntermediateDirectories: true)
        let transcript = chats.appendingPathComponent(components[2])
        let database = fixture.appendingPathComponent("replay.sqlite")
        let prefix = Data((header() + "\n" + message("native-first-id", "private first text") + "\r\n").utf8)
        try prefix.write(to: transcript)
        try prefix.write(to: chats.appendingPathComponent("session-2026-01-01T00-00-ffffffff.jsonl"))
        try prefix.write(to: chats.appendingPathComponent("session-2026-01-01T00-00-a95e1d32.json"))
        func append(_ text: String) throws {
            let file = try FileHandle(forWritingTo: transcript)
            defer { try? file.close() }
            try file.seekToEnd()
            try file.write(contentsOf: Data(text.utf8))
        }
        let identity = try CodexRolloutSource(root: root, layout: .geminiCLI).identity
        let grant = CodexReplayIngestor.Grant(id: UUID(), tokenKey: UUID(), identity: identity,
                                             bookmark: nil, selectedAt: .now, backfill: true, paused: false)
        let noHistory = CodexReplayIngestor.Grant(id: UUID(), tokenKey: UUID(), identity: identity,
                                                 bookmark: nil, selectedAt: .now, backfill: false, paused: false)
        let cancellation = TrafficReadCancellation()
        var ingestor = CodexReplayIngestor(storageURL: database, layout: .geminiCLI)
        XCTAssertEqual(try ingestor.scan(root: root, grant: noHistory, cancellation: cancellation).state, .unsupported)
        XCTAssertFalse(manager.fileExists(atPath: database.path))
        let initial = try ingestor.scan(root: root, grant: grant, cancellation: cancellation)
        XCTAssertEqual(initial.sessions.count, 1)
        XCTAssertTrue(initial.coverage.issues.contains(.conflictingSource))
        let session = try XCTUnwrap(initial.sessions.first)
        XCTAssertNotEqual(session.id, UUID(uuidString: self.session))
        let first = try XCTUnwrap(ingestor.events(root: root, grant: grant, sessionID: session.id,
                                                 offset: 0, limit: 10, cancellation: cancellation).first)
        func excerpts(_ revision: UUID, _ ids: [String]) throws -> [String: [ReplayExcerptSection]] {
            try ingestor.excerpts(root: root, grant: grant, sessionID: session.id, revision: revision,
                                  eventIDs: ids, cancellation: cancellation)
        }
        XCTAssertEqual(try excerpts(session.sourceRevision, [first.id])[first.id]?.map(\.text), ["private first text"])

        ingestor = CodexReplayIngestor(storageURL: database, layout: .geminiCLI)
        XCTAssertEqual(try ingestor.scan(root: root, grant: grant, cancellation: cancellation).sessions.first?.sourceRevision,
                       session.sourceRevision)
        try append(message("native-second-id", "private second text"))
        XCTAssertThrowsError(try excerpts(session.sourceRevision, [first.id])) { error in
            guard case CodexRolloutSource.AccessError.changed = error else { return XCTFail("Unexpected error: \(error)") }
        }
        let pending = try XCTUnwrap(ingestor.scan(root: root, grant: grant, cancellation: cancellation).sessions.first)
        XCTAssertEqual(pending.id, session.id)
        XCTAssertEqual(pending.sourceRevision, session.sourceRevision)
        XCTAssertTrue(pending.isPendingUpdate)
        XCTAssertThrowsError(try excerpts(pending.sourceRevision, [first.id]))
        try append("\n")
        let appended = try XCTUnwrap(ingestor.scan(root: root, grant: grant, cancellation: cancellation).sessions.first)
        XCTAssertEqual(appended.sourceRevision, session.sourceRevision)
        XCTAssertEqual(appended.eventCount, 2)
        XCTAssertTrue(appended.isLive)
        let second = try XCTUnwrap(ingestor.events(root: root, grant: grant, sessionID: session.id,
                                                  offset: 1, limit: 10, cancellation: cancellation).first)
        try append(#"{"$rewindTo":"native-second-id"}"# + "\n")
        XCTAssertThrowsError(try excerpts(appended.sourceRevision, [second.id]))
        let rewound = try XCTUnwrap(ingestor.scan(root: root, grant: grant, cancellation: cancellation).sessions.first)
        XCTAssertNotEqual(rewound.sourceRevision, appended.sourceRevision)
        XCTAssertEqual(rewound.eventCount, 1)
        XCTAssertEqual(try excerpts(appended.sourceRevision, [first.id]), [:])
        XCTAssertEqual(try excerpts(rewound.sourceRevision, [first.id, second.id])[first.id]?.map(\.text), ["private first text"])
        XCTAssertNil(try excerpts(rewound.sourceRevision, [second.id])[second.id])
        let indexBytes = try Data(contentsOf: database)
        for privateValue in [self.session, "native-first-id", "private first text", "fixture-project", components[0]] {
            XCTAssertNil(indexBytes.range(of: Data(privateValue.utf8)))
        }
        try append(#"{"$futureMutation":{}}"# + "\n")
        XCTAssertThrowsError(try excerpts(rewound.sourceRevision, [first.id]))
        let rejected = try ingestor.scan(root: root, grant: grant, cancellation: cancellation)
        XCTAssertTrue(rejected.sessions.isEmpty)
        XCTAssertTrue(rejected.coverage.issues.contains(.unknownRecords))
        XCTAssertEqual(try excerpts(rewound.sourceRevision, [first.id]), [:])
    }

    func testIngestorHidesInitialBacklogUntilSnapshotIsComplete() throws {
        let manager = FileManager.default
        let fixture = URL(fileURLWithPath: "/private/tmp/gemini-replay-backlog-\(UUID())", isDirectory: true)
        defer { try? manager.removeItem(at: fixture) }
        let chats = fixture.appendingPathComponent("\(components[0])/chats", isDirectory: true)
        try manager.createDirectory(at: chats, withIntermediateDirectories: true)
        let transcript = chats.appendingPathComponent(components[2])
        let records = (0..<513).map { message("pending-\($0)") }
        try Data(([header()] + records + [#"{"$rewindTo":"pending-1"}"#, ""]).joined(separator: "\n").utf8).write(to: transcript)
        let identity = try CodexRolloutSource(root: fixture, layout: .geminiCLI).identity
        let grant = CodexReplayIngestor.Grant(id: UUID(), tokenKey: UUID(), identity: identity,
                                             bookmark: nil, selectedAt: .now, backfill: true, paused: false)
        let cancellation = TrafficReadCancellation()
        let database = fixture.appendingPathComponent("replay.sqlite")
        var ingestor = CodexReplayIngestor(storageURL: database, layout: .geminiCLI)
        let staged = try ingestor.scan(root: fixture, grant: grant, cancellation: cancellation)
        XCTAssertEqual(staged.state, .indexing)
        XCTAssertTrue(staged.sessions.isEmpty)
        ingestor = CodexReplayIngestor(storageURL: database, layout: .geminiCLI)
        let complete = try ingestor.scan(root: fixture, grant: grant, cancellation: cancellation)
        let session = try XCTUnwrap(complete.sessions.first)
        XCTAssertEqual(session.eventCount, 1)
        XCTAssertFalse(session.isLive)
    }

    func testBatchFailureRollsBackTheWholePollAndDoesNotSkipUnknownMutation() throws {
        let location = try XCTUnwrap(GeminiReplayLocation(components: components))
        let generation = UUID()
        var reader = try Projection.Reader(historicalApproval: true, location: location)
        let prefix = Data((header() + "\n" + message("first") + "\n").utf8)
        let first = try poll(&reader, prefix, generation: generation, maximumLines: 1)
        XCTAssertTrue(first.hasBacklog)
        let checkpoint = try poll(&reader, prefix, generation: generation).commit.checkpoint
        reader = try Projection.Reader(historicalApproval: true, resuming: checkpoint,
                                       expectedSessionID: try bind(header(), location: location), location: location)
        let malformed = prefix + Data((message("uncommitted") + "\n" + #"{"$future":{}}"# + "\n" + message("after") + "\n").utf8)
        XCTAssertThrowsError(try poll(&reader, malformed, generation: generation)) {
            XCTAssertEqual($0 as? GeminiReplayParser.Failure, .unsupported)
        }
        XCTAssertEqual(reader.finish().checkpoint, checkpoint)
        XCTAssertNil(reader.finish().replacement)
        let oversized = prefix + Data(repeating: 0x20, count: ReplayJSONLFramer.defaultMaximumLineBytes + 1)
        XCTAssertThrowsError(try poll(&reader, oversized, generation: generation)) {
            XCTAssertEqual($0 as? GeminiReplayParser.Failure, .oversized)
        }
        XCTAssertEqual(reader.finish().checkpoint, checkpoint)
        XCTAssertThrowsError(try poll(&reader, Data(), generation: generation)) {
            XCTAssertEqual($0 as? Projection.Failure, .truncatedSnapshot)
        }
    }
}
