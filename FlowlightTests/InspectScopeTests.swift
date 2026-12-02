import XCTest
@testable import Flowlight

/// "Inspect Claude Code's Traffic" opened Inspect and showed Google Chrome.
///
/// The menu item put the app's name into the search field, and Inspect searches response bodies as well as
/// hosts and app names — so the term matched every page whose HTML happens to contain the words "Claude Code",
/// which on a machine browsing its own GitHub repository is most of them. The filter was working perfectly and
/// answering a different question from the one the menu item asks.
final class InspectScopeTests: XCTestCase {

    private func database() throws -> TrafficDatabase {
        try TrafficDatabase(url: FileManager.default.temporaryDirectory.appendingPathComponent("scope-\(UUID()).sqlite"))
    }

    private func exchange(app: (String, String), host: String, body: String = "",
                          agent: String? = nil, mcpServer: String? = nil,
                          toolCalls: [ToolCall] = [], started: Date = Date()) -> HTTPExchange {
        HTTPExchange(
            id: nil, started: started, duration: 0.1, scheme: "https", host: host, port: 443, method: "GET",
            path: "/", status: 200, requestHeaders: [], requestBody: Data(), requestSize: 0, requestTruncated: false,
            responseHeaders: [], responseBody: Data(body.utf8), responseSize: body.count, responseTruncated: false,
            contentType: "text/html", pid: 1, bundleID: app.0, appName: app.1, agent: agent, agentName: agent,
            mcpServer: mcpServer, toolCalls: toolCalls, toolResults: [], mcp: [], llm: nil, note: nil, mockRule: nil, guardrail: nil)
    }

    /// The exact shape of the bug: a page that merely mentions the app's name.
    func testScopingToAnAppExcludesAPageThatOnlyMentionsIt() throws {
        let db = try database()
        _ = try db.insertExchange(exchange(app: ("claude", "Claude Code"), host: "api.anthropic.com"))
        _ = try db.insertExchange(exchange(app: ("com.google.Chrome", "Google Chrome"), host: "github.com",
                                       body: "<p>Generated with Claude Code</p>"))

        let scoped = try db.exchanges(since: Date().addingTimeInterval(-60), app: "claude")
        XCTAssertEqual(scoped.count, 1)
        XCTAssertEqual(scoped.first?.appName, "Claude Code")

        let searched = try db.exchanges(since: Date().addingTimeInterval(-60), search: "Claude Code")
        XCTAssertEqual(searched.count, 2, "precondition: searching the text matches the page that mentions it")
    }

    func testScopingToMergedAliasesKeepsOnlyExactMembers() throws {
        let db = try database()
        _ = try db.insertExchange(exchange(app: ("claude", "Claude Code"), host: "api.anthropic.com"))
        _ = try db.insertExchange(exchange(app: ("claude-code", "Claude Code"), host: "api.anthropic.com"))
        _ = try db.insertExchange(exchange(app: ("com.google.Chrome", "Google Chrome"), host: "api.anthropic.com"))

        let scoped = try db.exchanges(
            since: Date().addingTimeInterval(-60),
            apps: ["claude", "claude-code"]
        )

        XCTAssertEqual(Set(scoped.map(\.bundleID)), ["claude", "claude-code"])
    }

    func testScopingToAHostKeepsItsSubdomains() throws {
        let db = try database()
        _ = try db.insertExchange(exchange(app: ("a", "A"), host: "api.github.com"))
        _ = try db.insertExchange(exchange(app: ("b", "B"), host: "github.com"))
        _ = try db.insertExchange(exchange(app: ("c", "C"), host: "example.com"))

        let scoped = try db.exchanges(since: Date().addingTimeInterval(-60), host: "github.com")
        XCTAssertEqual(Set(scoped.map(\.host)), ["github.com", "api.github.com"])

        let exact = try db.exchanges(
            since: Date().addingTimeInterval(-60),
            host: "github.com",
            hostIncludesSubdomains: false
        )
        XCTAssertEqual(exact.map(\.host), ["github.com"])
    }

    /// A scope and a search have to compose, or narrowing a scoped list would silently widen it.
    func testAScopeAndASearchBothApply() throws {
        let db = try database()
        _ = try db.insertExchange(exchange(app: ("claude", "Claude Code"), host: "api.anthropic.com"))
        _ = try db.insertExchange(exchange(app: ("claude", "Claude Code"), host: "registry.npmjs.org"))

        let both = try db.exchanges(since: Date().addingTimeInterval(-60), search: "npmjs", app: "claude")
        XCTAssertEqual(both.count, 1)
        XCTAssertEqual(both.first?.host, "registry.npmjs.org")
    }

