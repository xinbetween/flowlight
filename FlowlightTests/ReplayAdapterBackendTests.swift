import XCTest
@testable import Flowlight

final class ReplayAdapterBackendTests: XCTestCase {
    private let id = UUID(uuidString: "7c1e2a90-1b2c-4d5e-8f90-a1b2c3d4e5f6")!

    private func copilot(_ type: String, data: String) -> String {
        #"{"type":"\#(type)","id":"\#(UUID().uuidString)","parentId":null,"timestamp":"2026-11-27T19:12:01Z","data":\#(data)}"# + "\n"
    }

    private func cursor(_ role: String, text: String) -> String {
        #"{"role":"\#(role)","message":{"content":[{"type":"text","text":"\#(text)"}]}}"# + "\n"
    }

    func testWindsurfSnapshotReplacementDoesNotRevealOldOrPreConsentRows() throws {
        let root = URL(fileURLWithPath: "/private/tmp/windsurf-replay-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("trajectory-1.jsonl")
        let user = #"{"type":"user_input","status":"done","user_input":{"user_response":"Old snapshot"}}"# + "\n"
        let assistant = #"{"type":"planner_response","status":"done","planner_response":{"response":"Fresh answer"}}"# + "\n"
        let source = try CodexRolloutSource(root: root, layout: .windsurf)
        let cancel = TrafficReadCancellation()
        try Data(user.utf8).write(to: file)
        let historical = CodexReplayIngestor(storageURL: root.appendingPathComponent("history.sqlite"), layout: .windsurf)
        let historyGrant = CodexReplayIngestor.Grant(id: UUID(), tokenKey: UUID(), identity: source.identity,
                                                   bookmark: nil, selectedAt: .now, backfill: true, paused: false)
        let original = try XCTUnwrap(historical.scan(root: root, grant: historyGrant, cancellation: cancel).sessions.first)
        try Data(assistant.utf8).write(to: file, options: .atomic)
        let replaced = try XCTUnwrap(historical.scan(root: root, grant: historyGrant, cancellation: cancel).sessions.first)
        XCTAssertEqual(replaced.id, original.id)
        XCTAssertNotEqual(replaced.sourceRevision, original.sourceRevision)
        XCTAssertFalse(replaced.isLive)
        XCTAssertTrue(try historical.events(root: root, grant: historyGrant, sessionID: original.id, offset: 0,
                                            limit: 10, expectedSourceRevision: original.sourceRevision,
                                            cancellation: cancel).isEmpty)
        XCTAssertEqual(try historical.events(root: root, grant: historyGrant, sessionID: replaced.id, offset: 0,
                                             limit: 10, expectedSourceRevision: replaced.sourceRevision,
                                             cancellation: cancel).map(\.kind), [.assistantMessage])

        let live = CodexReplayIngestor(storageURL: root.appendingPathComponent("live.sqlite"), layout: .windsurf)
        let liveGrant = CodexReplayIngestor.Grant(id: UUID(), tokenKey: UUID(), identity: source.identity,
                                                bookmark: nil, selectedAt: .now, backfill: false, paused: false)
        XCTAssertTrue(try live.scan(root: root, grant: liveGrant, cancellation: cancel).sessions.isEmpty)
        // A genuinely new untimed snapshot cannot establish that its content was recorded after consent.
        try Data(user.utf8).write(to: root.appendingPathComponent("trajectory-copied.jsonl"))
        try FileManager.default.setAttributes([.creationDate: liveGrant.selectedAt.addingTimeInterval(1)],
                                              ofItemAtPath: root.appendingPathComponent("trajectory-copied.jsonl").path)
        XCTAssertTrue(try live.scan(root: root, grant: liveGrant, cancellation: cancel).sessions.isEmpty)
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(user.utf8))
        let appended = try live.scan(root: root, grant: liveGrant, cancellation: cancel)
        XCTAssertEqual(appended.sessions.count, 1)
        XCTAssertEqual(appended.sessions.first?.eventCount, 1)
        XCTAssertTrue(appended.sessions.first?.isLive == true)
        try Data((assistant + user).utf8).write(to: file, options: .atomic)
        XCTAssertTrue(try live.scan(root: root, grant: liveGrant, cancellation: cancel).sessions.isEmpty)
    }

