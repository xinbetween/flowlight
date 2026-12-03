import XCTest
@testable import Flowlight

final class LocalActivityTests: XCTestCase {
    private let time: Int64 = 1_700_002_800
    private var timestamp: Date { Date(timeIntervalSince1970: TimeInterval(time)) }

    private func withDatabase(_ body: (TrafficDatabase) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try body(TrafficDatabase(url: directory.appendingPathComponent("traffic.sqlite")))
    }

    private func insertAlert(_ db: TrafficDatabase, identity: String = "codex", age: TimeInterval = 0) throws -> AlertRecord {
        try db.addAlert(kind: AnomalyEngine.Kind.agentExfiltration.rawValue, bundleID: identity, appName: identity,
                        detail: "Unstructured alert detail", severity: 2, at: timestamp.addingTimeInterval(-age))
    }

    private func traffic(_ bundleID: String, host: String, bytes: Int64, parent: String? = nil) -> TrafficRecord {
        let key = FlowKey(pid: 7, bundleID: bundleID, appName: bundleID, appPath: "", remoteIP: "203.0.113.7", domain: host,
                          port: 443, transport: .tcp, appProtocol: "HTTPS", parentAgent: parent)
        return TrafficRecord(key: key, counters: .init(bytesOut: bytes, flows: 1))
    }

    func testExactAlertAndFocusedBucketsKeepOnlyProvenAgentTraffic() throws {
        try withDatabase { db in
            let first = try insertAlert(db, identity: "Codex", age: 120)
            let latest = try insertAlert(db)
            let other = try insertAlert(db, identity: "claude")
            let identities = LocalActivityScope.identities(for: "codex", observed: ["claude", "Codex"])
            try db.insert([.init(timestamp: time - 180, records: [
                traffic("Codex", host: "scope.example", bytes: 7),
                traffic("curl", host: "scope.example", bytes: 12, parent: "codex"),
                traffic("curl", host: "scope.example", bytes: 100, parent: "claude"),
                traffic("curl", host: "old-proof.scope.example", bytes: 200, parent: "codex"),
                traffic("codex", host: "outside.example", bytes: 500),
                traffic("codex", host: "", bytes: 5),
            ])])
            _ = try SQLiteConnection(path: db.url.path).run("UPDATE flows_1s SET attribution_epoch = 0 WHERE domain = ?",
                                                            [.text("old-proof.scope.example")])
            let focus = FocusScope(hosts: ["scope.example"])
            let scope = LocalActivityScope(identities: identities, alertID: first.id, focus: focus)
            let result = try XCTUnwrap(db.localActivity(scope, now: timestamp, limit: 1))
            XCTAssertEqual(result.alert.id, first.id)
            XCTAssertTrue(result.alert.detail.isEmpty)
            XCTAssertTrue(result.partial)
            XCTAssertEqual(result.traffic.count, 1)
            let row = try XCTUnwrap(result.traffic.first)
            XCTAssertEqual(row.bytesOut, 12)
            XCTAssertEqual(row.id.parent, "codex")
            XCTAssertEqual(row.historyFilter?.agentParent, "codex")
            XCTAssertEqual(row.inspectionHost, "scope.example")

            let broad = LocalActivityScope(identities: identities, alertID: nil, focus: .none)
            let broadResult = try XCTUnwrap(db.localActivity(broad, now: timestamp))
            XCTAssertEqual(broadResult.alert.id, latest.id)
            XCTAssertEqual(broadResult.traffic.map(\.bytesOut).sorted(), [5, 7, 12, 500])
            let ipOnly = try XCTUnwrap(broadResult.traffic.first { $0.id.host.isEmpty })
            XCTAssertNil(ipOnly.inspectionHost)
            XCTAssertEqual(ipOnly.historyFilter?.remoteIP, "203.0.113.7")
            XCTAssertNil(try db.localActivity(.init(identities: identities, alertID: other.id, focus: .none), now: timestamp))
            XCTAssertNil(try db.localActivity(.init(identities: [], alertID: nil, focus: .none), now: timestamp))
            XCTAssertNil(try db.localActivity(.init(identities: identities, alertID: first.id,
                                                     focus: .init(hosts: ["missing.example"])), now: timestamp))
        }
    }

    func testFocusFindsAnEarlierAlertWhileAnExactRouteStaysPinned() throws {
        try withDatabase { db in
            let earlier = try insertAlert(db, identity: "CODEX", age: 7_200)
            let latest = try insertAlert(db)
            try db.insert([
                .init(timestamp: time - 7_260, records: [traffic("CODEX", host: "scope.example", bytes: 50)]),
                .init(timestamp: time - 60, records: [traffic("codex", host: "outside.example", bytes: 100)]),
            ])
            let identities = LocalActivityScope.identities(for: earlier.bundleID)
            let focus = FocusScope(hosts: ["scope.example"])
            let automatic = LocalActivityScope(identities: identities, alertID: nil, focus: focus)
            let result = try XCTUnwrap(db.localActivity(automatic, now: timestamp))
            XCTAssertEqual(result.alert.id, earlier.id)
            XCTAssertEqual(result.traffic.map(\.bytesOut), [50])
            XCTAssertTrue(result.alert.detail.isEmpty)
            XCTAssertNil(try db.localActivity(.init(identities: identities, alertID: latest.id, focus: focus), now: timestamp))
            let exact = LocalActivityScope(identities: identities, alertID: earlier.id, focus: .none)
            XCTAssertEqual(try db.localActivity(exact, now: timestamp)?.alert.id, earlier.id)
        }
    }