    func testInspectLinkQueryKeepsVisibleScopeAndAddsParentCalls() throws {
        let db = try database()
        let call = LLMToolCallReader.make(.anthropic, id: "call-1", name: "mcp__github__create_issue",
                                          input: ["url": "https://api.github.com/repos/flowlight/issues"])
        let now = Date()
        _ = try db.insertExchange(exchange(app: ("claude", "Claude Code"), host: "api.anthropic.com",
                                           agent: "claude", toolCalls: [call],
                                           started: now.addingTimeInterval(-2)))
        let childID = try db.insertExchange(exchange(app: ("node", "Node"), host: "api.github.com",
                                                     agent: "claude", mcpServer: "github", started: now))
        _ = try db.insertExchange(exchange(app: ("node", "Node"), host: "api.github.com",
                                           agent: "cursor", mcpServer: "github"))
        _ = try db.insertExchange(exchange(app: ("node", "Node"), host: "api.github.com",
                                           agent: "claude", mcpServer: "filesystem"))

        let set = try InspectExchangeQuery(
            since: now.addingTimeInterval(-60), focus: FocusScope(bundleIDs: ["claude"]),
            app: "node", host: "api.github.com", agentParent: "claude", mcpServer: "github"
        ).loadSupportingRows(from: db)

        XCTAssertEqual(set.filter { $0.bundleID == "node" }.count, 1,
                       "supporting rows must not widen the visible child scope")
        XCTAssertEqual(ToolCallLinks.link(set)[childID]?.call.callID, "call-1",
                       "the parent agent exchange carries the initiating tool call")

        let rootSet = try InspectExchangeQuery(
            since: now.addingTimeInterval(-60), app: "claude", includeAttributedChildren: true
        ).loadSupportingRows(from: db)
        XCTAssertEqual(ToolCallLinks.link(rootSet)[childID]?.call.callID, "call-1",
                       "an agent-root scope also keeps its root exchanges for child linking")
    }

    func testFixedInspectRangeKeepsBothBoundsAndFocusOnReload() throws {
        let db = try database()
        let start = Date(timeIntervalSince1970: 100)
        let end = start.addingTimeInterval(60)
        let exactHost = "api.example.com"
        let app = ("agent", "Agent")
        _ = try db.insertExchange(exchange(app: app, host: exactHost, started: start.addingTimeInterval(-1)))
        let startID = try db.insertExchange(exchange(app: app, host: exactHost, started: start))
        let childID = try db.insertExchange(exchange(app: ("node", "Node"), host: exactHost, agent: "agent",
                                                     started: start.addingTimeInterval(1)))
        _ = try db.insertExchange(exchange(app: app, host: "child.\(exactHost)", started: start))
        _ = try db.insertExchange(exchange(app: ("alias", "Alias"), host: exactHost, started: start))
        _ = try db.insertExchange(exchange(app: ("other", "Other"), host: exactHost, started: start))
        _ = try db.insertExchange(exchange(app: app, host: exactHost, started: end))

        let query = InspectExchangeQuery(
            since: start, until: end, focus: FocusScope(bundleIDs: ["agent"]),
            apps: ["agent", "alias"], host: exactHost, hostIncludesSubdomains: false,
            includeAttributedChildren: true
        )
        XCTAssertEqual(try query.load(from: db).compactMap(\.id), [childID, startID])

        _ = try db.insertExchange(exchange(app: app, host: exactHost, started: end.addingTimeInterval(1)))
        let newID = try db.insertExchange(exchange(app: app, host: exactHost, started: end.addingTimeInterval(-1)))
        XCTAssertEqual(try query.load(from: db).compactMap(\.id), [newID, childID, startID])
    }

    func testReplayCapturedActivityChecksHistoryAndInspectIndependently() throws {
        let db = try database()
        let step = Date(timeIntervalSince1970: 10_000)
        let interval = DateInterval(start: step.addingTimeInterval(-30), duration: 61)
        let agent = AgentCatalog.pi.canonicalID
        let scope = ReplayCapturedTrafficScope(interval: interval, focus: FocusScope(bundleIDs: [agent]),
                                               identities: [agent], labels: [])
        let now = interval.end
        XCTAssertEqual(scope.retained(in: db, now: now).history, .window(false))
        XCTAssertEqual(scope.retained(in: db, now: now).inspect, .window(false))

        let sibling = FlowKey(pid: 1, bundleID: "node", appName: "Node", appPath: "", remoteIP: "192.0.2.1",
                              domain: "", port: 443, transport: .tcp, appProtocol: "HTTPS", parentAgent: "codex")
        var attributed = sibling
        attributed.parentAgent = agent
        let counters = FlowCounters(bytesIn: 100, bytesOut: 10, flows: 1)
        try db.insertAggregates("flows_1s", [(10_000, sibling, counters)])
        _ = try db.insertExchange(exchange(app: ("node", "Node"), host: "other.example", agent: "codex", started: step))
        XCTAssertEqual(scope.retained(in: db, now: now).history, .window(false))
        XCTAssertEqual(scope.retained(in: db, now: now).inspect, .window(false))

        try db.insertAggregates("flows_1s", [(10_000, attributed, counters)])
        XCTAssertEqual(scope.retained(in: db, now: now).history, .window(true), "IP-only traffic is visible in History")
        XCTAssertEqual(scope.retained(in: db, now: now).inspect, .window(false))
        XCTAssertEqual(scope.retained(in: db, now: step).history, .window(false), "the current second is excluded")

        _ = try db.insertExchange(exchange(app: ("node", "Node"), host: "tool.example", agent: agent, started: step))
        XCTAssertEqual(scope.retained(in: db, now: now).inspect, .window(true))
        let named = ReplayCapturedTrafficScope(interval: interval, focus: .none, identities: [agent], labels: ["tool.example"])
        XCTAssertEqual(named.retained(in: db, now: now).history, .hosts([]))
        XCTAssertEqual(named.retained(in: db, now: now).inspect, .hosts(["tool.example"]))
        let unrelatedFocus = ReplayCapturedTrafficScope(interval: interval, focus: FocusScope(hosts: ["elsewhere.example"]),
                                                        identities: [agent], labels: [])
        XCTAssertEqual(unrelatedFocus.retained(in: db, now: now).history, .window(false))
        XCTAssertEqual(unrelatedFocus.retained(in: db, now: now).inspect, .window(false))

        _ = try db.rollup(now: step.addingTimeInterval(24 * 60 * 60))
        XCTAssertEqual(scope.retained(in: db, now: now).history, .window(false))
        XCTAssertEqual(scope.retained(in: db, now: now).inspect, .window(true))
        try db.deleteAllExchanges()
        XCTAssertEqual(scope.retained(in: db, now: now).inspect, .window(false))
    }

