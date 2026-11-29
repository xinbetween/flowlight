import Foundation

/// Lends complete JSONL records to the parser. The caller commits its normalized records and the
/// last complete byte offset together. Reopen at that offset after a restart to retry a partial line.
struct ReplayJSONLFramer {
    static let defaultMaximumLineBytes = 256 * 1024

    enum Line: Equatable {
        case record(Data)
        case oversized
        case skippedPrefix
    }

    private enum Pending {
        case record(Data)
        case oversized
        case skippedPrefix
    }

    private(set) var offset: UInt64
    private(set) var completedOffset: UInt64
    private let maximumLineBytes: Int
    private var pending: Pending

    enum Discard: String, Codable { case oversized, preConsent }

    /// A discarded prefix carries no retained bytes and can resume from a bounded checkpoint.
    var discard: Discard? {
        switch pending {
        case .oversized: return .oversized
        case .skippedPrefix: return .preConsent
        case .record: return nil
        }
    }

    init(offset: UInt64 = 0, discard: Discard? = nil, maximumLineBytes: Int = Self.defaultMaximumLineBytes) {
        precondition(maximumLineBytes > 0)
        self.offset = offset
        self.completedOffset = offset
        self.maximumLineBytes = maximumLineBytes
        switch discard {
        case .oversized: pending = .oversized
        case .preConsent: pending = .skippedPrefix
        case nil: pending = .record(Data())
        }
    }

    /// Accepts the next bounded read. Returning false stops at this complete-line boundary.
    mutating func consume(_ bytes: Data, onLine: (Line, Range<UInt64>) -> Bool) {
        let base = bytes.startIndex
        let readOffset = offset
        var start = base
        while let newline = bytes[start...].firstIndex(of: 0x0A) {
            append(bytes[start..<newline])
            let next = bytes.index(after: newline)
            let end = readOffset + UInt64(next - base)
            let shouldContinue = onLine(finishLine(), completedOffset..<end)
            completedOffset = end
            if !shouldContinue {
                offset = end
                return
            }
            start = next
        }
        append(bytes[start...])
        offset = readOffset + UInt64(bytes.count)
    }

    private mutating func append(_ bytes: Data) {
        guard !bytes.isEmpty, case .record(var line) = pending else { return }
        guard bytes.count <= maximumLineBytes - line.count else {
            pending = .oversized
            return
        }
        // Release the enum's reference before appending so repeated reads do not copy the prefix.
        pending = .record(Data())
        line.append(bytes)
        pending = .record(line)
    }

    private mutating func finishLine() -> Line {
        defer { pending = .record(Data()) }
        switch pending {
        case .record(var bytes):
            if bytes.last == 0x0D { bytes.removeLast() }
            return .record(bytes)
        case .oversized:
            return .oversized
        case .skippedPrefix:
            return .skippedPrefix
        }
    }
}
