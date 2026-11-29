import CryptoKit
import Foundation
import XCTest
@testable import Flowlight

enum GeminiReplayFixtureKeys {
    private static let key = SymmetricKey(data: Data("synthetic-gemini-test-only".utf8))

    static func alias(_ domain: GeminiReplayParser.IdentityDomain, _ wire: String) -> UUID {
        let digest = HMAC<SHA256>.authenticationCode(for: Data("id:\(domain.rawValue):\(wire)".utf8), using: key)
        let b = Array(digest.prefix(16))
        return UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]))
    }

    static func proof(_ line: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: Data("proof:".utf8) + line, using: key))
    }
}

final class GeminiReplayParserTests: XCTestCase {
    private typealias Parser = GeminiReplayParser
    private let header = #"{"sessionId":"mixed-session","projectHash":"test-project-hash","startTime":"2026-01-01T00:00:00.000Z","lastUpdated":"2026-01-01T00:00:00.000Z","kind":"main"}"#
    private let time = "2026-01-01T00:02:00.000Z"

    private struct Line {
        let data: Data
        let range: Range<UInt64>

        init(_ body: String, at offset: UInt64 = 0, ending: String = "\n") {
            data = Data((body + ending).utf8)
            range = offset..<(offset + UInt64(data.count))
        }

        func parse() throws -> GeminiReplayParser.Record { try GeminiReplayParser.parse(data, range: range, alias: GeminiReplayFixtureKeys.alias) }
    }

    private func message(_ id: String, type: String = "user", content: String = #""prompt""#,
                         fields: String = "") -> String {
        #"{"id":"\#(id)","type":"\#(type)","timestamp":"\#(time)","content":\#(content)\#(fields)}"#
    }

    private func tool(_ id: String, status: String = "success", result: String = #""raw-output""#) -> String {
        #"{"id":"\#(id)","name":"read_file","args":{"path":"README.md","password":"fixture-secret"},"result":\#(result),"status":"\#(status)","timestamp":"\#(time)"}"#
    }

    private func state(limit: Int = 50_000) throws -> Parser.State {
        var state = Parser.State(expectedSessionID: GeminiReplayFixtureKeys.alias(.session, "mixed-session"), maximumEntries: limit)
        try state.apply(Line(header).parse())
        return state
    }

    private func excerpt(_ state: Parser.State, _ source: Parser.TextSource?, from line: Line) throws -> [ReplayExcerptSection] {
        let source = try XCTUnwrap(source)
        XCTAssertEqual(source.range, line.range)
        let message = try XCTUnwrap(state.messages.first {
            $0.text == source || $0.tools.contains { $0.arguments == source || $0.result == source }
        })
        return state.sections(from: line.data, messageID: message.id, source: source, alias: GeminiReplayFixtureKeys.alias)
    }

