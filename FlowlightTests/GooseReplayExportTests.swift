import XCTest
@testable import Flowlight

final class GooseReplayExportTests: XCTestCase {
    private typealias Reader = ReplayJSONExportReader
    private typealias Projection = GooseReplayProjection

    // Synthetic values in the v1.61.1 `test_import_session_drops_approval_state` fixture's shape.
    // https://github.com/aaif-goose/goose/blob/v1.61.1/crates/goose/src/session/session_manager.rs#L5328
    private let header = #"""
    "id":"20260101_1","name":"Synthetic Goose title","working_dir":"/fixture","created_at":"2026-01-01T00:00:00Z","updated_at":"2026-01-01T00:00:00Z","extension_data":{"fixture":[null, true, {"escaped":"雪 } \\"}]},"message_count":2
    """#
    private let user = #"""
    {"id":"msg_fixture","role":"user","created":1767225601,"metadata":{"userVisible":true,"agentVisible":false},"content":[{"type":"text","text":"雪 } ] [ { , \" \\ 😀\nfirst"}]}
    """#
    private let assistant = #"""
    {"id":null,"role":"assistant","created":1767225600,"metadata":{"userVisible":true,"agentVisible":true},"content":[{"type":"text","text":"Visible one","annotations":null},{"type":"text","text":"Assistant-only text","annotations":{"audience":["assistant"]}},{"type":"thinking","thinking":"hidden reasoning"},{"type":"toolRequest","id":"opaque","toolCall":{"Ok":{"name":"example","arguments":{}}}},{"type":"text","text":"Visible two","annotations":{"audience":["user"]}}]}
    """#

    func testFirstPartyEnvelopePreservesByteRangesAndArrayOrder() throws {
        let prefix = " \n{\"conversation\": [\t"
        let separator = " , \r\n"
        let data = Data((prefix + user + separator + assistant + " ]," + header + "}\r\n").utf8)
        let firstStart = UInt64(prefix.utf8.count)
        let firstEnd = firstStart + UInt64(user.utf8.count)
        let secondStart = firstEnd + UInt64(separator.utf8.count)
        var offset: UInt64 = 0
        var frames: [Reader.Message] = []
        let session = try Reader.readGoose(snapshotSize: UInt64(data.count), cancellation: .init(), chunkBytes: 1,
                                           readAt: { start, count in
            XCTAssertEqual(count, 1)
            XCTAssertEqual(start, offset)
            offset += 1
            return data[Int(start)..<Int(start) + count]
        }, onMessage: { frames.append($0) })
        XCTAssertEqual(offset, UInt64(data.count))
        XCTAssertEqual(session.id, "20260101_1")
        XCTAssertEqual(frames, [
            .init(range: firstStart..<firstEnd, bytes: Data(user.utf8)),
            .init(range: secondStart..<secondStart + UInt64(assistant.utf8.count), bytes: Data(assistant.utf8))
        ])
        let projected = try frames.map { frame -> Projection.Message in
            guard case .message(let message) = Projection.project(frame) else { throw FixtureError.missingMessage }
            return message
        }
        XCTAssertEqual(projected.map(\.role), [.user, .assistant])
        XCTAssertGreaterThan(projected[0].timestamp, projected[1].timestamp)
    }

    func testProjectsOnlyUserVisibleTextAndRechecksExcerptKind() throws {
        let frame = makeFrame(assistant)
        guard case .message(let message) = Projection.project(frame) else { return XCTFail("Expected projected text") }
        XCTAssertEqual(message.timestamp, Date(timeIntervalSince1970: 1_767_225_600))
        XCTAssertEqual(message.timestampPrecision, .init(origin: .event, fractionalDigits: 0))
        XCTAssertEqual(message.coverageIssues, [.unknownRecords])
        XCTAssertEqual(message.stepMetadata.textUTF8Bytes, "Visible oneVisible two".utf8.count)
        let sections = Projection.sections(fromAuthenticatedMessage: frame.bytes, expectedKind: .assistantMessage)
        XCTAssertEqual(sections.count, 1)
        XCTAssertEqual(sections.first?.text, "Visible one\nVisible two")
        XCTAssertTrue(Projection.sections(fromAuthenticatedMessage: frame.bytes, expectedKind: .userMessage).isEmpty)

        let hidden = makeFrame(assistant.replacingOccurrences(of: #""userVisible":true"#, with: #""userVisible":false"#))
        XCTAssertEqual(Projection.project(hidden), .limited(.unknownRecords))
        XCTAssertTrue(Projection.sections(fromAuthenticatedMessage: hidden.bytes, expectedKind: .assistantMessage).isEmpty)
        let malformed = makeFrame(assistant.replacingOccurrences(of: #""userVisible":true"#, with: #""userVisible":1"#))
        XCTAssertEqual(Projection.project(malformed), .limited(.malformedRecords))

        let oldTime = makeFrame(assistant.replacingOccurrences(of: "1767225600", with: "1767225600123"))
        guard case .message(let old) = Projection.project(oldTime) else { return XCTFail("Expected a legacy timestamp") }
        XCTAssertEqual(old.timestamp.timeIntervalSince1970, 1_767_225_600.123, accuracy: 0.000_001)
        XCTAssertEqual(old.timestampPrecision.fractionalDigits, 3)
    }

    func testStrictEnvelopeAndTrailingValidation() throws {
        let accepted = try read(document()) { _ in XCTFail("Expected no messages") }
        XCTAssertEqual(accepted.id, "20260101_1")
        let valid = document(user)
        var provisional = 0
        XCTAssertThrowsError(try read(valid + " {}") { _ in provisional += 1 }) {
            XCTAssertEqual($0 as? Reader.ReadError, .invalidJSON)
        }
        XCTAssertEqual(provisional, 1)
        for malformed in [
            document(user + ","),
            document() + "\u{0}",
            "{" + header + #", "conversation":[],}"#,
            "{" + header + #", "ignored":[1,], "conversation":[]}"#,
            "{" + header + #", "ignored":truE, "conversation":[]}"#,
            document(user.replacingOccurrences(of: #""userVisible":true"#, with: #""userVisible":false,"userVisible":true"#)),
            document(user.replacingOccurrences(of: "first", with: #"\q"#))
        ] {
            XCTAssertThrowsError(try read(malformed)) { XCTAssertEqual($0 as? Reader.ReadError, .invalidJSON) }
        }
        for unsupported in [
            "{\(header)}",
            #"{"id":"20260101_1","conversation":[]}"#,
            "{" + header + #", "id":"duplicate", "conversation":[]}"#,
            "{" + header + #", "conversation":null}"#,
            "{" + header + #", "conversation":[], "conversation":[]}"#
        ] {
            XCTAssertThrowsError(try read(unsupported)) { XCTAssertEqual($0 as? Reader.ReadError, .unsupportedSchema) }
        }
    }

    func testBoundsMetadataObjectsAndMessageDepth() throws {
        let padding = String(repeating: "a", count: 300)
        let oversized = "{\(header),\"opaque\":{\"padding\":\"\(padding)\"},\"conversation\":[]}"
        XCTAssertThrowsError(try read(oversized, objectBytes: 256)) {
            XCTAssertEqual($0 as? Reader.ReadError, .objectTooLarge)
        }
        let oversizeMessage = document(user.replacingOccurrences(of: "first", with: padding))
        XCTAssertThrowsError(try read(oversizeMessage, objectBytes: 256)) {
            XCTAssertEqual($0 as? Reader.ReadError, .objectTooLarge)
        }
        XCTAssertThrowsError(try read(document(user), depth: 4)) {
            XCTAssertEqual($0 as? Reader.ReadError, .nestingTooDeep)
        }
        XCTAssertThrowsError(try Reader.readGoose(snapshotSize: 10, cancellation: .init(), readAt: { _, _ in
            Data("{}".utf8)
        }, onMessage: { _ in XCTFail("Expected a failed read") })) {
            XCTAssertEqual($0 as? Reader.ReadError, .shortRead)
        }
        let token = TrafficReadCancellation()
        var emissions = 0
        XCTAssertThrowsError(try read(document(user + "," + assistant), cancellation: token) { _ in
            emissions += 1
            token.cancel()
        }) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertEqual(emissions, 1)
    }

    func testStreamsConversationLargerThanThePerObjectLimit() throws {
        let prefix = Data(("{\(header),\"conversation\":[").utf8)
        let record = Data((user + ",").utf8)
        let suffix = Data((user + "]}").utf8)
        let repetitionCount = Reader.maximumObjectBytes / record.count + 1
        let suffixOffset = prefix.count + repetitionCount * record.count
        let size = suffixOffset + suffix.count
        var requested = 0
        var emitted = 0
        let session = try Reader.readGoose(snapshotSize: UInt64(size), cancellation: .init(), readAt: { offset, count in
            XCTAssertEqual(offset, UInt64(requested))
            XCTAssertLessThanOrEqual(count, Reader.maximumChunkBytes)
            requested += count
            return Data((Int(offset)..<Int(offset) + count).map { index in
                if index < prefix.count { return prefix[index] }
                if index >= suffixOffset { return suffix[index - suffixOffset] }
                return record[(index - prefix.count) % record.count]
            })
        }, onMessage: { message in
            let start = UInt64(prefix.count + emitted * record.count)
            XCTAssertEqual(message.range, start..<start + UInt64(record.count - 1))
            emitted += 1
        })
        XCTAssertEqual(session.id, "20260101_1")
        XCTAssertEqual(emitted, repetitionCount + 1)
        XCTAssertEqual(requested, size)
    }

    private enum FixtureError: Error { case missingMessage }

    private func document(_ messages: String = "") -> String { "{\(header),\"conversation\":[\(messages)]}" }

    private func makeFrame(_ json: String) -> Reader.Message {
        let data = Data(json.utf8)
        return .init(range: 0..<UInt64(data.count), bytes: data)
    }

    private func read(_ json: String, objectBytes: Int = Reader.maximumObjectBytes, depth: Int = Reader.maximumDepth,
                      cancellation: TrafficReadCancellation = .init(),
                      onMessage: (Reader.Message) throws -> Void = { _ in }) throws -> Reader.GooseSession {
        let data = Data(json.utf8)
        return try Reader.readGoose(snapshotSize: UInt64(data.count), cancellation: cancellation, chunkBytes: 7,
                                    objectBytes: objectBytes, depth: depth, readAt: { offset, count in
            data[Int(offset)..<Int(offset) + count]
        }, onMessage: onMessage)
    }
}
