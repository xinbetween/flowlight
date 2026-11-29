import Foundation
import XCTest
@testable import Flowlight

final class HistoryArchiveTests: XCTestCase {
    private let midnight: Int64 = 1_728_000_000
    private let zone = TimeZone(secondsFromGMT: 0)!

    private func fixture() throws -> (root: URL, source: TrafficDatabase, local: TrafficDatabase, library: HistoryArchiveLibrary) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("history-transfer-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let source = try TrafficDatabase(url: root.appendingPathComponent("direct.sqlite"))
        let local = try TrafficDatabase(url: root.appendingPathComponent("store.sqlite"))
        return (root, source, local, HistoryArchiveLibrary(liveDatabaseURL: local.url))
    }

    private func batch(at second: Int64, bytes: Int64, named: Bool = true, launcherPath: String = "/private/source/Launcher.app") -> TrafficBatch {
        let key = FlowKey(pid: 42, bundleID: "fixture.tool", appName: "Fixture Tool", appPath: "/private/source/Tool.app",
                          remoteIP: named ? "192.0.2.1" : "192.0.2.2", domain: named ? "example.test" : "",
                          port: 443, transport: .tcp, appProtocol: "https", channel: .ip,
                          parentAgent: "fixture.agent", parentAgentName: "Fixture Agent", mcpServer: "fixture-mcp",
                          launcherBundleID: "fixture.launcher", launcherName: "Fixture Launcher", launcherPath: launcherPath)
        return TrafficBatch(timestamp: midnight + second, records: [TrafficRecord(key: key, counters: .init(bytesIn: bytes, bytesOut: 1, flows: 1))])
    }

    private func export(_ database: TrafficDatabase, to url: URL, cancellation: TrafficReadCancellation = TrafficReadCancellation()) throws {
        try HistoryArchiveLibrary(liveDatabaseURL: database.url).export(liveDatabaseURL: database.url, to: url,
                                                                       cancellation: cancellation, timeZone: zone)
    }

