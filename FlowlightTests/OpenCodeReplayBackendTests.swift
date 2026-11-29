import Darwin
import XCTest
@testable import Flowlight

final class OpenCodeReplayBackendTests: XCTestCase {
    private let sessionID = "ses_private_export_fixture"
    private let cancellation = TrafficReadCancellation()

    func testProjectsOnlyGrantedFileAndPersistsOnlyDerivedMetadata() throws {
        try withExport { file, index in
            let message = self.message("Private fixture prompt")
            try self.write([message], to: file)
            try self.write([self.message("Unapproved sibling transcript")], to: file.deletingLastPathComponent().appendingPathComponent("sibling.json"))
            let grant = try self.approval(file)
            let reader = CodexReplayIngestor(storageURL: index, layout: .openCode)
            XCTAssertEqual(ReplaySourceKind.resolve(identities: ["opencode"]), .openCode)
            XCTAssertFalse(ReplaySourceKind.openCode.hasDefaultFolder)
            XCTAssertTrue(ReplaySourceKind.openCode.usesExportFile)
            XCTAssertFalse(ReplaySourceKind.openCode.supportsLivePlayback)
            let snapshot = try reader.scan(root: file, grant: grant, cancellation: self.cancellation)
            XCTAssertEqual(snapshot.state, .ready)
            XCTAssertEqual(snapshot.sessions.count, 1)
            let session = try XCTUnwrap(snapshot.sessions.first)
            XCTAssertFalse(session.isLive)
            XCTAssertNil(session.metadata)
            let events = try self.events(reader, file: file, grant: grant, session: session)
            XCTAssertEqual(events.count, 1)
            let event = try XCTUnwrap(events.first)
            XCTAssertEqual(event.kind, .userMessage)
            XCTAssertEqual(event.source, .transcript)
            XCTAssertEqual(event.sequence, Int64(self.prefix.utf8.count))
            XCTAssertEqual(event.excerptLocator?.byteCount, message.utf8.count)
            XCTAssertEqual(event.stepMetadata, .init(textUTF8Bytes: 22))
            XCTAssertEqual(try self.excerpts(reader, file: file, grant: grant, session: session, event: event)[event.id]?.map(\.text),
                           ["Private fixture prompt"])
            for suffix in ["", "-wal", "-shm"] {
                let url = URL(fileURLWithPath: index.path + suffix)
                guard FileManager.default.fileExists(atPath: url.path) else { continue }
                let bytes = try Data(contentsOf: url)
                for raw in ["Private fixture prompt", "Private export title", "/private/fixture/raw", "msg_private_0",
                            "prt_private_0", self.sessionID, file.path, file.lastPathComponent, "Unapproved sibling transcript"] {
                    XCTAssertNil(bytes.range(of: Data(raw.utf8)), raw)
                }
            }
        }
    }

    func testRequiresBackfillAndARegularSingleLinkJSONFile() throws {
        try withExport { file, index in
            try self.write([self.message("Private fixture")], to: file)
            let grant = try self.approval(file, backfill: false)
            let reader = CodexReplayIngestor(storageURL: index, layout: .openCode)
            let denied = try reader.scan(root: file, grant: grant, cancellation: self.cancellation)
            XCTAssertEqual(denied.state, .unsupported)
            XCTAssertEqual(denied.coverage.issues, [.liveOnly, .unsupportedFormat])
            XCTAssertFalse(FileManager.default.fileExists(atPath: index.path))

            let parent = file.deletingLastPathComponent()
            let wrongExtension = parent.appendingPathComponent("fixture.txt")
            try FileManager.default.copyItem(at: file, to: wrongExtension)
            XCTAssertThrowsError(try self.approval(wrongExtension))
            let directory = parent.appendingPathComponent("directory.json", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            XCTAssertThrowsError(try self.approval(directory))
            let symlink = parent.appendingPathComponent("symlink.json")
            try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: file)
            XCTAssertThrowsError(try self.approval(symlink))
            let link = parent.appendingPathComponent("hardlink.json")
            try FileManager.default.linkItem(at: file, to: link)
            XCTAssertThrowsError(try self.approval(file))
            XCTAssertThrowsError(try self.approval(link))
        }
    }

