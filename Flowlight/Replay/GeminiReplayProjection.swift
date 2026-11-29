import Foundation

/// Historical Gemini projection. Row sequence is conversation order, independent of where each
/// field was written. A writer commits `Commit.checkpoint` and its optional replacement together.
enum GeminiReplayProjection {
    // Bound mutation state independently of UI pagination. Each entry can project more than one event.
    static let maximumEntries = 4_096
    private static let proofBytes = 32

    typealias LineProof = (Data) -> Data
    typealias LocatedLineProof = (UInt64, Data) -> Data

    enum Failure: Error, Equatable {
        case historicalApprovalRequired, noncontiguousLine, invalidProof, invalidCheckpoint, truncatedSnapshot
    }

    struct Checkpoint: Codable, Equatable, Sendable {
        let offset: UInt64
        fileprivate let version: Int
        fileprivate let metadata: GeminiReplayParser.Metadata?
        fileprivate let messages: [GeminiReplayParser.Message]
        fileprivate let proofs: [Proof]

        var sessionID: UUID? { metadata?.sessionID }
        var startTime: Date? { metadata?.startTime?.date }
        var lastUpdated: Date? { metadata?.lastUpdated?.date }
        var sessionKind: GeminiReplayParser.SessionKind? { metadata?.kind }
    }

    fileprivate struct Proof: Codable, Equatable, Sendable {
        let offset: UInt64
        let digest: Data

        private enum CodingKeys: String, CodingKey { case offset = "o", digest = "d" }
    }

    struct Excerpt: Equatable, Sendable {
        let range: Range<UInt64>
        let proof: Data
        fileprivate let field: GeminiReplayParser.TextSource
    }

    /// `ReplayEvent.excerptLocator` is intentionally unused because it assumes sequence is offset.
    struct Row: Equatable, Sendable {
        let event: ReplayEvent
        let excerpt: Excerpt?
        fileprivate let messageID: UUID
    }

    struct Window: Equatable, Sendable {
        let start: Int
        let rows: [Row]
    }

    struct Commit: Sendable {
        let checkpoint: Checkpoint
        /// A non-nil window replaces all rows for the recording, including when `rows` is empty.
        let replacement: Window?
        /// True only for a replacement that extends the previous logical tail without changing overlap.
        let firstAppendedSequence: Int64?
        var isPureAppend: Bool { firstAppendedSequence != nil }
        /// The caller rotates its public revision for conversation mutations, keeping line
        /// proofs scoped to a separate stable file generation and offset.
        let requiresNewRevision: Bool
    }

    struct Batch: Sendable {
        let commit: Commit
        let hasPartialTail: Bool
        let hasBacklog: Bool
    }

    struct Reader {
        private let baseline: Window
        private let location: GeminiReplayLocation?
        private var state: GeminiReplayParser.State
        private var proofs: [UInt64: Data]
        private var handledRewrite = false
        private(set) var offset: UInt64

        init(historicalApproval: Bool, resuming checkpoint: Checkpoint? = nil,
             expectedSessionID: UUID? = nil, location: GeminiReplayLocation? = nil) throws {
            guard historicalApproval else { throw Failure.historicalApprovalRequired }
            if location != nil, let checkpoint, checkpoint.offset > 0 {
                guard checkpoint.sessionKind != .subagent else { throw GeminiReplayParser.Failure.unsupported }
                guard checkpoint.sessionID != nil, expectedSessionID != nil else { throw Failure.invalidCheckpoint }
            }
            self.location = location
            self.offset = checkpoint?.offset ?? 0
            self.state = try .init(metadata: checkpoint?.metadata, messages: checkpoint?.messages ?? [],
                                   expectedSessionID: expectedSessionID, maximumEntries: maximumEntries)
            var proofs: [UInt64: Data] = [:]
            if let checkpoint {
                guard checkpoint.version == 1, checkpoint.proofs.count <= maximumEntries * 2 else {
                    throw Failure.invalidCheckpoint
                }
                for proof in checkpoint.proofs {
                    guard proof.digest.count == proofBytes, proof.offset < offset,
                          proofs.updateValue(proof.digest, forKey: proof.offset) == nil else {
                        throw Failure.invalidCheckpoint
                    }
                }
                let sources = Self.sources(in: checkpoint.messages)
                guard Set(proofs.keys) == Set(sources.map(\.range.lowerBound)),
                      sources.allSatisfy({ Self.valid($0, through: checkpoint.offset) }) else {
                    throw Failure.invalidCheckpoint
                }
            }
            self.proofs = proofs
            self.baseline = Self.project(state.messages, proofs: proofs)
        }

