import XCTest
@testable import Flowlight

final class ReplayRelationshipGraphTests: XCTestCase {
    func testStepSearchRanksExactMatchesAndFindsTyposInEventMetadata() {
        let entries = [
            ReplayStepSearch.Entry(["Tool requested", "exec_command", "example.com", "File upload intent"]),
            ReplayStepSearch.Entry(["Tool requested", "browser_navigate", "playwright", "docs.example.com"]),
            ReplayStepSearch.Entry(["Assistant response", "Navigaté"]),
            ReplayStepSearch.Entry(["Tool result", "browser_navigate"])
        ]
        XCTAssertEqual(ReplayStepSearch.matches("nAvIgAtE", in: entries, stepLabel: "Step 0"), [1, 2, 3])
        XCTAssertEqual(ReplayStepSearch.matches("uploda exampl", in: entries, stepLabel: "Step 0"), [0])
        XCTAssertEqual(ReplayStepSearch.matches("execcom", in: entries, stepLabel: "Step 0"), [0])
        XCTAssertEqual(ReplayStepSearch.matches("playwritght browser", in: entries, stepLabel: "Step 0"), [1])
        XCTAssertEqual(ReplayStepSearch.matches("tool missing", in: entries, stepLabel: "Step 0"), [])
    }

    func testStepSearchUsesExactOneBasedPositionsIncludingLocalizedLabels() {
        let entries = Array(repeating: ReplayStepSearch.Entry(["Turn started"]), count: 1_200)
        XCTAssertEqual(ReplayStepSearch.matches("#1001", in: entries, stepLabel: "Step 0"), [1_000])
        XCTAssertEqual(ReplayStepSearch.matches("Schritt 23", in: entries, stepLabel: "Schritt 0"), [22])
        XCTAssertEqual(ReplayStepSearch.matches("step 0", in: entries, stepLabel: "Step 0"), [])
        XCTAssertEqual(ReplayStepSearch.matches("1201", in: entries, stepLabel: "Step 0"), [])
        XCTAssertEqual(ReplayStepSearch.matches("2", in: [], stepLabel: "Step 0"), [])
    }

    func testSparseKindFilterComposesWithSearchAndExactStepAfterRetention() {
        let start = 1_000
        var records = (0..<390).map { event($0, .userMessage) }
        records[257] = event(257, .toolCall)
        records[371] = event(371, .toolResult)
        func matches(_ query: String, kind: ReplayStepFilter.Kind) -> [Int] {
            let filter = ReplayStepFilter(query: query, kind: kind, stepLabel: "Schritt 0")
            let range = filter.readRange(windowStart: start, eventCount: records.count)
            return stride(from: range.lowerBound, to: range.upperBound, by: 64).flatMap { offset in
                let events = Array(records[offset..<min(offset + 64, range.upperBound)])
                return filter.matches(in: events, at: offset) { ReplayStepSearch.Entry([$0.kind.rawValue]) }.map(\.offset)
            }
        }

        XCTAssertEqual(matches("", kind: .toolUsage), [257, 371])
        XCTAssertEqual(matches("", kind: .event(.toolResult)), [371])
        XCTAssertEqual(matches("toolresult", kind: .toolUsage), [371])
        XCTAssertEqual(matches("toolresult", kind: .event(.userMessage)), [])
        XCTAssertEqual(matches("Schritt 1258", kind: .toolUsage), [257])
        XCTAssertEqual(matches("#1258", kind: .event(.userMessage)), [])
        XCTAssertEqual(matches("#258", kind: .toolUsage), []) // eviction does not renumber steps
        XCTAssertEqual(ReplayStepFilter(query: "#1258", kind: .toolUsage, stepLabel: "Schritt 0")
            .readRange(windowStart: start, eventCount: records.count), 257..<258)
    }

