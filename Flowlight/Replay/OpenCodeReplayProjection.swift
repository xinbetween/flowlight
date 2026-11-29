import CoreFoundation
import Foundation

/// Projects the user and assistant text in the pinned OpenCode export format, in recorded part order.
/// OpenCode v1.2.27: https://github.com/anomalyco/opencode/blob/4ee426ba549131c4903a71dfb6259200467aca81/packages/opencode/src/session/message-v2.ts
/// Tool calls/results, reasoning, attachments, and synthetic or ignored text do not become events.
enum OpenCodeReplayProjection {
    private static let maximumParts = 128
    private typealias Object = [String: Any]

    enum Role: String, Equatable, Sendable {
        case user, assistant

        var eventKind: ReplayEventKind { self == .user ? .userMessage : .assistantMessage }
    }

    struct Message: Equatable, Sendable {
        let role: Role
        let timestamp: Date
        let stepMetadata: ReplayStepMetadata
        /// Zero-based ordinals into the authenticated object's `parts` array.
        let textPartIndices: [Int]
        let coverageIssues: Set<ReplayCoverageIssue>

        var timestampPrecision: ReplayTimestampPrecision { .init(origin: .event, fractionalDigits: 3) }
    }

    enum Projection: Equatable, Sendable {
        case message(Message)
        case limited(ReplayCoverageIssue)
    }

    /// Use the enclosing export's native session ID only to derive a grant-scoped alias. For each
    /// projected message, use `frame.range.lowerBound` as the event sequence and scope its event ID
    /// to the grant, session and source revision. Stage coverage and events until the reader succeeds.
    static func project(_ frame: ReplayJSONExportReader.Message) -> Projection {
        select(frame.bytes) { _ in true }.projection
    }

    /// The caller must reopen the source through the same grant, validate its revision and range,
    /// then authenticate the exact object bytes against the event's keyed excerpt proof. The
    /// message kind and deterministic part selection are checked again from those bytes. Bind the
    /// session via `matchesSessionID` by comparing a grant-scoped alias (the input is transient).
    static func sections(fromAuthenticatedMessage bytes: Data, expectedKind: ReplayEventKind,
                         matchesSessionID: (String) -> Bool) -> [ReplayExcerptSection] {
        let selection = select(bytes, matchesSessionID: matchesSessionID)
        guard case .message(let message) = selection.projection, message.role.eventKind == expectedKind else { return [] }
        return CodexReplayExcerpt.transcriptText(selection.text, kind: .message)
    }

    private static func select(_ bytes: Data, matchesSessionID: (String) -> Bool) -> (projection: Projection, text: [String]) {
        guard bytes.count <= ReplayJSONExportReader.maximumObjectBytes else { return (.limited(.oversizedRecords), []) }
        guard let object = (try? JSONSerialization.jsonObject(with: bytes)) as? Object,
              let info = object["info"] as? Object, let parts = object["parts"] as? [Any],
              let nativeRole = info["role"] as? String else { return (.limited(.malformedRecords), []) }
        guard let role = Role(rawValue: nativeRole) else { return (.limited(.unknownRecords), []) }
        guard let sessionID = info["sessionID"] as? String, sessionID.hasPrefix("ses"),
              let messageID = info["id"] as? String, messageID.hasPrefix("msg"),
              let time = info["time"] as? Object, let timestamp = timestamp(time["created"]) else {
            return (.limited(.malformedRecords), [])
        }
        guard matchesSessionID(sessionID) else { return (.limited(.malformedRecords), []) }
        guard parts.count <= maximumParts else { return (.limited(.oversizedRecords), []) }
        var text: [String] = []
        var indices: [Int] = []
        var issues: Set<ReplayCoverageIssue> = []
        for (index, value) in parts.enumerated() {
            guard let part = value as? Object, let type = part["type"] as? String else {
                return (.limited(.malformedRecords), [])
            }
            guard type == "text" else {
                issues.insert(.unknownRecords)
                continue
            }
            guard part["sessionID"] as? String == sessionID, part["messageID"] as? String == messageID,
                  let partID = part["id"] as? String, partID.hasPrefix("prt"),
                  let ignored = flag(part, "ignored"), let synthetic = flag(part, "synthetic"),
                  let content = part["text"] as? String else { return (.limited(.malformedRecords), []) }
            if ignored || synthetic {
                issues.insert(.unknownRecords)
                continue
            }
            guard content.contains(where: { !$0.isWhitespace }) else { continue }
            text.append(content)
            indices.append(index)
        }
        guard !text.isEmpty else { return (.limited(.unknownRecords), []) }
        let metadata = ReplayStepMetadata(textUTF8Bytes: text.reduce(0) { $0 + $1.utf8.count })
        return (.message(.init(role: role, timestamp: timestamp, stepMetadata: metadata,
                               textPartIndices: indices, coverageIssues: issues)), text)
    }

    private static func flag(_ object: Object, _ key: String) -> Bool? {
        guard let value = object[key] else { return false }
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    private static func timestamp(_ value: Any?) -> Date? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let milliseconds = number.doubleValue
        // The exporter writes JavaScript numbers. Accept integral Unix milliseconds in their safe range.
        guard (0...9_007_199_254_740_991).contains(milliseconds), milliseconds.rounded(.towardZero) == milliseconds else { return nil }
        return Date(timeIntervalSince1970: milliseconds / 1000)
    }
}
