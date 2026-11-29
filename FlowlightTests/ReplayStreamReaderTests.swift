import XCTest
@testable import Flowlight

final class ReplayStreamReaderTests: XCTestCase {
    func testReadsOnlyBoundedChunksAndLeavesIncompleteRecordAtItsStart() throws {
        let first = Data(repeating: 0x61, count: 20_000) + Data([0x0A])
        let partial = Data("new content".utf8)
        var records: [Range<UInt64>] = []
        var requested = 0
        let firstSnapshot = first + partial
        let cursor = try ReplayStreamReader.read(snapshotSize: UInt64(firstSnapshot.count), offset: 0, discard: nil,
                                                  maximumBytes: 32_768, maximumLines: 16, cancellation: .init(),
                                                  readAt: { offset, count in
            XCTAssertLessThanOrEqual(count, 16_384)
            requested += count
            return Data(firstSnapshot[Int(offset)..<Int(offset) + count])
        }, onLine: { line, range in
            guard case .record = line else { XCTFail("Expected a complete record"); return false }
            records.append(range)
            return true
        })
        XCTAssertEqual(requested, firstSnapshot.count)
        XCTAssertEqual(records, [0..<UInt64(first.count)])
        XCTAssertEqual(cursor.offset, UInt64(first.count))
        XCTAssertTrue(cursor.hasPartialTail)
        XCTAssertFalse(cursor.hasBacklog)

        let complete = firstSnapshot + Data([0x0A])
        let next = try ReplayStreamReader.read(snapshotSize: UInt64(complete.count), offset: cursor.offset,
                                                discard: cursor.discard, maximumBytes: 32_768,
                                                maximumLines: 16, cancellation: .init(), readAt: { offset, count in
            XCTAssertGreaterThanOrEqual(offset, UInt64(first.count))
            return Data(complete[Int(offset)..<Int(offset) + count])
        }, onLine: { line, range in
            XCTAssertEqual(line, .record(partial))
            records.append(range)
            return true
        })
        XCTAssertEqual(records, [0..<UInt64(first.count), UInt64(first.count)..<UInt64(complete.count)])
        XCTAssertEqual(next.offset, UInt64(complete.count))
        XCTAssertFalse(next.hasPartialTail)
        XCTAssertFalse(next.hasBacklog)
    }

    func testStopsAtLineBudgetEvenWhenTheSourceIsHundredsOfMegabytes() throws {
        var calls: [Int] = []
        var ranges: [Range<UInt64>] = []
        let cursor = try ReplayStreamReader.read(snapshotSize: 250 * 1024 * 1024, offset: 0, discard: nil,
                                                  maximumBytes: 512 * 1024, maximumLines: 3, cancellation: .init(),
                                                  readAt: { _, count in
            calls.append(count)
            return Data(repeating: 0x0A, count: count)
        }, onLine: { _, range in
            ranges.append(range)
            return true
        })
        XCTAssertEqual(calls, [16_384])
        XCTAssertEqual(ranges, [0..<1, 1..<2, 2..<3])
        XCTAssertEqual(cursor.offset, 3)
        XCTAssertTrue(cursor.hasBacklog)
    }
}