    @MainActor
    func testTransferKeepsTheFourTiersAndPendingTailSeparateFromOverlappingLocalTraffic() async throws {
        let (root, source, local, library) = try fixture()
        try source.insert([batch(at: 12, bytes: 9), batch(at: 12, bytes: 19, launcherPath: "/private/source/Other.app")])
        try source.rollup(now: Date(timeIntervalSince1970: Double(midnight + 65)), timeZone: zone)
        try source.insert([batch(at: 71, bytes: 29, named: false)])
        try source.saveOwner(ip: "192.0.2.2", .init(asn: 64512, name: "Fixture Network"))
        try source.saveOwner(ip: "192.0.2.3", .init(asn: 64513, name: "Unreferenced"))
        try source.addAlert(kind: "fixture", bundleID: "fixture.tool", appName: "Fixture Tool", detail: "PRIVATE ALERT", severity: 1)
        try local.insert([batch(at: 12, bytes: 99)])

        let file = root.appendingPathComponent("traffic.flowlight-history")
        try export(source, to: file)
        let portable = try String(contentsOf: file, encoding: .utf8)
        XCTAssertFalse(portable.contains("/private/source"))
        XCTAssertFalse(portable.contains("PRIVATE ALERT"))
        XCTAssertFalse(portable.contains("Unreferenced"))
        XCTAssertEqual(try source.historyCutoff(.minute), midnight + 60, "Export must leave the source watermark in place")

        let staged = try library.prepare(file, cancellation: .init())
        XCTAssertTrue(library.list().isEmpty)
        XCTAssertEqual(staged.header.tiers.map(\.tier), [.second, .minute, .hour, .day])
        XCTAssertEqual(staged.header.tiers.map(\.count), [2, 2, 2, 2])
        XCTAssertEqual(staged.header.tiers.map(\.sourceCutoff), [nil, midnight + 60, midnight + 60, midnight + 60])
        XCTAssertEqual(staged.header.tiers.map(\.normalizedCutoff), [nil, midnight + 120, midnight + 120, midnight + 120])
        XCTAssertEqual(staged.header.bounds, .init(first: midnight, last: midnight + 71))
        let archive = try library.publish(staged, cancellation: .init())
        let restarted = HistoryArchiveLibrary(liveDatabaseURL: local.url)
        XCTAssertEqual(restarted.list(), [archive])
        let store = HistoryArchiveStore(liveDatabaseURL: local.url)
        let bounds = archive.header.bounds.range
        let ownerFilter = TrafficFilter(owner: "Fixture Network")
        let agentFilter = TrafficFilter(agentParent: "fixture.agent", mcpServer: "fixture-mcp", channel: .ip)
        try await store.read(archive) { read in
            for tier in HistoryArchiveTier.allCases {
                let g = tier.granularity
                let series = try read.series(g, from: bounds.lowerBound, to: bounds.upperBound, filter: agentFilter, calendar: archive.header.calendar)
                XCTAssertEqual(series.reduce(0) { $0 + $1.total }, 60, "\(tier)")
                let breakdown = try read.reportsBreakdown(g, from: bounds.lowerBound, to: bounds.upperBound, filter: ownerFilter)
                XCTAssertEqual(breakdown.rows.map(\.counters.total), [30])
                XCTAssertEqual(breakdown.rows.map(\.appPath), [""])
                let coverage = try read.coverage(g, from: bounds.lowerBound, to: bounds.upperBound)
                XCTAssertEqual(coverage.named, 0.5)
                XCTAssertEqual(coverage.owned, 1)
                XCTAssertTrue(coverage.hasTraffic)
                let charts = try InsightsBuilder.load(db: read, dimensions: [.app, .destination], series: series, metric: .total,
                                                      granularity: g, from: bounds.lowerBound, to: bounds.upperBound,
                                                      filter: agentFilter, calendar: archive.header.calendar)
                XCTAssertEqual(charts.total.total, 60)
            }
            XCTAssertEqual(try read.raw("SELECT COUNT(*) FROM alerts") { $0.int(0) }, [0])
        }
        XCTAssertEqual(try local.series(.second, from: bounds.lowerBound, to: bounds.upperBound).reduce(0) { $0 + $1.total }, 100)

        let duplicateFile = root.appendingPathComponent("copy.flowlight-history")
        try export(source, to: duplicateFile)
        let duplicate = try restarted.prepare(duplicateFile, cancellation: .init())
        XCTAssertEqual(try restarted.publish(duplicate, cancellation: .init()), archive)
        XCTAssertEqual(restarted.list().count, 1)
        try restarted.remove(archive)
        XCTAssertTrue(restarted.list().isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: archive.databaseURL.path))
    }

    func testSelectionSpanningMinuteRetentionUsesTheHourTierWithoutDroppingOlderTraffic() throws {
        let (root, source, _, library) = try fixture()
        try source.insert([batch(at: 12, bytes: 9), batch(at: 7_212, bytes: 19)])
        try source.rollup(now: Date(timeIntervalSince1970: Double(midnight + 7_300)),
                          retention: .init(seconds: 600, minutes: 3_600), timeZone: zone)
        let file = root.appendingPathComponent("retained.flowlight-history")
        try export(source, to: file)
        let archive = try library.publish(library.prepare(file, cancellation: .init()), cancellation: .init())
        let db = try TrafficDatabase(url: archive.databaseURL, readOnly: true)
        let bounds = archive.header.bounds.range
        let selected = archive.header.resolution(for: bounds, preferred: .minute)
        XCTAssertEqual(selected, .hour)
        let series = try db.series(selected, from: bounds.lowerBound, to: bounds.upperBound, calendar: archive.header.calendar)
        let breakdown = try db.reportsBreakdown(selected, from: bounds.lowerBound, to: bounds.upperBound)
        XCTAssertEqual(series.reduce(0) { $0 + $1.total }, 30)
        XCTAssertEqual(breakdown.appTotals.map(\.counters.total), [30])

        let partial = Date(timeIntervalSince1970: Double(midnight + 5))...bounds.upperBound
        XCTAssertEqual(archive.header.resolution(for: partial, preferred: .minute), .hour)
        XCTAssertEqual(archive.header.alignedWindow(partial, resolution: .hour), bounds)
        let recent = Date(timeIntervalSince1970: Double(midnight + 7_200))...bounds.upperBound
        XCTAssertEqual(archive.header.resolution(for: recent, preferred: .minute), .minute)
        XCTAssertEqual(archive.header.resolution(for: bounds, preferred: .month), .month)
    }

    func testDailyTailUsesTheLocalMidnightsOnAClockChange() throws {
        let (root, source, _, library) = try fixture()
        let localZone = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = localZone
        let sunday = try XCTUnwrap(calendar.date(from: DateComponents(year: 2024, month: 3, day: 10)))
        let monday = try XCTUnwrap(calendar.date(byAdding: .day, value: 1, to: sunday))
        XCTAssertEqual(monday.timeIntervalSince(sunday), 23 * 3600)
        func pending(_ day: Date, bytes: Int64) -> TrafficBatch {
            batch(at: Int64(day.timeIntervalSince1970) + 5 * 60 + 1 - midnight, bytes: bytes)
        }
        try source.insert([pending(sunday, bytes: 9), pending(monday, bytes: 19)])
        let url = root.appendingPathComponent("dst.flowlight-history")
        try HistoryArchiveLibrary(liveDatabaseURL: source.url).export(liveDatabaseURL: source.url, to: url,
                                                                      cancellation: .init(), timeZone: localZone)
        let prepared = try library.prepare(url, cancellation: .init())
        let archive = try library.publish(prepared, cancellation: .init())
        let db = try TrafficDatabase(url: archive.databaseURL, readOnly: true)
        var starts: [Date] = []
        var totals: [Int64] = []
        try db.historyRows(.day) { row in
            starts.append(Date(timeIntervalSince1970: Double(row.timestamp)))
            totals.append(row.counters.total)
        }
        XCTAssertEqual(starts, [sunday, monday])
        XCTAssertEqual(totals, [10, 20])
    }

    @MainActor
    func testClearDeletesPublishedAndPreparedArchivesAndASeparateStoreCannotSeeThem() async throws {
        let (root, source, local, library) = try fixture()
        try source.insert([batch(at: 2, bytes: 9)])
        let file = root.appendingPathComponent("traffic.flowlight-history")
        try export(source, to: file)
        let store = HistoryArchiveStore(liveDatabaseURL: local.url)
        let preview = try await store.prepare(file)
        try await store.publish(preview)
        let other = HistoryArchiveStore(liveDatabaseURL: source.url)
        XCTAssertEqual(store.archives.count, 1)
        XCTAssertTrue(other.archives.isEmpty)
        let staged = try await store.prepare(file)
        try await store.clear()
        XCTAssertTrue(store.archives.isEmpty)
        XCTAssertTrue(library.list().isEmpty)
        XCTAssertThrowsError(try library.publish(staged, cancellation: .init()))
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    }

    func testRejectsMalformedTruncatedOverBudgetDuplicateAndCancelledInputsBeforePublication() throws {
        let (root, source, _, library) = try fixture()
        try source.insert([batch(at: 2, bytes: 9)])
        let validURL = root.appendingPathComponent("valid.flowlight-history")
        try export(source, to: validURL)
        let data = try Data(contentsOf: validURL)
        let sections = data.split(separator: 10)
        var header = try JSONDecoder().decode(HistoryArchiveHeader.self, from: sections[0])
        let candidate = root.appendingPathComponent("invalid.flowlight-history")
        func rejects(_ bytes: Data, file: StaticString = #filePath, line: UInt = #line) throws {
            try bytes.write(to: candidate)
            XCTAssertThrowsError(try library.prepare(candidate, cancellation: .init()), file: file, line: line)
            XCTAssertTrue(library.list().isEmpty, file: file, line: line)
        }
        try rejects(Data("not a traffic archive\n".utf8))
        try rejects(Data(data.dropLast()))
        try rejects(data + Data("{}\n".utf8))
        header.version = 2
        try rejects(try JSONEncoder().encode(header) + Data([10]))
        header.version = 1
        header.tiers[0].count = HistoryArchiveLimits.rows + 1
        try rejects(try JSONEncoder().encode(header) + Data([10]))
        header.tiers[0].count = 2
        let duplicate = try JSONEncoder().encode(header) + Data([10]) + sections[1] + Data([10])
        try rejects(duplicate + data.dropFirst(sections[0].count + 1))
        let oversized = try FileHandle(forWritingTo: candidate)
        try oversized.truncate(atOffset: UInt64(HistoryArchiveLimits.bytes + 1))
        try oversized.close()
        XCTAssertThrowsError(try library.prepare(candidate, cancellation: .init()))
        XCTAssertTrue(library.list().isEmpty)

        let cancelled = TrafficReadCancellation()
        cancelled.cancel()
        XCTAssertThrowsError(try library.prepare(validURL, cancellation: cancelled)) { XCTAssertTrue($0 is CancellationError) }
        let staged = try library.prepare(validURL, cancellation: .init())
        XCTAssertThrowsError(try library.publish(staged, cancellation: cancelled)) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertTrue(library.list().isEmpty)
        XCTAssertThrowsError(try export(source, to: validURL, cancellation: cancelled)) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertEqual(try Data(contentsOf: validURL), data)
    }
}