    func testGraphConnectsOnlyRelationshipsSupportedByEachStep() {
        let command = entity(.tool, "exec_command")
        let application = entity(.application, "curl")
        let domain = entity(.domain, "example.com")
        let server = entity(.mcpServer, "playwright")
        let browser = entity(.tool, "browser_navigate", scope: "playwright")
        let events = [
            event(0, .turnStarted), event(1, .userMessage),
            event(2, .toolCall, id: "command", family: .function, entities: [command, application, domain, domain]),
            event(3, .toolCall, id: "browser", family: .mcp, entities: [browser, server, domain]),
            event(4, .toolResult, id: "browser", family: .mcp),
            event(5, .toolResult, id: "command", family: .function),
            event(6, .assistantMessage), event(7, .turnCompleted)
        ]
        let graph = ReplayRelationshipGraph(events: events, pairs: ReplayCallPair.recorded(in: events, totalCount: 8))

        XCTAssertEqual(graph.relationships(at: 0), [.init(from: .agent, to: .agent, kind: .lifecycle)])
        XCTAssertEqual(graph.relationships(at: 1), [.init(from: .user, to: .agent, kind: .userMessage)])
        XCTAssertEqual(graph.relationships(at: 2), [
            .init(from: .agent, to: command, kind: .toolRequest),
            .init(from: command, to: application, kind: .requestedApplication),
            .init(from: command, to: domain, kind: .requestedDomain)
        ])
        XCTAssertTrue(graph.relationships(at: 3).contains(.init(from: browser, to: server, kind: .namedServer)))
        XCTAssertEqual(graph.relationships(at: 4), [.init(from: browser, to: .agent, kind: .toolResult)])
        XCTAssertEqual(graph.relationships(at: 5), [.init(from: command, to: .agent, kind: .toolResult)])
        XCTAssertEqual(graph.relationships(at: 6), [.init(from: .agent, to: .user, kind: .agentMessage)])
        XCTAssertEqual(graph.nextStep(for: domain, after: 2), 3)
        XCTAssertEqual(graph.nextStep(for: domain, after: 3), 2)
        XCTAssertEqual(graph.edges.first { $0.id.kind == .lifecycle }?.steps, [0, 7])
    }

    func testPartialAmbiguousAndConflictingResultsDoNotBorrowToolIdentity() {
        let server = entity(.mcpServer, "playwright")
        let command = entity(.tool, "browse", scope: "playwright")
        let request = event(0, .toolCall, id: "one", family: .mcp, entities: [command, server])
        let result = event(1, .toolResult, id: "one", family: .mcp)
        let conflicting = event(1, .toolResult, id: "one", family: .mcp, entities: [entity(.mcpServer, "another")])
        let ambiguous = event(2, .toolResult, id: "one", family: .mcp)
        let duplicate = [request, result, ambiguous]
        XCTAssertTrue(ReplayCallPair.recorded(in: duplicate, totalCount: 3).isEmpty)
        XCTAssertTrue(ReplayCallPair.recorded(in: [request, result], totalCount: 3).isEmpty)
        XCTAssertEqual(ReplayCallPair.recorded(in: [request, result], totalCount: 2), [.init(call: 0, result: 1)])
        XCTAssertTrue(ReplayCallPair.recorded(in: [request, result], totalCount: 2, windowStart: 1).isEmpty)
        let graph = ReplayRelationshipGraph(events: [request, conflicting], pairs: [.init(call: 0, result: 1)])
        XCTAssertFalse(graph.relationships(at: 1).contains { $0.from == command })
        XCTAssertTrue(graph.relationships(at: 1).contains(.init(from: .unnamedTool(.mcp), to: .agent, kind: .toolResult)))
    }

    private func entity(_ kind: ReplayStepEntity.Kind, _ label: String, scope: String? = nil) -> ReplayRelationshipGraph.Node {
        .entity(.init(kind: kind, label: label), mcpScope: scope)
    }

    private func event(_ index: Int, _ kind: ReplayEventKind, id: String? = nil,
                       family: ReplayToolFamily? = nil, entities: [ReplayRelationshipGraph.Node] = []) -> ReplayEvent {
        let safeEntities = entities.compactMap { node -> ReplayStepEntity? in
            if case .entity(let value, _) = node { return value }
            return nil
        }
        return ReplayEvent(id: String(index), kind: kind, source: .responseItem,
                           sequence: Int64(index), timestamp: nil, timestampPrecision: nil,
                           toolFamily: family, outcome: nil, turnID: nil, callID: id,
                           stepMetadata: .init(entities: safeEntities))
    }
}
