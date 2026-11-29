import Combine
import CryptoKit
import Darwin
import Foundation

enum HistoryArchiveTier: String, CaseIterable, Codable, Sendable {
    case second, minute, hour, day

    var granularity: Granularity { Granularity(rawValue: rawValue)! }
    var table: String { granularity.table }
    var watermark: String? {
        switch self {
        case .second: return nil
        case .minute: return "1m"
        case .hour: return "1h"
        case .day: return "1d"
        }
    }

    init(_ granularity: Granularity) {
        self = Self(rawValue: granularity.rawValue) ?? .day
    }

    func bucket(containing date: Date, calendar: Calendar) -> DateInterval {
        let width: TimeInterval
        switch self {
        case .second: width = 1
        case .minute: width = 60
        case .hour: width = 3_600
        case .day:
            if let day = calendar.dateInterval(of: .day, for: date) { return day }
            width = 86_400
        }
        let start = Date(timeIntervalSince1970: floor(date.timeIntervalSince1970 / width) * width)
        return DateInterval(start: start, duration: width)
    }
}

struct HistoryArchiveBounds: Codable, Equatable, Sendable {
    var first: Int64
    var last: Int64

    var range: ClosedRange<Date> {
        Date(timeIntervalSince1970: TimeInterval(first))...Date(timeIntervalSince1970: TimeInterval(last + 1))
    }

    var dateLabel: String {
        let start = range.lowerBound.formatted(date: .abbreviated, time: .shortened)
        let end = Date(timeIntervalSince1970: TimeInterval(last)).formatted(date: .abbreviated, time: .shortened)
        return "\(start) – \(end)"
    }
}

struct HistoryArchiveHeader: Codable, Equatable, Sendable {
    struct Tier: Codable, Equatable, Sendable {
        var tier: HistoryArchiveTier
        var count: Int
        var bounds: HistoryArchiveBounds?
        var sourceCutoff: Int64?
        var normalizedCutoff: Int64?
    }

    var format = "flowlight-traffic-history"
    var version = 1
    var timeZone: String
    var tiers: [Tier]
    var ownerCount: Int

    var bounds: HistoryArchiveBounds {
        let ranges = tiers.compactMap(\.bounds)
        return .init(first: ranges.map(\.first).min()!, last: ranges.map(\.last).max()!)
    }

    var calendar: Calendar {
        var calendar = Calendar.current
        if let zone = TimeZone(identifier: timeZone) { calendar.timeZone = zone }
        return calendar
    }

    var resolutionLabel: String {
        tiers.filter { $0.count > 0 }.map { $0.tier.granularity.title }.formatted(.list(type: .and))
    }

    var resolutionDetails: String {
        tiers.compactMap { tier in
            tier.bounds.map { L("%@: %@", tier.tier.granularity.title, $0.dateLabel) }
        }.joined(separator: "\n")
    }

    func resolution(for window: ClosedRange<Date>, preferred: Granularity) -> Granularity {
        let calendar = calendar
        let overlapping = tiers.compactMap { tier -> (tier: HistoryArchiveTier, first: Date)? in
            guard let bounds = tier.bounds else { return nil }
            let start = bounds.range.lowerBound
            let last = Date(timeIntervalSince1970: TimeInterval(bounds.last))
            let end = tier.tier.bucket(containing: last, calendar: calendar).end
            guard start < window.upperBound, end > window.lowerBound else { return nil }
            return (tier.tier, start)
        }
        guard let first = overlapping.map(\.first).min() else {
            return tiers.last(where: { $0.count > 0 })?.tier.granularity ?? .day
        }
        // A finer tier may have rows at the end of the window while retaining none at the start.
        // Queries use one table, so stay with a tier that reaches the earliest retained part of the window.
        let covering = Set(overlapping.compactMap { entry -> HistoryArchiveTier? in
            let firstBucket = entry.tier.bucket(containing: window.lowerBound, calendar: calendar).start
            return entry.first <= max(first, firstBucket) ? entry.tier : nil
        })
        // Week, month and year are presentations of the same retained daily rows.
        let available = Granularity.allCases.filter { covering.contains(HistoryArchiveTier($0)) }
        if available.contains(preferred) { return preferred }
        if let coarser = available.first(where: { $0 > preferred }) { return coarser }
        return available.last ?? .day
    }

