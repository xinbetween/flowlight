import Foundation

/// Read bounded batches of complete records from the snapshot size captured at the start of a pass.
/// The returned cursor is committed in the same transaction as the projected records.
enum ReplayStreamReader {
    struct Cursor {
        let offset: UInt64
        let discard: ReplayJSONLFramer.Discard?
        let hasPartialTail: Bool
        let hasBacklog: Bool
    }

    static func read(snapshotSize: UInt64, offset: UInt64, discard: ReplayJSONLFramer.Discard?,
                     maximumBytes: Int, maximumLines: Int, cancellation: TrafficReadCancellation,
                     readAt: (UInt64, Int) throws -> Data,
                     onLine: (ReplayJSONLFramer.Line, Range<UInt64>) -> Bool) throws -> Cursor {
        precondition(offset <= snapshotSize && maximumBytes > 0 && maximumLines > 0)
        var framer = ReplayJSONLFramer(offset: offset, discard: discard)
        let end = offset + min(UInt64(maximumBytes), snapshotSize - offset)
        var lineCount = 0
        var keepReading = true
        while framer.offset < end && lineCount < maximumLines && keepReading {
            try cancellation.check()
            let count = Int(min(16_384, end - framer.offset))
            let bytes = try readAt(framer.offset, count)
            guard bytes.count == count else { throw CocoaError(.fileReadCorruptFile) }
            framer.consume(bytes) { line, range in
                lineCount += 1
                keepReading = onLine(line, range)
                return keepReading && lineCount < maximumLines && !cancellation.isCancelled
            }
        }
        try cancellation.check()
        return Cursor(offset: framer.discard == nil ? framer.completedOffset : framer.offset,
                      discard: framer.discard,
                      hasPartialTail: framer.offset == snapshotSize && (framer.offset != framer.completedOffset || framer.discard != nil),
                      hasBacklog: framer.offset < snapshotSize)
    }
}
