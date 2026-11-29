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

        func record(_ role: String, text: String, id: UUID? = nil,
                    timestamp: String = "2026-11-27T19:12:01.000Z") throws -> Data {
            let fields: [String: Any] = [
                "type": role,
                "sessionId": (id ?? sessionID).uuidString,
                "uuid": UUID().uuidString,
                "timestamp": timestamp,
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

    func testProjectsUseValidatedLocatorAndKeepDuplicateSessionIDsSeparate() throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let other = fixture.root.appendingPathComponent("-Users-example--project", isDirectory: true)
        let nested = fixture.project.appendingPathComponent("\(fixture.sessionID.uuidString)/subagents", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let anotherSession = UUID()
        try fixture.record("user", text: "First project").write(to: fixture.transcript)
        try fixture.record("user", text: "Second project").write(to: other.appendingPathComponent(fixture.transcript.lastPathComponent))
        try fixture.record("user", text: "Same project", id: anotherSession)
            .write(to: fixture.project.appendingPathComponent("\(anotherSession.uuidString).jsonl"))
        try fixture.record("user", text: "Nested subagent").write(to: nested.appendingPathComponent(fixture.transcript.lastPathComponent))
        let root = try CodexRolloutSource(root: fixture.root, layout: .claudeCode)
        let grant = CodexReplayIngestor.Grant(id: UUID(), tokenKey: UUID(), identity: root.identity,
                                             bookmark: nil, selectedAt: .now, backfill: true, paused: false)
        let ingestor = CodexReplayIngestor(storageURL: fixture.database, layout: .claudeCode)
        let cancellation = TrafficReadCancellation()
        let snapshot = try ingestor.scan(root: fixture.root, grant: grant, cancellation: cancellation)
        let projects = ReplayProjectSessions.grouped(snapshot.sessions)
        XCTAssertEqual(Set(projects.map(\.project.folderName)), [fixture.project.lastPathComponent, other.lastPathComponent])
        XCTAssertEqual(projects.map(\.sessions.count).sorted(), [1, 2])
        XCTAssertEqual(Set(snapshot.sessions.map(\.route)).count, 3)
        XCTAssertFalse(snapshot.coverage.issues.contains(.conflictingSource))
        var messages = Set<String>()
        for session in snapshot.sessions {
            XCTAssertEqual(session.project?.route.sourceID, session.route.sourceID)
            let event = try XCTUnwrap(ingestor.events(root: fixture.root, grant: grant, sessionID: session.id,
                                                       offset: 0, limit: 1, expectedSourceRevision: session.sourceRevision,
                                                       cancellation: cancellation).first)
            let excerpts = try ingestor.excerpts(root: fixture.root, grant: grant, sessionID: session.id,
                                                 revision: session.sourceRevision, eventIDs: [event.id],
                                                 cancellation: cancellation)
            messages.formUnion(excerpts[event.id]?.map(\.text) ?? [])
        }
        XCTAssertEqual(messages, ["First project", "Second project", "Same project"])
    }

    func testHistoricalReplayPagesFromFirstPromptPastTwoThousand() throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let startup = try JSONSerialization.data(withJSONObject: ["type": "file-history-snapshot"]) + Data([0x0A])
        let marker = "Original prompt at the start"
        var bytes = startup + (try fixture.record("user", text: marker))
        for index in 1..<2_130 { bytes.append(try fixture.record("assistant", text: "Response \(index)")) }
        try bytes.write(to: fixture.transcript)
        let root = try CodexRolloutSource(root: fixture.root, layout: .claudeCode)
        let grant = CodexReplayIngestor.Grant(id: UUID(), tokenKey: UUID(), identity: root.identity,
                                             bookmark: nil, selectedAt: .now, backfill: true, paused: false)
        let ingestor = CodexReplayIngestor(storageURL: fixture.database, layout: .claudeCode)
        let cancellation = TrafficReadCancellation()
        var snapshot = try ingestor.scan(root: fixture.root, grant: grant, cancellation: cancellation)
        for _ in 0..<10 where snapshot.state == .indexing {
            snapshot = try ingestor.scan(root: fixture.root, grant: grant, cancellation: cancellation)
        }
        let session = try XCTUnwrap(snapshot.sessions.first)
        XCTAssertEqual(session.eventCount, 2_130)
        XCTAssertEqual(session.eventWindowStart, 0)
        XCTAssertFalse(session.coverage.issues.contains(.indexLimit))
        func page(_ offset: Int) throws -> [ReplayEvent] {
            try ingestor.events(root: fixture.root, grant: grant, sessionID: session.id,
                                offset: offset, limit: 64, expectedSourceRevision: session.sourceRevision,
                                expectedWindowStart: session.eventWindowStart, cancellation: cancellation)
        }
        let first = try XCTUnwrap(page(0).first)
        XCTAssertEqual(first.kind, .userMessage)
        let excerpt = try ingestor.excerpts(root: fixture.root, grant: grant, sessionID: session.id,
                                            revision: session.sourceRevision, eventIDs: [first.id], cancellation: cancellation)
        XCTAssertEqual(excerpt[first.id]?.map(\.text), [marker])
        let later = try XCTUnwrap(page(2_048).first)
        XCTAssertGreaterThan(later.sequence, first.sequence)
        XCTAssertEqual(try ingestor.eventOffset(root: fixture.root, grant: grant, sessionID: session.id,
                                                revision: session.sourceRevision, eventID: later.id,
                                                expectedWindowStart: 0, cancellation: cancellation), 2_048)
        try fixture.append(fixture.record("user", text: "New prompt"))
        let live = try ingestor.scan(root: fixture.root, grant: grant, cancellation: cancellation)
        XCTAssertEqual(live.sessions.first?.eventCount, 2_131)
        XCTAssertEqual(live.sessions.first?.isLive, true)
        XCTAssertEqual(try page(0).first?.id, first.id)
        XCTAssertEqual(try page(2_048).first?.id, later.id)
    }

    func testTimelinePagingKeepsSelectionUnlessFollowingLive() {
        XCTAssertEqual(ReplayTimelinePaging.requestedPages(selectedIndex: 0, viewportPage: 0, eventCount: 2_130), [0, 1])
        XCTAssertEqual(ReplayTimelinePaging.requestedPages(selectedIndex: 0, viewportPage: 32, eventCount: 2_130), [0, 32, 33, 31, 1])
        XCTAssertEqual(ReplayTimelinePaging.requestedPages(selectedIndex: 2_048, viewportPage: 32, eventCount: 2_130), [32, 33, 31])
        XCTAssertEqual(ReplayTimelinePaging.selectionAfterUpdate(2_048, eventCount: 2_131, dropped: 0,
                                                                  sameRevision: true, followingLive: false), 2_048)
        XCTAssertEqual(ReplayTimelinePaging.selectionAfterUpdate(2_048, eventCount: 2_131, dropped: 0,
                                                                  sameRevision: true, followingLive: true), 2_130)
        XCTAssertEqual(ReplayTimelinePaging.selectionAfterUpdate(2_048, eventCount: 2_131, dropped: 0,
                                                                  sameRevision: false, followingLive: true), 0)
    }

    func testLiveOnlyReplayStartsAtFirstApprovedAppend() throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let historical = try fixture.record("user", text: "Before approval")
        let interrupted = try fixture.record("user", text: "Incomplete before approval")
        try (historical + Data(interrupted.dropLast())).write(to: fixture.transcript)
        let root = try CodexRolloutSource(root: fixture.root, layout: .claudeCode)
        let grant = CodexReplayIngestor.Grant(id: UUID(), tokenKey: UUID(), identity: root.identity,
                                             bookmark: nil, selectedAt: Date().addingTimeInterval(1), backfill: false, paused: false)
        let ingestor = CodexReplayIngestor(storageURL: fixture.database, layout: .claudeCode)
        let cancellation = TrafficReadCancellation()
        XCTAssertTrue(try ingestor.scan(root: fixture.root, grant: grant, cancellation: cancellation).sessions.isEmpty)
        let after = try fixture.record("user", text: "After approval", timestamp: "2099-01-01T00:00:00.000Z")
        try fixture.append(Data([0x0A]) + after)
        let snapshot = try ingestor.scan(root: fixture.root, grant: grant, cancellation: cancellation)
        let session = try XCTUnwrap(snapshot.sessions.first)
        XCTAssertEqual(session.eventCount, 1)
        XCTAssertTrue(session.coverage.issues.contains(.liveOnly))
        let event = try XCTUnwrap(ingestor.events(root: fixture.root, grant: grant, sessionID: session.id,
                                                   offset: 0, limit: 64, expectedSourceRevision: session.sourceRevision,
                                                   cancellation: cancellation).first)
        let excerpts = try ingestor.excerpts(root: fixture.root, grant: grant, sessionID: session.id,
                                             revision: session.sourceRevision, eventIDs: [event.id], cancellation: cancellation)
        XCTAssertEqual(excerpts[event.id]?.map(\.text), ["After approval"])
    }

    func testNativeBashRendersOnlyTheRecordedCommand() throws {
        let sessionID = UUID()
        func sections(tool: String, command: String) throws -> [ReplayExcerptSection] {
            let fields: [String: Any] = [
                "type": "assistant", "sessionId": sessionID.uuidString, "timestamp": "2026-11-27T19:12:01.000Z",
                "message": ["role": "assistant", "content": [["type": "tool_use", "id": "toolu_fixture", "name": tool,
                          "input": ["command": command, "description": "metadata only"]]]]
            ]
            return ReplayRecordAdapter(layout: .claudeCode).sections(try JSONSerialization.data(withJSONObject: fields),
                                                                    expectedNativeSessionID: sessionID, kind: .toolCall)
        }
        XCTAssertEqual(try sections(tool: "Bash", command: "git worktree list --porcelain"),
                       [.init(kind: .command, text: "git worktree list --porcelain", truncated: false, programLabel: "git")])
        XCTAssertEqual(try sections(tool: "Bash", command: "git --password hidden-value").map(\.text), ["[Redacted]"])
        XCTAssertEqual(try sections(tool: "mcp__server__Bash", command: "git status").map(\.kind), [.arguments])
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
        XCTAssertEqual(session.project?.route.sourceID, session.route.sourceID)
        let alternate = fixture.home.appendingPathComponent("alternate-projects", isDirectory: true)
        let copiedProject = alternate.appendingPathComponent(fixture.project.lastPathComponent, isDirectory: true)
        try FileManager.default.createDirectory(at: copiedProject, withIntermediateDirectories: true)
        try fixture.record("user", text: "Alternate approved root")
            .write(to: copiedProject.appendingPathComponent(fixture.transcript.lastPathComponent))
        claude.addFolder(alternate)
        for _ in 0..<250 {
            if claude.sessions.count == 2 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let groups = ReplayProjectSessions.grouped(claude.sessions)
        XCTAssertEqual(groups.count, 2)
        XCTAssertEqual(Set(groups.map(\.project.folderName)), [fixture.project.lastPathComponent])
        XCTAssertEqual(Set(groups.map(\.id.sourceID)).count, 2)
        XCTAssertTrue(groups.allSatisfy { $0.sessions.first?.route.sourceID == $0.id.sourceID })
        claude.removeFolder(try XCTUnwrap(groups.first { $0.id.sourceID != session.route.sourceID }?.id.sourceID))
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
