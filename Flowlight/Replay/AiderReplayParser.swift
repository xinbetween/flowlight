import Foundation

/// Read a fixed, historical copy of a user-selected project's `.aider.chat.history.md`.
/// Aider v0.86.1's `aider/io.py` writes a local-time startup heading, `#### ` input headings
/// with hard breaks, `> ` for activity (only on its first line), and unescaped assistant Markdown.
/// Even Aider's own `split_chat_history_markdown` infers roles from those prefixes. Output can
/// reproduce any of them. A blank line, a write call, and an observed live EOF cannot certify
/// the end of a source record. Import blank-line-delimited transcript blocks as plain text;
/// they are neither role-attributed messages nor session boundaries.
enum AiderReplayParser {
    static let filename = ".aider.chat.history.md"
    static let maximumBlockBytes = 256 * 1024

    enum Block: Equatable, Sendable {
        /// The exact bytes in the range, including each line ending and excluding separators.
        case transcript(Data)
        case malformed
        case oversized
        case incomplete
    }

    /// Invoke only with bytes authenticated against the exact range returned by the reader.
    static func sections(from verifiedBlock: Data) -> [ReplayExcerptSection] {
        guard verifiedBlock.count <= maximumBlockBytes,
              verifiedBlock.last == 0x0A,
              let text = String(data: verifiedBlock, encoding: .utf8) else { return [] }
        let plain = text.replacingOccurrences(of: "\r\n", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return CodexReplayExcerpt.transcriptText([plain], kind: .message)
    }

    fileprivate enum Line: String, Codable, Sendable {
        case empty, carriageReturn, content
    }

    /// Persist this checkpoint atomically with the emitted ranges. Only the offset and the
    /// state required to skip an oversized block survive a restart, never any transcript bytes.
    struct Checkpoint: Codable, Equatable, Sendable {
        fileprivate struct Discard: Codable, Equatable, Sendable {
            let blockStart: UInt64
            let line: Line
        }

        let snapshotSize: UInt64
        let offset: UInt64
        fileprivate let discard: Discard?
    }

    /// Keep the reader in memory between batches. On restart, resume from the persisted checkpoint
    /// to reread at most one bounded block. The caller must pin the snapshot's identity and bytes
    /// across all batches, including validating the source after reads before committing results.
    /// A new or extended snapshot is a separate import and starts from byte zero.
    struct Reader {
        private let snapshotSize: UInt64
        private var offset: UInt64
        private var blockStart: UInt64
        private var line: Line
        private var block = Data()
        private var discarding: Bool

        var checkpoint: Checkpoint {
            .init(snapshotSize: snapshotSize, offset: discarding ? offset : blockStart,
                  discard: discarding ? .init(blockStart: blockStart, line: line) : nil)
        }

        var isFinished: Bool { offset == snapshotSize && blockStart == offset }

        init(snapshotSize: UInt64, resuming checkpoint: Checkpoint? = nil) throws {
            let offset = checkpoint?.offset ?? 0
            guard offset <= snapshotSize,
                  checkpoint.map({ $0.snapshotSize == snapshotSize }) ?? true else {
                throw CocoaError(.fileReadCorruptFile)
            }
            if let discard = checkpoint?.discard {
                guard discard.blockStart < offset, offset - discard.blockStart > UInt64(maximumBlockBytes) else {
                    throw CocoaError(.fileReadCorruptFile)
                }
            }
            self.snapshotSize = snapshotSize
            self.offset = offset
            blockStart = checkpoint?.discard?.blockStart ?? offset
            line = checkpoint?.discard?.line ?? .empty
            discarding = checkpoint?.discard != nil
        }

        /// On error, discard this reader and retry from the last committed checkpoint. The caller
        /// owns the snapshot, reads and cancellation and must commit only a successful batch.
        mutating func read(maximumBytes: Int, maximumBlocks: Int, checkCancellation: () throws -> Void = {},
                           readAt: (UInt64, Int) throws -> Data,
                           onBlock: (Block, Range<UInt64>) -> Void) throws {
            precondition(maximumBytes > 0 && maximumBlocks > 0)
            let end = offset + min(UInt64(maximumBytes), snapshotSize - offset)
            var remainingBlocks = maximumBlocks
            while offset < end && remainingBlocks > 0 {
                try checkCancellation()
                let count = Int(min(16_384, end - offset))
                let bytes = try readAt(offset, count)
                guard bytes.count == count else { throw CocoaError(.fileReadCorruptFile) }
                var start = bytes.startIndex
                while start != bytes.endIndex && remainingBlocks > 0 {
                    let newline = bytes[start...].firstIndex(of: 0x0A)
                    let fragment = bytes[start..<(newline ?? bytes.endIndex)]
                    appendLineContent(fragment)
                    offset += UInt64(fragment.count)
                    guard let newline else { break }
                    start = bytes.index(after: newline)
                    if line == .content {
                        append(bytes[newline..<start])
                        offset += 1
                    } else {
                        let blockEnd = offset - (line == .carriageReturn ? 1 : 0)
                        offset += 1
                        if finishBlock(at: blockEnd, incomplete: false, onBlock: onBlock) {
                            remainingBlocks -= 1
                        }
                    }
                    line = .empty
                }
            }
            try checkCancellation()
            if offset == snapshotSize && remainingBlocks > 0 {
                _ = finishBlock(at: offset, incomplete: line != .empty, onBlock: onBlock)
            }
        }

        private mutating func appendLineContent(_ fragment: Data) {
            guard !fragment.isEmpty else { return }
            if line == .empty && fragment.count == 1 && fragment.first == 0x0D {
                // Defer a lone CR until we know whether it belongs to a blank CRLF separator.
                line = .carriageReturn
                return
            }
            if line == .carriageReturn { append(Data([0x0D])) }
            line = .content
            append(fragment)
        }

        private mutating func append(_ fragment: Data) {
            guard !discarding else { return }
            if fragment.count > maximumBlockBytes - block.count {
                block = Data()
                discarding = true
            } else {
                block.append(fragment)
            }
        }

        @discardableResult
        private mutating func finishBlock(at end: UInt64, incomplete: Bool,
                                          onBlock: (Block, Range<UInt64>) -> Void) -> Bool {
            defer {
                blockStart = offset
                block = Data()
                discarding = false
            }
            guard blockStart < end else { return false }
            let result: Block
            if discarding { result = .oversized }
            else if incomplete { result = .incomplete }
            else if String(data: block, encoding: .utf8) == nil { result = .malformed }
            else { result = .transcript(block) }
            onBlock(result, blockStart..<end)
            return true
        }
    }
}
