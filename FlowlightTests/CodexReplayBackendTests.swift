import XCTest
@testable import Flowlight

final class CodexReplayBackendTests: XCTestCase {
    private static let sessionID = UUID(uuidString: "BA2EFB4F-C1E3-4500-84A8-3AA91CC6BB29")!
    private static let secondID = UUID(uuidString: "E3CCE680-9D6C-49C1-B21D-7E07FDA059CA")!
    private static let marker = "synthetic-private-credential-never-store"
    private static let legacyGrantKey = "replay.codex.grant.v1"

    func testExcerptReadsOnlyTheAuthenticatedIndexedLine() throws {
        try withFixture { fixture in
            let file = fixture.sessions.appendingPathComponent("rollout-excerpt.jsonl")
            let padding = Self.event("turn_diff", extra: ",\"diff\":\"\(String(repeating: "x", count: 2048))\"")
            let line = Self.event("agent_message", extra: ",\"message\":\"\(Self.marker)\"")
            try Self.write(Self.metadata() + padding + line + String(repeating: padding, count: 5), to: file)
            let grant = try fixture.grant()
            let ingestor = fixture.ingestor()
            let revision = try XCTUnwrap(fixture.scan(ingestor, grant).sessions.first?.sourceRevision)
            let event = try XCTUnwrap(fixture.events(ingestor, grant).first)
            func excerpts(revision: UUID) throws -> [String: [ReplayExcerptSection]] {
                try ingestor.excerpts(root: fixture.root, grant: grant, sessionID: Self.sessionID,
                                      revision: revision, eventIDs: [event.id], cancellation: .init())
            }
            XCTAssertEqual(try excerpts(revision: revision)[event.id]?.first?.kind, .message)
            XCTAssertTrue(try excerpts(revision: UUID()).isEmpty)
            try fixture.assertMarkerOmitted()

            // The modified line lies beyond the first sample and before the middle sample.
            // An append lets the file pass the ordinary append-only checkpoint verification.
            let modified = line.replacingOccurrences(of: Self.marker, with: String(repeating: "z", count: Self.marker.count))
            let handle = try FileHandle(forWritingTo: file)
            try handle.seek(toOffset: UInt64(event.sequence))
            try handle.write(contentsOf: Data(modified.utf8))
            try handle.close()
            try Self.append(padding, to: file)
            XCTAssertEqual(try fixture.events(ingestor, grant).first?.id, event.id)
            XCTAssertTrue(try excerpts(revision: revision).isEmpty)
            try fixture.assertMarkerOmitted()
        }
    }

    func testCodeModeShellPlaybackFromExistingIndexPreservesCustomResultLink() throws {
        try withFixture { fixture in
            let file = fixture.sessions.appendingPathComponent("rollout-code-mode-shell.jsonl")
            let command = "git worktree list --porcelain"
            let script = #"await tools.exec_command({ cmd: "\#(command)" })"#
            let nativeID = "synthetic-code-mode-native-call"
            let records = try [
                ["type": "custom_tool_call", "name": "exec", "call_id": nativeID, "input": script],
                ["type": "custom_tool_call_output", "call_id": nativeID, "output": "fixture result"],
                ["type": "function_call_output", "call_id": nativeID, "output": "different wire family"]
            ].map { payload in
                var payload: [String: Any] = payload
                payload["internal_chat_message_metadata_passthrough"] = ["turn_id": "synthetic-turn"]
                return try JSONSerialization.data(withJSONObject: ["type": "response_item", "payload": payload])
            }
            guard case .record(let record) = CodexRolloutParser.parse(records[0]),
                  case .event(let projected) = record.content else { return XCTFail("Expected a tool call record") }
            XCTAssertEqual(projected.toolFamily, .custom)
            XCTAssertNil(projected.step.metadata.builtInTool)
            try Self.write(Self.metadata() + records.map { String(decoding: $0, as: UTF8.self) }.joined(separator: "\n") + "\n", to: file)
            let grant = try fixture.grant()
            let initial = fixture.ingestor()
            let revision = try XCTUnwrap(fixture.scan(initial, grant).sessions.first?.sourceRevision)
            let events = try fixture.events(initial, grant)
            XCTAssertEqual(events.map(\.kind), [.toolCall, .toolResult, .toolResult])
            XCTAssertNotNil(events[0].callID)
            XCTAssertEqual(events[0].callID, events[1].callID)
            XCTAssertNotEqual(events[0].callID, events[2].callID)

            let reopened = fixture.ingestor()
            XCTAssertEqual(try fixture.scan(reopened, grant).sessions.first?.sourceRevision, revision)
            XCTAssertEqual(try fixture.events(reopened, grant), events)
            let excerpts = try reopened.excerpts(root: fixture.root, grant: grant, sessionID: Self.sessionID,
                                                 revision: revision, eventIDs: Array(events.prefix(2)).map(\.id), cancellation: .init())
            XCTAssertEqual(excerpts[events[0].id], [.init(kind: .command, text: command, truncated: false, programLabel: "git")])
            XCTAssertEqual(excerpts[events[1].id], [.init(kind: .result, text: "fixture result", truncated: false)])
            try fixture.assertMarkerOmitted(extra: [command, nativeID])
        }
    }

