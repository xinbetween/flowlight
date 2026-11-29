import XCTest
@testable import Flowlight

final class ClaudeCodeReplayBackendTests: XCTestCase {
    private struct Fixture {
        let home: URL
        let sessionID = UUID()
        var root: URL { home.appendingPathComponent(".claude/projects", isDirectory: true) }
        var project: URL { root.appendingPathComponent("-Users-example-project", isDirectory: true) }
        var transcript: URL { project.appendingPathComponent(sessionID.uuidString + ".jsonl") }
        var database: URL { home.appendingPathComponent("claude-replay.sqlite") }

        init() throws {
            home = URL(fileURLWithPath: "/private/tmp/flowlight-claude-replay-\(UUID())", isDirectory: true)
            try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        }

        func record(_ role: String, text: String, id: UUID? = nil) throws -> Data {
            let fields: [String: Any] = [
                "type": role,
                "sessionId": (id ?? sessionID).uuidString,
                "uuid": UUID().uuidString,
                "timestamp": "2026-11-27T19:12:01.000Z",
                "message": ["role": role, "content": [["type": "text", "text": text]]],
            ]
            return try JSONSerialization.data(withJSONObject: fields) + Data([0x0A])
        }

        func append(_ bytes: Data) throws {
            let file = try FileHandle(forWritingTo: transcript)
            defer { try? file.close() }
            try file.seekToEnd()
            try file.write(contentsOf: bytes)
        }
    }

    func testReadsClaudeMessagesInChunksAndOnlyFollowsCompleteLines() throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let marker = "fixture-prompt-should-stay-out-of-db-9d2b"
        try fixture.record("user", text: marker).write(to: fixture.transcript)
        try fixture.record("user", text: "Unrelated file").write(to: fixture.project.appendingPathComponent("notes.jsonl"))
        let root = try CodexRolloutSource(root: fixture.root, layout: .claudeCode)
        let grant = CodexReplayIngestor.Grant(id: UUID(), tokenKey: UUID(), identity: root.identity,
                                             bookmark: nil, selectedAt: .now, backfill: true, paused: false)
        let ingestor = CodexReplayIngestor(storageURL: fixture.database, layout: .claudeCode)
        let token = TrafficReadCancellation()
        let first = try ingestor.scan(root: fixture.root, grant: grant, cancellation: token)
        XCTAssertEqual(first.sessions.count, 1)
        let session = try XCTUnwrap(first.sessions.first)
        XCTAssertNotEqual(session.id, fixture.sessionID)
        XCTAssertEqual(session.eventCount, 1)
        XCTAssertFalse(session.isLive)
        let response = try fixture.record("assistant", text: "Synthetic response")
        try fixture.append(Data(response.dropLast()))
        let partial = try ingestor.scan(root: fixture.root, grant: grant, cancellation: token)
        XCTAssertEqual(partial.sessions.first?.eventCount, 1)
        XCTAssertEqual(partial.sessions.first?.isLive, false)
        try fixture.append(Data([0x0A]))
        let live = try ingestor.scan(root: fixture.root, grant: grant, cancellation: token)
        XCTAssertEqual(live.sessions.first?.eventCount, 2)
        XCTAssertEqual(live.sessions.first?.isLive, true)
        XCTAssertEqual(live.sessions.first?.sourceRevision, session.sourceRevision)
        let events = try ingestor.events(root: fixture.root, grant: grant, sessionID: session.id,
                                        offset: 0, limit: 10, expectedSourceRevision: session.sourceRevision,
                                        cancellation: token)
        XCTAssertEqual(events.map(\.kind), [.userMessage, .assistantMessage])
        let excerpts = try ingestor.excerpts(root: fixture.root, grant: grant, sessionID: session.id,
                                            revision: session.sourceRevision, eventIDs: events.map(\.id),
                                            cancellation: token, requestCancellation: .init())
        XCTAssertEqual(excerpts.count, 2)
        let indexBytes = try Data(contentsOf: fixture.database)
        XCTAssertNil(indexBytes.range(of: Data(marker.utf8)))
        XCTAssertNil(indexBytes.range(of: Data(fixture.sessionID.uuidString.utf8)))
    }

    @MainActor
    func testConsentAndSessionRouteAreScopedToTheAgent() async throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let suite = "FlowlightTests.Replay.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try fixture.record("user", text: "Private synthetic input").write(to: fixture.transcript)
        let claude = ReplayService(storageURL: fixture.database, persistGrant: true, home: fixture.home,
                                   defaults: defaults, layout: .claudeCode)
        let codex = ReplayService(storageURL: fixture.home.appendingPathComponent("codex-replay.sqlite"),
                                  persistGrant: true, home: fixture.home, defaults: defaults)
        let root = claude.defaultFolder
        XCTAssertEqual(root.resolvingSymlinksInPath().path, fixture.root.resolvingSymlinksInPath().path)
        claude.openSessions()
        XCTAssertTrue(claude.sessions.isEmpty)
        XCTAssertEqual(codex.defaultAccess, .unapproved)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.database.path))
        claude.approveDefaultFolder(root)
        for _ in 0..<250 {
            if !claude.sessions.isEmpty { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let session = try XCTUnwrap(claude.sessions.first)
        let wrongOwner = await codex.events(for: session.route, expectedSourceRevision: session.sourceRevision)
        XCTAssertTrue(wrongOwner.isEmpty)
        XCTAssertNotNil(defaults.data(forKey: "replay.claudeCode.sources.v1"))
        XCTAssertNil(defaults.data(forKey: "replay.codex.sources.v2"))

        let reopened = ReplayService(storageURL: fixture.database, persistGrant: true, home: fixture.home,
                                     defaults: defaults, layout: .claudeCode)
        reopened.openSessions()
        for _ in 0..<250 {
            if !reopened.sessions.isEmpty { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(reopened.sessions.first?.route, session.route)
        XCTAssertEqual(reopened.sessions.first?.sourceRevision, session.sourceRevision)
        reopened.removeFolder(session.sourceID)
        let revoked = await reopened.events(for: session.route, expectedSourceRevision: session.sourceRevision)
        XCTAssertTrue(revoked.isEmpty)
        XCTAssertEqual(codex.defaultAccess, .unapproved)
    }
}
