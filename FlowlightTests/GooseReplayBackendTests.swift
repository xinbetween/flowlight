import Darwin
import XCTest
@testable import Flowlight

final class GooseReplayBackendTests: XCTestCase {
    private let cancellation = TrafficReadCancellation()
    private let nativeID = "20260101_1234"

    func testOnlySelectedExportIsIndexedAndExcerptsAreFiltered() throws {
        try withFolder { folder in
            let file = folder.appendingPathComponent("selected.json")
            try write([message("Visible fixture answer", role: "assistant"), message("Hidden fixture answer", visible: false)], to: file)
            try write([message("Unapproved sibling message")], to: folder.appendingPathComponent("sibling.json"))
            let index = folder.appendingPathComponent("replay.sqlite")
            let grant = try approve(file)
            let reader = CodexReplayIngestor(storageURL: index, layout: .goose)
            XCTAssertEqual(ReplaySourceKind.resolve(identities: ["goose"]), .goose)
            XCTAssertFalse(ReplaySourceKind.goose.hasDefaultFolder)
            XCTAssertTrue(ReplaySourceKind.goose.usesExportFile)
            XCTAssertTrue(ReplaySourceKind.goose.requiresHistoricalApproval)
            let snapshot = try reader.scan(root: file, grant: grant, cancellation: cancellation)
            XCTAssertEqual(snapshot.coverage.issues, [.unknownRecords])
            XCTAssertEqual(snapshot.sessions.count, 1)
            let session = try XCTUnwrap(snapshot.sessions.first)
            XCTAssertFalse(session.isLive)
            let events = try events(reader, file, grant, session)
            XCTAssertEqual(events.map(\.kind), [.assistantMessage])
            let event = try XCTUnwrap(events.first)
            XCTAssertEqual(try excerpts(reader, file, grant, session, event), ["Visible fixture answer"])
            for suffix in ["", "-wal", "-shm"] {
                let path = index.path + suffix
                guard FileManager.default.fileExists(atPath: path) else { continue }
                let bytes = try Data(contentsOf: URL(fileURLWithPath: path))
                for marker in ["Visible fixture answer", "Hidden fixture answer", "Unapproved sibling message",
                               "Private export name", "/private/fixture/working-directory", "private_message_id", nativeID, file.path] {
                    XCTAssertNil(bytes.range(of: Data(marker.utf8)), marker)
                }
            }
        }
    }

    func testPagesTheFullConversationAndAuthenticatesBothEnds() throws {
        try withFolder { folder in
            let file = folder.appendingPathComponent("selected.json")
            let count = 2_003
            try write((0..<count).map { message("Fixture \($0)") }, to: file)
            let grant = try approve(file)
            let reader = CodexReplayIngestor(storageURL: folder.appendingPathComponent("replay.sqlite"), layout: .goose)
            let snapshot = try reader.scan(root: file, grant: grant, cancellation: cancellation)
            let session = try XCTUnwrap(snapshot.sessions.first)
            XCTAssertEqual(snapshot.state, .ready)
            XCTAssertEqual(session.eventCount, count)
            XCTAssertEqual(session.eventWindowStart, 0)
            let first = try XCTUnwrap(events(reader, file, grant, session).first)
            let tail = try reader.events(root: file, grant: grant, sessionID: session.id, offset: 2_000, limit: 10,
                                         expectedSourceRevision: session.sourceRevision, cancellation: cancellation)
            XCTAssertEqual(tail.count, 3)
            let last = try XCTUnwrap(tail.last)
            XCTAssertLessThan(first.sequence, last.sequence)
            XCTAssertEqual(try excerpts(reader, file, grant, session, first), ["Fixture 0"])
            XCTAssertEqual(try excerpts(reader, file, grant, session, last), ["Fixture 2002"])
        }
    }

    func testGrantsKeepSameNativeSessionSeparate() throws {
        try withFolder { folder in
            let left = folder.appendingPathComponent("left.json")
            let right = folder.appendingPathComponent("right.json")
            try write([message("left fixture")], to: left)
            try write([message("right fixture")], to: right)
            let leftGrant = try approve(left)
            let rightGrant = try approve(right)
            let leftReader = CodexReplayIngestor(storageURL: folder.appendingPathComponent("left.sqlite"), layout: .goose)
            let rightReader = CodexReplayIngestor(storageURL: folder.appendingPathComponent("right.sqlite"), layout: .goose)
            let leftResult = try leftReader.scan(root: left, grant: leftGrant, cancellation: cancellation)
            let rightResult = try rightReader.scan(root: right, grant: rightGrant, cancellation: cancellation)
            let leftSession = try XCTUnwrap(leftResult.sessions.first)
            let rightSession = try XCTUnwrap(rightResult.sessions.first)
            XCTAssertNotEqual(leftSession.id, rightSession.id)
            let leftEvent = try XCTUnwrap(events(leftReader, left, leftGrant, leftSession).first)
            XCTAssertTrue(try events(rightReader, right, rightGrant, leftSession).isEmpty)
            XCTAssertTrue(try excerpts(rightReader, right, rightGrant, rightSession, leftEvent).isEmpty)
            XCTAssertThrowsError(try leftReader.scan(root: right, grant: leftGrant, cancellation: cancellation))
        }
    }

