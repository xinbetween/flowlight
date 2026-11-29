import XCTest
@testable import Flowlight

final class AiderReplayParserTests: XCTestCase {
    private typealias Block = AiderReplayParser.Block
    private typealias Reader = AiderReplayParser.Reader
    private typealias Checkpoint = AiderReplayParser.Checkpoint

    func testWriterShapesProducePlainTranscriptWithExactRawRanges() throws {
        // Synthetic versions of the strings written by InputOutput in Aider v0.86.1.
        let heading = "# aider chat started at 2025-08-09 10:11:12\r\n"
        let activity = "> First activity line\r\nUnprefixed continuation  \r\n"
        let input = "#### First prompt  \r\n#### café 🐈  \r\n"
        let response = "One paragraph\r\n\r\nAnother paragraph with a heading below\r\n#### A prompt lookalike  \r\n"
        let snapshot = Data(("\r\n" + heading + "\r\n" + activity + "\r\n" + input + "\r\n" + response + "\r\n").utf8)
        let expected = [heading, activity, input, "One paragraph\r\n", "Another paragraph with a heading below\r\n#### A prompt lookalike  \r\n"]
        var reader = try Reader(snapshotSize: UInt64(snapshot.count))
        var actual: [String] = []
        var end: UInt64 = 0
        while !reader.isFinished {
            try read(&reader, from: snapshot, maximumBytes: 1, maximumBlocks: 1) { block, range in
                guard case .transcript(let raw) = block else { return XCTFail("Expected transcript") }
                XCTAssertGreaterThanOrEqual(range.lowerBound, end)
                XCTAssertEqual(raw, snapshot.subdata(in: Int(range.lowerBound)..<Int(range.upperBound)))
                end = range.upperBound
                actual.append(String(decoding: raw, as: UTF8.self))
                XCTAssertEqual(AiderReplayParser.sections(from: raw).map(\.kind), [.message])
            }
        }
        XCTAssertEqual(actual, expected)
        XCTAssertEqual(reader.checkpoint.offset, UInt64(snapshot.count))
    }

    func testRestartFromCheckpointRereadsPendingBlockAndHonorsBlockBudget() throws {
        let snapshot = Data("first\n\nsecond\n\nthird\n".utf8)
        let size = UInt64(snapshot.count)
        var reader = try Reader(snapshotSize: size)
        try read(&reader, from: snapshot, maximumBytes: 10, maximumBlocks: 10) { block, range in
            XCTAssertEqual(block, .transcript(Data("first\n".utf8)))
            XCTAssertEqual(range, 0..<6)
        }
        XCTAssertEqual(reader.checkpoint.offset, 7)
        reader = try Reader(snapshotSize: size, resuming: roundTrip(reader.checkpoint))
        try read(&reader, from: snapshot, maximumBytes: snapshot.count, maximumBlocks: 1) { block, range in
            XCTAssertEqual(block, .transcript(Data("second\n".utf8)))
            XCTAssertEqual(range, 7..<14)
        }
        XCTAssertFalse(reader.isFinished)
        XCTAssertEqual(reader.checkpoint.offset, 15)
        try read(&reader, from: snapshot, maximumBytes: snapshot.count, maximumBlocks: 1) { block, range in
            XCTAssertEqual(block, .transcript(Data("third\n".utf8)))
            XCTAssertEqual(range, 15..<size)
        }
        XCTAssertTrue(reader.isFinished)
        XCTAssertThrowsError(try Reader(snapshotSize: size + 1, resuming: reader.checkpoint))
    }

    func testOversizedBlockResumesInMiddleOfLineAndSplitCRLFSeparator() throws {
        let maximum = AiderReplayParser.maximumBlockBytes
        var snapshot = Data(repeating: 0x61, count: maximum * 2)
        snapshot.append(Data("\r\n\r\nnext\r\n".utf8))
        let size = UInt64(snapshot.count)
        var reader = try Reader(snapshotSize: size)
        try read(&reader, from: snapshot, maximumBytes: maximum + 1, maximumBlocks: 1) { _, _ in
            XCTFail("An oversized block still needs a boundary")
        }
        XCTAssertEqual(reader.checkpoint.offset, UInt64(maximum + 1))
        reader = try Reader(snapshotSize: size, resuming: roundTrip(reader.checkpoint))
        try read(&reader, from: snapshot, maximumBytes: maximum + 2, maximumBlocks: 1) { _, _ in
            XCTFail("A split CRLF separator is incomplete")
        }
        XCTAssertEqual(reader.checkpoint.offset, UInt64(maximum * 2 + 3))
        reader = try Reader(snapshotSize: size, resuming: roundTrip(reader.checkpoint))
        try read(&reader, from: snapshot, maximumBytes: 50, maximumBlocks: 1) { block, range in
            XCTAssertEqual(block, .oversized)
            XCTAssertEqual(range, 0..<UInt64(maximum * 2 + 2))
        }
        try read(&reader, from: snapshot, maximumBytes: 50, maximumBlocks: 1) { block, range in
            XCTAssertEqual(block, .transcript(Data("next\r\n".utf8)))
            XCTAssertEqual(range, UInt64(maximum * 2 + 4)..<size)
        }
        XCTAssertTrue(reader.isFinished)
    }

