import XCTest
@testable import Flowlight

final class ReplayJSONExportReaderTests: XCTestCase {
    private typealias Reader = ReplayJSONExportReader

    // Synthetic values in the export.ts envelope at OpenCode v1.2.27 (4ee426ba549131c4903a71dfb6259200467aca81).
    // The message and text part follow the `fill` fixture in its test/session/messages-pagination.test.ts.
    private let sessionInfo = #"{"id":"ses_fixture","slug":"fixture","projectID":"global","directory":"/fixture","title":"Synthetic session","version":"1.2.27","time":{"created":1710000000123,"updated":1710000000456}}"#
    private let fixtureMessage = #"""
    {
      "info": {"id":"msg_fixture","sessionID":"ses_fixture","role":"user","time":{"created":1710000000123},"agent":"test","model":{"providerID":"test","modelID":"test"}},
      "parts": [{"id":"prt_fixture","sessionID":"ses_fixture","messageID":"msg_fixture","type":"text","text":"雪 } ] [ { , \" \\ 😀\n"}]
    }
    """#

    func testFirstPartyShapeEmitsExactObjectBytesAcrossSingleByteReads() throws {
        let first = fixtureMessage
        let second = fixtureMessage.replacingOccurrences(of: "msg_fixture", with: "msg_second")
            .replacingOccurrences(of: "prt_fixture", with: "prt_second")
        let prefix = " \t\r\n{\"info\":\(sessionInfo),\"messages\":[\r\n "
        let separator = ",\n\t"
        let data = Data((prefix + first + separator + second + "\n ]}\r\n").utf8)
        let firstStart = UInt64(prefix.utf8.count)
        let firstEnd = firstStart + UInt64(first.utf8.count)
        let secondStart = firstEnd + UInt64(separator.utf8.count)
        var requested: UInt64 = 0
        var messages: [Reader.Message] = []
        let session = try Reader.readOpenCode(snapshotSize: UInt64(data.count), cancellation: .init(), chunkBytes: 1,
                                              readAt: { offset, count in
            XCTAssertEqual(count, 1)
            XCTAssertEqual(offset, requested)
            requested += UInt64(count)
            return data[Int(offset)..<Int(offset) + count] // Deliberately return a nonzero-index slice.
        }, onMessage: { messages.append($0) })

        XCTAssertEqual(requested, UInt64(data.count))
        XCTAssertEqual(session.id, "ses_fixture")
        XCTAssertEqual(session.title, "Synthetic session")
        XCTAssertEqual(session.version, "1.2.27")
        XCTAssertEqual(session.time, .init(created: 1710000000123, updated: 1710000000456))
        XCTAssertEqual(messages, [
            .init(range: firstStart..<firstEnd, bytes: Data(first.utf8)),
            .init(range: secondStart..<secondStart + UInt64(second.utf8.count), bytes: Data(second.utf8))
        ])
    }

    func testSupportsReorderedMembersEscapedKeysAndAnEmptyArray() throws {
        let metadataFirst = try read("{\"info\":\(sessionInfo),\"messages\":[]}") { _ in XCTFail("Expected no messages") }
        var count = 0
        let messagesFirst = try read(#"{"messages":["# + fixtureMessage + #"],"info":"# + sessionInfo + "}") { _ in
            count += 1
        }
        XCTAssertEqual(messagesFirst, metadataFirst)
        XCTAssertEqual(count, 1)
    }

    func testRejectsMalformedDocumentsAndNestedValues() throws {
        let prefix = "{\"info\":\(sessionInfo),\"messages\":["
        let malformed = [
            "", "[]", "{" + #""info" "# + sessionInfo + "}",
            prefix + fixtureMessage + ",]}", prefix + fixtureMessage + "] ,}",
            prefix + fixtureMessage + "\n" + fixtureMessage + "]}", prefix + fixtureMessage,
            prefix + #"{"info":{"sessionID":"ses_fixture",},"parts":[]}"# + "]}",
            prefix + #"{"info":{"sessionID":"ses_fixture"},"parts":[1, ]}"# + "]}",
            prefix + #"{"info":{"sessionID":"ses_fixture"},"parts":[truefalse]}"# + "]}",
            prefix + #"{"info":{"sessionID":"ses_fixture"},"parts":[{"text":"\q"}]}"# + "]}",
            prefix + #"{"info":{"sessionID":"ses_fixture"},"parts":[{]]}"# + "]}",
            prefix + #"{"info":{"sessionID":"ses_fixture"},"parts":[{"text":"unfinished"#,
            prefix + #"{"info":{"sessionID":"ses_fixture"},"parts":[{"text":""# + "\u{0}" + #""}]}"# + "]}"
        ]
        for data in malformed.map({ Data($0.utf8) }) + [
            Data((prefix + #"{"info":{"sessionID":"ses_fixture"},"parts":[""#).utf8) + Data([0xFF]) + Data(#""]}]}"#.utf8)
        ] {
            XCTAssertThrowsError(try read(data)) { XCTAssertEqual($0 as? Reader.ReadError, .invalidJSON) }
        }
    }

    func testRejectsTrailingDataAfterDeliveringOnlyProvisionalFrames() throws {
        let complete = "{\"info\":\(sessionInfo),\"messages\":[\(fixtureMessage)]}"
        for suffix in [" {}", " " + complete, "\nextra", "\u{0}", "\u{a0}"] {
            var count = 0
            XCTAssertThrowsError(try read(complete + suffix) { _ in count += 1 }) {
                XCTAssertEqual($0 as? Reader.ReadError, .invalidJSON)
            }
            XCTAssertEqual(count, 1)
        }
    }

    func testRejectsUnsupportedEnvelopeAndMixedSessionIDs() throws {
        let otherInfo = sessionInfo.replacingOccurrences(of: "ses_fixture", with: "ses_other")
        let unsupported = [
            #"{"messages":[]}"#,
            "{\"info\":\(sessionInfo)}",
            #"{"info":{"id":"foreign"},"messages":[]}"#,
            "{\"info\":\(sessionInfo),\"messages\":[],\"messages\":[]}",
            "{\"info\":\(sessionInfo),\"messages\":[],\"unknown\":[]}",
            "{\"info\":\(sessionInfo),\"messages\":[{}]}",
            "{\"info\":\(sessionInfo),\"messages\":[{\"info\":{\"sessionID\":\"ses_fixture\"},\"parts\":{}}]}",
            "{\"info\":\(otherInfo),\"messages\":[\(fixtureMessage)]}",
            "{\"messages\":[\(fixtureMessage)],\"info\":\(otherInfo)}"
        ]
        for json in unsupported {
            XCTAssertThrowsError(try read(json)) { XCTAssertEqual($0 as? Reader.ReadError, .unsupportedSchema) }
        }
    }

    func testBoundsObjectSizeAndContainerDepth() throws {
        let exactSize = fixtureMessage.utf8.count
        let json = "{\"info\":\(sessionInfo),\"messages\":[\(fixtureMessage)]}"
        _ = try read(Data(json.utf8), objectBytes: exactSize, depth: 5)
        XCTAssertThrowsError(try read(Data(json.utf8), objectBytes: exactSize - 1)) {
            XCTAssertEqual($0 as? Reader.ReadError, .objectTooLarge)
        }
        XCTAssertThrowsError(try read(Data(json.utf8), depth: 4)) {
            XCTAssertEqual($0 as? Reader.ReadError, .nestingTooDeep)
        }
        let deepInfo = #"{"info":{"id":"ses_fixture","unknown":[[[0]]]},"messages":[]}"#
        XCTAssertThrowsError(try read(Data(deepInfo.utf8), depth: 4)) {
            XCTAssertEqual($0 as? Reader.ReadError, .nestingTooDeep)
        }
    }

    func testReadsManyRecordsInBoundedChunksFromOneVirtualSnapshot() throws {
        let prefix = Data("{\"info\":\(sessionInfo),\"messages\":[".utf8)
        let record = Data((fixtureMessage + ",").utf8)
        let suffix = Data((fixtureMessage + "]}").utf8)
        let repeatedCount = Reader.maximumObjectBytes / record.count + 1
        let suffixOffset = prefix.count + repeatedCount * record.count
        let size = suffixOffset + suffix.count
        XCTAssertGreaterThan(size, Reader.maximumObjectBytes)
        var requested = 0
        var emitted = 0
        _ = try Reader.readOpenCode(snapshotSize: UInt64(size), cancellation: .init(), readAt: { offset, count in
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
        XCTAssertEqual(emitted, repeatedCount + 1)
        XCTAssertEqual(requested, size)
    }

    func testStopsEarlyAtObjectLimitInAVeryLargeSnapshot() throws {
        let prefix = Data(("{\"info\":\(sessionInfo),\"messages\":[" + #"{"padding":""#).utf8)
        var requested = 0
        XCTAssertThrowsError(try Reader.readOpenCode(snapshotSize: 250 * 1024 * 1024, cancellation: .init(),
                                                      chunkBytes: 64, objectBytes: 256, readAt: { offset, count in
            XCTAssertEqual(offset, UInt64(requested))
            requested += count
            return Data((Int(offset)..<Int(offset) + count).map { $0 < prefix.count ? prefix[$0] : 0x61 })
        }, onMessage: { _ in XCTFail("Expected only complete objects") })) {
            XCTAssertEqual($0 as? Reader.ReadError, .objectTooLarge)
        }
        XCTAssertLessThanOrEqual(requested, prefix.count + 256 + 64)
    }

    func testStopsOnShortReadAndCancellation() throws {
        XCTAssertThrowsError(try Reader.readOpenCode(snapshotSize: 10, cancellation: .init(),
                                                      readAt: { _, _ in Data("{}".utf8) }, onMessage: { _ in XCTFail() })) {
            XCTAssertEqual($0 as? Reader.ReadError, .shortRead)
        }
        let data = Data("{\"info\":\(sessionInfo),\"messages\":[\(fixtureMessage),\(fixtureMessage)]}".utf8)
        let cancellation = TrafficReadCancellation()
        var emissions = 0
        XCTAssertThrowsError(try read(data, cancellation: cancellation) { _ in
            emissions += 1
            cancellation.cancel()
        }) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertEqual(emissions, 1)
    }

    private func read(_ json: String, onMessage: (Reader.Message) throws -> Void = { _ in }) throws -> Reader.Session {
        try read(Data(json.utf8), onMessage: onMessage)
    }

    private func read(_ data: Data, objectBytes: Int = Reader.maximumObjectBytes, depth: Int = Reader.maximumDepth,
                      cancellation: TrafficReadCancellation = .init(),
                      onMessage: (Reader.Message) throws -> Void = { _ in }) throws -> Reader.Session {
        try Reader.readOpenCode(snapshotSize: UInt64(data.count), cancellation: cancellation, chunkBytes: 7,
                                objectBytes: objectBytes, depth: depth, readAt: { offset, count in
            data[Int(offset)..<Int(offset) + count]
        }, onMessage: onMessage)
    }
}