    func testNewUntimedFilesResumeAfterAConservativeBoundary() throws {
        let native = id.uuidString.lowercased()
        let cases: [(ReplaySourceKind, String, String, String)] = [
            (.cursor, "workspace/agent-transcripts/\(native)/\(native).jsonl",
             cursor("user", text: "Private copied line"), cursor("assistant", text: "New recorded line")),
            (.windsurf, "trajectory-new.jsonl",
             #"{"type":"user_input","status":"done","user_input":{"user_response":"Private copied line"}}"# + "\n",
             #"{"type":"planner_response","status":"done","planner_response":{"response":"New recorded line"}}"# + "\n"),
        ]
        for (kind, relativePath, prior, next) in cases {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("replay-boundary-\(UUID())")
            let file = root.appendingPathComponent(relativePath)
            let index = root.appendingPathComponent("index.sqlite")
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let source = try CodexRolloutSource(root: root, layout: kind)
            let grant = CodexReplayIngestor.Grant(id: UUID(), tokenKey: UUID(), identity: source.identity,
                bookmark: nil, selectedAt: .now, backfill: false, paused: false)
            let cancel = TrafficReadCancellation()
            let original = CodexReplayIngestor(storageURL: index, layout: kind)
            XCTAssertTrue(try original.scan(root: root, grant: grant, cancellation: cancel).sessions.isEmpty)
            try Data((prior + String(prior.dropLast())).utf8).write(to: file)
            try FileManager.default.setAttributes([.creationDate: grant.selectedAt.addingTimeInterval(1)], ofItemAtPath: file.path)
            XCTAssertTrue(try original.scan(root: root, grant: grant, cancellation: cancel).sessions.isEmpty)
            let handle = try FileHandle(forWritingTo: file)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(("\n" + next).utf8))

            let resumed = CodexReplayIngestor(storageURL: index, layout: kind)
            let summary = try XCTUnwrap(resumed.scan(root: root, grant: grant, cancellation: cancel).sessions.first)
            XCTAssertEqual(summary.eventCount, 1, kind.rawValue)
            let events = try resumed.events(root: root, grant: grant, sessionID: summary.id, offset: 0, limit: 10,
                                            expectedSourceRevision: summary.sourceRevision, cancellation: cancel)
            XCTAssertEqual(events.map(\.kind), [.assistantMessage], kind.rawValue)
            let event = try XCTUnwrap(events.first)
            let excerpts = try resumed.excerpts(root: root, grant: grant, sessionID: summary.id,
                                                 revision: summary.sourceRevision, eventIDs: [event.id], cancellation: cancel)
            XCTAssertEqual(excerpts[event.id]?.map(\.text), ["New recorded line"], kind.rawValue)
        }
    }