    func testRejectsMalformedTrailingAndMixedSessionDocumentsBeforeCommit() throws {
        try withExport { file, index in
            try self.write([self.message("Valid original")], to: file)
            let grant = try self.approval(file)
            let reader = CodexReplayIngestor(storageURL: index, layout: .openCode)
            let previous = try reader.scan(root: file, grant: grant, cancellation: self.cancellation)
            let session = try XCTUnwrap(previous.sessions.first)
            let first = self.message("Never commit staged content")
            let malformed = self.message("Malformed", index: 1).replacingOccurrences(of: #""created":1710000000123"#, with: #""created":true"#)
            let mixed = self.message("Cross session", index: 1).replacingOccurrences(of: self.sessionID, with: "ses_other_fixture")
            for document in [self.prefix + first + ",", self.prefix + first + "]} {}", self.prefix + first + "," + malformed + "]}",
                             self.prefix + first + "," + mixed + "]}"] {
                try Data(document.utf8).write(to: file)
                let snapshot = try reader.scan(root: file, grant: grant, cancellation: self.cancellation)
                XCTAssertEqual(snapshot.state, .unsupported)
                XCTAssertTrue(snapshot.sessions.isEmpty)
                XCTAssertTrue(snapshot.coverage.issues.contains(.unsupportedFormat))
                XCTAssertTrue(try self.events(reader, file: file, grant: grant, session: session).isEmpty)
                let checkpoints = try ReplayIndex(url: index).checkpoints()
                XCTAssertEqual(checkpoints.count, 1)
                let (fileID, checkpoint) = try XCTUnwrap(checkpoints.first)
                XCTAssertNil(checkpoint.sessionID)
                XCTAssertEqual(checkpoint.eventCount, 0)
                let rows = try ReplayIndex(url: index).events(fileID: fileID, scope: grant.id, revision: checkpoint.revision,
                                                              offset: 0, limit: 10, cancellation: self.cancellation)
                XCTAssertTrue(rows.isEmpty)
            }
        }
    }

    func testPagesFullSnapshotInByteOrderAndUsesFreshRevisionForChanges() throws {
        try withExport { file, index in
            let count = 2_007
            try self.write((0..<count).map { self.message("Fixture text \($0)", index: $0) }, to: file)
            let grant = try self.approval(file)
            let reader = CodexReplayIngestor(storageURL: index, layout: .openCode)
            let first = try reader.scan(root: file, grant: grant, cancellation: self.cancellation)
            let session = try XCTUnwrap(first.sessions.first)
            XCTAssertEqual(first.state, .ready)
            XCTAssertTrue(first.coverage.issues.isEmpty)
            XCTAssertEqual(session.eventCount, count)
            XCTAssertEqual(session.eventWindowStart, 0)
            let head = try self.events(reader, file: file, grant: grant, session: session, limit: 2_000)
            let tail = try self.events(reader, file: file, grant: grant, session: session, offset: head.count)
            XCTAssertEqual(head.count, 2_000)
            XCTAssertEqual(tail.count, 7)
            let sequences = (head + tail).map(\.sequence)
            XCTAssertEqual(sequences, sequences.sorted())
            XCTAssertEqual(Set(sequences).count, count)
            let firstEvent = try XCTUnwrap(head.first)
            let lastEvent = try XCTUnwrap(tail.last)
            XCTAssertEqual(try self.excerpts(reader, file: file, grant: grant, session: session, event: firstEvent)[firstEvent.id]?.map(\.text),
                           ["Fixture text 0"])
            XCTAssertEqual(try self.excerpts(reader, file: file, grant: grant, session: session, event: lastEvent)[lastEvent.id]?.map(\.text),
                           ["Fixture text 2006"])
            let unchanged = try reader.scan(root: file, grant: grant, cancellation: self.cancellation)
            XCTAssertEqual(unchanged.sessions.first?.sourceRevision, session.sourceRevision)
            try self.write([self.message("Replacement snapshot")], to: file)
            XCTAssertThrowsError(try self.excerpts(reader, file: file, grant: grant, session: session, event: firstEvent))
            let replacement = try XCTUnwrap(reader.scan(root: file, grant: grant, cancellation: self.cancellation).sessions.first)
            XCTAssertEqual(replacement.id, session.id)
            XCTAssertNotEqual(replacement.sourceRevision, session.sourceRevision)
            XCTAssertFalse(replacement.isLive)
            XCTAssertTrue(try self.events(reader, file: file, grant: grant, session: session).isEmpty)
        }
    }

    func testProofRejectsSameSizeRewritesOutsideSamplesAndApprovalRejectsReplacements() throws {
        try withExport { file, index in
            let before = self.prefix + String(repeating: " ", count: 1_024)
            let text = "Proof fixture text"
            let object = self.message(text)
            try Data((before + object + "]}" + String(repeating: " ", count: 8_192)).utf8).write(to: file)
            let handle = try FileHandle(forWritingTo: file)
            defer { try? handle.close() }
            let time = timespec(tv_sec: 1_748_000_000, tv_nsec: 123_456_789)
            XCTAssertEqual(futimens(handle.fileDescriptor, [time, time]), 0)
            let grant = try self.approval(file)
            let reader = CodexReplayIngestor(storageURL: index, layout: .openCode)
            let session = try XCTUnwrap(reader.scan(root: file, grant: grant, cancellation: self.cancellation).sessions.first)
            let event = try XCTUnwrap(self.events(reader, file: file, grant: grant, session: session).first)
            XCTAssertEqual(try self.excerpts(reader, file: file, grant: grant, session: session, event: event)[event.id]?.map(\.text), [text])
            let marker = try XCTUnwrap(Data(object.utf8).range(of: Data(text.utf8)))
            try handle.seek(toOffset: UInt64(before.utf8.count + marker.lowerBound))
            try handle.write(contentsOf: Data("X".utf8))
            XCTAssertEqual(futimens(handle.fileDescriptor, [time, time]), 0)
            XCTAssertThrowsError(try self.events(reader, file: file, grant: grant, session: session))
            XCTAssertThrowsError(try self.excerpts(reader, file: file, grant: grant, session: session, event: event))
            let updated = try XCTUnwrap(reader.scan(root: file, grant: grant, cancellation: self.cancellation).sessions.first)
            XCTAssertNotEqual(updated.sourceRevision, session.sourceRevision)
            let updatedEvent = try XCTUnwrap(self.events(reader, file: file, grant: grant, session: updated).first)
            try FileManager.default.moveItem(at: file, to: file.deletingLastPathComponent().appendingPathComponent("original.json"))
            try self.write([object], to: file)
            XCTAssertThrowsError(try reader.scan(root: file, grant: grant, cancellation: self.cancellation))
            XCTAssertThrowsError(try self.excerpts(reader, file: file, grant: grant, session: updated, event: updatedEvent))
        }
    }

    func testSnapshotAndObjectSizeCapsFailClosed() throws {
        try withExport { file, index in
            try self.write([self.message(String(repeating: "x", count: ReplayJSONExportReader.maximumObjectBytes))], to: file)
            let grant = try self.approval(file)
            let reader = CodexReplayIngestor(storageURL: index, layout: .openCode)
            func validateLimit() throws {
                let snapshot = try reader.scan(root: file, grant: grant, cancellation: self.cancellation)
                XCTAssertEqual(snapshot.state, .unsupported)
                XCTAssertTrue(snapshot.sessions.isEmpty)
                XCTAssertEqual(snapshot.coverage.issues, [.oversizedRecords, .unsupportedFormat])
            }
            try validateLimit()
            let handle = try FileHandle(forWritingTo: file)
            defer { try? handle.close() }
            try handle.truncate(atOffset: 256 * 1024 * 1024 + 1)
            try validateLimit()
        }
    }

    private var prefix: String {
        #"{"info":{"id":"\#(sessionID)","slug":"test","projectID":"global","directory":"/private/fixture/raw","title":"Private export title","version":"1.2.27","time":{"created":1710000000000,"updated":1710000001000}},"messages":["#
    }

    // Synthetic values using the session, user, and text fields in OpenCode v1.2.27's export schema.
    private func message(_ text: String, index: Int = 0) -> String {
        #"{"info":{"id":"msg_private_\#(index)","sessionID":"\#(sessionID)","role":"user","time":{"created":1710000000123},"agent":"test","model":{"providerID":"test","modelID":"test"}},"parts":[{"id":"prt_private_\#(index)","messageID":"msg_private_\#(index)","sessionID":"\#(sessionID)","type":"text","text":"\#(text)"}]}"#
    }

    private func write(_ messages: [String], to file: URL) throws {
        try Data((prefix + messages.joined(separator: ",") + "]}\n").utf8).write(to: file)
    }

    private func withExport(_ body: (URL, URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("opencode-replay-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        try body(root.appendingPathComponent("private-fixture-export.json"), root.appendingPathComponent("replay.sqlite"))
    }

    private func approval(_ file: URL, backfill: Bool = true) throws -> CodexReplayIngestor.Grant {
        let source = try CodexRolloutSource(root: file, layout: .openCode)
        try source.validateSessionDirectory(checkCancellation: cancellation.check)
        return .init(id: UUID(), tokenKey: UUID(), identity: source.identity,
                     bookmark: nil, selectedAt: .now, backfill: backfill, paused: false)
    }

    private func events(_ reader: CodexReplayIngestor, file: URL, grant: CodexReplayIngestor.Grant,
                        session: ReplaySessionSummary, offset: Int = 0, limit: Int = 10) throws -> [ReplayEvent] {
        try reader.events(root: file, grant: grant, sessionID: session.id, offset: offset, limit: limit,
                          expectedSourceRevision: session.sourceRevision, cancellation: cancellation)
    }

    private func excerpts(_ reader: CodexReplayIngestor, file: URL, grant: CodexReplayIngestor.Grant,
                          session: ReplaySessionSummary, event: ReplayEvent) throws -> [String: [ReplayExcerptSection]] {
        try reader.excerpts(root: file, grant: grant, sessionID: session.id, revision: session.sourceRevision,
                            eventIDs: [event.id], cancellation: cancellation)
    }
}