    func testMalformedSnapshotDiscardsStagedRowsAndRepairRotatesRevision() throws {
        try withFolder { folder in
            let file = folder.appendingPathComponent("selected.json")
            let index = folder.appendingPathComponent("replay.sqlite")
            try write([message("original fixture")], to: file)
            let grant = try approve(file)
            let reader = CodexReplayIngestor(storageURL: index, layout: .goose)
            let original = try XCTUnwrap(reader.scan(root: file, grant: grant, cancellation: cancellation).sessions.first)
            let originalEvent = try XCTUnwrap(events(reader, file, grant, original).first)
            try write([message("provisional fixture")], suffix: " {}", to: file)
            XCTAssertThrowsError(try excerpts(reader, file, grant, original, originalEvent))
            let rejected = try reader.scan(root: file, grant: grant, cancellation: cancellation)
            XCTAssertEqual(rejected.state, .unsupported)
            XCTAssertTrue(rejected.sessions.isEmpty)
            let checkpoints = try ReplayIndex(url: index).checkpoints()
            XCTAssertEqual(checkpoints.count, 1)
            XCTAssertTrue(checkpoints.values.allSatisfy { $0.eventCount == 0 && $0.sessionID == nil })
            try write([message("replacement fixture")], to: file)
            let repaired = try XCTUnwrap(reader.scan(root: file, grant: grant, cancellation: cancellation).sessions.first)
            XCTAssertEqual(repaired.id, original.id)
            XCTAssertNotEqual(repaired.sourceRevision, original.sourceRevision)
            XCTAssertTrue(try events(reader, file, grant, original).isEmpty)
            let repairedEvent = try XCTUnwrap(events(reader, file, grant, repaired).first)
            XCTAssertEqual(try excerpts(reader, file, grant, repaired, repairedEvent), ["replacement fixture"])
        }
    }

    func testExactProofRejectsRewriteOutsideSnapshotSamples() throws {
        try withFolder { folder in
            let file = folder.appendingPathComponent("selected.json")
            let payload = message("Exact proof fixture")
            let leading = prefix + String(repeating: " ", count: 1_024)
            try Data((leading + payload + "]}" + String(repeating: " ", count: 8_192)).utf8).write(to: file)
            let handle = try FileHandle(forWritingTo: file)
            defer { try? handle.close() }
            let time = timespec(tv_sec: 1_767_225_600, tv_nsec: 123_456_789)
            XCTAssertEqual(futimens(handle.fileDescriptor, [time, time]), 0)
            let grant = try approve(file)
            let reader = CodexReplayIngestor(storageURL: folder.appendingPathComponent("replay.sqlite"), layout: .goose)
            let session = try XCTUnwrap(reader.scan(root: file, grant: grant, cancellation: cancellation).sessions.first)
            let event = try XCTUnwrap(events(reader, file, grant, session).first)
            XCTAssertEqual(try excerpts(reader, file, grant, session, event), ["Exact proof fixture"])
            let marker = try XCTUnwrap(Data(payload.utf8).range(of: Data("Exact proof fixture".utf8)))
            try handle.seek(toOffset: UInt64(leading.utf8.count + marker.lowerBound))
            try handle.write(contentsOf: Data("X".utf8))
            XCTAssertEqual(futimens(handle.fileDescriptor, [time, time]), 0)
            XCTAssertThrowsError(try events(reader, file, grant, session))
            XCTAssertThrowsError(try excerpts(reader, file, grant, session, event))
            let updated = try XCTUnwrap(reader.scan(root: file, grant: grant, cancellation: cancellation).sessions.first)
            XCTAssertNotEqual(updated.sourceRevision, session.sourceRevision)
        }
    }

    // Synthetic data using the Goose v1.61.1 Session export envelope.
    private var prefix: String {
        #"{"id":"\#(nativeID)","name":"Private export name","working_dir":"/private/fixture/working-directory","created_at":"2026-01-01T00:00:00Z","updated_at":"2026-01-01T00:00:00Z","conversation":["#
    }

    private func message(_ text: String, role: String = "user", visible: Bool = true) -> String {
        #"{"id":"private_message_id","role":"\#(role)","created":1767225600,"metadata":{"userVisible":\#(visible),"agentVisible":true},"content":[{"type":"text","text":"\#(text)"}]}"#
    }

    private func write(_ messages: [String], suffix: String = "\n", to file: URL) throws {
        try Data((prefix + messages.joined(separator: ",") + "]}" + suffix).utf8).write(to: file)
    }

    private func withFolder(_ body: (URL) throws -> Void) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("goose-replay-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        try body(folder)
    }

    private func approve(_ file: URL) throws -> CodexReplayIngestor.Grant {
        let source = try CodexRolloutSource(root: file, layout: .goose)
        try source.validateSessionDirectory(checkCancellation: cancellation.check)
        return .init(id: UUID(), tokenKey: UUID(), identity: source.identity,
                     bookmark: nil, selectedAt: .now, backfill: true, paused: false)
    }

    private func events(_ reader: CodexReplayIngestor, _ file: URL, _ grant: CodexReplayIngestor.Grant,
                        _ session: ReplaySessionSummary) throws -> [ReplayEvent] {
        try reader.events(root: file, grant: grant, sessionID: session.id, offset: 0, limit: 10,
                          expectedSourceRevision: session.sourceRevision, cancellation: cancellation)
    }

    private func excerpts(_ reader: CodexReplayIngestor, _ file: URL, _ grant: CodexReplayIngestor.Grant,
                          _ session: ReplaySessionSummary, _ event: ReplayEvent) throws -> [String] {
        try reader.excerpts(root: file, grant: grant, sessionID: session.id, revision: session.sourceRevision,
                            eventIDs: [event.id], cancellation: cancellation)[event.id]?.map(\.text) ?? []
    }
}