    func testCopilotRotatedHeadKeepsFreshRecordsWithoutReadingPriorJournal() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("copilot-head-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let native = id.uuidString.lowercased()
        let folder = root.appendingPathComponent(native)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let current = folder.appendingPathComponent("events.jsonl")
        let prior = folder.appendingPathComponent("events.2.jsonl")
        try Data((copilot("session.start", data: #"{"sessionId":"\#(native)"}"#)
                  + copilot("user.message", data: #"{"content":"Previous journal"}"#)).utf8).write(to: prior)
        let restored = copilot("user.message", data: #"{"content":"Reconstructed context"}"#)
            .replacingOccurrences(of: #""parentId":null"#, with: #""parentId":null,"checkpoint":true"#)
        try Data((copilot("session.journal_link", data: #"{"sessionId":"\#(native)","previousFile":"events.2.jsonl","version":1}"#)
                  + restored + copilot("user.message", data: #"{"content":"Current journal"}"#)).utf8).write(to: current)
        let source = try CodexRolloutSource(root: root, layout: .copilot)
        let grant = CodexReplayIngestor.Grant(id: UUID(), tokenKey: UUID(), identity: source.identity,
            bookmark: nil, selectedAt: .now, backfill: true, paused: false)
        let cancel = TrafficReadCancellation()
        let reader = CodexReplayIngestor(storageURL: root.appendingPathComponent("index.sqlite"), layout: .copilot)
        let snapshot = try reader.scan(root: root, grant: grant, cancellation: cancel)
        let summary = try XCTUnwrap(snapshot.sessions.first)
        XCTAssertEqual(summary.eventCount, 1)
        XCTAssertTrue(summary.coverage.issues.contains(.unknownRecords))
        let events = try reader.events(root: root, grant: grant, sessionID: summary.id, offset: 0, limit: 10,
                                       expectedSourceRevision: summary.sourceRevision, cancellation: cancel)
        let event = try XCTUnwrap(events.first)
        let excerpts = try reader.excerpts(root: root, grant: grant, sessionID: summary.id, revision: summary.sourceRevision,
                                          eventIDs: [event.id], cancellation: cancel)
        XCTAssertEqual(excerpts[event.id]?.map(\.text), ["Current journal"])
    }

    func testDiscoversOnlyEachAdapterCanonicalPathAndFollowsAppend() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("replay-adapters-\(UUID())")
        defer { try? FileManager.default.removeItem(at: home) }
        let native = id.uuidString.lowercased()
        let fixtures: [(ReplaySourceKind, String, String, String, String)] = [
            (.copilot, "\(native)/events.jsonl", "\(native)/events.1.jsonl",
             copilot("session.start", data: #"{"sessionId":"\#(native)"}"#)
                 + copilot("user.message", data: #"{"content":"Private prompt"}"#),
             copilot("assistant.message", data: #"{"messageId":"output-1","content":"Fixture answer"}"#)),
            (.cursor, "my-workspace/agent-transcripts/\(native)/\(native).jsonl",
             "my-workspace/agent-transcripts/\(native)/subagents/\(native).jsonl",
             cursor("user", text: "Private prompt"), cursor("assistant", text: "Fixture answer")),
            (.windsurf, "trajectory-1.jsonl", "archive/trajectory-1.jsonl",
             #"{"type":"user_input","status":"done","user_input":{"user_response":"Private prompt"}}"# + "\n",
             #"{"type":"planner_response","status":"done","planner_response":{"response":"Fixture answer"}}"# + "\n"),
        ]
        for (kind, filename, decoy, first, next) in fixtures {
            let root = home.appendingPathComponent(kind.defaultPath)
            let file = root.appendingPathComponent(filename)
            let ignored = root.appendingPathComponent(decoy)
            for path in [file, ignored] {
                try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data(first.utf8).write(to: path)
            }
            let source = try CodexRolloutSource(root: root, layout: kind)
            let cancel = TrafficReadCancellation()
            let found = try source.discover(maximumEntries: 128, maximumFiles: 16, cancellation: cancel)
            XCTAssertEqual(found.files.map { $0.components.joined(separator: "/") }, [filename])
            let storage = home.appendingPathComponent("\(kind.rawValue).sqlite")
            let ingestor = CodexReplayIngestor(storageURL: storage, layout: kind)
            let grant = CodexReplayIngestor.Grant(id: UUID(), tokenKey: UUID(), identity: source.identity,
                                                 bookmark: nil, selectedAt: .now, backfill: true, paused: false)
            let initial = try ingestor.scan(root: root, grant: grant, cancellation: cancel)
            let session = try XCTUnwrap(initial.sessions.first)
            XCTAssertEqual(initial.sessions.count, 1)
            XCTAssertNotEqual(session.id, id)
            XCTAssertEqual(session.eventCount, 1)

            let handle = try FileHandle(forWritingTo: file)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(next.utf8.dropLast()))
            let partial = try ingestor.scan(root: root, grant: grant, cancellation: cancel)
            XCTAssertEqual(partial.sessions.first?.eventCount, 1)
            try handle.write(contentsOf: Data([0x0A]))
            let appended = try ingestor.scan(root: root, grant: grant, cancellation: cancel)
            XCTAssertEqual(appended.sessions.first?.eventCount, 2)
            XCTAssertEqual(appended.sessions.first?.sourceRevision, session.sourceRevision)
            XCTAssertEqual(appended.sessions.first?.isLive, true)

            let events = try ingestor.events(root: root, grant: grant, sessionID: session.id,
                                             offset: 0, limit: 10, expectedSourceRevision: session.sourceRevision,
                                             cancellation: cancel)
            XCTAssertEqual(events.map(\.kind), [.userMessage, .assistantMessage])
            let excerpts = try ingestor.excerpts(root: root, grant: grant, sessionID: session.id,
                                                 revision: session.sourceRevision, eventIDs: events.map(\.id),
                                                 cancellation: cancel, requestCancellation: .init())
            XCTAssertEqual(excerpts.count, 2)
            for suffix in ["", "-wal", "-shm"] {
                if let bytes = try? Data(contentsOf: URL(fileURLWithPath: storage.path + suffix)) {
                    XCTAssertNil(bytes.range(of: Data("Private prompt".utf8)))
                    XCTAssertNil(bytes.range(of: Data(native.utf8)))
                }
            }
        }
    }
}