    /// A stored rollup can only answer for its whole bucket. Show and query those same bounds.
    func alignedWindow(_ window: ClosedRange<Date>, resolution: Granularity) -> ClosedRange<Date> {
        let tier = HistoryArchiveTier(resolution)
        let calendar = calendar
        let start = tier.bucket(containing: window.lowerBound, calendar: calendar).start
        let last = tier.bucket(containing: window.upperBound, calendar: calendar)
        let end = last.start == window.upperBound ? last.start : last.end
        let retained = bounds.range
        let lower = min(retained.upperBound, max(retained.lowerBound, start))
        return lower...max(lower, min(retained.upperBound, end))
    }

    func validate() throws {
        guard format == "flowlight-traffic-history" else { throw HistoryArchiveError.invalid }
        guard version == 1 else { throw HistoryArchiveError.unsupported }
        guard timeZone.utf8.count <= 128, TimeZone(identifier: timeZone) != nil,
              tiers.map(\.tier) == HistoryArchiveTier.allCases,
              ownerCount >= 0, ownerCount <= HistoryArchiveLimits.owners else { throw HistoryArchiveError.invalid }
        var count = 0
        for tier in tiers {
            guard tier.count >= 0, tier.count <= HistoryArchiveLimits.rows - count else { throw HistoryArchiveError.tooLarge }
            count += tier.count
            guard (tier.count == 0) == (tier.bounds == nil) else { throw HistoryArchiveError.invalid }
            if let bounds = tier.bounds {
                guard HistoryArchiveLimits.timestamp.contains(bounds.first), HistoryArchiveLimits.timestamp.contains(bounds.last),
                      bounds.first <= bounds.last else { throw HistoryArchiveError.invalid }
            }
            switch (tier.tier.watermark, tier.sourceCutoff, tier.normalizedCutoff) {
            case (nil, nil, nil): break
            case (.some, .some(let source), .some(let normalized)):
                guard source >= 0, normalized >= source, normalized <= HistoryArchiveLimits.timestamp.upperBound + 60,
                      source % 60 == 0, normalized % 60 == 0 else { throw HistoryArchiveError.invalid }
            default: throw HistoryArchiveError.invalid
            }
        }
        guard count > 0 else { throw HistoryArchiveError.empty }
    }
}

struct HistoryArchiveRow: Codable, Sendable {
    var timestamp: Int64
    var pid: Int64
    var bundleID: String
    var appName: String
    var remoteIP: String
    var domain: String
    var port: Int64
    var transport: String
    var appProtocol: String
    var counters: FlowCounters
    var parentAgent: String
    var parentAgentName: String
    var mcpServer: String
    var launcherID: String
    var launcherName: String
    var upstreamID: String
    var upstreamName: String
    var proxyID: String
    var proxyName: String
    var channel: String
    var exact: Int64
    var epoch: Int64

    func validate(tier: HistoryArchiveTier) throws {
        let alignment: Int64 = tier == .hour ? 3600 : tier == .minute ? 60 : 1
        guard HistoryArchiveLimits.timestamp.contains(timestamp), timestamp % alignment == 0,
              (Int64(Int32.min)...Int64(Int32.max)).contains(pid), (0...65535).contains(port),
              counters.bytesIn >= 0, counters.bytesOut >= 0, counters.flows >= 0,
              (0...1).contains(exact), (0...1).contains(epoch),
              TransportProtocol(rawValue: transport) != nil || transport.isEmpty,
              NetworkChannel(rawValue: channel) != nil || channel.isEmpty,
              [bundleID, appName, remoteIP, domain, appProtocol, parentAgent, parentAgentName, mcpServer,
               launcherID, launcherName, upstreamID, upstreamName, proxyID, proxyName].allSatisfy(HistoryArchiveLimits.validText)
        else { throw HistoryArchiveError.invalid }
    }
}

struct HistoryArchiveOwner: Codable, Sendable {
    var ip: String
    var asn: Int64
    var name: String

    func validate() throws {
        guard !ip.isEmpty, HistoryArchiveLimits.validText(ip), HistoryArchiveLimits.validText(name),
              (0...Int64(UInt32.max)).contains(asn) else { throw HistoryArchiveError.invalid }
    }
}

enum HistoryArchiveLimits {
    static let bytes = 512 * 1024 * 1024
    static let rows = 2_000_000
    static let owners = 250_000
    static let line = 32 * 1024
    static let datasets = 32
    static let timestamp: ClosedRange<Int64> = 1...4_102_444_800 // Through 2100-01-01.