        /// `framedLine` is `ReplayJSONLFramer.Line.record` data, with LF and optional CR removed.
        /// `proof` signs the exact physical line, including LF or CRLF, under the grant's key.
        /// Stop at invalid or missing records. Skipping a line could skip a removal or a mask.
        mutating func apply(_ framedLine: Data, range: Range<UInt64>, alias: GeminiReplayParser.Alias,
                            proof: LineProof) throws {
            let length = range.upperBound - range.lowerBound
            guard range.lowerBound == offset, framedLine.count <= ReplayJSONLFramer.defaultMaximumLineBytes,
                  length == UInt64(framedLine.count) + 1 || length == UInt64(framedLine.count) + 2 else {
                throw Failure.noncontiguousLine
            }
            let record = try GeminiReplayParser.parse(framedLine, range: range) { domain, wire in
                try self.alias(domain, wire, using: alias)
            }
            if location != nil {
                if record.declaredSessionKind == .subagent { throw GeminiReplayParser.Failure.unsupported }
                if state.metadata == nil {
                    guard case .metadata = record else { throw GeminiReplayParser.Failure.missingHeader }
                }
            }
            let rewritesHistory: Bool
            switch record {
            case .message(let message): rewritesHistory = state.message(message.id) != nil
            case .metadata(_, let messages): rewritesHistory = state.metadata != nil && !messages.isEmpty
            case .set(_, let checkpoint): rewritesHistory = checkpoint != nil
            case .patch, .rewind: rewritesHistory = true
            case .blank: rewritesHistory = false
            }
            var digest: Data?
            if record.canAddTextSource {
                var physicalLine = framedLine
                if length == UInt64(framedLine.count) + 2 { physicalLine.append(0x0D) }
                physicalLine.append(0x0A)
                let signed = proof(physicalLine)
                guard signed.count == proofBytes else { throw Failure.invalidProof }
                digest = signed
            }
            try state.apply(record)
            handledRewrite = handledRewrite || rewritesHistory
            if let digest { proofs[range.lowerBound] = digest }
            offset = range.upperBound
            if proofs.count > maximumEntries * 2 + 64 {
                proofs = Self.activeProofs(state.messages, proofs: proofs)
            }
        }

        /// Stage a bounded poll. Any failed line, read, or cancellation discards the entire poll.
        mutating func readBatch(snapshotSize: UInt64, maximumBytes: Int, maximumLines: Int,
                                cancellation: TrafficReadCancellation, readAt: (UInt64, Int) throws -> Data,
                                alias: GeminiReplayParser.Alias, proofAt: LocatedLineProof) throws -> Batch {
            guard snapshotSize >= offset else { throw Failure.truncatedSnapshot }
            var staged = self
            var failure: Error?
            let cursor = try ReplayStreamReader.read(snapshotSize: snapshotSize, offset: offset, discard: nil,
                                                      maximumBytes: maximumBytes, maximumLines: maximumLines,
                                                      cancellation: cancellation, readAt: readAt) { line, range in
                do {
                    switch line {
                    case .record(let data):
                        try staged.apply(data, range: range, alias: alias) { proofAt(range.lowerBound, $0) }
                    case .oversized: throw GeminiReplayParser.Failure.oversized
                    case .skippedPrefix: throw Failure.noncontiguousLine
                    }
                    return true
                } catch {
                    failure = error
                    return false
                }
            }
            if let failure { throw failure }
            // A partially discarded oversized line cannot be safely skipped or resumed.
            guard cursor.discard == nil else { throw GeminiReplayParser.Failure.oversized }
            guard staged.offset == cursor.offset else { throw Failure.noncontiguousLine }
            let commit = staged.finish()
            self = staged
            return .init(commit: commit, hasPartialTail: cursor.hasPartialTail, hasBacklog: cursor.hasBacklog)
        }

