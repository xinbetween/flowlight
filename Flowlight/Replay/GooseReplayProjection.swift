import Foundation

/// Projects the ordered, user-visible text of a Goose v1.61.1 session export.
/// https://github.com/aaif-goose/goose/blob/v1.61.1/crates/oi-kit-provider-types/src/conversation/message.rs#L979
/// A frame has no session foreign key. Excerpts rely on the caller's file, grant and revision proof.
enum GooseReplayProjection {
    private static let maximumBlocks = 128

    enum Role: String, Equatable, Sendable {
        case user, assistant

        var eventKind: ReplayEventKind { self == .user ? .userMessage : .assistantMessage }
    }

    struct Message: Equatable, Sendable {
        let role: Role
        let timestamp: Date
        let timestampPrecision: ReplayTimestampPrecision
        let stepMetadata: ReplayStepMetadata
        let coverageIssues: Set<ReplayCoverageIssue>
    }

    enum Projection: Equatable, Sendable {
        case message(Message)
        case limited(ReplayCoverageIssue)
    }

    private struct WireMessage: Decodable {
        struct Metadata: Decodable {
            let userVisible: Bool
        }

        struct Block: Decodable {
            struct Annotations: Decodable {
                let audience: [String]?
            }

            let text: String?
            let annotations: Annotations?

            enum CodingKeys: String, CodingKey { case type, text, annotations }

            init(from decoder: Decoder) throws {
                let fields = try decoder.container(keyedBy: CodingKeys.self)
                if try fields.decode(String.self, forKey: .type) == "text" {
                    text = try fields.decode(String.self, forKey: .text)
                    annotations = try fields.decodeIfPresent(Annotations.self, forKey: .annotations)
                } else {
                    text = nil
                    annotations = nil
                }
            }
        }

        let role: String
        let created: Int64
        let content: [Block]
        let metadata: Metadata
    }

    static func project(_ frame: ReplayJSONExportReader.Message) -> Projection {
        select(frame.bytes).projection
    }

    /// Call only on bytes authenticated against the event's stored excerpt proof.
    static func sections(fromAuthenticatedMessage bytes: Data, expectedKind: ReplayEventKind) -> [ReplayExcerptSection] {
        let selection = select(bytes)
        guard case .message(let message) = selection.projection, message.role.eventKind == expectedKind else { return [] }
        return CodexReplayExcerpt.transcriptText(selection.text, kind: .message)
    }

    private static func select(_ bytes: Data) -> (projection: Projection, text: [String]) {
        guard bytes.count <= ReplayJSONExportReader.maximumObjectBytes else { return (.limited(.oversizedRecords), []) }
        guard let wire = try? JSONDecoder().decode(WireMessage.self, from: bytes),
              let time = time(wire.created) else { return (.limited(.malformedRecords), []) }
        guard let role = Role(rawValue: wire.role), wire.metadata.userVisible else { return (.limited(.unknownRecords), []) }
        guard wire.content.count <= maximumBlocks else { return (.limited(.oversizedRecords), []) }

        var text: [String] = []
        var issues: Set<ReplayCoverageIssue> = []
        for block in wire.content {
            guard let body = block.text else {
                issues.insert(.unknownRecords)
                continue
            }
            if let audience = block.annotations?.audience, !audience.contains("user") { continue }
            guard body.contains(where: { !$0.isWhitespace }) else { continue }
            text.append(body)
        }
        guard !text.isEmpty else { return (.limited(.unknownRecords), []) }
        let metadata = ReplayStepMetadata(textUTF8Bytes: text.reduce(0) { $0 + $1.utf8.count })
        return (.message(.init(role: role, timestamp: time.date, timestampPrecision: time.precision,
                               stepMetadata: metadata, coverageIssues: issues)), text)
    }

    private static func time(_ created: Int64) -> (date: Date, precision: ReplayTimestampPrecision)? {
        // Goose normally writes Unix seconds and recognizes older millisecond values above this threshold.
        // https://github.com/aaif-goose/goose/blob/v1.61.1/crates/goose/src/session/session_manager.rs#L864
        let milliseconds = created > 10_000_000_000
        let seconds = Double(created) / (milliseconds ? 1000 : 1)
        guard (0...253_402_300_799).contains(seconds) else { return nil }
        return (Date(timeIntervalSince1970: seconds), .init(origin: .event, fractionalDigits: milliseconds ? 3 : 0))
    }
}
