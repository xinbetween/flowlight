import XCTest
@testable import Flowlight

final class ReplayAdapterBackendTests: XCTestCase {
    private let id = UUID(uuidString: "7c1e2a90-1b2c-4d5e-8f90-a1b2c3d4e5f6")!

    private let piSession = "native_test.session-1"
    private let piTime = "2026-11-28T12:00:00.000Z"

    private func piRow(_ entry: String, parent: String?, timestamp: String? = nil, body: String) -> String {
        let parentJSON = parent.map { "\"\($0)\"" } ?? "null"
        return #"{"id":"\#(entry)","parentId":\#(parentJSON),"timestamp":"\#(timestamp ?? piTime)",\#(body)}"# + "\n"
    }

    private func piHeader(id: String? = nil, version: Int = 3) -> String {
        #"{"type":"session","version":\#(version),"id":"\#(id ?? piSession)","timestamp":"\#(piTime)","cwd":"/private/test-workspace","parentSession":"/private/retain-no-parent-path"}"# + "\n"
    }

    private func piFixture(_ root: URL) throws -> URL {
        let project = root.appendingPathComponent("--private-test-workspace--")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        return project.appendingPathComponent("2026-11-28T12-00-00-000Z_\(piSession).jsonl")
    }

    private func append(_ text: String, to file: URL) throws {
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(text.utf8))
    }

    func testPiReplayPersistsAppendCursorInFileOrderAndAuthenticatesBranchExcerpts() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pi-replay-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let file = try piFixture(root)
        let storage = root.appendingPathComponent("index.sqlite")
        let first = piRow("decafbad", parent: nil, body: #""type":"message","message":{"role":"user","content":"Fixture original"}"#)
        let padding = String(repeating: "p", count: 3_000)
        let before = piRow("1234abcd", parent: "decafbad", body: #""type":"custom","customType":"fixture","data":"\#(padding)""#)
        let call = piRow("aabbccee", parent: "1234abcd", body: #""type":"message","message":{"role":"assistant","content":[{"type":"toolCall","id":"private-call-id","name":"bash","arguments":{"command":"pwd"}}]}"#)
        let result = piRow("12344321", parent: "aabbccee", body: #""type":"message","message":{"role":"toolResult","toolCallId":"private-call-id","toolName":"bash","content":[{"type":"text","text":"Fixture result"}],"isError":false}"#)
        let after = piRow("ab12cd34", parent: "12344321", body: #""type":"custom","customType":"fixture","data":"\#(padding + padding)""#)
        let branch = piRow("deadbeef", parent: "decafbad", timestamp: "2026-11-28T11:59:59.000Z",
                           body: #""type":"message","message":{"role":"assistant","content":[{"type":"text","text":"Fixture branch"}]}"#)
        let input = piHeader() + first + before + call + result + after
        try Data(input.utf8).write(to: file)
        let source = try CodexRolloutSource(root: root, layout: .pi)
        let cancel = TrafficReadCancellation()
        let grant = CodexReplayIngestor.Grant(id: UUID(), tokenKey: UUID(), identity: source.identity,
                                             bookmark: nil, selectedAt: .now, backfill: true, paused: false)
        let initial = CodexReplayIngestor(storageURL: storage, layout: .pi)
        let session = try XCTUnwrap(initial.scan(root: root, grant: grant, cancellation: cancel).sessions.first)
        XCTAssertEqual(session.eventCount, 3)
        XCTAssertFalse(session.canPairCalls)
        try append(String(branch.dropLast()), to: file)
        let partial = try XCTUnwrap(initial.scan(root: root, grant: grant, cancellation: cancel).sessions.first)
        XCTAssertEqual(partial.eventCount, 3)
        XCTAssertTrue(partial.coverage.issues.contains(.incompleteRecord))
        try append("\n", to: file)
        let resumed = CodexReplayIngestor(storageURL: storage, layout: .pi)
        let completedBranch = try XCTUnwrap(resumed.scan(root: root, grant: grant, cancellation: cancel).sessions.first)
        XCTAssertEqual(completedBranch.eventCount, 4)
        XCTAssertEqual(completedBranch.sourceRevision, session.sourceRevision)
        let summary = piRow("abcdef12", parent: nil, body: #""type":"branch_summary","fromId":"deadbeef","summary":"Fixture branch summary""#)
        try append(summary, to: file)
        let completed = try XCTUnwrap(resumed.scan(root: root, grant: grant, cancellation: cancel).sessions.first)
        XCTAssertEqual(completed.sourceRevision, session.sourceRevision)
        XCTAssertEqual(completed.id, session.id)
        XCTAssertEqual(completed.eventCount, 5)
        XCTAssertTrue(completed.isLive)
        XCTAssertFalse(completed.coverage.issues.contains(.incompleteRecord))
        let events = try resumed.events(root: root, grant: grant, sessionID: completed.id, offset: 1, limit: 4,
                                        expectedSourceRevision: completed.sourceRevision, cancellation: cancel)
        XCTAssertEqual(events.map(\.kind), [.toolCall, .toolResult, .assistantMessage, .transcriptBlock])
        guard events.count == 4 else { return }
        XCTAssertTrue(events.allSatisfy { $0.callID == nil })
        XCTAssertEqual(events.map { $0.stepMetadata?.piBranchTransition }, [nil, nil, .differentParent, .summary])
        XCTAssertEqual(try resumed.eventOffset(root: root, grant: grant, sessionID: completed.id,
                                               revision: completed.sourceRevision, eventID: events[3].id,
                                               expectedWindowStart: 0, cancellation: cancel), 4)
        let excerpts = try resumed.excerpts(root: root, grant: grant, sessionID: completed.id,
                                            revision: completed.sourceRevision, eventIDs: [events[1].id, events[3].id], cancellation: cancel)
        XCTAssertEqual(excerpts[events[1].id]?.map(\.text), ["Fixture result"])
        XCTAssertEqual(excerpts[events[3].id]?.map(\.text), ["Fixture branch summary"])

        // Change an indexed line outside the sampled prefix windows and grow the file.
        // Snapshot validation still permits a read, but the selected line fails its keyed proof.
        let replacement = Data(result.replacingOccurrences(of: "Fixture result", with: "Fixture forged").utf8)
        let writer = try FileHandle(forWritingTo: file)
        defer { try? writer.close() }
        try writer.seek(toOffset: UInt64((piHeader() + first + before + call).utf8.count))
        try writer.write(contentsOf: replacement)
        try append(piRow("7654cafe", parent: "abcdef12", body: #""type":"thinking_level_change","thinkingLevel":"off""#), to: file)
        let tampered = try resumed.excerpts(root: root, grant: grant, sessionID: completed.id,
                                             revision: completed.sourceRevision, eventIDs: [events[1].id, events[3].id], cancellation: cancel)
        XCTAssertNil(tampered[events[1].id])
        XCTAssertEqual(tampered[events[3].id]?.map(\.text), ["Fixture branch summary"])

        for suffix in ["", "-wal", "-shm"] {
            if let bytes = try? Data(contentsOf: URL(fileURLWithPath: storage.path + suffix)) {
                for raw in [piSession, "decafbad", "deadbeef", "abcdef12", "private-call-id", "Fixture original",
                            "Fixture result", "Fixture branch summary", "/private/test-workspace", "retain-no-parent-path"] {
                    XCTAssertNil(bytes.range(of: Data(raw.utf8)), raw)
                }
            }
        }
    }

    func testPiReplayPagesPastEightThousandRecordedSteps() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pi-long-replay-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let file = try piFixture(root)
        let count = 8_200
        var recording = Data(piHeader().utf8)
        for step in 0..<count {
            let parent = step == 0 ? nil : String(format: "%08x", step - 1)
            let row = piRow(String(format: "%08x", step), parent: parent,
                            body: #""type":"message","message":{"role":"user","content":"Recorded Pi step \#(step)"}"#)
            recording.append(contentsOf: row.utf8)
        }
        try recording.write(to: file)
        let source = try CodexRolloutSource(root: root, layout: .pi)
        let grant = CodexReplayIngestor.Grant(id: UUID(), tokenKey: UUID(), identity: source.identity,
                                             bookmark: nil, selectedAt: .now, backfill: true, paused: false)
        let ingest = CodexReplayIngestor(storageURL: root.appendingPathComponent("index.sqlite"), layout: .pi)
        let cancel = TrafficReadCancellation()
        var sessions: [ReplaySessionSummary] = []
        for _ in 0..<24 {
            sessions = try ingest.scan(root: root, grant: grant, cancellation: cancel).sessions
            if sessions.first?.eventCount == count { break }
        }
        let session = try XCTUnwrap(sessions.first)
        XCTAssertEqual(session.eventCount, count)
        XCTAssertFalse(session.coverage.issues.contains(.indexLimit))
        for offset in [0, count - 1] {
            let page = try ingest.events(root: root, grant: grant, sessionID: session.id, offset: offset, limit: 1,
                                         expectedSourceRevision: session.sourceRevision, cancellation: cancel)
            let event = try XCTUnwrap(page.first)
            let excerpts = try ingest.excerpts(root: root, grant: grant, sessionID: session.id,
                                                revision: session.sourceRevision, eventIDs: [event.id], cancellation: cancel)
            XCTAssertEqual(excerpts[event.id]?.map(\.text), ["Recorded Pi step \(offset)"])
        }
    }

    func testPiReplayBaselinesExistingFilesAndRejectsUnverifiedHeaders() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pi-consent-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let file = try piFixture(root)
        let cancel = TrafficReadCancellation()
        let source = try CodexRolloutSource(root: root, layout: .pi)
        let old = piRow("decafbad", parent: nil, body: #""type":"message","message":{"role":"user","content":"Before approval"}"#)
        // The partial line already existed at consent, even though its timestamp is newer.
        let straddles = piRow("1234abcd", parent: "decafbad", body: #""type":"message","message":{"role":"user","content":"Straddling boundary"}"#)
        try Data((piHeader() + old + String(straddles.dropLast())).utf8).write(to: file)
        let selectedAt = try CodexTimestamp.parseUTC("2026-11-28T11:00:00Z").date
        try FileManager.default.setAttributes([.creationDate: selectedAt.addingTimeInterval(-10)], ofItemAtPath: file.path)
        let ingest = CodexReplayIngestor(storageURL: root.appendingPathComponent("index.sqlite"), layout: .pi)
        let grant = CodexReplayIngestor.Grant(id: UUID(), tokenKey: UUID(), identity: source.identity,
                                             bookmark: nil, selectedAt: selectedAt, backfill: false, paused: false)
        XCTAssertTrue(try ingest.scan(root: root, grant: grant, cancellation: cancel).sessions.isEmpty)
        let fresh = piRow("55aaff00", parent: "1234abcd", body: #""type":"message","message":{"role":"assistant","content":[{"type":"text","text":"After approval"}]}"#)
        let reset = piRow("2314cafe", parent: nil, body: #""type":"message","message":{"role":"user","content":"New root"}"#)
        let copied = piRow("ab00cd00", parent: "1234abcd", timestamp: "2026-11-27T12:00:00.000Z",
                           body: #""type":"message","message":{"role":"user","content":"Copied older history","timestamp":9999999999999}"#)
        try append("\n" + copied + fresh + reset, to: file)
        let session = try XCTUnwrap(ingest.scan(root: root, grant: grant, cancellation: cancel).sessions.first)
        XCTAssertEqual(session.eventCount, 2)
        XCTAssertTrue(session.coverage.issues.contains(.liveOnly))
        let events = try ingest.events(root: root, grant: grant, sessionID: session.id, offset: 0, limit: 3,
                                       expectedSourceRevision: session.sourceRevision, cancellation: cancel)
        XCTAssertEqual(events.map { $0.stepMetadata?.piBranchTransition }, [nil, .newRoot])
        guard events.count == 2 else { return }
        let excerpts = try ingest.excerpts(root: root, grant: grant, sessionID: session.id,
                                            revision: session.sourceRevision, eventIDs: events.map(\.id), cancellation: cancel)
        XCTAssertEqual(excerpts[events[0].id]?.map(\.text), ["After approval"])
        var paused = grant
        paused.paused = true
        XCTAssertTrue(try ingest.excerpts(root: root, grant: paused, sessionID: session.id,
                                           revision: session.sourceRevision, eventIDs: events.map(\.id), cancellation: cancel).isEmpty)

        try Data((piHeader(id: "different-session") + fresh).utf8).write(to: file, options: .atomic)
        let conflict = try ingest.scan(root: root, grant: grant, cancellation: cancel)
        XCTAssertTrue(conflict.sessions.isEmpty)
        XCTAssertTrue(conflict.coverage.issues.contains(.conflictingSource))
        try Data((piHeader(version: 2) + fresh).utf8).write(to: file, options: .atomic)
        XCTAssertEqual(try ingest.scan(root: root, grant: grant, cancellation: cancel).state, .unsupported)
        XCTAssertEqual(ReplaySourceKind.resolve(identities: ["@earendil-works/pi-coding-agent"]), .pi)
        XCTAssertNil(ReplaySourceKind.resolve(identities: ["pi"]))
    }

    func testPiAdditionalFolderDiscoversFlatFilesAndKeepsTheGroupedDefaultBounded() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("pi-custom-\(UUID())")
        defer { try? fm.removeItem(at: root) }
        let groupedFile = try piFixture(root)
        func file(_ id: String, in directory: URL) -> URL {
            directory.appendingPathComponent("2026-11-28T12-00-00-000Z_\(id).jsonl")
        }
        let message = piRow("decafbad", parent: nil, body: #""type":"message","message":{"role":"user","content":"Fixture Pi turn"}"#)
        try Data((piHeader() + message).utf8).write(to: groupedFile)
        let valid = file("flat-native", in: root)
        let metadata = piRow("00000011", parent: "decafbad", body: #""type":"thinking_level_change","thinkingLevel":"off""#)
        try Data((piHeader(id: "flat-native") + message + metadata).utf8).write(to: valid)
        try Data((piHeader(id: "not-the-filename") + message).utf8).write(to: file("conflict", in: root))
        try Data((piHeader(id: "old-version", version: 2) + message).utf8).write(to: file("old-version", in: root))
        try Data((piHeader() + message).utf8).write(to: root.appendingPathComponent("arbitrary.jsonl"))
        let nested = groupedFile.deletingLastPathComponent().appendingPathComponent("--nested--")
        try fm.createDirectory(at: nested, withIntermediateDirectories: false)
        try Data((piHeader(id: "nested") + message).utf8).write(to: file("nested", in: nested))
        try fm.createSymbolicLink(at: file("symlink", in: root), withDestinationURL: valid)
        let linked = file("shared", in: root)
        try Data((piHeader(id: "shared") + message).utf8).write(to: linked)
        try fm.linkItem(at: linked, to: root.appendingPathComponent("other-link"))

        let cancel = TrafficReadCancellation()
        let grouped = try CodexRolloutSource(root: root, layout: .pi)
        let custom = try CodexRolloutSource(root: root, expectedIdentity: grouped.identity,
                                            layout: .pi, allowsFlatPiSessions: true)
        let defaultInventory = try grouped.discover(maximumEntries: 128, maximumFiles: 8, cancellation: cancel)
        XCTAssertEqual(defaultInventory.files.map(\.components), [[groupedFile.deletingLastPathComponent().lastPathComponent,
                                                                  groupedFile.lastPathComponent]])
        let bounded = try custom.discover(maximumEntries: 128, maximumFiles: 1, cancellation: cancel)
        XCTAssertEqual(bounded.files.count, 1)
        XCTAssertTrue(bounded.issues.contains(.discoveryLimit))
        let inventory = try custom.discover(maximumEntries: 128, maximumFiles: 8, cancellation: cancel)
        XCTAssertEqual(Set(inventory.files.compactMap { $0.components.last }), Set([groupedFile.lastPathComponent,
            valid.lastPathComponent, file("conflict", in: root).lastPathComponent, file("old-version", in: root).lastPathComponent]))
        XCTAssertTrue(inventory.issues.contains(.inaccessibleSource))
        let flat = try XCTUnwrap(inventory.files.first { $0.components == [valid.lastPathComponent] })
        XCTAssertTrue(flat.parentIdentities.isEmpty)
        XCTAssertThrowsError(try grouped.withFile(flat) { _ in XCTFail("default reader must not open flat locators") })

        let grant = CodexReplayIngestor.Grant(id: UUID(), tokenKey: UUID(), identity: custom.identity,
                                             bookmark: nil, selectedAt: .now, backfill: true, paused: false)
        let storage = root.appendingPathComponent("custom-index.sqlite")
        let ingestor = CodexReplayIngestor(storageURL: storage, layout: .pi, allowsFlatPiSessions: true)
        let snapshot = try ingestor.scan(root: root, grant: grant, cancellation: cancel)
        XCTAssertEqual(snapshot.sessions.map(\.eventCount), [1, 1])
        XCTAssertTrue(snapshot.coverage.issues.contains(.conflictingSource))
        XCTAssertTrue(snapshot.coverage.issues.contains(.unsupportedFormat))
        try append(piRow("1234abcd", parent: "decafbad", body: #""type":"message","message":{"role":"user","content":"Fixture Pi branch"}"#),
                   to: valid)
        let restored = CodexReplayIngestor(storageURL: storage, layout: .pi, allowsFlatPiSessions: true)
        let session = try XCTUnwrap(restored.scan(root: root, grant: grant, cancellation: cancel).sessions.first { $0.eventCount == 2 })
        XCTAssertTrue(snapshot.sessions.contains { $0.id == session.id && $0.sourceRevision == session.sourceRevision })
        let events = try restored.events(root: root, grant: grant, sessionID: session.id, offset: 0, limit: 2,
                                         expectedSourceRevision: session.sourceRevision, cancellation: cancel)
        XCTAssertEqual(events.map { $0.stepMetadata?.piBranchTransition }, [nil, .differentParent])
        let id = try XCTUnwrap(events.last?.id)
        let excerpts = try restored.excerpts(root: root, grant: grant, sessionID: session.id,
                                            revision: session.sourceRevision, eventIDs: [id], cancellation: cancel)
        XCTAssertEqual(excerpts[id]?.map(\.text), ["Fixture Pi branch"])
    }

    @MainActor
    func testPiFlatReplayNeedsAnAdditionalGrantAndReopensWithThatGrant() async throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.appendingPathComponent("pi-grants-\(UUID())")
        defer { try? fm.removeItem(at: home) }
        let suite = "FlowlightTests.PiReplay.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let storage = home.appendingPathComponent("pi-index.sqlite")
        let official = home.appendingPathComponent(ReplaySourceKind.pi.defaultPath, isDirectory: true)
        let grouped = try piFixture(official)
        let additional = home.appendingPathComponent("picked-sessions", isDirectory: true)
        try fm.createDirectory(at: additional, withIntermediateDirectories: true)
        let flatName = "2026-11-28T12-00-00-000Z_flat-native.jsonl"
        let message = piRow("decafbad", parent: nil, body: #""type":"message","message":{"role":"user","content":"Synthetic Pi session"}"#)
        let flat = Data((piHeader(id: "flat-native") + message).utf8)
        try Data((piHeader() + message).utf8).write(to: grouped)
        try flat.write(to: official.appendingPathComponent(flatName))
        try flat.write(to: additional.appendingPathComponent(flatName))
        func waitUntil(_ condition: () -> Bool) async throws {
            for _ in 0..<250 {
                if condition() { return }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTFail("Timed out waiting for Pi Replay")
        }

        let defaultSource: ReplayFolderStatus
        let custom: ReplaySessionSummary
        do {
            let first = ReplayService(storageURL: storage, persistGrant: true, home: home, defaults: defaults, layout: .pi)
            first.openSessions()
            XCTAssertTrue(first.sessions.isEmpty)
            XCTAssertEqual(first.defaultAccess, .unapproved)
            first.approveDefaultFolder(official)
            try await waitUntil { first.sessions.count == 1 && !first.isAddingFolder }
            defaultSource = try XCTUnwrap(first.sources.first(where: \.isDefault))
            XCTAssertEqual(first.sessions.map(\.sourceID), [defaultSource.id])
            first.addFolder(additional)
            try await waitUntil { first.sessions.count == 2 && !first.isAddingFolder }
            custom = try XCTUnwrap(first.sessions.first { $0.sourceID != defaultSource.id })
        }

        let reopened = ReplayService(storageURL: storage, persistGrant: true, home: home, defaults: defaults, layout: .pi)
        reopened.openSessions()
        try await waitUntil { reopened.sessions.count == 2 && !reopened.isAddingFolder }
        XCTAssertTrue(reopened.sessions.contains { $0.route == custom.route && $0.sourceRevision == custom.sourceRevision })
        reopened.removeFolder(custom.sourceID)
        let revoked = await reopened.events(for: custom.route, expectedSourceRevision: custom.sourceRevision)
        XCTAssertTrue(revoked.isEmpty)
        XCTAssertEqual(reopened.sessions.map(\.sourceID), [defaultSource.id])
    }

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