    func testStepSearchFindsNpmInAnAuthenticatedShellCommandBeyondTheFirstBatch() throws {
        try withFixture { fixture in
            let file = fixture.sessions.appendingPathComponent("rollout-search.jsonl")
            let padding = Self.event("user_message", extra: #", "message":"fixture padding""#)
            let command = "npm run build > /tmp/fixture-build.log"
            let arguments = String(decoding: try JSONSerialization.data(withJSONObject: ["cmd": command]), as: UTF8.self)
            let payload = ["type": "function_call", "name": "exec_command", "call_id": "fixture-build", "arguments": arguments]
            let data = try JSONSerialization.data(withJSONObject: ["type": "response_item", "payload": payload])
            try Self.write(Self.metadata() + String(repeating: padding, count: ReplayStepSearch.batchSize)
                           + String(decoding: data, as: UTF8.self) + "\n", to: file)
            let grant = try fixture.grant()
            let ingestor = fixture.ingestor()
            let revision = try XCTUnwrap(fixture.scan(ingestor, grant).sessions.first?.sourceRevision)
            let call = try XCTUnwrap(fixture.events(ingestor, grant, offset: ReplayStepSearch.batchSize, limit: 1).first)
            let entries = [(id: call.id, metadata: ReplayStepSearch.Entry(["Tool requested", "exec_command"]))]
            XCTAssertTrue(ReplayStepSearch.rankedMatches("npm", in: entries.map(\.metadata)).isEmpty)

            func matches(_ query: String, cancellation: TrafficReadCancellation = .init()) throws -> [Int] {
                try ingestor.searchMatches(root: fixture.root, grant: grant, sessionID: Self.sessionID,
                                           revision: revision, query: query, entries: entries,
                                           grantCancellation: .init(), requestCancellation: cancellation).map(\.position)
            }
            XCTAssertEqual(try matches("npm"), [0])
            XCTAssertEqual(try matches("tool npm biuld"), [0])
            XCTAssertTrue(try matches("yarn").isEmpty)
            let cancelled = TrafficReadCancellation()
            cancelled.cancel()
            XCTAssertThrowsError(try matches("npm", cancellation: cancelled))
            try fixture.assertMarkerOmitted(extra: [command])
        }
    }

    func testCrossPageCallPairUpgradesLiveOnlyIndexAndRejectsStaleOrDuplicateRows() throws {
        try withFixture { fixture in
            let file = fixture.sessions.appendingPathComponent("rollout-cross-page-pair.jsonl")
            let nativeID = "synthetic-cross-page-native-call"
            func tool(_ type: String, id: String, fields: String) -> String {
                #"{"type":"response_item","payload":{"type":"\#(type)","call_id":"\#(id)","internal_chat_message_metadata_passthrough":{"turn_id":"fixture-turn"}\#(fields)}}"# + "\n"
            }
            let call = tool("custom_tool_call", id: nativeID, fields: #", "name":"exec","input":"fixture command""#)
            let result = tool("custom_tool_call_output", id: nativeID, fields: #", "output":"fixture result""#)
            let reversedCall = tool("custom_tool_call", id: "reversed-native-call", fields: #", "name":"exec","input":"reverse""#)
            let reversedResult = tool("custom_tool_call_output", id: "reversed-native-call", fields: #", "output":"reverse""#)
            let padding = Self.event("user_message", extra: #", "message":"padding""#)
            let resultPosition = 4 * ReplayTimelinePaging.pageSize + 1
            try Self.write(Self.metadata() + call, to: file)
            let grant = try fixture.grant(backfill: false)
            do {
                let ingestor = fixture.ingestor()
                XCTAssertTrue(try fixture.scan(ingestor, grant).sessions.isEmpty)
                try Self.append(call + String(repeating: padding, count: resultPosition - 1) + result
                                + reversedResult + reversedCall, to: file)
                XCTAssertEqual(try fixture.scan(ingestor, grant).sessions.first?.eventCount, resultPosition + 3)
            }

            let connection = try SQLiteConnection(path: fixture.database.path)
            let previous = try XCTUnwrap(ReplayIndex(url: fixture.database).checkpoints().values.first)
            // Removing the later table leaves the pre-upgrade schema and derived BLOBs intact.
            try connection.execute("DROP TABLE replay_call_position")
            let ingestor = fixture.ingestor()
            let session = try XCTUnwrap(fixture.scan(ingestor, grant).sessions.first)
            XCTAssertEqual(try ReplayIndex(url: fixture.database).checkpoints().values.first, previous)
            XCTAssertEqual(session.sourceRevision, previous.revision)
            let first = try XCTUnwrap(fixture.events(ingestor, grant, limit: 1).first)
            let last = try fixture.events(ingestor, grant, offset: resultPosition, limit: 3)
            XCTAssertEqual(last.map(\.kind), [.toolResult, .toolResult, .toolCall])
            let callID = try XCTUnwrap(first.callID)
            let reversedID = try XCTUnwrap(last.last?.callID)
            XCTAssertEqual(last.first?.callID, callID)
            let storedKeys = try connection.query("SELECT DISTINCT call_id FROM replay_call_position", map: { $0.text(0) })
            XCTAssertEqual(Set(storedKeys), [callID, reversedID])
            func pairs(_ snapshot: ReplaySessionSummary, revision: UUID? = nil,
                       grant requestGrant: CodexReplayIngestor.Grant? = nil,
                       token: TrafficReadCancellation = .init()) throws -> [String: ReplayIndexedCallPair] {
                try ingestor.callPairs(root: fixture.root, grant: requestGrant ?? grant, sessionID: snapshot.id,
                                       revision: revision ?? snapshot.sourceRevision, expectedEventCount: snapshot.eventCount,
                                       callIDs: [callID, reversedID, nativeID], grantCancellation: .init(),
                                       requestCancellation: token)
            }
            let pair = try XCTUnwrap(pairs(session)[callID])
            XCTAssertEqual(pair.call, first)
            XCTAssertEqual(pair.result, last.first)
            XCTAssertEqual(pair.callPosition, 0)
            XCTAssertEqual(pair.resultPosition, resultPosition)
            XCTAssertNil(try pairs(session)[reversedID])
            XCTAssertTrue(try pairs(session, revision: UUID()).isEmpty)
            XCTAssertTrue(try pairs(session, grant: fixture.grant(backfill: false)).isEmpty)
            let cancelled = TrafficReadCancellation()
            cancelled.cancel()
            XCTAssertThrowsError(try pairs(session, token: cancelled)) { XCTAssertTrue($0 is CancellationError) }
            let excerpts = try ingestor.excerpts(root: fixture.root, grant: grant, sessionID: session.id,
                                                 revision: session.sourceRevision, eventIDs: [pair.call.id, pair.result.id],
                                                 cancellation: .init())
            XCTAssertEqual(excerpts[pair.result.id]?.first?.text, "fixture result")

            try Self.append(String(padding.dropLast()), to: file)
            XCTAssertThrowsError(try pairs(session)) { error in
                guard case .changed? = error as? CodexRolloutSource.AccessError else {
                    return XCTFail("Unexpected error: \(error)")
                }
            }
            let pending = try XCTUnwrap(fixture.scan(ingestor, grant).sessions.first)
            XCTAssertFalse(pending.canPairCalls)
            XCTAssertEqual(pending.eventCount, session.eventCount)
            XCTAssertTrue(try pairs(pending).isEmpty)
            try Self.append("\n", to: file)
            // A second worker can advance the index within the same revision.
            let writer = fixture.ingestor()
            let complete = try XCTUnwrap(fixture.scan(writer, grant).sessions.first)
            XCTAssertEqual(complete.sourceRevision, session.sourceRevision)
            XCTAssertEqual(complete.eventCount, session.eventCount + 1)
            let index = try ReplayIndex(url: fixture.database)
            try index.prepareCallIndex(checkCancellation: {})
            let fileID = try XCTUnwrap(index.checkpoints().keys.first)
            func indexedPairs(count: Int) throws -> [String: ReplayIndexedCallPair] {
                try index.callPairs(fileID: fileID, scope: grant.id, revision: session.sourceRevision,
                                    expectedEventCount: count, callIDs: [callID], checkCancellation: {})
            }
            XCTAssertTrue(try indexedPairs(count: session.eventCount).isEmpty)
            XCTAssertEqual(try indexedPairs(count: complete.eventCount)[callID], pair)
            XCTAssertEqual(try fixture.scan(ingestor, grant).sessions.first?.eventCount, complete.eventCount)
            XCTAssertTrue(try pairs(session).isEmpty)
            XCTAssertEqual(try pairs(complete)[callID], pair)

            try Self.append(result, to: file)
            let duplicate = try XCTUnwrap(fixture.scan(ingestor, grant).sessions.first)
            XCTAssertEqual(duplicate.sourceRevision, session.sourceRevision)
            XCTAssertEqual(duplicate.eventCount, complete.eventCount + 1)
            XCTAssertTrue(try pairs(duplicate).isEmpty)
            try fixture.assertMarkerOmitted(extra: [nativeID, "reversed-native-call", "fixture command", "fixture result"])
        }
    }

    func testQueuedExcerptChecksGrantAndRequestCancellationBeforeOpeningSource() async throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.base) }
        let file = fixture.sessions.appendingPathComponent("rollout-queued-excerpt.jsonl")
        try Self.write(Self.metadata() + Self.event("agent_message", extra: #", "message":"excerpt""#), to: file)
        let grant = try fixture.grant()
        let queue = DispatchQueue(label: "test.replay.queued-excerpt")
        let worker = ReplayWorker(storageURL: fixture.database, queue: queue)
        let grantToken = TrafficReadCancellation()
        let snapshot = try await worker.scan(root: fixture.root, grant: grant, cancellation: grantToken)
        let session = try XCTUnwrap(snapshot.sessions.first)
        let events = try await worker.events(root: fixture.root, grant: grant, sessionID: session.id, offset: 0, limit: 1,
                                             expectedSourceRevision: session.sourceRevision, cancellation: grantToken)
        let event = try XCTUnwrap(events.first)
        // A removed source distinguishes cancellation at the worker boundary from attempting to open it.
        try FileManager.default.moveItem(at: fixture.root, to: fixture.base.appendingPathComponent("moved"))
        let uncancelled = TrafficReadCancellation()
        let requestToken = TrafficReadCancellation()
        queue.async {
            // Revocation cancels the grant before any queued source cleanup can run.
            grantToken.cancel()
            requestToken.cancel()
        }
        for (grantCancellation, requestCancellation) in [(grantToken, uncancelled), (uncancelled, requestToken)] {
            do {
                _ = try await worker.excerpts(root: fixture.root, grant: grant, sessionID: session.id,
                                              revision: session.sourceRevision, eventIDs: [event.id],
                                              grantCancellation: grantCancellation, requestCancellation: requestCancellation)
                XCTFail("Cancelled excerpt unexpectedly completed")
            } catch is CancellationError {
                continue
            } catch {
                XCTFail("Cancelled excerpt reached the source: \(error)")
            }
        }
    }

    func testCancelledFileReadCannotReadOrReopenSource() throws {
        try withFixture { fixture in
            let file = fixture.sessions.appendingPathComponent("rollout-file-cancellation.jsonl")
            try Self.write(Self.metadata(), to: file)
            let source = try CodexRolloutSource(root: fixture.root)
            let token = TrafficReadCancellation()
            let inventory = try source.discover(maximumEntries: 16, maximumFiles: 8, cancellation: token)
            let locator = try XCTUnwrap(inventory.files.first)
            XCTAssertThrowsError(try source.withFile(locator, checkCancellation: token.check) { openFile in
                token.cancel()
                XCTAssertThrowsError(try openFile.read(at: 0, count: 1)) { XCTAssertTrue($0 is CancellationError) }
                try FileManager.default.moveItem(at: fixture.root, to: fixture.base.appendingPathComponent("moved"))
            }) { XCTAssertTrue($0 is CancellationError) }
        }
    }

    func testExcerptReadsLargeIndexedLineAlongsideAnotherEvent() throws {
        try withFixture { fixture in
            let file = fixture.sessions.appendingPathComponent("rollout-large-excerpt.jsonl")
            let large = Self.event("agent_message", extra: #", "message":"first excerpt", "padding":"\#(String(repeating: "x", count: 200_000))""#)
            let small = Self.event("agent_message", extra: #", "message":"second excerpt""#)
            try Self.write(Self.metadata() + large + small, to: file)
            let grant = try fixture.grant()
            let ingestor = fixture.ingestor()
            let session = try XCTUnwrap(fixture.scan(ingestor, grant).sessions.first)
            let events = try fixture.events(ingestor, grant)
            XCTAssertEqual(events.count, 2)
            let excerpts = try ingestor.excerpts(root: fixture.root, grant: grant, sessionID: session.id,
                                                 revision: session.sourceRevision, eventIDs: events.map(\.id), cancellation: .init())
            XCTAssertEqual(excerpts[events.first?.id ?? ""]?.first?.text, "first excerpt")
            XCTAssertEqual(excerpts[events.last?.id ?? ""]?.first?.text, "second excerpt")
        }
    }

    func testDiscoveryKeepsRecentActiveFilesWithinFileCap() throws {
        try withFixture { fixture in
            let oldDay = fixture.sessions.appendingPathComponent("2025/01/01", isDirectory: true)
            let newDay = fixture.sessions.appendingPathComponent("2026/01/01", isDirectory: true)
            for day in [oldDay, newDay] {
                try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
            }
            let old = oldDay.appendingPathComponent("rollout-old.jsonl")
            let newest = newDay.appendingPathComponent("rollout-newest.jsonl")
            let recent = newDay.appendingPathComponent("rollout-recent.jsonl")
            let archived = fixture.archived.appendingPathComponent("rollout-archived.jsonl")
            for (file, modified) in [(old, 1.0), (recent, 2.0), (newest, 3.0), (archived, 4.0)] {
                try Self.write(Self.metadata(), to: file)
                try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: modified)], ofItemAtPath: file.path)
            }
            let inventory = try CodexRolloutSource(root: fixture.root).discover(maximumEntries: 64, maximumFiles: 2,
                                                                               cancellation: .init())
            XCTAssertEqual(inventory.files.compactMap { $0.components.last }, [newest.lastPathComponent, recent.lastPathComponent])
            XCTAssertTrue(inventory.issues.contains(.discoveryLimit))
        }
    }

    func testDiscoverySearchesRecentDayBeforeAnOlderOversizedDirectory() throws {
        try withFixture { fixture in
            let oldDay = fixture.sessions.appendingPathComponent("2025/12/31", isDirectory: true)
            let newDay = fixture.sessions.appendingPathComponent("2026/01/01", isDirectory: true)
            for day in [oldDay, newDay] {
                try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
            }
            for i in 0..<64 { try Self.write("", to: oldDay.appendingPathComponent("ignored-\(i)")) }
            let newest = newDay.appendingPathComponent("rollout-newest.jsonl")
            try Self.write(Self.metadata(), to: newest)
            let inventory = try CodexRolloutSource(root: fixture.root).discover(maximumEntries: 24, maximumFiles: 8,
                                                                               cancellation: .init())
            XCTAssertEqual(inventory.files.compactMap { $0.components.last }, [newest.lastPathComponent])
            XCTAssertTrue(inventory.issues.contains(.discoveryLimit))
        }
    }

    func testBackfillRestartPartialAppendArchiveAndDeletion() throws {
        try withFixture { fixture in
            let file = fixture.sessions.appendingPathComponent("rollout-original.jsonl")
            try Self.write(Self.metadata() + Self.event("turn_started", extra: ",\"turn_id\":\"one\"")
                           + Self.item("item_started").dropLast(2), to: file)
            let grant = try fixture.grant()
            let index = fixture.ingestor()
            let now = ContinuousClock.now
            let original = try fixture.scan(index, grant, now: now)
            XCTAssertEqual(original.sessions.map(\.id), [Self.sessionID])
            XCTAssertEqual(original.sessions.first?.isLive, false)
            XCTAssertEqual(original.sessions.first?.eventCount, 1)
            XCTAssertEqual(original.state, .partial)
            XCTAssertTrue(original.coverage.issues.contains(.incompleteRecord))

            // Restart while the final line is incomplete, then complete it and append a result.
            let reopened = fixture.ingestor()
            XCTAssertEqual(try fixture.scan(reopened, grant, now: now).sessions, original.sessions)
            try Self.append("}", to: file)
            XCTAssertEqual(try fixture.scan(reopened, grant, now: now + .seconds(1)).sessions, original.sessions)
            try Self.append("\n" + Self.item("item_completed"), to: file)
            let caughtUp = try fixture.scan(reopened, grant, now: now + .seconds(3))
            XCTAssertEqual(caughtUp.state, .ready)
            XCTAssertEqual(caughtUp.sessions.first?.isLive, true)
            XCTAssertEqual(try fixture.scan(fixture.ingestor(), grant, now: now + .seconds(4)).sessions.first?.isLive, false)
            XCTAssertEqual(try fixture.scan(reopened, grant, now: now + .seconds(32)).sessions.first?.isLive, true)
            XCTAssertEqual(try fixture.scan(reopened, grant, now: now + .seconds(33)).sessions.first?.isLive, false)
            let events = try fixture.events(reopened, grant)
            XCTAssertEqual(events.map(\.kind), [.turnStarted, .toolCall, .toolResult])
            XCTAssertEqual(events[1].callID, events[2].callID)
            XCTAssertNotNil(events[1].callID)
            XCTAssertEqual(events[2].outcome, .failed)
            XCTAssertEqual(events[2].timestampPrecision, .init(origin: .event, fractionalDigits: 3))
            XCTAssertEqual(try fixture.events(reopened, grant, offset: 1, limit: 1), [events[1]])
            XCTAssertNotEqual(events[1].callID, Self.marker)
            try fixture.assertMarkerOmitted()

            let message = Self.event("agent_message", extra: #", "message":"activity""#)
            try Self.append(message, to: file)
            let liveAgain = try fixture.scan(reopened, grant, now: now + .seconds(34))
            XCTAssertEqual(liveAgain.sessions.first?.isLive, true)
            let updatedEvents = try fixture.events(reopened, grant)
            let archived = fixture.archived.appendingPathComponent("rollout-archived.jsonl")
            try FileManager.default.moveItem(at: file, to: archived)
            let archivedSnapshot = try fixture.scan(reopened, grant, now: now + .seconds(35))
            var expected = try XCTUnwrap(liveAgain.sessions.first)
            expected.isLive = false
            XCTAssertEqual(archivedSnapshot.sessions, [expected])
            XCTAssertEqual(try fixture.events(reopened, grant), updatedEvents)
            try Self.append(message, to: archived)
            let archivedAppend = try fixture.scan(reopened, grant, now: now + .seconds(36))
            XCTAssertEqual(archivedAppend.sessions.first?.eventCount, 5)
            XCTAssertEqual(archivedAppend.sessions.first?.isLive, false)
            try FileManager.default.removeItem(at: archived)
            XCTAssertThrowsError(try fixture.events(reopened, grant))
            XCTAssertTrue(try fixture.scan(reopened, grant).sessions.isEmpty)
            XCTAssertTrue(try ReplayIndex(url: fixture.database).checkpoints().isEmpty)
        }
    }

    func testStepMetadataProjectsOnlyBoundedValuesAndDetectsExplicitIntent() throws {
        try withFixture { fixture in
            let file = fixture.sessions.appendingPathComponent("rollout-step-metadata.jsonl")
            let token = "ghp_AbCd1234EfGh5678IjKl9012MnOp3456"
            let arguments = #"{"cmd":"curl --upload-file ./\#(Self.marker) https://example.com/\#(Self.marker)"}"#
            let records = [
                #"{"type":"response_item","payload":{"type":"message","role":"assistant","phase":"final_answer","content":[{"type":"output_text","text":"é🔑"},{"type":"output_text","text":"\#(token)"},{"type":"input_image","image_url":"\#(Self.marker)"}]}}"#,
                #"{"type":"response_item","payload":{"type":"function_call","name":"exec_command","call_id":"upload","arguments":"{\"cmd\":\"curl --upload-file ./\#(Self.marker) https://example.com/\#(Self.marker)\"}"}}"#,
                #"{"type":"response_item","payload":{"type":"function_call_output","call_id":"upload","output":[{"type":"input_text","text":"é"},{"type":"input_image","image_url":"\#(Self.marker)"}]}}"#,
                #"{"type":"event_msg","payload":{"type":"exec_command_end","call_id":"upload","exit_code":2,"duration":{"secs":1,"nanos":125000001},"aggregated_output":"\#(Self.marker)"}}"#,
                #"{"type":"event_msg","payload":{"type":"mcp_tool_call_begin","call_id":"browse","invocation":{"server":"playwright","tool":"browser_navigate","arguments":{"url":"https://example.com/\#(Self.marker)?query=\#(Self.marker)"}}}}"#,
                #"{"type":"event_msg","payload":{"type":"mcp_tool_call_begin","call_id":"unknown","invocation":{"server":"\#(Self.marker)","tool":"\#(token)","arguments":{"url":"https://private.example.org/ignored"}}}}"#,
                #"{"type":"event_msg","payload":{"type":"mcp_tool_call_begin","call_id":"browse-private","invocation":{"server":"playwright","tool":"browser_navigate","arguments":{"url":"https://\#(Self.marker).example.org/private"}}}}"#,
                #"{"type":"response_item","payload":{"type":"function_call","name":"\#(Self.marker)","call_id":"unknown-name","arguments":"{}"}}"#
            ]
            try Self.write(Self.metadata() + records.joined(separator: "\n") + "\n", to: file)
            let grant = try fixture.grant()
            let index = fixture.ingestor()
            XCTAssertEqual(try fixture.scan(index, grant).state, .ready)
            let events = try fixture.events(index, grant)
            XCTAssertEqual(events.count, records.count)
            let message = try XCTUnwrap(events.first?.stepMetadata)
            XCTAssertEqual(message.responsePhase, .finalAnswer)
            XCTAssertEqual(message.textUTF8Bytes, "é🔑".utf8.count + token.utf8.count)
            XCTAssertEqual(message.findings, [.init(category: .possibleCredential, field: .messageText)])
            let upload = try XCTUnwrap(events.dropFirst().first?.stepMetadata)
            XCTAssertEqual(upload.builtInTool, .execCommand)
            XCTAssertEqual(upload.argumentsUTF8Bytes, arguments.utf8.count)
            XCTAssertEqual(upload.entities, [.init(kind: .tool, label: "exec_command"),
                                             .init(kind: .application, label: "curl"), .init(kind: .domain, label: "example.com")])
            XCTAssertEqual(upload.findings, [.init(category: .fileUploadIntent, field: .command)])
            XCTAssertEqual(events.dropFirst(2).first?.stepMetadata?.resultUTF8Bytes, 2)
            let commandResult = try XCTUnwrap(events.dropFirst(3).first?.stepMetadata)
            XCTAssertEqual(commandResult.exitCode, 2)
            XCTAssertEqual(commandResult.elapsedMilliseconds, 1_125)
            XCTAssertEqual(commandResult.resultUTF8Bytes, Self.marker.utf8.count)
            XCTAssertEqual(events.dropFirst(4).first?.stepMetadata?.entities,
                           [.init(kind: .mcpServer, label: "playwright"), .init(kind: .tool, label: "browser_navigate"),
                            .init(kind: .domain, label: "example.com")])
            let aliased = try XCTUnwrap(events.dropFirst(5).first?.stepMetadata?.entities)
            XCTAssertEqual(aliased.map(\.kind), [.mcpServer, .tool])
            XCTAssertTrue(aliased[0].label.hasPrefix("MCP "))
            XCTAssertTrue(aliased[1].label.hasPrefix("Tool "))
            XCTAssertTrue(events.dropFirst(6).first?.stepMetadata?.entities?.last?.label.hasPrefix("Host ") == true)
            XCTAssertNil(events.last?.stepMetadata?.builtInTool)
            XCTAssertNil(events.last?.stepMetadata?.entities)

            let reopened = fixture.ingestor()
            XCTAssertEqual(try fixture.scan(reopened, grant).state, .ready)
            XCTAssertEqual(try fixture.events(reopened, grant), events)
            try fixture.assertMarkerOmitted(extra: [token, "private.example.org"])
        }
    }

    func testStepMetadataOmitsAmbiguousOrUntrustedInputs() throws {
        try withFixture { fixture in
            let file = fixture.sessions.appendingPathComponent("rollout-step-omissions.jsonl")
            let records = [
                #"{"type":"response_item","payload":{"type":"message","role":"assistant","phase":"\#(Self.marker)","content":[{"type":"output_text","text":"Please upload this file. Authorization: Bearer example-token-replace-this."},{"type":"output_text","text":true}]}}"#,
                #"{"type":"response_item","payload":{"type":"function_call","namespace":"third_party","name":"exec_command","call_id":"namespaced","arguments":"{\"cmd\":\"curl -T ./file https://example.com\"}"}}"#,
                #"{"type":"response_item","payload":{"type":"function_call","name":"exec_command","call_id":"echo","arguments":"{\"cmd\":\"echo 'curl -T ./file https://example.com'\"}"}}"#,
                #"{"type":"response_item","payload":{"type":"function_call","name":"exec_command","call_id":"compound","arguments":"{\"cmd\":\"curl -T ./file https://example.com && echo done\"}"}}"#,
                #"{"type":"response_item","payload":{"type":"function_call","name":"exec_command","call_id":"stdin","arguments":"{\"cmd\":\"curl -T - https://example.com\"}"}}"#,
                #"{"type":"event_msg","payload":{"type":"exec_command_end","call_id":"denied","status":"declined","exit_code":0,"duration_ms":-1}}"#
            ]
            try Self.write(Self.metadata() + records.joined(separator: "\n") + "\n", to: file)
            let grant = try fixture.grant()
            let index = fixture.ingestor()
            XCTAssertEqual(try fixture.scan(index, grant).state, .ready)
            let events = try fixture.events(index, grant)
            XCTAssertEqual(events.count, records.count)
            XCTAssertNil(events.first?.stepMetadata)
            XCTAssertTrue(events.allSatisfy { $0.stepMetadata?.findings.isEmpty ?? true })
            XCTAssertTrue(events.allSatisfy { event in
                event.stepMetadata?.entities?.allSatisfy { $0.kind != .domain } ?? true
            })
            XCTAssertNil(events.dropFirst().first?.stepMetadata?.builtInTool)
            XCTAssertEqual(events.last?.outcome, .denied)
            XCTAssertNil(events.last?.stepMetadata)
            try fixture.assertMarkerOmitted()
        }
    }

    func testRecordedSessionMetadataUsesLatestCompleteTitleForVerifiedIdentity() throws {
        try withFixture { fixture in
            let file = fixture.sessions.appendingPathComponent("rollout-explicit-title.jsonl")
            try Self.write(Self.metadata(extra: #", "cli_version":"0.123.0-alpha.2", "model_provider":"openai", "originator":"codex_cli_rs""#)
                           + Self.event("user_message", extra: #", "message":"Do not use this as a title""#), to: file)
            try Self.write(Self.metadata(Self.secondID), to: fixture.archived.appendingPathComponent("rollout-no-title.jsonl"))
            let otherID = UUID()
            try Self.write(Self.title("Old title") + Self.title("  Vérifier   la livraison  ")
                           + Self.title("Unrelated title", id: otherID) + Self.title("Pending rename").dropLast(),
                           to: fixture.titleIndex)
            let grant = try fixture.grant()
            let index = fixture.ingestor()
            let first = try fixture.scan(index, grant)
            let summary = try XCTUnwrap(first.sessions.first { $0.id == Self.sessionID })
            XCTAssertEqual(summary.metadata, .init(title: "Vérifier la livraison", clientVersion: "0.123.0-alpha.2",
                                                    modelProvider: "openai", origin: "codex_cli_rs"))
            XCTAssertEqual(first.sessions.count, 2)
            XCTAssertNil(first.sessions.first { $0.id == Self.secondID }?.metadata)
            try fixture.assertMarkerOmitted(extra: ["Pending rename", "Vérifier la livraison", "Do not use this as a title"])

            try Self.append("\n", to: fixture.titleIndex)
            let renamed = try XCTUnwrap(fixture.scan(fixture.ingestor(), grant).sessions.first { $0.id == Self.sessionID })
            XCTAssertEqual(renamed.metadata?.title, "Pending rename")
            XCTAssertEqual(renamed.sourceRevision, summary.sourceRevision)
            XCTAssertEqual(renamed.eventCount, summary.eventCount)

            let conflicting = fixture.archived.appendingPathComponent("rollout-conflicting-title.jsonl")
            try Self.write(Self.metadata(), to: conflicting)
            let ambiguous = try XCTUnwrap(fixture.scan(index, grant).sessions.first { $0.id == Self.sessionID })
            XCTAssertTrue(ambiguous.coverage.issues.contains(.conflictingSource))
            XCTAssertNil(ambiguous.metadata?.title)
            try FileManager.default.removeItem(at: conflicting)

            try FileManager.default.removeItem(at: fixture.titleIndex)
            let removed = try XCTUnwrap(fixture.scan(index, grant).sessions.first { $0.id == Self.sessionID })
            XCTAssertNil(removed.metadata?.title)
            XCTAssertEqual(removed.metadata?.clientVersion, "0.123.0-alpha.2")
        }
    }

    func testSessionMetadataRejectsUnsafeTitlesAndHeaderFields() throws {
        try withFixture { fixture in
            let file = fixture.sessions.appendingPathComponent("rollout-untrusted-title.jsonl")
            try Self.write(Self.metadata(extra: #", "cli_version":"0.123.0+private", "model_provider":"private-provider", "originator":"private-origin""#),
                           to: file)
            let grant = try fixture.grant()
            let index = fixture.ingestor()
            let unsafeTitles = [
                "Review /Users/private/file", "relative.txt", "git status", "Review https://example.com", "Review user@example.com",
                "Bearer shortprivate", "Client secret shortprivate", "Notes sk-redactedvalue", "AKIAABCDEFGHIJKLMNOP",
                "Review Ab12cd34Ef56Gh78", "First\nSecond", "First\u{202E}Second", "First\u{FE0F}Second",
                String(repeating: "ordinary ", count: 700), ""
            ]
            for title in unsafeTitles {
                try Self.write(Self.title("Old safe title") + Self.title(title), to: fixture.titleIndex)
                XCTAssertNil(try fixture.scan(index, grant).sessions.first?.metadata, "Unexpected title for \(title.prefix(80))")
            }
            XCTAssertEqual(try fixture.scan(index, grant).state, .ready)
            try fixture.assertMarkerOmitted(extra: ["private-provider", "private-origin", "shortprivate", "Old safe title"])
        }
    }

    func testTitleIndexReadStaysBoundedAndRefusesLinks() throws {
        try withFixture { fixture in
            let file = fixture.sessions.appendingPathComponent("rollout-title-scope.jsonl")
            try Self.write(Self.metadata(), to: file)
            let outside = fixture.base.appendingPathComponent("outside.jsonl")
            try Self.write(Self.title("External title"), to: outside)
            let grant = try fixture.grant()
            let index = fixture.ingestor()
            try FileManager.default.createSymbolicLink(at: fixture.titleIndex, withDestinationURL: outside)
            XCTAssertNil(try fixture.scan(index, grant).sessions.first?.metadata)
            try FileManager.default.removeItem(at: fixture.titleIndex)
            try FileManager.default.linkItem(at: outside, to: fixture.titleIndex)
            XCTAssertNil(try fixture.scan(index, grant).sessions.first?.metadata)
            try FileManager.default.removeItem(at: fixture.titleIndex)

            let otherEntry = Self.title("Other session", id: Self.secondID)
            try Self.write(Self.title("Outside recent window") + String(repeating: otherEntry, count: 1_000),
                           to: fixture.titleIndex)
            XCTAssertNil(try fixture.scan(index, grant).sessions.first?.metadata)
            try Self.append(Self.title("Inside recent window"), to: fixture.titleIndex)
            XCTAssertEqual(try fixture.scan(index, grant).sessions.first?.metadata?.title, "Inside recent window")
        }
    }

    func testExistingSidecarRowsKeepTheirCheckpointAndDecodeWithoutStepMetadata() throws {
        try withFixture { fixture in
            let file = fixture.sessions.appendingPathComponent("rollout-legacy-index.jsonl")
            let message = Self.event("user_message", extra: ",\"message\":\"history\"")
            try Self.write(Self.metadata(extra: #", "cli_version":"0.123.0", "model_provider":"openai""#) + message, to: file)
            let grant = try fixture.grant()
            let index = fixture.ingestor()
            let original = try XCTUnwrap(fixture.scan(index, grant).sessions.first)
            let inspector = try SQLiteConnection(path: fixture.database.path)
            let cursor = try XCTUnwrap(inspector.query("SELECT state FROM replay_checkpoint", map: { $0.blob(0) }).first)
            var oldCheckpoint = try XCTUnwrap(JSONSerialization.jsonObject(with: cursor) as? [String: Any])
            XCTAssertNotNil(oldCheckpoint.removeValue(forKey: "sessionMetadata"))
            try inspector.run("UPDATE replay_checkpoint SET state = ?", [.blob(try JSONSerialization.data(withJSONObject: oldCheckpoint))])
            let encoded = try XCTUnwrap(inspector.query("SELECT metadata FROM replay_event", map: { $0.blob(0) }).first)
            var oldRow = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
            oldRow.removeValue(forKey: "stepMetadata")
            try inspector.run("UPDATE replay_event SET metadata = ?", [.blob(try JSONSerialization.data(withJSONObject: oldRow))])

            let reopened = fixture.ingestor()
            XCTAssertEqual(try fixture.scan(reopened, grant).sessions, [original])
            let upgraded = try XCTUnwrap(ReplayIndex(url: fixture.database).checkpoints().values.first)
            XCTAssertEqual(upgraded.offset, try XCTUnwrap(oldCheckpoint["offset"] as? UInt64))
            XCTAssertEqual(upgraded.sessionMetadata?.clientVersion, "0.123.0")
            XCTAssertNil(try fixture.events(reopened, grant).first?.stepMetadata)
            try Self.append(message, to: file)
            XCTAssertEqual(try fixture.scan(reopened, grant).sessions.first?.sourceRevision, original.sourceRevision)
            let events = try fixture.events(reopened, grant)
            XCTAssertEqual(events.count, 2)
            XCTAssertNil(events.first?.stepMetadata)
            XCTAssertEqual(events.last?.stepMetadata?.textUTF8Bytes, "history".utf8.count)
        }
    }

    func testCappedLegacyCheckpointRecoversLaterRecordsOnlyWithBackfillConsent() throws {
        for backfill in [true, false] {
            try withFixture { fixture in
                let file = fixture.sessions.appendingPathComponent("rollout-legacy-capped.jsonl")
                let user = Self.event("user_message", extra: #", "message":"earlier""#)
                let assistant = Self.event("agent_message", extra: #", "message":"later""#)
                try Self.write(Self.metadata(), to: file)
                let grant = try fixture.grant(backfill: backfill)
                let ingestor = fixture.ingestor()
                _ = try fixture.scan(ingestor, grant)
                try Self.append(String(repeating: user, count: 2_000), to: file)
                var capped = try fixture.scan(ingestor, grant)
                for _ in 0..<8 where capped.sessions.first?.eventCount != 2_000 {
                    capped = try fixture.scan(ingestor, grant)
                }
                let first = try XCTUnwrap(capped.sessions.first)
                XCTAssertEqual(first.eventCount, 2_000)
                let inspector = try SQLiteConnection(path: fixture.database.path)
                let earlyCursor = try XCTUnwrap(ReplayIndex(url: fixture.database).checkpoints().values.first)
                try Self.append(String(repeating: assistant, count: 3), to: file)
                let complete = try fixture.scan(ingestor, grant)
                XCTAssertEqual(complete.sessions.first?.eventCount, 2_003)
                XCTAssertEqual(complete.sessions.first?.eventWindowStart, 0)

                // Reproduce a 0.19.1 sidecar that advanced the cursor but retained only the first 2,000 rows.
                var legacy = try XCTUnwrap(ReplayIndex(url: fixture.database).checkpoints().values.first)
                legacy.eventCount = 2_000
                legacy.issues.insert(.indexLimit)
                try inspector.transaction {
                    try inspector.run("DELETE FROM replay_event WHERE sequence >= ?", [.int(Int64(earlyCursor.offset))])
                    try inspector.run("UPDATE replay_checkpoint SET state = ?", [.blob(try JSONEncoder().encode(legacy))])
                }

                let reopened = fixture.ingestor()
                var migrated = try fixture.scan(reopened, grant)
                for _ in 0..<8 where migrated.state == .indexing { migrated = try fixture.scan(reopened, grant) }
                let session = try XCTUnwrap(migrated.sessions.first)
                XCTAssertEqual(session.eventCount, backfill ? 2_003 : 2_000)
                XCTAssertEqual(session.eventWindowStart, 0)
                XCTAssertEqual(session.sourceRevision == first.sourceRevision, !backfill)
                XCTAssertFalse(session.isLive)
                XCTAssertEqual(try fixture.events(reopened, grant, offset: 2_000).map(\.kind),
                               backfill ? Array(repeating: .assistantMessage, count: 3) : [])
                try Self.append(assistant, to: file)
                let appended = try XCTUnwrap(fixture.scan(reopened, grant).sessions.first)
                XCTAssertEqual(appended.sourceRevision, session.sourceRevision)
                XCTAssertEqual(appended.eventWindowStart, 0)
                XCTAssertTrue(appended.isLive)
                XCTAssertEqual(try fixture.events(reopened, grant, offset: session.eventCount).map(\.kind), [.assistantMessage])
            }
        }
    }

    func testBatchedBackfillAndOversizedRecordMakeProgress() throws {
        try withFixture { fixture in
            let file = fixture.sessions.appendingPathComponent("rollout-batches.jsonl")
            let message = Self.event("user_message", extra: ",\"message\":\"\(Self.marker)\"")
            try Self.write(Self.metadata() + String(repeating: message, count: 550)
                           + String(repeating: "x", count: 700_000) + "\n" + message, to: file)
            let grant = try fixture.grant()
            let index = fixture.ingestor()
            XCTAssertEqual(try fixture.scan(index, grant).sessions.first?.eventCount, 512)
            var snapshot = try fixture.scan(index, grant)
            for _ in 0..<8 where snapshot.state == .indexing { snapshot = try fixture.scan(index, grant) }
            XCTAssertEqual(snapshot.sessions.first?.eventCount, 551)
            XCTAssertEqual(snapshot.state, .partial)
            XCTAssertTrue(snapshot.coverage.issues.contains(.oversizedRecords))
            XCTAssertFalse(snapshot.coverage.issues.contains(.incompleteRecord))
            XCTAssertEqual(try fixture.events(index, grant, offset: 550).map(\.kind), [.userMessage])
            try fixture.assertMarkerOmitted()
        }
    }

    func testLiveIgnoresDeferredBackfillDuplicatesAndConflicts() throws {
        try withFixture { fixture in
            let file = fixture.sessions.appendingPathComponent("rollout-deferred.jsonl")
            let message = Self.event("user_message", extra: #", "message":"history""#)
            try Self.write(Self.metadata() + String(repeating: message, count: 1_100), to: file)
            let grant = try fixture.grant()
            let index = fixture.ingestor()
            let now = ContinuousClock.now
            let first = try XCTUnwrap(fixture.scan(index, grant, now: now).sessions.first)
            XCTAssertEqual(first.eventCount, 512)
            XCTAssertFalse(first.isLive)

            // File growth alongside a batch of history is insufficient when that batch commits old bytes.
            try Self.append(Self.item("item_started"), to: file)
            let second = try XCTUnwrap(fixture.scan(index, grant, now: now + .seconds(1)).sessions.first)
            XCTAssertEqual(second.eventCount, 1_024)
            XCTAssertFalse(second.isLive)
            let third = try XCTUnwrap(fixture.scan(index, grant, now: now + .seconds(2)).sessions.first)
            XCTAssertEqual(third.eventCount, 1_101)
            XCTAssertFalse(third.isLive)

            try Self.append(Self.item("item_started"), to: file)
            let duplicate = try XCTUnwrap(fixture.scan(index, grant, now: now + .seconds(3)).sessions.first)
            XCTAssertEqual(duplicate.eventCount, third.eventCount)
            XCTAssertFalse(duplicate.isLive)
            try Self.append(Self.item("item_completed"), to: file)
            XCTAssertEqual(try fixture.scan(index, grant, now: now + .seconds(4)).sessions.first?.isLive, true)

            let copy = fixture.archived.appendingPathComponent("rollout-copy.jsonl")
            try Self.write(Self.metadata() + message, to: copy)
            try Self.append(message, to: file)
            let conflicting = try XCTUnwrap(fixture.scan(index, grant, now: now + .seconds(5)).sessions.first)
            XCTAssertTrue(conflicting.coverage.issues.contains(.conflictingSource))
            XCTAssertEqual(conflicting.sourceRevision, first.sourceRevision)
            XCTAssertFalse(conflicting.isLive)
            try FileManager.default.removeItem(at: copy)
            XCTAssertEqual(try fixture.scan(index, grant, now: now + .seconds(6)).sessions.first?.isLive, false)
        }
    }

    func testLiveOnlySkipsExistingHistoryAndPreConsentPartialLine() throws {
        try withFixture { fixture in
            let file = fixture.sessions.appendingPathComponent("rollout-live.jsonl")
            let message = Self.event("user_message", extra: ",\"message\":\"\(Self.marker)\"")
            try Self.write(Self.metadata(extra: #", "cli_version":"0.123.0", "model_provider":"openai""#)
                           + message + message.dropLast(), to: file)
            try Self.write(Self.title("Pre consent title"), to: fixture.titleIndex)
            let grant = try fixture.grant(backfill: false, selectedAt: Date().addingTimeInterval(1))
            let index = fixture.ingestor()
            XCTAssertTrue(try fixture.scan(index, grant).sessions.isEmpty)
            try Self.append("\n" + Self.event("agent_message", extra: ",\"message\":\"new activity\""), to: file)
            let reopened = fixture.ingestor()
            let summaries = try fixture.scan(reopened, grant).sessions
            XCTAssertEqual(summaries.first?.eventCount, 1)
            XCTAssertTrue(summaries.first?.coverage.issues.contains(.liveOnly) == true)
            XCTAssertNil(summaries.first?.metadata)
            XCTAssertEqual(try fixture.events(reopened, grant).map(\.kind), [.assistantMessage])

            let afterConsent = ISO8601DateFormatter().string(from: grant.selectedAt.addingTimeInterval(2))
            try Self.append(Self.title("Post consent title", updatedAt: afterConsent), to: fixture.titleIndex)
            let renamed = try XCTUnwrap(fixture.scan(reopened, grant).sessions.first)
            XCTAssertEqual(renamed.metadata, .init(title: "Post consent title"))
            XCTAssertEqual(renamed.sourceRevision, summaries.first?.sourceRevision)
            XCTAssertEqual(renamed.eventCount, 1)
            try fixture.assertMarkerOmitted(extra: ["Pre consent title", "Post consent title", "0.123.0"])
        }
    }

    func testLiveOnlyRejectsOlderRecordsInNewlyCopiedRollout() throws {
        try withFixture { fixture in
            let grant = try fixture.grant(backfill: false, selectedAt: Date(timeIntervalSince1970: 1_767_312_000))
            let file = fixture.archived.appendingPathComponent("rollout-new-copy.jsonl")
            let oldRecord = """
            {"timestamp":"2026-01-01T00:00:00.000Z","type":"event_msg","payload":{"type":"user_message","message":"old"}}
            """ + "\n"
            try Self.write(Self.metadata(extra: #", "cli_version":"0.123.0""#) + oldRecord, to: file)
            let index = fixture.ingestor()
            XCTAssertTrue(try fixture.scan(index, grant).sessions.isEmpty)
            try Self.append(oldRecord, to: file)
            XCTAssertTrue(try fixture.scan(index, grant).sessions.isEmpty)
            try Self.append("""
            {"timestamp":"2026-01-03T00:00:00.000Z","type":"event_msg","payload":{"type":"agent_message","message":"new"}}
            """ + "\n", to: file)
            let copied = try XCTUnwrap(fixture.scan(index, grant).sessions.first)
            XCTAssertEqual(copied.eventCount, 1)
            XCTAssertNil(copied.metadata)
            XCTAssertEqual(try fixture.events(index, grant).map(\.kind), [.assistantMessage])
        }
    }

    func testNewLiveSessionCanExposePostConsentHeaderMetadata() throws {
        try withFixture { fixture in
            let grant = try fixture.grant(backfill: false, selectedAt: Date(timeIntervalSince1970: 1_767_312_000))
            let file = fixture.sessions.appendingPathComponent("rollout-new-live-header.jsonl")
            try Self.write(Self.metadata(timestamp: "2026-01-03T00:00:00.000Z",
                                         extra: #", "cli_version":"0.123.0", "model_provider":"openai", "originator":"Codex Desktop""#)
                           + #"{"timestamp":"2026-01-03T00:00:00.000Z","type":"event_msg","payload":{"type":"agent_message","message":"new"}}"#
                           + "\n", to: file)
            let summary = try XCTUnwrap(fixture.scan(fixture.ingestor(), grant).sessions.first)
            XCTAssertEqual(summary.metadata, .init(clientVersion: "0.123.0", modelProvider: "openai", origin: "Codex Desktop"))
            XCTAssertEqual(summary.eventCount, 1)
        }
    }

    func testScopeRejectsSymlinksHardLinksAndChangedRoot() throws {
        try withFixture { fixture in
            let outside = fixture.base.appendingPathComponent("outside", isDirectory: true)
            try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
            let source = outside.appendingPathComponent("rollout-outside.jsonl")
            try Self.write(Self.metadata(), to: source)
            try FileManager.default.createSymbolicLink(at: fixture.sessions.appendingPathComponent("rollout-symlink.jsonl"),
                                                        withDestinationURL: source)
            try FileManager.default.createSymbolicLink(at: fixture.sessions.appendingPathComponent("directory-link"),
                                                        withDestinationURL: outside)
            try FileManager.default.linkItem(at: source, to: fixture.archived.appendingPathComponent("rollout-hardlink.jsonl"))
            let grant = try fixture.grant()
            let index = fixture.ingestor()
            let snapshot = try fixture.scan(index, grant)
            XCTAssertTrue(snapshot.sessions.isEmpty)
            XCTAssertTrue(snapshot.coverage.issues.contains(.inaccessibleSource))
            let discovery = try CodexRolloutSource(root: fixture.root).discover(maximumEntries: 1, maximumFiles: 8,
                                                                               cancellation: .init())
            XCTAssertTrue(discovery.issues.contains(.discoveryLimit))
            let alias = fixture.base.appendingPathComponent("root-alias")
            try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: fixture.root)
            XCTAssertThrowsError(try CodexRolloutSource(root: alias))
            try FileManager.default.moveItem(at: fixture.root, to: fixture.base.appendingPathComponent("moved-root"))
            try FileManager.default.createDirectory(at: fixture.sessions, withIntermediateDirectories: true)
            XCTAssertThrowsError(try fixture.scan(index, grant))
        }
    }

    func testReplacementConflictsAndUnknownMetadataDoNotJoin() throws {
        try withFixture { fixture in
            let file = fixture.sessions.appendingPathComponent("rollout-first.jsonl")
            let text = Self.event("user_message", extra: ",\"message\":\"\(Self.marker)\"")
            try Self.write(Self.metadata() + text, to: file)
            let grant = try fixture.grant()
            let index = fixture.ingestor()
            let old = try XCTUnwrap(fixture.scan(index, grant).sessions.first)

            let copy = fixture.archived.appendingPathComponent("rollout-copy.jsonl")
            try Self.write(Self.metadata() + Self.item("item_started", thread: Self.secondID) + "{malformed}\n"
                           + Self.event("future_variant") + text + text, to: copy)
            let snapshot = try fixture.scan(index, grant)
            XCTAssertEqual(snapshot.sessions.map(\.id), [Self.sessionID])
            XCTAssertEqual(snapshot.sessions.first?.eventCount, 2)
            XCTAssertTrue(snapshot.coverage.issues.isSuperset(of: [.conflictingSource, .malformedRecords, .unknownRecords]))
            XCTAssertEqual(try fixture.events(index, grant).map(\.kind), [.userMessage, .userMessage])

            try FileManager.default.removeItem(at: copy)
            try Self.write(Self.metadata() + Self.event("agent_message", extra: ",\"message\":\"changed\""), to: file,
                           options: .atomic)
            XCTAssertThrowsError(try fixture.events(index, grant))
            let replacement = try XCTUnwrap(fixture.scan(index, grant).sessions.first)
            XCTAssertEqual(replacement.id, old.id)
            XCTAssertNotEqual(replacement.sourceRevision, old.sourceRevision)
            XCTAssertFalse(replacement.isLive)
            XCTAssertTrue(try fixture.events(index, grant, expectedSourceRevision: old.sourceRevision).isEmpty)
            XCTAssertEqual(try fixture.events(index, grant, expectedSourceRevision: replacement.sourceRevision).map(\.kind),
                           [.assistantMessage])

            try Self.write(Self.event("future_variant"), to: file, options: .atomic)
            XCTAssertEqual(try fixture.scan(index, grant).state, .unsupported)
            XCTAssertTrue(try fixture.events(index, grant).isEmpty)
        }
    }

    func testPageRejectsRowsFromAnotherWorkersCheckpoint() throws {
        try withFixture { fixture in
            let file = fixture.sessions.appendingPathComponent("rollout-shared-store.jsonl")
            let original = Self.metadata() + Self.item("item_started")
            try Self.write(original, to: file)
            let grant = try fixture.grant()
            let firstWorker = fixture.ingestor()
            let first = try XCTUnwrap(fixture.scan(firstWorker, grant).sessions.first)
            XCTAssertEqual(try fixture.events(firstWorker, grant, expectedSourceRevision: first.sourceRevision).count, 1)

            // Replace the indexed revision from a second connection while keeping the same file identity.
            let secondWorker = fixture.ingestor()
            try Self.write(Self.metadata() + Self.event("task_started"), to: file)
            let second = try XCTUnwrap(fixture.scan(secondWorker, grant).sessions.first)
            XCTAssertNotEqual(first.sourceRevision, second.sourceRevision)
            XCTAssertEqual(try fixture.events(secondWorker, grant, expectedSourceRevision: second.sourceRevision).map(\.kind),
                           [.turnStarted])

            // Restore the original prefix with growth so the first worker's filesystem proof still matches.
            // Only checking the stored revision can prevent it from returning the second worker's rows.
            try Self.write(original + Self.item("item_completed"), to: file)
            XCTAssertTrue(try fixture.events(firstWorker, grant, expectedSourceRevision: first.sourceRevision).isEmpty)
        }
    }

    func testCheckpointTransactionRollsBackWhenEventBatchCannotCommit() throws {
        try withFixture { fixture in
            let file = fixture.sessions.appendingPathComponent("rollout-rollback.jsonl")
            try Self.write(Self.metadata() + Self.item("item_started"), to: file)
            let grant = try fixture.grant()
            let index = fixture.ingestor()
            XCTAssertEqual(try fixture.scan(index, grant).sessions.first?.eventCount, 1)
            let inspector = try SQLiteConnection(path: fixture.database.path)
            let oldCursor = try inspector.query("SELECT state FROM replay_checkpoint", map: { $0.blob(0) })
            try inspector.execute("""
            CREATE TRIGGER simulate_checkpoint_failure BEFORE UPDATE ON replay_checkpoint
            BEGIN SELECT RAISE(ABORT, 'synthetic failure'); END;
            """)
            try Self.append(Self.item("item_completed"), to: file)
            XCTAssertThrowsError(try fixture.scan(index, grant))
            XCTAssertEqual(try inspector.query("SELECT COUNT(*) FROM replay_event", map: { $0.int(0) }), [1])
            XCTAssertEqual(try inspector.query("SELECT state FROM replay_checkpoint", map: { $0.blob(0) }), oldCursor)
            try inspector.execute("DROP TRIGGER simulate_checkpoint_failure")
            XCTAssertEqual(try fixture.scan(index, grant).sessions.first?.eventCount, 2)
            try index.clear()
            XCTAssertTrue(try fixture.events(index, grant).isEmpty)
            XCTAssertEqual(try inspector.query("SELECT COUNT(*) FROM replay_event", map: { $0.int(0) }), [0])
            let cancelled = TrafficReadCancellation()
            cancelled.cancel()
            XCTAssertThrowsError(try index.scan(root: fixture.root, grant: grant, cancellation: cancelled))
        }
    }

    @MainActor
    func testServiceClearsRefreshesAndRemovesSourceAndInvalidatesQueuedRead() async throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.base) }
        let file = fixture.sessions.appendingPathComponent("rollout-service.jsonl")
        try Self.write(Self.metadata() + Self.item("item_started"), to: file)
        let service = ReplayService(storageURL: fixture.database, home: fixture.base)
        service.openSessions()
        XCTAssertEqual(service.state, .disabled)
        service.addFolder(fixture.root)
        try await waitUntil { service.state == .ready }
        let source = try XCTUnwrap(service.sources.first)
        let session = try XCTUnwrap(service.sessions.first)
        let sidecar = fixture.database(for: source.id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sidecar.path))
        XCTAssertEqual(session.sourceID, source.id)
        XCTAssertEqual(session.eventCount, 1)

        let read = Task { await service.events(for: session.route, expectedSourceRevision: session.sourceRevision) }
        service.clearReplayData(for: source.id)
        XCTAssertTrue(service.sessions.isEmpty)
        XCTAssertEqual(service.sources.first?.id, source.id)
        XCTAssertEqual(service.sources.first?.path, fixture.root.path)
        XCTAssertEqual(service.sources.first?.paused, true)
        XCTAssertEqual(service.sources.first?.includesHistory, false)
        XCTAssertTrue(service.coverage.issues.contains(.paused))
        let result = await read.value
        XCTAssertTrue(result.isEmpty)

        service.refresh(source.id)
        try await waitUntil { service.state == .ready }
        XCTAssertTrue(service.sessions.isEmpty)
        XCTAssertTrue(service.coverage.issues.contains(.liveOnly))
        try Self.append(Self.item("item_completed"), to: file)
        service.refresh(source.id)
        try await waitUntil { service.sessions.first?.eventCount == 1 }
        let current = await service.events(for: session.route)
        XCTAssertEqual(current.map(\.kind), [.toolResult])
        let stale = await service.events(for: session.route, expectedSourceRevision: session.sourceRevision)
        XCTAssertTrue(stale.isEmpty)

        service.removeFolder(source.id)
        XCTAssertEqual(service.state, .disabled)
        XCTAssertTrue(service.sources.isEmpty)
        XCTAssertTrue(service.sessions.isEmpty)
        let afterRemoval = await service.events(for: session.route)
        XCTAssertTrue(afterRemoval.isEmpty)
        try await waitUntil { (try? ReplayIndex(url: sidecar).checkpoints().isEmpty) == true }
    }

    @MainActor
    func testDefaultCodexFolderRequiresOptInAndReopensWithHistoryOnSessionsRoute() async throws {
        let fixture = try Fixture(folderName: ".codex")
        defer { try? FileManager.default.removeItem(at: fixture.base) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: fixture.preferencesSuite))
        defer { defaults.removePersistentDomain(forName: fixture.preferencesSuite) }
        let rollout = fixture.sessions.appendingPathComponent("rollout-existing.jsonl")
        try Self.write(Self.metadata() + Self.item("item_started"), to: rollout)

        let original: ReplaySessionSummary
        do {
            let service = ReplayService(storageURL: fixture.database, persistGrant: true, home: fixture.base, defaults: defaults)
            XCTAssertEqual(service.defaultFolder.resolvingSymlinksInPath(), fixture.root.resolvingSymlinksInPath())
            service.openSessions()
            XCTAssertEqual(service.defaultAccess, .unapproved)
            XCTAssertEqual(service.state, .disabled)
            XCTAssertFalse(service.isAddingFolder)
            XCTAssertTrue(service.sources.isEmpty)
            XCTAssertTrue(service.sessions.isEmpty)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.base.path), [".codex"])

            service.approveDefaultFolder()
            try await waitUntil { service.state == .ready }
            let source = try XCTUnwrap(service.sources.first)
            XCTAssertEqual(service.defaultAccess, .approved)
            XCTAssertEqual(service.sources.count, 1)
            XCTAssertTrue(source.isDefault)
            XCTAssertTrue(source.includesHistory)
            XCTAssertEqual(URL(fileURLWithPath: source.path).resolvingSymlinksInPath().path,
                           fixture.root.resolvingSymlinksInPath().path)
            XCTAssertFalse(service.coverage.issues.contains(.liveOnly))
            XCTAssertEqual(service.sessions.map(\.id), [Self.sessionID])
            original = try XCTUnwrap(service.sessions.first)
            XCTAssertEqual(original.sourceID, source.id)
            XCTAssertEqual(original.sourceName, "~/.codex")
            XCTAssertEqual(original.eventCount, 1)
            XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.database(for: source.id).path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.database.path))
        }

        let reopened = ReplayService(storageURL: fixture.database, persistGrant: true, home: fixture.base, defaults: defaults)
        XCTAssertEqual(reopened.defaultAccess, .approved)
        XCTAssertEqual(reopened.sources.map(\.id), [original.sourceID])
        XCTAssertTrue(reopened.sessions.isEmpty)
        XCTAssertFalse(reopened.isAddingFolder)
        let beforeOpen = await reopened.events(for: original.route)
        XCTAssertTrue(beforeOpen.isEmpty)
        reopened.openSessions()
        try await waitUntil { reopened.state == .ready }
        XCTAssertEqual(reopened.sessions, [original])
        let events = await reopened.events(for: original.route, expectedSourceRevision: original.sourceRevision)
        XCTAssertEqual(events.map(\.kind), [.toolCall])
    }

    @MainActor
    func testSymlinkedDefaultCodexFolderLeavesIndependentCustomSelectionAvailable() async throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.base) }
        let rollout = fixture.archived.appendingPathComponent("rollout-custom.jsonl")
        try Self.write(Self.metadata() + Self.item("item_started"), to: rollout)
        let linkedRoot = fixture.base.appendingPathComponent("linked-codex", isDirectory: true)
        let linkedSessions = linkedRoot.appendingPathComponent("sessions", isDirectory: true)
        try FileManager.default.createDirectory(at: linkedSessions, withIntermediateDirectories: true)
        try Self.write(Self.metadata(Self.secondID) + Self.item("item_started", thread: Self.secondID),
                       to: linkedSessions.appendingPathComponent("rollout-linked.jsonl"))
        let defaultRoot = fixture.base.appendingPathComponent(".codex", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: defaultRoot, withDestinationURL: linkedRoot)
        let service = ReplayService(storageURL: fixture.database, home: fixture.base)
        service.openSessions()
        service.approveDefaultFolder()
        try await waitUntil { service.state == .unavailable }
        XCTAssertEqual(service.defaultAccess, .needsFolder)
        XCTAssertNotNil(service.folderError)
        XCTAssertTrue(service.sources.isEmpty)
        XCTAssertTrue(service.sessions.isEmpty)

        service.addFolder(fixture.root)
        try await waitUntil { service.state == .ready }
        let source = try XCTUnwrap(service.sources.first)
        XCTAssertEqual(service.sources.count, 1)
        XCTAssertFalse(source.isDefault)
        XCTAssertEqual(source.path, fixture.root.path)
        XCTAssertEqual(service.defaultAccess, .needsFolder)
        XCTAssertNil(service.folderError)
        XCTAssertEqual(service.sessions.map(\.id), [Self.sessionID])
    }

    @MainActor
    func testServiceKeepsDuplicateNativeSessionIDsAndRemovalIsolatedBySource() async throws {
        let fixture = try Fixture(folderName: ".codex")
        defer { try? FileManager.default.removeItem(at: fixture.base) }
        let customRoot = fixture.base.appendingPathComponent("custom", isDirectory: true)
        let customSessions = customRoot.appendingPathComponent("sessions", isDirectory: true)
        try FileManager.default.createDirectory(at: customSessions, withIntermediateDirectories: true)
        let filename = "rollout-shared-session.jsonl"
        try Self.write(Self.metadata() + Self.event("user_message", extra: #", "message":"default excerpt""#),
                       to: fixture.sessions.appendingPathComponent(filename))
        try Self.write(Self.metadata() + Self.event("agent_message", extra: #", "message":"custom excerpt""#),
                       to: customSessions.appendingPathComponent(filename))
        let service = ReplayService(storageURL: fixture.database, home: fixture.base)
        service.openSessions()
        service.approveDefaultFolder()
        try await waitUntil { service.state == .ready }
        service.addFolder(customRoot)
        try await waitUntil { service.sources.count == 2 && service.state == .ready }
        let defaultSource = try XCTUnwrap(service.sources.first(where: \.isDefault))
        let customSource = try XCTUnwrap(service.sources.first { !$0.isDefault })
        let defaultSession = try XCTUnwrap(service.sessions.first { $0.sourceID == defaultSource.id })
        let customSession = try XCTUnwrap(service.sessions.first { $0.sourceID == customSource.id })
        XCTAssertEqual(service.sessions.map(\.id), [Self.sessionID, Self.sessionID])
        XCTAssertNotEqual(defaultSession.route, customSession.route)
        XCTAssertFalse(service.coverage.issues.contains(.conflictingSource))

        let defaultEvents = await service.events(for: defaultSession.route, expectedSourceRevision: defaultSession.sourceRevision)
        let customEvents = await service.events(for: customSession.route, expectedSourceRevision: customSession.sourceRevision)
        XCTAssertEqual(defaultEvents.map(\.kind), [.userMessage])
        XCTAssertEqual(customEvents.map(\.kind), [.assistantMessage])
        let defaultEvent = try XCTUnwrap(defaultEvents.first)
        let customEvent = try XCTUnwrap(customEvents.first)
        let defaultExcerpt = await service.excerpts(for: defaultSession.route, revision: defaultSession.sourceRevision,
                                                    eventIDs: [defaultEvent.id])
        XCTAssertEqual(defaultExcerpt[defaultEvent.id]?.map(\.text), ["default excerpt"])
        let customExcerpt = await service.excerpts(for: customSession.route, revision: customSession.sourceRevision,
                                                   eventIDs: [customEvent.id])
        XCTAssertEqual(customExcerpt[customEvent.id]?.map(\.text), ["custom excerpt"])
        let foreignExcerpt = await service.excerpts(for: customSession.route, revision: customSession.sourceRevision,
                                                    eventIDs: [defaultEvent.id])
        XCTAssertTrue(foreignExcerpt.isEmpty)
        let foreignRevision = await service.events(for: customSession.route, expectedSourceRevision: defaultSession.sourceRevision)
        XCTAssertTrue(foreignRevision.isEmpty)

        let defaultSidecar = fixture.database(for: defaultSource.id)
        let customSidecar = fixture.database(for: customSource.id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: defaultSidecar.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: customSidecar.path))
        service.removeFolder(defaultSource.id)
        XCTAssertEqual(service.defaultAccess, .revoked)
        XCTAssertEqual(service.sources.map(\.id), [customSource.id])
        XCTAssertEqual(service.sessions, [customSession])
        let removedEvents = await service.events(for: defaultSession.route)
        XCTAssertTrue(removedEvents.isEmpty)
        let removedExcerpt = await service.excerpts(for: defaultSession.route, revision: defaultSession.sourceRevision,
                                                    eventIDs: [defaultEvent.id])
        XCTAssertTrue(removedExcerpt.isEmpty)
        try await waitUntil { (try? ReplayIndex(url: defaultSidecar).checkpoints().isEmpty) == true }
        let remainingEvents = await service.events(for: customSession.route, expectedSourceRevision: customSession.sourceRevision)
        XCTAssertEqual(remainingEvents, customEvents)
        let remainingExcerpt = await service.excerpts(for: customSession.route, revision: customSession.sourceRevision,
                                                      eventIDs: [customEvent.id])
        XCTAssertEqual(remainingExcerpt[customEvent.id]?.map(\.text), ["custom excerpt"])
    }

    @MainActor
    func testServiceMigratesLegacyGrantAndReusesExistingSidecar() async throws {
        let fixture = try Fixture(folderName: ".codex")
        defer { try? FileManager.default.removeItem(at: fixture.base) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: fixture.preferencesSuite))
        defer { defaults.removePersistentDomain(forName: fixture.preferencesSuite) }
        let rollout = fixture.sessions.appendingPathComponent("rollout-legacy-service.jsonl")
        try Self.write(Self.metadata() + Self.item("item_started"), to: rollout)
        let bookmark = try fixture.root.bookmarkData(options: [.minimalBookmark])
        let grant = try fixture.grant(bookmark: bookmark)
        defaults.set(try PropertyListEncoder().encode(grant), forKey: Self.legacyGrantKey)
        let original: ReplaySessionSummary
        let indexedEvents: [ReplayEvent]
        do {
            let index = fixture.ingestor()
            original = try XCTUnwrap(fixture.scan(index, grant).sessions.first)
            indexedEvents = try fixture.events(index, grant)
            XCTAssertEqual(indexedEvents.map(\.kind), [.toolCall])
        }

        let service = ReplayService(storageURL: fixture.database, persistGrant: true, home: fixture.base, defaults: defaults)
        XCTAssertNil(defaults.data(forKey: Self.legacyGrantKey))
        XCTAssertTrue(service.sessions.isEmpty)
        service.openSessions()
        try await waitUntil { service.state == .ready }
        let source = try XCTUnwrap(service.sources.first)
        XCTAssertEqual(source.id, grant.id)
        XCTAssertEqual(source.path, fixture.root.path)
        XCTAssertEqual(service.defaultAccess, .approved)
        XCTAssertTrue(source.isDefault)
        XCTAssertTrue(source.includesHistory)
        XCTAssertFalse(source.paused)
        let migrated = try XCTUnwrap(service.sessions.first)
        XCTAssertEqual(migrated.route, original.route)
        XCTAssertEqual(migrated.sourceRevision, original.sourceRevision)
        let events = await service.events(for: migrated.route, expectedSourceRevision: original.sourceRevision)
        XCTAssertEqual(events, indexedEvents)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.database(for: grant.id).path))
    }

    @MainActor
    func testServiceMigratesPausedLegacyGrantWithoutReadingHistory() async throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.base) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: fixture.preferencesSuite))
        defer { defaults.removePersistentDomain(forName: fixture.preferencesSuite) }
        let rollout = fixture.sessions.appendingPathComponent("rollout-paused-service.jsonl")
        try Self.write(Self.metadata() + Self.item("item_started"), to: rollout)
        let bookmark = try fixture.root.bookmarkData(options: [.minimalBookmark])
        let grant = try fixture.grant(backfill: false, bookmark: bookmark, paused: true)
        defaults.set(try PropertyListEncoder().encode(grant), forKey: Self.legacyGrantKey)

