import XCTest
@testable import Flowlight

final class OpenCodeReplayProjectionTests: XCTestCase {
    private typealias Adapter = OpenCodeReplayProjection

    // Synthetic records use the pinned v1.2.27 message-v2.ts schema and export.ts wrapper.
    private let userInfo = #"{"id":"msg_fixture_user","sessionID":"ses_fixture","role":"user","time":{"created":1710000000123},"agent":"test","model":{"providerID":"test","modelID":"test"}}"#
    private let assistantInfo = #"{"id":"msg_fixture_assistant","sessionID":"ses_fixture","role":"assistant","parentID":"msg_fixture_user","time":{"created":1710000000456,"completed":1710000001000},"agent":"test","mode":"test","modelID":"test","providerID":"test","path":{"cwd":"/private/fixture","root":"/private/fixture"},"cost":0,"tokens":{"input":4,"output":12,"reasoning":0,"cache":{"read":0,"write":0}}}"#

    func testFirstPartyExportProjectsOrderedTextForBothRoles() throws {
        let user = record(info: userInfo, parts: [text("雪", messageID: "msg_fixture_user")])
        let assistant = record(info: assistantInfo, parts: [
            text("First", messageID: "msg_fixture_assistant", index: 1),
            #"{"id":"prt_reasoning","messageID":"msg_fixture_assistant","sessionID":"ses_fixture","type":"reasoning","text":"hidden reasoning","time":{"start":1710000000500,"end":1710000000550}}"#,
            text("Second", messageID: "msg_fixture_assistant", index: 2)
        ])
        let source = Data((#"{"info":{"id":"ses_fixture","slug":"test","projectID":"global","directory":"/private/fixture","title":"Private title","version":"1.2.27","time":{"created":1710000000000,"updated":1710000001000}},"messages":["# + user + "," + assistant + "]}").utf8)
        var frames: [ReplayJSONExportReader.Message] = []
        let session = try ReplayJSONExportReader.readOpenCode(snapshotSize: UInt64(source.count), cancellation: .init(),
                                                              chunkBytes: 13, readAt: { offset, count in
            source[Int(offset)..<Int(offset) + count]
        }, onMessage: { frames.append($0) })
        XCTAssertEqual(frames.count, 2)
        let userProjection = try XCTUnwrap(message(from: Adapter.project(frames[0])))
        XCTAssertEqual(userProjection.role.eventKind, .userMessage)
        XCTAssertEqual(userProjection.timestamp, Date(timeIntervalSince1970: 1_710_000_000.123))
        XCTAssertEqual(userProjection.timestampPrecision, .init(origin: .event, fractionalDigits: 3))
        XCTAssertEqual(userProjection.stepMetadata, .init(textUTF8Bytes: 3))
        XCTAssertEqual(userProjection.textPartIndices, [0])
        XCTAssertTrue(userProjection.coverageIssues.isEmpty)

        let assistantProjection = try XCTUnwrap(message(from: Adapter.project(frames[1])))
        XCTAssertEqual(assistantProjection.role.eventKind, .assistantMessage)
        XCTAssertEqual(assistantProjection.timestamp, Date(timeIntervalSince1970: 1_710_000_000.456))
        XCTAssertEqual(assistantProjection.stepMetadata, .init(textUTF8Bytes: 11))
        XCTAssertEqual(assistantProjection.textPartIndices, [0, 2])
        XCTAssertEqual(assistantProjection.coverageIssues, [.unknownRecords])
        let sections = Adapter.sections(fromAuthenticatedMessage: frames[1].bytes, expectedKind: .assistantMessage) { $0 == session.id }
        XCTAssertEqual(sections, [.init(kind: .message, text: "First\nSecond", truncated: false)])
    }

    func testIgnoresSyntheticAndIgnoredTextAndLeavesToolOnlyRecordsLimited() throws {
        let visible = text("Visible", messageID: "msg_fixture_user")
        let synthetic = text("Synthetic text", messageID: "msg_fixture_user", index: 1, flags: #", "synthetic": true"#)
        let ignored = text("Ignored text", messageID: "msg_fixture_user", index: 2, flags: #", "ignored": true"#)
        let tool = #"{"id":"prt_tool","messageID":"msg_fixture_user","sessionID":"ses_fixture","type":"tool","callID":"fixture_call","tool":"example","state":{"status":"pending","input":{},"raw":""}}"#
        let projected = try XCTUnwrap(message(from: projection(info: userInfo, parts: [synthetic, visible, ignored, tool])))
        XCTAssertEqual(projected.textPartIndices, [1])
        XCTAssertEqual(projected.stepMetadata, .init(textUTF8Bytes: 7))
        XCTAssertEqual(projected.coverageIssues, [.unknownRecords])
        XCTAssertEqual(sections(info: userInfo, parts: [synthetic, visible, ignored, tool]),
                       [.init(kind: .message, text: "Visible", truncated: false)])
        XCTAssertEqual(projection(info: userInfo, parts: [tool]), .limited(.unknownRecords))
        XCTAssertEqual(projection(info: userInfo, parts: [synthetic, ignored]), .limited(.unknownRecords))
        XCTAssertTrue(sections(info: userInfo, parts: [synthetic, ignored]).isEmpty)
    }

    func testExcerptUsesSharedRedactionAndBindsKindAndSession() {
        let parts = [
            text("sk-", messageID: "msg_fixture_user"),
            text("abcdef0123456789abcdef", messageID: "msg_fixture_user", index: 1)
        ]
        let bytes = Data(record(info: userInfo, parts: parts).utf8)
        XCTAssertTrue(Adapter.sections(fromAuthenticatedMessage: bytes, expectedKind: .assistantMessage) { _ in true }.isEmpty)
        XCTAssertTrue(Adapter.sections(fromAuthenticatedMessage: bytes, expectedKind: .userMessage) { _ in false }.isEmpty)
        XCTAssertEqual(Adapter.sections(fromAuthenticatedMessage: bytes, expectedKind: .userMessage) { $0 == "ses_fixture" },
                       [.init(kind: .message, text: "[Redacted]", truncated: false)])
    }

    func testRejectsMalformedExpectedFieldsAndForeignTextOwnership() {
        let valid = text("Visible", messageID: "msg_fixture_user")
        for created in ["true", "1.5", "-1", "9007199254740992", #""1710000000123""#] {
            let info = userInfo.replacingOccurrences(of: "1710000000123", with: created)
            XCTAssertEqual(projection(info: info, parts: [valid]), .limited(.malformedRecords))
        }
        XCTAssertEqual(projection(info: userInfo.replacingOccurrences(of: #""user""#, with: #""system""#), parts: [valid]),
                       .limited(.unknownRecords))
        let malformedParts = [
            text("Foreign message", messageID: "msg_other"),
            valid.replacingOccurrences(of: "ses_fixture", with: "ses_other"),
            text("Invalid flag", messageID: "msg_fixture_user", flags: #", "ignored": 0"#),
            valid.replacingOccurrences(of: #""Visible""#, with: "null"),
            "null"
        ]
        for malformed in malformedParts {
            XCTAssertEqual(projection(info: userInfo, parts: [valid, malformed]), .limited(.malformedRecords))
            XCTAssertTrue(sections(info: userInfo, parts: [valid, malformed]).isEmpty)
        }
    }

    func testProjectionBoundsPartGrowth() {
        let parts = (0..<129).map { text("Part", messageID: "msg_fixture_user", index: $0) }
        XCTAssertEqual(projection(info: userInfo, parts: parts), .limited(.oversizedRecords))
        XCTAssertTrue(sections(info: userInfo, parts: parts).isEmpty)
    }

    private func text(_ content: String, messageID: String, index: Int = 0, flags: String = "") -> String {
        "{\"id\":\"prt_fixture_\(index)\",\"sessionID\":\"ses_fixture\",\"messageID\":\"\(messageID)\",\"type\":\"text\",\"text\":\"\(content)\"\(flags)}"
    }

    private func record(info: String, parts: [String]) -> String {
        "{\"info\":\(info),\"parts\":[\(parts.joined(separator: ","))]}"
    }

    private func projection(info: String, parts: [String]) -> Adapter.Projection {
        let bytes = Data(record(info: info, parts: parts).utf8)
        return Adapter.project(.init(range: 0..<UInt64(bytes.count), bytes: bytes))
    }

    private func message(from projection: Adapter.Projection) -> Adapter.Message? {
        guard case .message(let message) = projection else { return nil }
        return message
    }

    private func sections(info: String, parts: [String]) -> [ReplayExcerptSection] {
        Adapter.sections(fromAuthenticatedMessage: Data(record(info: info, parts: parts).utf8), expectedKind: .userMessage) {
            $0 == "ses_fixture"
        }
    }
}