    func testExactSizeLimitExcludesSeparatorsAndIncludesRecordEndings() throws {
        let maximum = AiderReplayParser.maximumBlockBytes
        var snapshot = Data(repeating: 0x61, count: maximum - 2)
        snapshot.append(Data("\r\n\r\n".utf8))
        var reader = try Reader(snapshotSize: UInt64(snapshot.count))
        try read(&reader, from: snapshot, maximumBytes: snapshot.count, maximumBlocks: 1) { block, range in
            XCTAssertEqual(block, .transcript(Data(snapshot.prefix(maximum))))
            XCTAssertEqual(range, 0..<UInt64(maximum))
        }
        XCTAssertTrue(reader.isFinished)
    }

    func testIncompleteAndMalformedBlocksDoNotExposePartialText() throws {
        let snapshot = Data([0xff, 0x0a, 0x0a]) + Data("complete line\ntruncated tail\r".utf8)
        let size = UInt64(snapshot.count)
        var reader = try Reader(snapshotSize: size)
        var blocks: [Block] = []
        try read(&reader, from: snapshot, maximumBytes: snapshot.count, maximumBlocks: 2) { block, range in
            let expected = blocks.isEmpty ? 0..<2 : 3..<size
            XCTAssertEqual(range, expected)
            blocks.append(block)
        }
        XCTAssertEqual(blocks, [.malformed, .incomplete])
        XCTAssertTrue(reader.isFinished)
        XCTAssertTrue(AiderReplayParser.sections(from: Data([0xff, 0x0a])).isEmpty)
        XCTAssertTrue(AiderReplayParser.sections(from: Data("incomplete\r".utf8)).isEmpty)
    }

    func testExcerptSanitizesBeforeDisplay() {
        let raw = Data("#### Password=fixture-only-value  \r\n".utf8)
        XCTAssertEqual(AiderReplayParser.sections(from: raw).map(\.text), ["[Redacted]"])
        let harmless = Data("One line\r\nAnother line\r\n".utf8)
        XCTAssertEqual(AiderReplayParser.sections(from: harmless).map(\.text), ["One line\nAnother line"])
    }

    func testReadErrorsAndCancellationDoNotCompleteTheSnapshot() throws {
        var reader = try Reader(snapshotSize: 10)
        XCTAssertThrowsError(try reader.read(maximumBytes: 10, maximumBlocks: 1, readAt: { _, _ in Data() }) { _, _ in
            XCTFail("Short reads are errors")
        })
        XCTAssertFalse(reader.isFinished)
        XCTAssertEqual(reader.checkpoint.offset, 0)
        XCTAssertThrowsError(try reader.read(maximumBytes: 10, maximumBlocks: 1, checkCancellation: { throw CancellationError() },
                                             readAt: { _, _ in XCTFail("Cancelled before read"); return Data() }) { _, _ in
            XCTFail("Cancelled before framing")
        })
    }

    private func roundTrip(_ checkpoint: Checkpoint) throws -> Checkpoint {
        try JSONDecoder().decode(Checkpoint.self, from: JSONEncoder().encode(checkpoint))
    }

    private func read(_ reader: inout Reader, from snapshot: Data, maximumBytes: Int, maximumBlocks: Int,
                      onBlock: (Block, Range<UInt64>) -> Void) throws {
        try reader.read(maximumBytes: maximumBytes, maximumBlocks: maximumBlocks, readAt: { offset, count in
            XCTAssertLessThanOrEqual(count, 16_384)
            return snapshot[Int(offset)..<(Int(offset) + count)]
        }, onBlock: onBlock)
    }
}