    static func validText(_ text: String) -> Bool {
        text.utf8.count <= 1024 && !text.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }
}

enum HistoryArchiveError: LocalizedError {
    case invalid, unsupported, empty, tooLarge, tooMany, missing

    var errorDescription: String? {
        switch self {
        case .invalid: return L("The traffic history archive is damaged or contains invalid data.")
        case .unsupported: return L("This version of Flowlight cannot read this traffic history archive.")
        case .empty: return L("There is no recorded traffic to transfer.")
        case .tooLarge: return L("Traffic history archives support up to 512 MB and 2 million traffic rows.")
        case .tooMany: return L("Remove an imported History dataset before adding another.")
        case .missing: return L("This History archive is no longer available.")
        }
    }
}

struct HistoryArchive: Identifiable, Equatable, Sendable {
    var id: String // SHA-256 receipt of the verified archive bytes.
    var header: HistoryArchiveHeader
    var databaseURL: URL
    var importedAt: Date

    var title: String { L("Archive %@", String(id.prefix(8))) }
}

/// The external file is read as bounded newline-delimited JSON, never passed to SQLite. A header defines
/// the ordered row sections and exact counts. A missing line, an extra line, or bytes after the last line fail.
private final class HistoryArchiveReader {
    private let file: FileHandle
    private var buffer = Data()
    private var size = 0
    private var digest = SHA256()
    private let decoder = JSONDecoder()