        /// Measure changes against the window at the start of this pass. A caller that has
        /// committed this result starts the next pass by resuming the returned checkpoint.
        func finish() -> Commit {
            let messages = state.messages
            let active = Self.activeProofs(messages, proofs: proofs)
            let checkpoint = Checkpoint(offset: offset, version: 1, metadata: state.metadata, messages: messages,
                                        proofs: active.keys.sorted().compactMap { start in
                                            active[start].map { Proof(offset: start, digest: $0) }
                                        })
            let window = Self.project(messages, proofs: active)
            let replacement = window == baseline ? nil : window
            let isPureAppend = !handledRewrite && Self.extends(baseline, to: window)
            let firstAppendedSequence = isPureAppend ? baseline.rows.last.map { $0.event.sequence + 1 } : nil
            return .init(checkpoint: checkpoint, replacement: replacement, firstAppendedSequence: firstAppendedSequence,
                         requiresNewRevision: handledRewrite || (replacement != nil && !baseline.rows.isEmpty && !isPureAppend))
        }

        private static func extends(_ old: Window, to new: Window) -> Bool {
            !old.rows.isEmpty && new.rows.count > old.rows.count && old.rows.elementsEqual(new.rows.prefix(old.rows.count))
        }

        private func alias(_ domain: GeminiReplayParser.IdentityDomain, _ wire: String,
                           using alias: GeminiReplayParser.Alias) throws -> UUID {
            if let location { return try location.alias(domain, wire, using: alias) }
            return try alias(domain, wire)
        }

        func excerpt(for eventID: String) -> Excerpt? {
            currentRow(for: eventID)?.excerpt
        }

        /// Requires the bytes reread from the indicated physical range. Re-select the field
        /// from the current window before verifying the proof so stale rows cannot reveal text.
        func sections(for eventID: String, exactLine: Data, alias: GeminiReplayParser.Alias,
                      proof: LineProof) -> [ReplayExcerptSection] {
            guard let row = currentRow(for: eventID), let excerpt = row.excerpt,
                  UInt64(exactLine.count) == excerpt.range.upperBound - excerpt.range.lowerBound,
                  exactLine.last == 0x0A else { return [] }
            let actual = proof(exactLine)
            guard actual.count == proofBytes,
                  zip(actual, excerpt.proof).reduce(UInt8(0), { $0 | ($1.0 ^ $1.1) }) == 0 else { return [] }
            return state.sections(from: exactLine, messageID: row.messageID, source: excerpt.field) { domain, wire in
                try self.alias(domain, wire, using: alias)
            }
        }

        func sections(for eventID: String, exactLine: Data, alias: GeminiReplayParser.Alias,
                      proofAt: LocatedLineProof) -> [ReplayExcerptSection] {
            guard let start = excerpt(for: eventID)?.range.lowerBound else { return [] }
            return sections(for: eventID, exactLine: exactLine, alias: alias) { proofAt(start, $0) }
        }

        func modelReference(for eventID: String, exactLine: Data, proofAt: LocatedLineProof) -> ReplayModelReference? {
            guard let excerpt = excerpt(for: eventID),
                  UInt64(exactLine.count) == excerpt.range.upperBound - excerpt.range.lowerBound,
                  exactLine.last == 0x0A else { return nil }
            let actual = proofAt(excerpt.range.lowerBound, exactLine)
            guard actual.count == proofBytes,
                  zip(actual, excerpt.proof).reduce(UInt8(0), { $0 | ($1.0 ^ $1.1) }) == 0 else { return nil }
            return GeminiReplayParser.modelReference(from: exactLine, source: excerpt.field)
        }

