import Darwin
import XCTest
@testable import Flowlight

final class AiderReplayBackendTests: XCTestCase {
    private let header = "\n# aider chat started at 2025-08-09 10:11:12\n\n"

    func testHistoricalConsentAndExactProjectFile() throws {
        try withProject { root, history, index in
            XCTAssertEqual(ReplaySourceKind.resolve(identities: ["aider"]), .aider)
            XCTAssertFalse(ReplaySourceKind.aider.hasDefaultFolder)
            XCTAssertFalse(ReplaySourceKind.aider.supportsLivePlayback)
            let nested = root.appendingPathComponent("nested")
            try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
            try Data((header + "Nested text\n").utf8).write(to: nested.appendingPathComponent(AiderReplayParser.filename))
            let differentlyNamed = root.appendingPathComponent(".aider.CHAT.history.md")
            try Data((header + "Case variant\n").utf8).write(to: differentlyNamed)
            try Data("Unrelated input\n".utf8).write(to: root.appendingPathComponent(".aider.input.history"))

            let grant = try approval(root)
            let reader = CodexReplayIngestor(storageURL: index, layout: .aider)
            let cancel = TrafficReadCancellation()
            let noHistory = try approval(root, backfill: false, sharingIdentity: grant)
            let denied = try reader.scan(root: root.appendingPathComponent("missing"), grant: noHistory, cancellation: cancel)
            XCTAssertEqual(denied.state, .unsupported)
            XCTAssertTrue(denied.sessions.isEmpty)
            XCTAssertFalse(FileManager.default.fileExists(atPath: index.path))

            let missing = try reader.scan(root: root, grant: grant, cancellation: cancel)
            XCTAssertTrue(missing.sessions.isEmpty)
            XCTAssertTrue(missing.coverage.issues.contains(.noRollouts))
            try FileManager.default.removeItem(at: differentlyNamed)
            try FileManager.default.createSymbolicLink(at: history, withDestinationURL: nested.appendingPathComponent(AiderReplayParser.filename))
            let symlink = try reader.scan(root: root, grant: grant, cancellation: cancel)
            XCTAssertTrue(symlink.sessions.isEmpty)
            XCTAssertTrue(symlink.coverage.issues.contains(.inaccessibleSource))
            try FileManager.default.removeItem(at: history)

            let block = "#### Private fixture prompt  \n"
            try Data((header + block).utf8).write(to: history)
            let snapshot = try reader.scan(root: root, grant: grant, cancellation: cancel)
            XCTAssertEqual(snapshot.state, .ready)
            let session = try XCTUnwrap(snapshot.sessions.first)
            XCTAssertEqual(session.eventCount, 1)
            XCTAssertFalse(session.isLive)
            XCTAssertNil(session.firstObservedAt)
            XCTAssertNil(session.lastObservedAt)
            let events = try reader.events(root: root, grant: grant, sessionID: session.id, offset: 0, limit: 10,
                                           expectedSourceRevision: session.sourceRevision, cancellation: cancel)
            let event = try XCTUnwrap(events.first)
            XCTAssertEqual(event.kind, .transcriptBlock)
            XCTAssertEqual(event.source, .transcript)
            XCTAssertEqual(event.sequence, Int64(header.utf8.count))
            XCTAssertEqual(event.excerptLocator?.byteCount, block.utf8.count)
            let excerpt = try reader.excerpts(root: root, grant: grant, sessionID: session.id, revision: session.sourceRevision,
                                              eventIDs: [event.id], cancellation: cancel)
            XCTAssertEqual(excerpt[event.id]?.map(\.text), ["#### Private fixture prompt"])
            XCTAssertTrue(try reader.events(root: root, grant: noHistory, sessionID: session.id, offset: 0,
                                            limit: 10, cancellation: cancel).isEmpty)
            XCTAssertTrue(try reader.excerpts(root: root, grant: noHistory, sessionID: session.id, revision: session.sourceRevision,
                                              eventIDs: [event.id], cancellation: cancel).isEmpty)
            for suffix in ["", "-wal", "-shm"] {
                if let bytes = try? Data(contentsOf: URL(fileURLWithPath: index.path + suffix)) {
                    for raw in ["Private fixture prompt", "2025-08-09", root.path, AiderReplayParser.filename] {
                        XCTAssertNil(bytes.range(of: Data(raw.utf8)))
                    }
                }
            }
        }
    }

    func testMalformedSourceAndIncompleteTailHaveExplicitCoverage() throws {
        try withProject { root, history, index in
            let grant = try approval(root)
            let reader = CodexReplayIngestor(storageURL: index, layout: .aider)
            let cancel = TrafficReadCancellation()
            try Data("Unrelated markdown\n\n#### Looks like input  \n".utf8).write(to: history)
            let unsupported = try reader.scan(root: root, grant: grant, cancellation: cancel)
            XCTAssertEqual(unsupported.state, .unsupported)
            XCTAssertTrue(unsupported.sessions.isEmpty)
            XCTAssertTrue(unsupported.coverage.issues.contains(.unsupportedFormat))
            let bytes = Data((header + "Expected transcript\n\n").utf8) + Data([0xff, 0x0a, 0x0a]) + Data("Truncated tail".utf8)
            try bytes.write(to: history)
            let partial = try reader.scan(root: root, grant: grant, cancellation: cancel)
            XCTAssertEqual(partial.state, .partial)
            XCTAssertEqual(partial.sessions.first?.eventCount, 1)
            XCTAssertEqual(partial.coverage.issues, [.malformedRecords, .incompleteRecord])
        }
    }