    init(_ url: URL) throws {
        let fd = try url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { throw HistoryArchiveError.invalid }
            let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            return fd
        }
        file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { throw HistoryArchiveError.invalid }
        guard info.st_size <= HistoryArchiveLimits.bytes else { throw HistoryArchiveError.tooLarge }
    }

    private func chunk() throws -> Data {
        let data = try file.read(upToCount: 64 * 1024) ?? Data()
        size += data.count
        guard size <= HistoryArchiveLimits.bytes else { throw HistoryArchiveError.tooLarge }
        digest.update(data: data)
        return data
    }

    func decode<T: Decodable>(_ type: T.Type) throws -> T {
        while buffer.firstIndex(of: 10) == nil {
            guard buffer.count <= HistoryArchiveLimits.line else { throw HistoryArchiveError.tooLarge }
            let next = try chunk()
            guard !next.isEmpty else { throw HistoryArchiveError.invalid }
            buffer.append(next)
        }
        let newline = buffer.firstIndex(of: 10)!
        let line = buffer[..<newline]
        guard line.count <= HistoryArchiveLimits.line else { throw HistoryArchiveError.tooLarge }
        buffer = buffer.suffix(from: buffer.index(after: newline))
        do { return try decoder.decode(type, from: line) }
        catch { throw HistoryArchiveError.invalid }
    }

    func receipt() throws -> String {
        guard buffer.isEmpty, try chunk().isEmpty else { throw HistoryArchiveError.invalid }
        return digest.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

private final class HistoryArchiveWriter {
    private let file: FileHandle
    private let encoder = JSONEncoder()
    private var buffer = Data()
    private var size = 0

    init(_ url: URL) throws {
        guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
        else { throw CocoaError(.fileWriteUnknown) }
        file = try FileHandle(forWritingTo: url)
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    }

    func write<T: Encodable>(_ value: T) throws {
        let encoded = try encoder.encode(value)
        size += encoded.count + 1
        guard encoded.count <= HistoryArchiveLimits.line, size <= HistoryArchiveLimits.bytes else { throw HistoryArchiveError.tooLarge }
        buffer.append(encoded)
        buffer.append(10)
        if buffer.count >= 64 * 1024 { try flush() }
    }

    private func flush() throws {
        try file.write(contentsOf: buffer)
        buffer.removeAll(keepingCapacity: true)
    }

    func finish() throws {
        try flush()
        try file.synchronize()
        try file.close()
    }
}

/// Serial entry points are owned by HistoryArchiveStore. Test fixtures use disposable roots directly.
struct HistoryArchiveLibrary: Sendable {
    struct Prepared: Sendable, Identifiable {
        var id: UUID
        var receipt: String
        var header: HistoryArchiveHeader
    }

    private let root: URL
    private var fm: FileManager { .default }
    private var published: URL { root.appendingPathComponent("Imported", isDirectory: true) }
    private let databaseName = "history.sqlite"
    private let headerName = "header.json"

    init(liveDatabaseURL: URL) {
        root = liveDatabaseURL.deletingLastPathComponent().resolvingSymlinksInPath()
            .appendingPathComponent(liveDatabaseURL.lastPathComponent + ".history-archives", isDirectory: true)
    }

    private func stage(_ id: UUID) -> URL { root.appendingPathComponent("staging-\(id.uuidString)", isDirectory: true) }

    private func createDirectory(_ url: URL) throws {
        try fm.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    func removeAbandonedStages() {
        for entry in (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        where entry.lastPathComponent.hasPrefix("staging-") {
            try? fm.removeItem(at: entry)
        }
    }

    func list() -> [HistoryArchive] {
        let entries = (try? fm.contentsOfDirectory(at: published, includingPropertiesForKeys: [.creationDateKey])) ?? []
        return entries.compactMap(archive(at:)).sorted { ($0.importedAt, $0.id) > ($1.importedAt, $1.id) }
    }

    private func archive(at folder: URL) -> HistoryArchive? {
        let receipt = folder.lastPathComponent
        guard receipt.utf8.count == 64, receipt.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        // Directory enumeration can return /private/var even when the app built the URL from /var.
        let folder = folder.resolvingSymlinksInPath()
        let headerURL = folder.appendingPathComponent(headerName)
        let databaseURL = folder.appendingPathComponent(databaseName)
        guard fm.fileExists(atPath: databaseURL.path),
              let size = try? headerURL.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size <= HistoryArchiveLimits.line,
              let data = try? Data(contentsOf: headerURL),
              let header = try? JSONDecoder().decode(HistoryArchiveHeader.self, from: data),
              (try? header.validate()) != nil else { return nil }
        let importedAt = (try? folder.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
        return HistoryArchive(id: receipt, header: header, databaseURL: databaseURL, importedAt: importedAt)
    }

    func prepare(_ input: URL, cancellation: TrafficReadCancellation) throws -> Prepared {
        let access = input.startAccessingSecurityScopedResource()
        defer { if access { input.stopAccessingSecurityScopedResource() } }
        try cancellation.check()
        let reader = try HistoryArchiveReader(input)
        let header = try reader.decode(HistoryArchiveHeader.self)
        try header.validate()
        let id = UUID()
        let folder = stage(id)
        try createDirectory(folder)
        do {
            let database = try TrafficDatabase(url: folder.appendingPathComponent(databaseName))
            try database.withTransaction {
                for tier in header.tiers {
                    var observed = HistoryArchiveStatistics()
                    for _ in 0..<tier.count {
                        try cancellation.check()
                        let row = try reader.decode(HistoryArchiveRow.self)
                        try row.validate(tier: tier.tier)
                        try observed.record(row)
                        try database.insertHistoryRow(row, tier: tier.tier)
                    }
                    guard observed.bounds == tier.bounds else { throw HistoryArchiveError.invalid }
                    if let cutoff = tier.normalizedCutoff { try database.setHistoryCutoff(tier.tier, value: cutoff) }
                }
                for _ in 0..<header.ownerCount {
                    try cancellation.check()
                    let owner = try reader.decode(HistoryArchiveOwner.self)
                    try owner.validate()
                    try database.insertHistoryOwner(owner)
                }
            }
            let receipt = try reader.receipt()
            try database.sealHistoryDatabase()
            try cancellation.check()
            try JSONEncoder().encode(header).write(to: folder.appendingPathComponent(headerName), options: .atomic)
            return Prepared(id: id, receipt: receipt, header: header)
        } catch {
            try? fm.removeItem(at: folder)
            if error is SQLiteError { throw HistoryArchiveError.invalid }
            throw error
        }
    }

    /// Drops the staged copy for a byte-identical import and returns the original dataset.
    func publish(_ prepared: Prepared, cancellation: TrafficReadCancellation) throws -> HistoryArchive {
        let folder = stage(prepared.id)
        defer { try? fm.removeItem(at: folder) }
        try cancellation.check()
        try createDirectory(published)
        let destination = published.appendingPathComponent(prepared.receipt, isDirectory: true)
        if let existing = archive(at: destination) { return existing }
        guard list().count < HistoryArchiveLimits.datasets else { throw HistoryArchiveError.tooMany }
        guard fm.fileExists(atPath: folder.appendingPathComponent(databaseName).path) else { throw HistoryArchiveError.missing }
        try cancellation.check()
        try fm.moveItem(at: folder, to: destination) // Same volume. Both the database and metadata publish together.
        guard let archive = archive(at: destination) else {
            try? fm.removeItem(at: destination)
            throw HistoryArchiveError.invalid
        }
        return archive
    }

    func discard(_ prepared: Prepared) { try? fm.removeItem(at: stage(prepared.id)) }

    func remove(_ archive: HistoryArchive) throws {
        guard let current = list().first(where: { $0.id == archive.id }) else { return }
        let folder = current.databaseURL.deletingLastPathComponent()
        try fm.removeItem(at: folder)
    }

    func clear() throws {
        do { try fm.removeItem(at: root) }
        catch CocoaError.fileNoSuchFile { }
    }

    func export(liveDatabaseURL: URL, to target: URL, cancellation: TrafficReadCancellation,
                timeZone: TimeZone = .current) throws {
        let access = target.startAccessingSecurityScopedResource()
        defer { if access { target.stopAccessingSecurityScopedResource() } }
        try cancellation.check()
        // An unrestricted edition also accepts an arbitrary save-panel target. Never replace a live DB or
        // any file inside the library, even if someone types its name into that panel.
        let canonicalTarget = target.resolvingSymlinksInPath().standardizedFileURL.path
        let canonicalLive = liveDatabaseURL.resolvingSymlinksInPath().standardizedFileURL.path
        let canonicalRoot = root.resolvingSymlinksInPath().standardizedFileURL.path
        guard canonicalTarget != canonicalLive, canonicalTarget != canonicalLive + "-wal", canonicalTarget != canonicalLive + "-shm",
              canonicalTarget != canonicalRoot, !canonicalTarget.hasPrefix(canonicalRoot + "/") else { throw HistoryArchiveError.invalid }
        let folder = stage(UUID())
        try createDirectory(folder)
        defer { try? fm.removeItem(at: folder) }
        let source = try TrafficDatabase(url: liveDatabaseURL, readOnly: true)
        let draft = try TrafficDatabase(url: folder.appendingPathComponent(databaseName))
        var sourceCutoffs: [HistoryArchiveTier: Int64] = [:]
        var ownerCount = 0
        var rows = 0
        var budget = 0
        // Copy only the traffic projection and relevant routing metadata from one committed snapshot.
        // The WAL snapshot is released before normalization or writing to the selected location.
        try source.readSnapshot(cancellation: cancellation) {
            try draft.withTransaction {
                for tier in HistoryArchiveTier.allCases {
                    sourceCutoffs[tier] = try source.historyCutoff(tier)
                    try source.historyRows(tier) { row in
                        try cancellation.check()
                        try row.validate(tier: tier)
                        rows += 1
                        guard rows <= HistoryArchiveLimits.rows else { throw HistoryArchiveError.tooLarge }
                        // Bound the private staging size as well as the eventual encoded output.
                        budget += row.stagingCost
                        guard budget <= HistoryArchiveLimits.bytes else { throw HistoryArchiveError.tooLarge }
                        try draft.insertHistoryRow(row, tier: tier)
                    }
                }
                try source.historyOwners { owner in
                    try cancellation.check()
                    try owner.validate()
                    ownerCount += 1
                    budget += 64 + owner.ip.utf8.count + owner.name.utf8.count
                    guard ownerCount <= HistoryArchiveLimits.owners, budget <= HistoryArchiveLimits.bytes else { throw HistoryArchiveError.tooLarge }
                    try draft.insertHistoryOwner(owner)
                }
            }
        }
        let header = try draft.normalizeHistoryArchive(sourceCutoffs: sourceCutoffs, ownerCount: ownerCount, timeZone: timeZone,
                                                        cancellation: cancellation)
        try header.validate()
        // The replacement directory is on the destination volume and is supported for save-panel sandbox access.
        let replacement = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: target, create: true)
        defer { try? fm.removeItem(at: replacement) }
        let output = replacement.appendingPathComponent("traffic.history")
        let writer = try HistoryArchiveWriter(output)
        try writer.write(header)
        try draft.readSnapshot(cancellation: cancellation) {
            for tier in HistoryArchiveTier.allCases {
                var totals = HistoryArchiveStatistics()
                try draft.historyRows(tier) { row in
                    try cancellation.check()
                    try totals.record(row)
                    try writer.write(row)
                }
            }
            try draft.historyOwners { owner in
                try cancellation.check()
                try writer.write(owner)
            }
        }
        try writer.finish()
        try cancellation.check()
        try output.withUnsafeFileSystemRepresentation { from in
            try target.withUnsafeFileSystemRepresentation { to in
                guard let from, let to else { throw HistoryArchiveError.invalid }
                guard Darwin.rename(from, to) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            }
        }
    }
}

private extension HistoryArchiveRow {
    var stagingCost: Int {
        [bundleID, appName, remoteIP, domain, appProtocol, parentAgent, parentAgentName, mcpServer,
         launcherID, launcherName, upstreamID, upstreamName, proxyID, proxyName].reduce(160) { $0 + $1.utf8.count }
    }
}

private struct HistoryArchiveStatistics {
    var bounds: HistoryArchiveBounds?
    private var bytes: Int64 = 0
    private var flows: Int64 = 0

    mutating func record(_ row: HistoryArchiveRow) throws {
        // Reports sum subsets in SQL and again in Swift. Checks over the entire nonnegative tier cover both.
        let (rowBytes, rowOverflow) = row.counters.bytesIn.addingReportingOverflow(row.counters.bytesOut)
        let (totalBytes, byteOverflow) = bytes.addingReportingOverflow(rowBytes)
        let (totalFlows, flowOverflow) = flows.addingReportingOverflow(row.counters.flows)
        guard !rowOverflow, !byteOverflow, !flowOverflow else { throw HistoryArchiveError.invalid }
        bytes = totalBytes
        flows = totalFlows
        let ts = row.timestamp
        bounds = .init(first: min(bounds?.first ?? ts, ts), last: max(bounds?.last ?? ts, ts))
    }
}

@MainActor
final class HistoryArchiveStore: ObservableObject {
    @Published private(set) var archives: [HistoryArchive] = []
    private let library: HistoryArchiveLibrary
    private let liveDatabaseURL: URL
    private let queue = DispatchQueue(label: "flowlight.history-transfer", qos: .userInitiated)
    private var activeTransfer: TrafficReadCancellation?

    init(liveDatabaseURL: URL) {
        self.liveDatabaseURL = liveDatabaseURL
        library = HistoryArchiveLibrary(liveDatabaseURL: liveDatabaseURL)
        archives = library.list()
        queue.async { [library] in library.removeAbandonedStages() }
    }

    private func run<T: Sendable>(_ body: @escaping @Sendable (HistoryArchiveLibrary) throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [library] in continuation.resume(with: Result { try body(library) }) }
        }
    }

    private func transfer<T: Sendable>(_ body: @escaping @Sendable (HistoryArchiveLibrary, TrafficReadCancellation) throws -> T) async throws -> T {
        guard activeTransfer == nil else { throw CancellationError() }
        let cancellation = TrafficReadCancellation()
        activeTransfer = cancellation
        defer { activeTransfer = nil }
        return try await withTaskCancellationHandler {
            try await run { try body($0, cancellation) }
        } onCancel: { cancellation.cancel() }
    }

    func read<T: Sendable>(_ archive: HistoryArchive, _ body: @escaping @Sendable (TrafficDatabase) throws -> T) async throws -> T {
        let cancellation = TrafficReadCancellation()
        return try await withTaskCancellationHandler {
            // Keep database lifetimes on the same queue as removal and Clear All Data.
            try await run { _ in
                try cancellation.check()
                let database = try TrafficDatabase(url: archive.databaseURL, readOnly: true)
                return try database.cancellableHistoryRead(cancellation) { try body(database) }
            }
        } onCancel: { cancellation.cancel() }
    }

    func export(to target: URL) async throws {
        try await transfer { [liveDatabaseURL] in try $0.export(liveDatabaseURL: liveDatabaseURL, to: target, cancellation: $1) }
    }

    func prepare(_ input: URL) async throws -> HistoryArchiveLibrary.Prepared {
        try await transfer { try $0.prepare(input, cancellation: $1) }
    }

    func publish(_ prepared: HistoryArchiveLibrary.Prepared) async throws {
        _ = try await transfer { try $0.publish(prepared, cancellation: $1) }
        archives = try await run { $0.list() }
    }

    func cancelTransfer() { activeTransfer?.cancel() }

    func discard(_ prepared: HistoryArchiveLibrary.Prepared) {
        queue.async { [library] in library.discard(prepared) }
    }

    func remove(_ archive: HistoryArchive) async throws {
        archives = try await run {
            try $0.remove(archive)
            return $0.list()
        }
    }

    func clear() async throws {
        cancelTransfer()
        archives = try await run {
            try $0.clear()
            return $0.list()
        }
    }
}