        private func currentRow(for eventID: String) -> Row? {
            Self.project(state.messages, proofs: proofs).rows.first { $0.event.id == eventID }
        }

        private static func valid(_ source: GeminiReplayParser.TextSource, through offset: UInt64) -> Bool {
            let length = source.range.upperBound - source.range.lowerBound
            return source.range.upperBound <= offset && length > 0 &&
                length <= ReplayJSONLFramer.defaultMaximumLineBytes + 2 && source.utf8Bytes > 0
        }

        private static func sources(in messages: [GeminiReplayParser.Message]) -> [GeminiReplayParser.TextSource] {
            messages.flatMap { message in
                [message.text].compactMap { $0 } + message.tools.flatMap { [$0.arguments, $0.result].compactMap { $0 } }
            }
        }

        private static func activeProofs(_ messages: [GeminiReplayParser.Message], proofs: [UInt64: Data]) -> [UInt64: Data] {
            let referenced = Set(sources(in: messages).map(\.range.lowerBound))
            return proofs.filter { referenced.contains($0.key) }
        }

        private static func project(_ messages: [GeminiReplayParser.Message], proofs: [UInt64: Data]) -> Window {
            var rows: [Row] = []
            func append(_ kind: ReplayEventKind, id: String, messageID: UUID,
                        timestamp: GeminiReplayParser.Timestamp? = nil, tool: String? = nil,
                        outcome: ReplayOutcome? = nil, field: GeminiReplayParser.TextSource?) {
                var metadata = ReplayStepMetadata()
                switch kind {
                case .userMessage, .assistantMessage: metadata.textUTF8Bytes = field?.utf8Bytes
                case .toolCall: metadata.argumentsUTF8Bytes = field?.utf8Bytes
                case .toolResult: metadata.resultUTF8Bytes = field?.utf8Bytes
                default: break
                }
                let event = ReplayEvent(id: id, kind: kind, source: .eventMessage, sequence: Int64(rows.count),
                                        timestamp: timestamp?.date,
                                        timestampPrecision: timestamp.map { .init(origin: .recorder, fractionalDigits: $0.fractionalDigits) },
                                        toolFamily: tool == nil ? nil : .function, outcome: outcome, turnID: nil,
                                        callID: tool, stepMetadata: metadata.ifPresent)
                let excerpt: Excerpt? = field.flatMap { field in
                    proofs[field.range.lowerBound].map { .init(range: field.range, proof: $0, field: field) }
                }
                rows.append(.init(event: event, excerpt: excerpt, messageID: messageID))
            }

            for message in messages where message.kind == .user || message.kind == .gemini {
                let messageKey = message.id.uuidString
                if let text = message.text {
                    append(message.kind == .user ? .userMessage : .assistantMessage,
                           id: "gemini:message:\(messageKey)", messageID: message.id,
                           timestamp: message.timestamp, field: text)
                }
                var occurrences: [UUID: Int] = [:]
                for tool in message.tools {
                    let occurrence = occurrences[tool.id, default: 0]
                    occurrences[tool.id] = occurrence + 1
                    let call = "gemini:tool:\(messageKey):\(tool.id.uuidString):\(occurrence)"
                    append(.toolCall, id: "\(call):call", messageID: message.id,
                           timestamp: tool.timestamp, tool: call, field: tool.arguments)
                    switch tool.status {
                    case .success, .error, .cancelled:
                        let outcome: ReplayOutcome? = tool.status == .success ? .succeeded : tool.status == .error ? .failed : nil
                        // The snapshot carries one tool timestamp and no separate completion time.
                        append(.toolResult, id: "\(call):result", messageID: message.id,
                               tool: call, outcome: outcome, field: tool.result)
                    default: break
                    }
                }
            }
            return .init(start: 0, rows: rows)
        }
    }
}