    // Adapted from upstream chatRecordingService.test.ts, main@60f8082, lines 2213–2299.
    // The upstream fixture mixes a legacy checkpoint, a later standalone turn and a batched patch.
    func testLegacyCheckpointAndMixedDeltaKeepSeparateSourceFields() throws {
        var state = try state()
        try state.apply(Line(message("superseded"), at: 256).parse())
        let first = message("m1", content: #""First user prompt""#)
        let second = message("m2", type: "gemini", content: #""Initial model response""#,
                             fields: #", "toolCalls":[\#(tool("tc-1"))]"#)
        let checkpoint = Line(#"{"$set":{"messages":[\#(first),\#(second)]}}"#, at: 512)
        try state.apply(checkpoint.parse())
        let third = Line(message("m3", content: #""Second user prompt""#), at: 1024)
        try state.apply(third.parse())
        let patch = Line(#"{"$patch":{"updates":[{"id":"m2","content":[{"text":"Updated model response"}],"toolCalls":[{"id":"tc-1","result":[{"text":"masked-output"}]}]}]}}"#, at: 1280)
        try state.apply(patch.parse())

        XCTAssertEqual(state.messages.map(\.id), ["m1", "m2", "m3"].map { GeminiReplayFixtureKeys.alias(.message, $0) })
        let model = state.messages[1]
        XCTAssertEqual(model.kind, .gemini)
        XCTAssertEqual(model.timestamp.date, try CodexTimestamp.parseUTC(time).date)
        XCTAssertEqual(try excerpt(state, state.messages[0].text, from: checkpoint).map(\.text), ["First user prompt"])
        XCTAssertEqual(try excerpt(state, model.text, from: patch).map(\.text), ["Updated model response"])
        XCTAssertEqual(try excerpt(state, model.tools[0].result, from: patch).map(\.text), ["masked-output"])
        XCTAssertEqual(model.tools[0].status, .success)
        let args = try XCTUnwrap(excerpt(state, model.tools[0].arguments, from: checkpoint).first)
        XCTAssertEqual(args.kind, .arguments)
        XCTAssertTrue(args.text.contains("README.md"))
        XCTAssertFalse(args.text.contains("fixture-secret"))
        XCTAssertEqual(try excerpt(state, state.messages[2].text, from: third).map(\.text), ["Second user prompt"])
    }

    func testShellCommandUsesItsVerifiedArgumentField() throws {
        var state = try state()
        let shellArgs = #"{"command":"git worktree list --porcelain","description":"metadata only","dir_path":"/synthetic/project"}"#
        let other = #"{"id":"other","name":"read_file","args":\#(shellArgs),"status":"success","timestamp":"\#(time)"}"#
        let shell = #"{"id":"shell","name":"run_shell_command","args":\#(shellArgs),"result":"recorded result","status":"success","timestamp":"\#(time)"}"#
        let line = Line(message("g", type: "gemini", fields: #", "toolCalls":[\#(other),\#(shell)]"#), at: 256)
        try state.apply(line.parse())
        let tools = try XCTUnwrap(state.messages.first?.tools)
        XCTAssertEqual(tools[1].arguments?.utf8Bytes, tools[0].arguments?.utf8Bytes)
        XCTAssertEqual(try excerpt(state, tools[0].arguments, from: line).map(\.kind), [.arguments])
        XCTAssertEqual(try excerpt(state, tools[1].arguments, from: line), [
            .init(kind: .command, text: "git worktree list --porcelain", truncated: false, programLabel: "git"),
            .init(kind: .arguments, text: "Working directory: /synthetic/project", truncated: false)
        ])
        XCTAssertEqual(try excerpt(state, tools[1].result, from: line).map(\.text), ["recorded result"])
    }

    func testDuplicateSnapshotsReplaceInPlaceIncludingTools() throws {
        var state = try state()
        let original = Line(message("g", type: "gemini", content: #""old display""#,
                                    fields: #", "toolCalls":[\#(tool("tc", status: "executing")),\#(tool("gone"))]"#), at: 256)
        try state.apply(original.parse())
        try state.apply(Line(message("later"), at: 768).parse())
        let replacement = Line(message("g", type: "gemini", content: #""new display""#,
                                       fields: #", "toolCalls":[\#(tool("tc", result: #""final output""#))]"#), at: 1024)
        try state.apply(replacement.parse())

        XCTAssertEqual(state.messages.map(\.id), ["g", "later"].map { GeminiReplayFixtureKeys.alias(.message, $0) })
        XCTAssertEqual(try excerpt(state, state.messages[0].text, from: replacement).map(\.text), ["new display"])
        XCTAssertEqual(state.messages[0].tools.map(\.id), ["tc"].map { GeminiReplayFixtureKeys.alias(.tool, $0) })
        XCTAssertEqual(state.messages[0].tools.first?.status, .success)
        XCTAssertEqual(try excerpt(state, state.messages[0].tools.first?.result, from: replacement).map(\.text), ["final output"])
    }

    func testPatchAppliesDirectThenBatchThenRemovalAndOrder() throws {
        var state = try state()
        for (index, id) in ["first", "a", "b", "remove"].enumerated() {
            try state.apply(Line(message(id), at: UInt64(256 * (index + 1))).parse())
        }
        let patch = Line(#"{"$patch":{"id":"a","content":"direct","updates":[{"id":"a","content":"batch1"},{"id":"missing","content":"never appended"},{"id":"a","content":"batch2"},{"id":"remove","content":"also removed"}],"removeIds":["remove","absent"],"orderIds":["b","remove","a","b"]}}"#, at: 1280)
        try state.apply(patch.parse())
        XCTAssertEqual(state.messages.map(\.id), ["first", "b", "a"].map { GeminiReplayFixtureKeys.alias(.message, $0) })
        XCTAssertEqual(try excerpt(state, state.messages[2].text, from: patch).map(\.text), ["batch2"])

        // The upstream record reader removes the target too and evaluates it in current order.
        try state.apply(Line(#"{"$rewindTo":"b"}"#, at: 1792).parse())
        XCTAssertEqual(state.messages.map(\.id), ["first"].map { GeminiReplayFixtureKeys.alias(.message, $0) })
        try state.apply(Line(#"{"$rewindTo":"missing"}"#, at: 2048).parse())
        XCTAssertTrue(state.messages.isEmpty)
    }

    func testResultsMaskMatchingToolAndNullClearsItsSource() throws {
        var state = try state()
        let original = Line(message("g", type: "gemini", fields: #", "toolCalls":[\#(tool("tc")),\#(tool("other"))]"#), at: 256)
        try state.apply(original.parse())
        let originalSource = try XCTUnwrap(state.messages[0].tools[0].result)
        // Mirrors the shape emitted by upstream masking sync, which can retain sibling responses.
        let patch = Line(#"{"$patch":{"id":"g","toolCalls":[{"id":"tc","result":[{"functionResponse":{"id":"other","response":{"output":"keep separate"}}},{"functionResponse":{"id":"tc","response":{"output":"masked","details":"hidden"}}}]},{"id":"other"},{"id":"missing","result":"cannot add matching tool"}]}}"#, at: 1024)
        try state.apply(patch.parse())
        XCTAssertEqual(state.messages[0].tools.map(\.id), ["tc", "other"].map { GeminiReplayFixtureKeys.alias(.tool, $0) })
        XCTAssertEqual(try excerpt(state, state.messages[0].tools[0].result, from: patch).map(\.text), ["masked"])
        XCTAssertTrue(state.sections(from: original.data, messageID: state.messages[0].id, source: originalSource, alias: GeminiReplayFixtureKeys.alias).isEmpty)
        XCTAssertEqual(try excerpt(state, state.messages[0].tools[1].result, from: original).map(\.text), ["raw-output"])
        try state.apply(Line(#"{"$patch":{"id":"g","toolCalls":[{"id":"tc","result":null}]}}"#, at: 1536).parse())
        XCTAssertNil(state.messages[0].tools[0].result)
        XCTAssertEqual(state.messages[0].tools[0].status, .success)
    }

    func testDisplaySelectionAndFramedCRLFOnlyRenderSupportedText() throws {
        var state = try state()
        let line = Line(message("m", content: #""expanded context""#,
                                fields: #", "displayContent":[{"text":"Résumé"},{"text":"private thought","thought":true},{"inlineData":{"data":"binary"},"text":"hidden"},{"functionResponse":{"response":{"output":"not a prompt"}}},{"text":"second part"}]"#),
                        at: 256, ending: "\r\n")
        var framed = Data(line.data.dropLast(2))
        try state.apply(Parser.parse(framed, range: line.range, alias: GeminiReplayFixtureKeys.alias))
        let displayed = try XCTUnwrap(state.messages.first?.text)
        XCTAssertEqual(displayed.utf8Bytes, "Résumé".utf8.count + "second part".utf8.count)
        XCTAssertEqual(try excerpt(state, displayed, from: line).map(\.text), ["Résumé\nsecond part"])
        XCTAssertEqual(state.sections(from: framed, messageID: GeminiReplayFixtureKeys.alias(.message, "m"), source: displayed, alias: GeminiReplayFixtureKeys.alias).map(\.text), ["Résumé\nsecond part"])

        try state.apply(Line(#"{"$patch":{"id":"m","content":"changed expanded context"}}"#, at: 768).parse())
        XCTAssertEqual(state.messages.first?.text, displayed)
        let blank = Line(message("n", content: #""expanded context""#, fields: #", "displayContent":[]"#), at: 1024)
        try state.apply(blank.parse())
        XCTAssertNil(state.messages.last?.text)
        framed.append(0x7B)
        XCTAssertTrue(state.sections(from: framed, messageID: GeminiReplayFixtureKeys.alias(.message, "m"), source: displayed, alias: GeminiReplayFixtureKeys.alias).isEmpty)
    }

    func testMetadataSetRetainsHistoryAndEmptyCheckpointClearsIt() throws {
        var state = try state()
        let inline = Line(#"{"sessionId":"mixed-session","projectHash":"test-project-hash","messages":[\#(message("first"))]}"#, at: 256)
        try state.apply(inline.parse())
        try state.apply(Line(message("second"), at: 512).parse())
        try state.apply(Line(#"{"$set":{"lastUpdated":"2026-01-01T00:08:00.000Z","directories":["/fixture"],"summary":"omitted"}}"#, at: 768).parse())
        XCTAssertEqual(state.messages.map(\.id), ["first", "second"].map { GeminiReplayFixtureKeys.alias(.message, $0) })
        XCTAssertEqual(state.metadata?.startTime?.date, try CodexTimestamp.parseUTC("2026-01-01T00:00:00.000Z").date)
        XCTAssertEqual(state.metadata?.lastUpdated?.date, try CodexTimestamp.parseUTC("2026-01-01T00:08:00.000Z").date)
        XCTAssertEqual(state.metadata?.kind, .main)
        try state.apply(Line(#"{"$set":{"messages":[]}}"#, at: 1024).parse())
        XCTAssertTrue(state.messages.isEmpty)
        XCTAssertEqual(state.metadata?.sessionID, GeminiReplayFixtureKeys.alias(.session, "mixed-session"))
    }

    func testHeaderBindingAndBoundsLeaveExistingStateIntact() throws {
        var unbound = Parser.State(expectedSessionID: GeminiReplayFixtureKeys.alias(.session, "other"))
        XCTAssertThrowsError(try unbound.apply(Line(message("a")).parse())) { XCTAssertEqual($0 as? Parser.Failure, .missingHeader) }
        XCTAssertThrowsError(try unbound.apply(Line(header).parse())) { XCTAssertEqual($0 as? Parser.Failure, .conflictingSession) }
        XCTAssertNil(unbound.metadata)

        var state = try state(limit: 2)
        try state.apply(Line(message("first"), at: 256).parse())
        let conflicting = Line(#"{"$set":{"sessionId":"other","messages":[]}}"#, at: 512)
        XCTAssertThrowsError(try state.apply(conflicting.parse())) { XCTAssertEqual($0 as? Parser.Failure, .conflictingSession) }
        let tooMany = Line(#"{"$set":{"messages":[\#(message("a")),\#(message("b")),\#(message("c"))]}}"#, at: 768)
        XCTAssertThrowsError(try state.apply(tooMany.parse())) { XCTAssertEqual($0 as? Parser.Failure, .stateLimit) }
        let toolOnly = Line(message("g", type: "gemini", fields: #", "toolCalls":[\#(tool("tc"))]"#), at: 1280)
        XCTAssertThrowsError(try state.apply(toolOnly.parse())) { XCTAssertEqual($0 as? Parser.Failure, .stateLimit) }
        XCTAssertEqual(state.messages.map(\.id), ["first"].map { GeminiReplayFixtureKeys.alias(.message, $0) })
    }

    func testRejectsMalformedOversizedAndUnknownRecords() throws {
        for input in [#"{"$patch":{}} trailing"#, #"{"$set":{},"$patch":{}}"#,
                      #"{"$patch":{"id":"a","id":"b"}}"#, #"{"$patch":{"removeIds":[1]}}"#,
                      #"{"$rewindTo":4}"#, #"{"$set":{"messages":null}}"#] {
            XCTAssertThrowsError(try Line(input).parse(), input) { XCTAssertEqual($0 as? Parser.Failure, .malformed) }
        }
        XCTAssertThrowsError(try Line(#"{"$futureOperation":{}}"#).parse()) { XCTAssertEqual($0 as? Parser.Failure, .unsupported) }
        XCTAssertThrowsError(try Line(String(repeating: "x", count: ReplayJSONLFramer.defaultMaximumLineBytes + 1)).parse()) {
            XCTAssertEqual($0 as? Parser.Failure, .oversized)
        }
        XCTAssertThrowsError(try Parser.parse(Data([0xFF]), range: 0..<1, alias: GeminiReplayFixtureKeys.alias)) { XCTAssertEqual($0 as? Parser.Failure, .malformed) }
        XCTAssertEqual(try Line(" \t").parse(), .blank)
    }
}
