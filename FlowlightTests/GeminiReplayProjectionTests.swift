import Foundation
import XCTest
@testable import Flowlight

final class GeminiReplayProjectionTests: XCTestCase {
    private typealias Projection = GeminiReplayProjection
    private typealias Keys = GeminiReplayFixtureKeys
    private let header = #"{"sessionId":"fixture-native-session","projectHash":"fixture-private-project","directories":["/fixture/private-dir"],"kind":"main"}"#
    private let timestamp = "2026-01-01T00:00:00.000Z"

    @discardableResult
    private func append(_ line: String, to reader: inout Projection.Reader, ending: String = "\n",
                        proof: Projection.LineProof = Keys.proof) throws -> Data {
        let framed = Data(line.utf8)
        let physical = framed + Data(ending.utf8)
        let start = reader.offset
        try reader.apply(framed, range: start..<(start + UInt64(physical.count)), alias: Keys.alias, proof: proof)
        return physical
    }

    private func message(_ id: String, content: String = "fixture-transcript") -> String {
        #"{"id":"\#(id)","type":"user","timestamp":"\#(timestamp)","content":"\#(content)"}"#
    }

    func testRestartKeepsAliasesAndExactProofsThenReplacesRowsOnPatch() throws {
        let sessionID = Keys.alias(.session, "fixture-native-session")
        var reader = try Projection.Reader(historicalApproval: true, expectedSessionID: sessionID)
        var signed: [Data] = []
        func sign(_ bytes: Data) -> Data {
            signed.append(bytes)
            return Keys.proof(bytes)
        }
        try append(header, to: &reader, proof: sign)
        let original = try append(message("fixture-native-message", content: "old payload"), to: &reader, ending: "\r\n", proof: sign)
        let another = try append(message("other-message", content: "different but same logical order after patch"), to: &reader, proof: sign)
        let before = reader.finish()
        let first = try XCTUnwrap(before.replacement?.rows.first)
        let id = first.event.id
        XCTAssertEqual(first.event.sequence, 0)
        XCTAssertEqual(first.excerpt?.range.lowerBound, UInt64(header.utf8.count + 1))
        XCTAssertEqual(signed, [original, another])
        XCTAssertEqual(before.checkpoint.sessionID, sessionID)

        let bytes = try JSONEncoder().encode(before.checkpoint)
        let serialized = String(decoding: bytes, as: UTF8.self)
        for privateValue in ["fixture-native-session", "fixture-native-message", "other-message", "fixture-private-project",
                             "private-dir", "old payload", "different but same logical order after patch"] {
            XCTAssertFalse(serialized.contains(privateValue))
        }
        let restored = try JSONDecoder().decode(Projection.Checkpoint.self, from: bytes)
        reader = try Projection.Reader(historicalApproval: true, resuming: restored, expectedSessionID: sessionID)
        XCTAssertEqual(reader.finish().checkpoint, before.checkpoint)
        XCTAssertNil(reader.finish().replacement)
        XCTAssertEqual(reader.sections(for: id, exactLine: original, alias: Keys.alias, proof: Keys.proof).map(\.text), ["old payload"])
        XCTAssertTrue(reader.sections(for: id, exactLine: Data(original.dropLast(2)) + Data(" \n".utf8), alias: Keys.alias, proof: Keys.proof).isEmpty)
        XCTAssertTrue(reader.sections(for: id, exactLine: original, alias: Keys.alias, proof: { _ in Data(repeating: 0, count: 32) }).isEmpty)
        XCTAssertEqual(signed.count, 2)

        let patch = try append(#"{"$patch":{"id":"fixture-native-message","content":"new payload"}}"#, to: &reader, proof: sign)
        let after = reader.finish()
        let patched = try XCTUnwrap(after.replacement?.rows.first)
        XCTAssertEqual(patched.event.id, id)
        XCTAssertEqual(patched.event.sequence, 0)
        XCTAssertEqual(patched.excerpt?.range.lowerBound, restored.offset)
        XCTAssertEqual(after.replacement?.rows.last, before.replacement?.rows.last)
        XCTAssertTrue(reader.sections(for: id, exactLine: original, alias: Keys.alias, proof: Keys.proof).isEmpty)
        XCTAssertEqual(reader.sections(for: id, exactLine: patch, alias: Keys.alias, proof: Keys.proof).map(\.text), ["new payload"])
        XCTAssertEqual(signed, [original, another, patch])
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(after.checkpoint), as: UTF8.self).contains(Keys.proof(original).base64EncodedString()))
    }

    func testCheckpointLineHasSeparateSelectorsForMessageToolArgumentsAndMaskedResult() throws {
        var reader = try Projection.Reader(historicalApproval: true)
        try append(header, to: &reader)
        let snapshot = try append(#"{"$set":{"messages":[{"id":"same","type":"gemini","timestamp":"\#(timestamp)","content":"response fixture","toolCalls":[{"id":"same","name":"custom-private-name","timestamp":"\#(timestamp)","status":"success","args":{"x":"arg fixture"},"result":"result fixture"}]}]}}"#,
                                  to: &reader)
        let rows = try XCTUnwrap(reader.finish().replacement?.rows)
        XCTAssertEqual(rows.map(\.event.kind), [.assistantMessage, .toolCall, .toolResult])
        XCTAssertEqual(rows.map(\.event.sequence), [0, 1, 2])
        XCTAssertEqual(Set(rows.compactMap(\.excerpt?.range)).count, 1)
        XCTAssertEqual(Set(rows.compactMap(\.excerpt?.proof)).count, 1)
        XCTAssertEqual(Set(rows.map(\.event.id)).count, 3)
        XCTAssertNotEqual(Keys.alias(.message, "same"), Keys.alias(.tool, "same"))
        let values = rows.map { reader.sections(for: $0.event.id, exactLine: snapshot, alias: Keys.alias, proof: Keys.proof) }
        XCTAssertEqual(values[0].map(\.text), ["response fixture"])
        XCTAssertEqual(values[1].map(\.kind), [.arguments])
        XCTAssertTrue(values[1].first?.text.contains("arg fixture") == true)
        XCTAssertEqual(values[2].map(\.text), ["result fixture"])
        XCTAssertEqual(rows[1].event.callID, rows[2].event.callID)
        XCTAssertEqual(rows[2].event.outcome, .succeeded)
        XCTAssertNil(rows[2].event.timestamp)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(reader.finish().checkpoint), as: UTF8.self).contains("custom-private-name"))
    }

    func testAllRowsRemainReadableThroughStateBoundAndRewind() throws {
        var reader = try Projection.Reader(historicalApproval: true)
        try append(header, to: &reader)
        var firstLine = Data()
        for i in 0..<Projection.maximumEntries {
            let line = try append(message("msg-\(i)"), to: &reader)
            if i == 0 { firstLine = line }
        }
        let full = reader.finish()
        let window = try XCTUnwrap(full.replacement)
        XCTAssertEqual(window.rows.count, Projection.maximumEntries)
        XCTAssertEqual(window.start, 0)
        XCTAssertEqual(window.rows.first?.event.sequence, 0)
        let oldest = try XCTUnwrap(window.rows.first?.event.id)
        XCTAssertEqual(reader.sections(for: oldest, exactLine: firstLine, alias: Keys.alias, proof: Keys.proof).map(\.text),
                       ["fixture-transcript"])
        XCTAssertThrowsError(try append(message("over-the-cap"), to: &reader)) {
            XCTAssertEqual($0 as? GeminiReplayParser.Failure, .stateLimit)
        }
        XCTAssertEqual(reader.offset, full.checkpoint.offset)
        let encoded = try JSONEncoder().encode(full.checkpoint)
        XCTAssertLessThan(encoded.count, 1_048_576)

        reader = try Projection.Reader(historicalApproval: true, resuming: JSONDecoder().decode(Projection.Checkpoint.self, from: encoded))
        try append(#"{"$rewindTo":"msg-4"}"#, to: &reader, proof: { _ in XCTFail("Rewind need not hash an excerpt"); return Data() })
        let after = try XCTUnwrap(reader.finish().replacement)
        XCTAssertEqual(after.start, 0)
        XCTAssertEqual(after.rows.map(\.event.sequence), [0, 1, 2, 3])
        let recovered = try XCTUnwrap(after.rows.first)
        XCTAssertEqual(reader.sections(for: recovered.event.id, exactLine: firstLine, alias: Keys.alias, proof: Keys.proof).map(\.text), ["fixture-transcript"])
        XCTAssertNil(reader.excerpt(for: try XCTUnwrap(window.rows.last?.event.id)))
    }

    func testMetadataOnlyAndBlankLinesAdvanceWithoutReplacementOrProof() throws {
        var reader = try Projection.Reader(historicalApproval: true)
        try append(header, to: &reader)
        try append(message("first"), to: &reader)
        let original = reader.finish()
        reader = try Projection.Reader(historicalApproval: true, resuming: original.checkpoint)
        func unused(_ line: Data) -> Data { XCTFail("Unexpected proof request"); return Data() }
        try append(#"{"$set":{"lastUpdated":"2026-01-01T00:00:01.000Z"}}"#, to: &reader, proof: unused)
        try append("", to: &reader, proof: unused)
        let next = reader.finish()
        XCTAssertGreaterThan(next.checkpoint.offset, original.checkpoint.offset)
        XCTAssertNotEqual(next.checkpoint.lastUpdated, original.checkpoint.lastUpdated)
        XCTAssertNil(next.replacement)
        try append(#"{"$set":{"messages":[]}}"#, to: &reader, proof: unused)
        XCTAssertEqual(reader.finish().replacement?.rows, [])
    }

    func testAppendBeyondTwoThousandKeepsHistoryAndRewritingOldestRowRotatesRevision() throws {
        var reader = try Projection.Reader(historicalApproval: true)
        try append(header, to: &reader)
        let oldestLine = try append(message("m-0"), to: &reader)
        for i in 1..<2_000 { try append(message("m-\(i)"), to: &reader) }
        let initial = reader.finish()
        reader = try Projection.Reader(historicalApproval: true, resuming: initial.checkpoint)
        try append(message("appended"), to: &reader)
        let appended = reader.finish()
        XCTAssertTrue(appended.isPureAppend)
        XCTAssertFalse(appended.requiresNewRevision)
        XCTAssertEqual(appended.firstAppendedSequence, 2_000)
        XCTAssertEqual(appended.replacement?.start, 0)
        XCTAssertEqual(appended.replacement?.rows.count, 2_001)
        XCTAssertEqual(appended.replacement?.rows.dropLast().map(\.event), initial.replacement?.rows.map(\.event))

        reader = try Projection.Reader(historicalApproval: true, resuming: appended.checkpoint)
        let patch = try append(#"{"$patch":{"id":"m-0","content":"different old prompt"}}"#, to: &reader)
        try append(message("second-append"), to: &reader)
        let rewritten = reader.finish()
        XCTAssertFalse(rewritten.isPureAppend)
        XCTAssertTrue(rewritten.requiresNewRevision)
        XCTAssertEqual(rewritten.replacement?.start, 0)
        XCTAssertEqual(rewritten.replacement?.rows.count, 2_002)
        let oldestID = try XCTUnwrap(rewritten.replacement?.rows.first?.event.id)
        XCTAssertTrue(reader.sections(for: oldestID, exactLine: oldestLine, alias: Keys.alias, proof: Keys.proof).isEmpty)
        XCTAssertEqual(reader.sections(for: oldestID, exactLine: patch, alias: Keys.alias, proof: Keys.proof).map(\.text),
                       ["different old prompt"])
    }

    func testRejectsUnapprovedHistoryGapsInvalidProofAndForeignCheckpoint() throws {
        XCTAssertThrowsError(try Projection.Reader(historicalApproval: false)) {
            XCTAssertEqual($0 as? Projection.Failure, .historicalApprovalRequired)
        }
        var reader = try Projection.Reader(historicalApproval: true)
        let line = Data(header.utf8)
        XCTAssertThrowsError(try reader.apply(line, range: 3..<(UInt64(line.count) + 4), alias: Keys.alias, proof: Keys.proof)) {
            XCTAssertEqual($0 as? Projection.Failure, .noncontiguousLine)
        }
        XCTAssertEqual(reader.offset, 0)
        try append(header, to: &reader)
        let headerOffset = reader.offset
        XCTAssertThrowsError(try append(message("first"), to: &reader, proof: { _ in Data([0]) })) {
            XCTAssertEqual($0 as? Projection.Failure, .invalidProof)
        }
        XCTAssertEqual(reader.offset, headerOffset)
        XCTAssertNil(reader.finish().replacement)
        XCTAssertThrowsError(try Projection.Reader(historicalApproval: true, resuming: reader.finish().checkpoint,
                                                    expectedSessionID: Keys.alias(.session, "different"))) {
            XCTAssertEqual($0 as? GeminiReplayParser.Failure, .conflictingSession)
        }
    }
}