        let service = ReplayService(storageURL: fixture.database, persistGrant: true, home: fixture.base, defaults: defaults)
        service.openSessions()
        try await waitUntil { service.state == .partial && !service.isAddingFolder }
        let source = try XCTUnwrap(service.sources.first)
        XCTAssertEqual(source.id, grant.id)
        XCTAssertEqual(source.path, fixture.root.path)
        XCTAssertEqual(service.defaultAccess, .unapproved)
        XCTAssertFalse(source.isDefault)
        XCTAssertFalse(source.includesHistory)
        XCTAssertTrue(source.paused)
        XCTAssertTrue(service.coverage.issues.contains(.paused))
        XCTAssertTrue(service.sessions.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.database.path))

        service.refresh(source.id)
        try await waitUntil { service.state == .ready }
        XCTAssertEqual(service.sources.first?.paused, false)
        XCTAssertTrue(service.coverage.issues.contains(.liveOnly))
        XCTAssertTrue(service.sessions.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.database.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.database(for: grant.id).path))
    }

    @MainActor
    func testServiceReadsFullBoundedSnapshotAndIncrementalTail() async throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.base) }
        let file = fixture.sessions.appendingPathComponent("rollout-service-bounded.jsonl")
        let event = Self.event("user_message", extra: #", "message":"history""#)
        try Self.write(Self.metadata() + String(repeating: event, count: 1_200), to: file)
        let service = ReplayService(storageURL: fixture.database, home: fixture.base)
        service.openSessions()
        service.addFolder(fixture.root)
        try await waitUntil { service.sessions.first?.eventCount == 1_200 }
        let session = try XCTUnwrap(service.sessions.first)
        let history = await service.events(for: session.route, limit: 2_000, expectedSourceRevision: session.sourceRevision)
        XCTAssertEqual(history.count, 1_200)
        XCTAssertFalse(session.isLive)

        try Self.append(String(repeating: event, count: 3), to: file)
        service.refresh(session.sourceID)
        try await waitUntil { service.sessions.first?.eventCount == 1_203 }
        XCTAssertEqual(service.sessions.first?.sourceRevision, session.sourceRevision)
        XCTAssertEqual(service.sessions.first?.isLive, true)
        let appended = await service.events(for: session.route, offset: history.count, limit: 2_000,
                                            expectedSourceRevision: session.sourceRevision)
        XCTAssertEqual(appended.count, 3)

        try Self.append(String(repeating: event, count: 847), to: file)
        service.refresh(session.sourceID)
        try await waitUntil { service.sessions.first?.eventCount == 2_050 }
        let firstPage = await service.events(for: session.route, limit: Int.max, expectedSourceRevision: session.sourceRevision,
                                             expectedWindowStart: 0)
        XCTAssertEqual(firstPage.count, 2_000)
        XCTAssertEqual(Array(firstPage.prefix(history.count + appended.count)), history + appended)
        let tailPage = await service.events(for: session.route, offset: 2_000, limit: 100,
                                            expectedSourceRevision: session.sourceRevision, expectedWindowStart: 0)
        XCTAssertEqual(tailPage.count, 50)
        let tailAnchor = try XCTUnwrap(tailPage.last)
        let tailOffset = await service.eventOffset(for: session.route, revision: session.sourceRevision,
                                                  eventID: tailAnchor.id, expectedWindowStart: 0)
        XCTAssertEqual(tailOffset, 2_049)
        try Self.append(event, to: file)
        service.refresh(session.sourceID)
        try await waitUntil { service.sessions.first?.eventCount == 2_051 }
        XCTAssertEqual(service.sessions.first?.sourceRevision, session.sourceRevision)
        XCTAssertEqual(service.sessions.first?.eventWindowStart, 0)
        XCTAssertEqual(service.sessions.first?.isLive, true)
        let newest = await service.events(for: session.route, offset: 2_050, limit: 1,
                                          expectedSourceRevision: session.sourceRevision, expectedWindowStart: 0)
        XCTAssertEqual(newest.count, 1)
        XCTAssertGreaterThan(try XCTUnwrap(newest.first?.sequence), tailAnchor.sequence)
        let stale = await service.events(for: session.route, offset: 1, expectedSourceRevision: UUID())
        XCTAssertTrue(stale.isEmpty)
    }

    func testStreamsLargeRolloutAcrossRestartAndFollowsCompletedAppend() throws {
        try withFixture { fixture in
            let url = fixture.sessions.appendingPathComponent("rollout-large-stream.jsonl")
            try Self.write(Self.metadata(), to: url)
            let payload = String(repeating: "x", count: 208 * 1024)
            let record = Self.event("user_message", extra: ",\"message\":\"\(payload)\"")
            let historicalCount = 512
            let bytes = Data(record.utf8)
            do {
                let handle = try FileHandle(forWritingTo: url)
                defer { try? handle.close() }
                try handle.seekToEnd()
                for _ in 0..<historicalCount { try handle.write(contentsOf: bytes) }
            }
            let size = try XCTUnwrap(try url.resourceValues(forKeys: [.fileSizeKey]).fileSize)
            XCTAssertGreaterThanOrEqual(size, 100 * 1024 * 1024)

            let grant = try fixture.grant()
            var ingestor: CodexReplayIngestor? = fixture.ingestor()
            let first = try XCTUnwrap(try fixture.scan(XCTUnwrap(ingestor), grant).sessions.first)
            XCTAssertEqual(first.eventCount, 1, "One scan must stay within its byte budget")
            XCTAssertFalse(first.isLive)
            ingestor = nil

            let restarted = fixture.ingestor()
            let resumed = try XCTUnwrap(try fixture.scan(restarted, grant).sessions.first)
            XCTAssertEqual(resumed.sourceRevision, first.sourceRevision)
            XCTAssertEqual(resumed.eventCount, first.eventCount + 1)
            var complete = resumed
            for _ in 0..<historicalCount where complete.eventCount < historicalCount {
                complete = try XCTUnwrap(try fixture.scan(restarted, grant).sessions.first)
            }
            XCTAssertEqual(complete.eventCount, historicalCount)
            XCTAssertFalse(complete.isLive)

            let appended = Self.event("agent_message", extra: #", "message":"new tail""#)
            try Self.append(String(appended.dropLast()), to: url)
            let partial = try XCTUnwrap(try fixture.scan(restarted, grant).sessions.first)
            XCTAssertEqual(partial.eventCount, historicalCount)
            XCTAssertFalse(partial.isLive)
            try Self.append("\n", to: url)
            let live = try XCTUnwrap(try fixture.scan(restarted, grant).sessions.first)
            XCTAssertEqual(live.sourceRevision, first.sourceRevision)
            XCTAssertEqual(live.eventCount, historicalCount + 1)
            XCTAssertTrue(live.isLive)
            let tail = try fixture.events(restarted, grant, offset: historicalCount, expectedSourceRevision: first.sourceRevision)
            XCTAssertEqual(tail.map(\.kind), [.assistantMessage])
            XCTAssertEqual(tail.first?.sequence, Int64(size))
            XCTAssertEqual(try fixture.scan(restarted, grant).sessions.first?.eventCount, historicalCount + 1)
        }
    }

    @MainActor
    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<250 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("Timed out waiting for a replay service state")
        throw CancellationError()
    }

    private static func metadata(_ id: UUID = sessionID, timestamp: String = "2026-01-01T00:00:00.000Z",
                                 extra: String = "") -> String {
        "{\"type\":\"session_meta\",\"timestamp\":\"\(timestamp)\",\"payload\":{\"id\":\"\(id)\",\"cwd\":\"\(marker)\"\(extra)}}\n"
    }

    private static func title(_ name: String, id: UUID = sessionID, updatedAt: String = "2026-01-02T00:00:00.000Z") -> String {
        let data = try! JSONSerialization.data(withJSONObject: ["id": id.uuidString, "thread_name": name, "updated_at": updatedAt])
        return String(decoding: data, as: UTF8.self) + "\n"
    }

    private static func event(_ type: String, extra: String = "") -> String {
        "{\"type\":\"event_msg\",\"payload\":{\"type\":\"\(type)\"\(extra)}}\n"
    }

    private static func item(_ type: String, thread: UUID = sessionID) -> String {
        event(type, extra: ",\"thread_id\":\"\(thread)\",\"turn_id\":\"one\",\"completed_at_ms\":1780000000534,\"item\":{\"type\":\"CommandExecution\",\"id\":\"\(marker)\",\"command\":\"\(marker)\",\"status\":\"failed\"}")
    }

    private static func write(_ text: String, to url: URL, options: Data.WritingOptions = []) throws {
        try Data(text.utf8).write(to: url, options: options)
    }

    private static func append(_ text: String, to url: URL) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(text.utf8))
    }

    private func withFixture(_ test: (Fixture) throws -> Void) throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.base) }
        try test(fixture)
    }

    private struct Fixture {
        let base = URL(fileURLWithPath: "/private/tmp/flowlight-replay-test-\(UUID())", isDirectory: true)
        let root: URL
        var sessions: URL { root.appendingPathComponent("sessions", isDirectory: true) }
        var archived: URL { root.appendingPathComponent("archived_sessions", isDirectory: true) }
        var titleIndex: URL { root.appendingPathComponent("session_index.jsonl") }
        var database: URL { base.appendingPathComponent("test-replay.sqlite") }
        var preferencesSuite: String { "test.replay.\(base.lastPathComponent)" }

        init(folderName: String = "codex") throws {
            root = base.appendingPathComponent(folderName, isDirectory: true)
            try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: archived, withIntermediateDirectories: true)
        }

        func database(for sourceID: UUID) -> URL {
            database.deletingPathExtension().appendingPathExtension(sourceID.uuidString).appendingPathExtension("sqlite")
        }

        func grant(backfill: Bool = true, selectedAt: Date = .now, bookmark: Data? = nil,
                   paused: Bool = false) throws -> CodexReplayIngestor.Grant {
            .init(id: UUID(), tokenKey: UUID(), identity: try CodexRolloutSource(root: root).identity,
                  bookmark: bookmark, selectedAt: selectedAt, backfill: backfill, paused: paused)
        }

        func ingestor() -> CodexReplayIngestor { .init(storageURL: database) }

        func scan(_ index: CodexReplayIngestor, _ grant: CodexReplayIngestor.Grant,
                  now: ContinuousClock.Instant = .now) throws -> CodexReplayIngestor.Snapshot {
            try index.scan(root: root, grant: grant, cancellation: .init(), now: now)
        }

        func events(_ index: CodexReplayIngestor, _ grant: CodexReplayIngestor.Grant, offset: Int = 0,
                    limit: Int = 200, expectedSourceRevision: UUID? = nil) throws -> [ReplayEvent] {
            try index.events(root: root, grant: grant, sessionID: Self.sessionID, offset: offset, limit: limit,
                             expectedSourceRevision: expectedSourceRevision, cancellation: .init())
        }

        func assertMarkerOmitted(extra: [String] = []) throws {
            let markers = [CodexReplayBackendTests.marker] + extra
            for url in [database, URL(fileURLWithPath: database.path + "-wal")] where FileManager.default.fileExists(atPath: url.path) {
                let contents = try Data(contentsOf: url)
                for marker in markers { XCTAssertNil(contents.range(of: Data(marker.utf8))) }
            }
        }

        private static var sessionID: UUID { CodexReplayBackendTests.sessionID }
    }
}
