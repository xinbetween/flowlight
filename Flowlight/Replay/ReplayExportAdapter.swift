import Foundation

/// The export-specific reader validates the envelope before returning its native session ID.
/// The caller stages only derived rows until validation of the snapshot has completed.
enum ReplayExportAdapter {
    struct Message {
        let kind: ReplayEventKind
        let timestamp: Date
        let precision: ReplayTimestampPrecision
        let metadata: ReplayStepMetadata
        let coverage: Set<ReplayCoverageIssue>
    }

    enum Projection {
        case message(Message)
        case limited(ReplayCoverageIssue)
    }

    static func read(_ layout: ReplaySourceKind, snapshotSize: UInt64, cancellation: TrafficReadCancellation,
                     readAt: (UInt64, Int) throws -> Data,
                     onMessage: (ReplayJSONExportReader.Message, Projection) throws -> Void) throws -> String {
        switch layout {
        case .openCode:
            return try ReplayJSONExportReader.readOpenCode(snapshotSize: snapshotSize, cancellation: cancellation,
                                                            readAt: readAt) { frame in
                switch OpenCodeReplayProjection.project(frame) {
                case .message(let row):
                    try onMessage(frame, .message(.init(kind: row.role.eventKind, timestamp: row.timestamp,
                        precision: row.timestampPrecision, metadata: row.stepMetadata, coverage: row.coverageIssues)))
                case .limited(let issue):
                    try onMessage(frame, .limited(issue))
                }
            }.id
        case .goose:
            return try ReplayJSONExportReader.readGoose(snapshotSize: snapshotSize, cancellation: cancellation,
                                                        readAt: readAt) { frame in
                switch GooseReplayProjection.project(frame) {
                case .message(let row):
                    try onMessage(frame, .message(.init(kind: row.role.eventKind, timestamp: row.timestamp,
                        precision: row.timestampPrecision, metadata: row.stepMetadata, coverage: row.coverageIssues)))
                case .limited(let issue):
                    try onMessage(frame, .limited(issue))
                }
            }.id
        default:
            throw ReplayJSONExportReader.ReadError.unsupportedSchema
        }
    }

    /// Called only after proving the exact bytes belong to the approved snapshot and revision.
    static func sections(_ layout: ReplaySourceKind, from bytes: Data, expectedKind: ReplayEventKind,
                         matchesSessionID: (String) -> Bool) -> [ReplayExcerptSection] {
        switch layout {
        case .openCode:
            OpenCodeReplayProjection.sections(fromAuthenticatedMessage: bytes, expectedKind: expectedKind,
                                              matchesSessionID: matchesSessionID)
        case .goose:
            GooseReplayProjection.sections(fromAuthenticatedMessage: bytes, expectedKind: expectedKind)
        default:
            []
        }
    }
}