    func testBackfillRestartsOversizedDiscardAndAppendChangesGeneration() throws {
        try withProject { root, history, index in
            let text = header + "First fixture block\n\n" + String(repeating: "x", count: 640 * 1024) + "\n\nLast fixture block\n"
            try Data(text.utf8).write(to: history)
            let grant = try approval(root)
            let cancel = TrafficReadCancellation()
            var reader = CodexReplayIngestor(storageURL: index, layout: .aider)
            let first = try reader.scan(root: root, grant: grant, cancellation: cancel)
            XCTAssertEqual(first.state, .indexing)
            let original = try XCTUnwrap(first.sessions.first)
            XCTAssertEqual(original.eventCount, 1)
            reader = CodexReplayIngestor(storageURL: index, layout: .aider)
            var snapshot = first
            for _ in 0..<4 where snapshot.state == .indexing {
                snapshot = try reader.scan(root: root, grant: grant, cancellation: cancel)
            }
            XCTAssertEqual(snapshot.state, .partial)
            XCTAssertEqual(snapshot.coverage.issues, [.oversizedRecords])
            let finished = try XCTUnwrap(snapshot.sessions.first)
            XCTAssertEqual(finished.sourceRevision, original.sourceRevision)
            XCTAssertEqual(finished.eventCount, 2)
            XCTAssertFalse(finished.isLive)
            let events = try reader.events(root: root, grant: grant, sessionID: finished.id, offset: 0, limit: 10, cancellation: cancel)
            XCTAssertEqual(events.count, 2)
            let file = try FileHandle(forWritingTo: history)
            defer { try? file.close() }
            try file.seekToEnd()
            try file.write(contentsOf: Data("\nNew snapshot block\n".utf8))
            XCTAssertThrowsError(try reader.excerpts(root: root, grant: grant, sessionID: finished.id, revision: finished.sourceRevision,
                                                     eventIDs: events.map(\.id), cancellation: cancel))
            let changed = try reader.scan(root: root, grant: grant, cancellation: cancel)
            let replacement = try XCTUnwrap(changed.sessions.first)
            XCTAssertNotEqual(replacement.sourceRevision, finished.sourceRevision)
            XCTAssertFalse(replacement.isLive)
            XCTAssertTrue(try reader.excerpts(root: root, grant: grant, sessionID: finished.id, revision: finished.sourceRevision,
                                              eventIDs: events.map(\.id), cancellation: cancel).isEmpty)
        }
    }

    func testExactRangeProofRejectsRewrittenLineEndingOutsideSnapshotSamples() throws {
        try withProject { root, history, index in
            // The second record is beyond the leading 512 bytes, before the middle sample, and before the tail sample.
            let before = header + String(repeating: "a", count: 1_024) + "\n\n"
            let target = "Original fixture text\r\n"
            let after = "\n" + String(repeating: "z", count: 8_192) + "\n"
            try Data((before + target + after).utf8).write(to: history)
            let handle = try FileHandle(forWritingTo: history)
            defer { try? handle.close() }
            let times = [timespec(tv_sec: 1_748_000_000, tv_nsec: 123_456_789), timespec(tv_sec: 1_748_000_000, tv_nsec: 123_456_789)]
            XCTAssertEqual(futimens(handle.fileDescriptor, times), 0)
            let grant = try approval(root)
            let reader = CodexReplayIngestor(storageURL: index, layout: .aider)
            let cancel = TrafficReadCancellation()
            let snapshot = try reader.scan(root: root, grant: grant, cancellation: cancel)
            let session = try XCTUnwrap(snapshot.sessions.first)
            let events = try reader.events(root: root, grant: grant, sessionID: session.id, offset: 0, limit: 10, cancellation: cancel)
            let event = try XCTUnwrap(events.first { $0.sequence == Int64(before.utf8.count) })
            func excerpt() throws -> [String: [ReplayExcerptSection]] {
                try reader.excerpts(root: root, grant: grant, sessionID: session.id, revision: session.sourceRevision,
                                    eventIDs: [event.id], cancellation: cancel)
            }
            XCTAssertEqual(try excerpt()[event.id]?.map(\.text), ["Original fixture text"])
            // A same-size edit with the original mtime defeats sampling but must fail the keyed range proof.
            try handle.seek(toOffset: UInt64(before.utf8.count + target.utf8.count - 2))
            try handle.write(contentsOf: Data([0x20]))
            XCTAssertEqual(futimens(handle.fileDescriptor, times), 0)
            XCTAssertTrue(try excerpt().isEmpty)
        }
    }

    private func withProject(_ body: (URL, URL, URL) throws -> Void) throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("aider-replay-\(UUID())")
        let root = home.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        try body(root, root.appendingPathComponent(AiderReplayParser.filename), home.appendingPathComponent("replay.sqlite"))
    }

    private func approval(_ root: URL, backfill: Bool = true,
                          sharingIdentity: CodexReplayIngestor.Grant? = nil) throws -> CodexReplayIngestor.Grant {
        let identity = try CodexRolloutSource(root: root, layout: .aider).identity
        return .init(id: sharingIdentity?.id ?? UUID(), tokenKey: sharingIdentity?.tokenKey ?? UUID(), identity: identity,
                     bookmark: nil, selectedAt: .now, backfill: backfill, paused: false)
    }
}