    func testOneRetainedTierAndNoPostAlertTraffic() throws {
        try withDatabase { db in
            let alert = try insertAlert(db)
            try db.insert([
                .init(timestamp: time - 61, records: [traffic("codex", host: "scope.example", bytes: 11)]),
                .init(timestamp: time - 60, records: [traffic("codex", host: "scope.example", bytes: 15)]),
                .init(timestamp: time, records: [traffic("codex", host: "scope.example", bytes: 100)]),
            ])
            let now = timestamp.addingTimeInterval(600)
            try db.rollup(now: now)
            let scope = LocalActivityScope(identities: ["codex"], alertID: alert.id, focus: .none)
            let seconds = try XCTUnwrap(db.localActivity(scope, now: now))
            XCTAssertEqual(seconds.resolution, .second)
            XCTAssertEqual(seconds.traffic.map(\.bytesOut), [11, 15])
            let minutes = try XCTUnwrap(db.localActivity(scope, now: now, retention: .init(seconds: 1200)))
            XCTAssertEqual(minutes.resolution, .minute)
            XCTAssertEqual(minutes.traffic.map(\.bytesOut), [11, 15])
            let hours = try XCTUnwrap(db.localActivity(scope, now: now, retention: .init(seconds: 10, minutes: 20)))
            XCTAssertEqual(hours.resolution, .hour)
            XCTAssertEqual(hours.traffic.map(\.bytesOut), [26])
            let expired = try XCTUnwrap(db.localActivity(scope, now: now, retention: .init(seconds: 10, minutes: 20, hours: 30)))
            XCTAssertNil(expired.resolution)
            XCTAssertTrue(expired.traffic.isEmpty)
        }
    }

    func testInspectTargetNeedsExactHostWindowAndAgentAndCanExpire() throws {
        try withDatabase { db in
            func exchange(host: String, agent: String, time: Date) throws -> Int64 {
                try db.insertExchange(HTTPExchange(started: time, duration: 0.2, scheme: "https", host: host,
                                                   port: 443, method: "POST", path: "/upload", status: 204,
                                                   requestHeaders: [], requestBody: Data(), requestSize: 0, requestTruncated: false,
                                                   responseHeaders: [], responseBody: Data(), responseSize: 0, responseTruncated: false,
                                                   contentType: "", pid: 7, bundleID: "curl", appName: "curl", agent: agent,
                                                   agentName: agent, mcpServer: nil, toolCalls: []))
            }
            let (start, end) = (timestamp.addingTimeInterval(-60), timestamp)
            let interval = DateInterval(start: start, end: end)
            let validID = try exchange(host: "scope.example", agent: "codex", time: start)
            _ = try exchange(host: "sub.scope.example", agent: "codex", time: start)
            _ = try exchange(host: "scope.example", agent: "claude", time: start)
            _ = try exchange(host: "scope.example", agent: "codex", time: end)
            let matches = try db.replayInspectRows(in: interval, focus: .none, apps: ["codex"], host: "scope.example",
                                                  includeAttributedChildren: true, limit: 5)
            XCTAssertEqual(matches.map(\.id), [validID])
            let retained = try db.replayInspectRows(in: interval, focus: .none, apps: ["codex"], host: "scope.example",
                                                   includeAttributedChildren: true, limit: 1, exchangeID: validID)
            XCTAssertEqual(retained.first?.id, validID)
            _ = try SQLiteConnection(path: db.url.path).run("DELETE FROM http_exchanges WHERE id = ?", [.int(validID)])
            let deleted = try db.replayInspectRows(in: interval, focus: .none, apps: ["codex"], host: "scope.example",
                                                  includeAttributedChildren: true, limit: 1, exchangeID: validID)
            XCTAssertTrue(deleted.isEmpty)
        }
    }

    @MainActor
    func testBackRestoresExactAlertAndEvidenceSelection() {
        let nav = AppNavigation()
        nav.show(.alerts)
        let origin = AlertActivityReturn(alertID: 123, filter: .investigating, rule: AnomalyEngine.Kind.agentExfiltration.rawValue)
        nav.openLocalActivity(agentID: "codex", origin: origin)
        XCTAssertEqual(nav.agentDetailTab, .localActivity)
        XCTAssertEqual(nav.localActivityAlertID, origin.alertID)
        nav.localActivityRowID = .demoFile
        nav.showReport(filter: .init(bundleID: "codex"))
        nav.goBack()
        XCTAssertEqual(nav.selection, .agents)
        XCTAssertEqual(nav.localActivityRowID, .demoFile)
        XCTAssertEqual(nav.localActivityAlertID, origin.alertID)
        nav.openAgentSession(.init(sourceID: UUID(), sessionID: UUID()), from: .codex)
        nav.goBackInAgents()
        XCTAssertEqual(nav.agentDetailTab, .localActivity)
        XCTAssertEqual(nav.localActivityRowID, .demoFile)
        nav.goBackInAgents()
        XCTAssertEqual(nav.selection, .alerts)
        XCTAssertEqual(nav.alertActivityReturn, origin)
    }
}
