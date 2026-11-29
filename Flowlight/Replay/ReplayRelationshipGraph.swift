import Foundation

struct ReplayCallPair: Equatable, Sendable {
    let call: Int
    let result: Int

    func counterpart(of position: Int) -> Int? {
        if position == call { return result }
        if position == result { return call }
        return nil
    }

    static func recorded(in events: [ReplayEvent], totalCount: Int, windowStart: Int = 0) -> [Self] {
        // A partial page or an evicted prefix cannot rule out duplicate call IDs.
        guard windowStart == 0, events.count == totalCount else { return [] }
        var byID: [String: [Int]] = [:]
        for (index, event) in events.enumerated() {
            if let id = event.callID { byID[id, default: []].append(index) }
        }
        return byID.values.compactMap { indices in
            guard indices.count == 2, events[indices[0]].kind == .toolCall,
                  events[indices[1]].kind == .toolResult else { return nil }
            return Self(call: indices[0], result: indices[1])
        }.sorted { $0.call < $1.call }
    }
}

/// A projection of loaded replay records. Every relationship retains the source-order steps behind it.
struct ReplayRelationshipGraph: Sendable {
    enum Node: Hashable, Sendable {
        case user, agent
        case entity(ReplayStepEntity, mcpScope: String?)
        case unnamedTool(ReplayToolFamily?)

        var column: Int {
            switch self {
            case .user: 0
            case .agent: 1
            case .entity(let entity, _): entity.kind == .tool ? 2 : 3
            case .unnamedTool: 2
            }
        }
    }

    struct Relationship: Hashable, Sendable {
        enum Kind: Hashable, Sendable {
            case userMessage, agentMessage, toolRequest, toolResult, namedServer, requestedApplication, requestedDomain, lifecycle
        }

        let from: Node
        let to: Node
        let kind: Kind
    }

    struct Edge: Identifiable, Sendable {
        let id: Relationship
        let steps: [Int]

        func step(after position: Int) -> Int {
            steps.first { $0 > position } ?? steps[0]
        }
    }

    var nodes: [Node] = []
    var edges: [Edge] = []
    var stepsByNode: [Node: [Int]] = [:]
    var relationshipsByStep: [[Relationship]] = []

    init(events: [ReplayEvent] = [], pairs: [ReplayCallPair] = []) {
        let callForResult = Dictionary(uniqueKeysWithValues: pairs.map { ($0.result, $0.call) })
        var edgeOrder: [Relationship] = []
        var stepsByEdge: [Relationship: [Int]] = [:]
        for (index, event) in events.enumerated() {
            let pairedCall = callForResult[index].map { events[$0] }
            var seen: Set<Relationship> = []
            let relationships = Self.relationships(for: event, pairedCall: pairedCall)
                .filter { seen.insert($0).inserted }
            relationshipsByStep.append(relationships)
            var stepNodes: Set<Node> = []
            for edge in relationships {
                if stepsByEdge[edge] == nil { edgeOrder.append(edge) }
                stepsByEdge[edge, default: []].append(index)
                for node in [edge.from, edge.to] where stepNodes.insert(node).inserted {
                    if stepsByNode[node] == nil { nodes.append(node) }
                    stepsByNode[node, default: []].append(index)
                }
            }
        }
        edges = edgeOrder.map { Edge(id: $0, steps: stepsByEdge[$0, default: []]) }
    }

    func relationships(at position: Int) -> [Relationship] {
        relationshipsByStep.indices.contains(position) ? relationshipsByStep[position] : []
    }

    func nextStep(for node: Node, after position: Int) -> Int? {
        guard let steps = stepsByNode[node] else { return nil }
        return steps.first { $0 > position } ?? steps.first
    }

    /// Keep the layout stable for typical sessions and surface active nodes even in dense sessions.
    func visibleNodes(active: Set<Node>, perColumn: Int) -> [[Node]] {
        (0..<4).map { column in
            let candidates = nodes.filter { $0.column == column }
            let included = Set((candidates.filter { active.contains($0) } + candidates.filter { !active.contains($0) })
                .prefix(perColumn))
            return candidates.filter { included.contains($0) }
        }
    }

    private static func relationships(for event: ReplayEvent, pairedCall: ReplayEvent?) -> [Relationship] {
        func link(_ from: Node, _ to: Node, _ kind: Relationship.Kind) -> Relationship {
            Relationship(from: from, to: to, kind: kind)
        }
        switch event.kind {
        case .userMessage: return [link(.user, .agent, .userMessage)]
        case .assistantMessage: return [link(.agent, .user, .agentMessage)]
        case .transcriptBlock: return []
        case .turnStarted, .turnCompleted, .turnAborted: return [link(.agent, .agent, .lifecycle)]
        case .toolCall, .toolResult:
            let recorded = event.stepMetadata?.entities ?? []
            let counterpart = pairedCall?.stepMetadata?.entities ?? []
            let explicitTools = recorded.filter { $0.kind == .tool }
            let explicitServers = recorded.filter { $0.kind == .mcpServer }
            let pairedServers = counterpart.filter { $0.kind == .mcpServer }
            let pairedTools = counterpart.filter { $0.kind == .tool }
            let serversAgree = explicitServers.isEmpty || explicitServers == pairedServers
            let toolsAgree = explicitTools.isEmpty || explicitTools == pairedTools
            let canUsePair = event.kind == .toolResult && serversAgree && toolsAgree
            let toolNames = canUsePair && explicitTools.isEmpty ? pairedTools : explicitTools
            let servers = canUsePair && explicitServers.isEmpty ? pairedServers : explicitServers
            let scope = servers.count == 1 ? servers[0].label : nil
            let toolNodes = toolNames.map { Node.entity($0, mcpScope: scope) }
            let tools = toolNodes.isEmpty ? [Node.unnamedTool(event.toolFamily)] : toolNodes
            if event.kind == .toolResult {
                var rows = tools.map { link($0, .agent, .toolResult) }
                // A server explicitly named in a result is an association, independent of traffic.
                if tools.count == 1 {
                    rows += recorded.filter { $0.kind == .mcpServer }
                        .map { link(tools[0], .entity($0, mcpScope: nil), .namedServer) }
                }
                return rows
            }
            var rows = tools.map { link(.agent, $0, .toolRequest) }
            // Multiple tools in a record do not identify which tool a target belongs to.
            let owner: Node = tools.count == 1 ? tools[0] : .agent
            for entity in recorded where entity.kind != .tool {
                let target = Node.entity(entity, mcpScope: nil)
                switch entity.kind {
                case .mcpServer: rows.append(link(owner, target, .namedServer))
                case .application: rows.append(link(owner, target, .requestedApplication))
                case .domain: rows.append(link(owner, target, .requestedDomain))
                case .tool: break
                }
            }
            return rows
        }
    }
}