    func testReplayMetadataUsesTheSameOrderAndScopeAsTheInspectList() throws {
        let db = try database()
        let start = Date(timeIntervalSince1970: 100)
        let interval = DateInterval(start: start, duration: 61)
        let host = "api.example.com"
        let focus = FocusScope(bundleIDs: ["agent"])
        let oldest = try db.insertExchange(exchange(app: ("agent", "Agent"), host: host, started: start))
        for _ in 0..<TrafficDatabase.inspectExchangeListLimit {
            _ = try db.insertExchange(exchange(app: ("agent", "Agent"), host: host, started: start.addingTimeInterval(1)))
        }
        _ = try db.insertExchange(exchange(app: ("node", "Node"), host: host, agent: "agent", started: start))
        _ = try db.insertExchange(exchange(app: ("agent", "Agent"), host: "child.\(host)", started: start))
        let query = InspectExchangeQuery(since: interval.start, until: interval.end, focus: focus, apps: ["agent"],
                                         host: host, hostIncludesSubdomains: false)
        let metadata = try db.replayInspectRows(in: interval, focus: focus, apps: ["agent"], host: host,
                                               includeAttributedChildren: false, limit: TrafficDatabase.inspectExchangeListLimit)
        XCTAssertEqual(metadata.map(\.id), try query.load(from: db).compactMap(\.id))
        XCTAssertEqual(metadata.count, TrafficDatabase.inspectExchangeListLimit)
        XCTAssertFalse(metadata.contains { $0.id == oldest })
    }

    func testFixedInspectRangeAlsoBoundsSupportingRows() throws {
        let db = try database()
        let start = Date(timeIntervalSince1970: 100)
        let end = start.addingTimeInterval(60)
        let root = ("agent", "Agent")
        let child = ("node", "Node")
        _ = try db.insertExchange(exchange(app: root, host: "model.example.com", started: start.addingTimeInterval(-1)))
        let rootID = try db.insertExchange(exchange(app: root, host: "model.example.com", started: start))
        let childID = try db.insertExchange(exchange(app: child, host: "tool.example.com", agent: "agent", started: start))
        _ = try db.insertExchange(exchange(app: root, host: "model.example.com", started: end))
        _ = try db.insertExchange(exchange(app: child, host: "tool.example.com", agent: "agent", started: end))

        let query = InspectExchangeQuery(since: start, until: end, app: "node", host: "tool.example.com",
                                         agentParent: "agent")
        XCTAssertEqual(try query.load(from: db).compactMap(\.id), [childID])
        XCTAssertEqual(try query.loadSupportingRows(from: db).compactMap(\.id), [childID, rootID])
    }

    func testEmptySearchStillLoadsParentSupportForCausalLinks() {
        let since = Date(timeIntervalSince1970: 100)
        XCTAssertTrue(InspectExchangeQuery(since: since, app: "node", agentParent: "claude",
                                           mcpServer: "github").needsSupportingRows)
        XCTAssertFalse(InspectExchangeQuery(since: since, app: "Safari").needsSupportingRows)
    }

    func testScopeSummaryDisclosesEveryActiveRestriction() {
        XCTAssertEqual(
            InspectScopeSummary.text(appName: "Node", host: "api.github.com", potentialHarmOnly: true),
            L("Showing only traffic from %@", "Node") + " · "
                + L("Showing only traffic to %@", "api.github.com") + " · "
                + L("Showing only requests with medium or high potential harm")
        )
    }

    func testNoScopeStillReturnsEverything() throws {
        let db = try database()
        _ = try db.insertExchange(exchange(app: ("a", "A"), host: "one.example"))
        _ = try db.insertExchange(exchange(app: ("b", "B"), host: "two.example"))
        XCTAssertEqual(try db.exchanges(since: Date().addingTimeInterval(-60)).count, 2)
    }
}
