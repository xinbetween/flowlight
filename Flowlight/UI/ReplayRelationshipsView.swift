import SwiftUI

struct ReplayRelationshipsView: View {
    private typealias Graph = ReplayRelationshipGraph
    let graph: ReplayRelationshipGraph
    let agentName: String
    let position: Int
    let loadedCount: Int
    let totalCount: Int
    let start: Int
    let branchTransition: ReplayPiBranchTransition?
    let select: (Int) -> Void
    let compact: Bool
    @State private var showsRecordedRelationships = false

    private var visiblePerColumn: Int { compact ? 3 : 4 }
    private let rowHeight: CGFloat = 32
    private let verticalGap: CGFloat = 6

    var body: some View {
        let selected = graph.relationships(at: position)
        let active = Set(selected)
        let selectedNodes = Set(selected.flatMap { [$0.from, $0.to] })
        let columns = graph.visibleNodes(active: selectedNodes, perColumn: visiblePerColumn)
        VStack(alignment: .leading, spacing: Spacing.s) {
            Text(L("Session relationships")).font(.headline)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("replay.relationships")
            if graph.edges.isEmpty {
                Text(L("No recorded relationships in these steps."))
                    .font(.caption).foregroundStyle(FL.muted)
            } else {
                diagram(columns: columns, active: active, selectedNodes: selectedNodes)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: Spacing.m) {
                    relationshipLegend.fixedSize(horizontal: true, vertical: false)
                    Spacer(minLength: 0)
                    windowLabel.fixedSize(horizontal: true, vertical: false)
                }
                VStack(alignment: .leading, spacing: Spacing.xs) {
                    relationshipLegend
                    windowLabel
                }
            }
            if let branchTransition {
                Label(branchTransition.displayTitle, systemImage: branchTransition.icon)
                    .font(.caption).foregroundStyle(FL.muted)
            }
            if !graph.edges.isEmpty {
                DisclosureGroup(L("Recorded relationships"), isExpanded: $showsRecordedRelationships) {
                    if showsRecordedRelationships { relationshipList(active: active) }
                }
                .font(.caption)
                .accessibilityIdentifier("replay.relationships.records")
            }
        }
        .padding(Spacing.m)
        .background(FL.surfaceDeep, in: RoundedRectangle(cornerRadius: Radius.panel))
    }

    private var relationshipLegend: some View {
        HStack(spacing: Spacing.m) {
            Label(L("Step %lld", start + position + 1), systemImage: "record.circle.fill")
                .fontWeight(.semibold)
                .accessibilityIdentifier("replay.relationships.position")
            if !graph.edges.isEmpty {
                Label(L("Recorded action"), systemImage: "arrow.right")
                Label(L("Requested or named entity"), systemImage: "ellipsis")
            }
        }
        .font(.caption).foregroundStyle(FL.muted)
    }

    @ViewBuilder private var windowLabel: some View {
        if start > 0 || loadedCount < totalCount {
            Text(L("Steps %lld through %lld of %lld", start + 1, start + loadedCount, totalCount))
                .font(.caption).foregroundStyle(FL.muted)
        }
    }

    private func diagram(columns: [[Graph.Node]], active: Set<Graph.Relationship>,
                         selectedNodes: Set<Graph.Node>) -> some View {
        let rows = max(1, columns.map(\.count).max() ?? 0)
        let height = CGFloat(rows) * (rowHeight + verticalGap) - verticalGap + 24
        return GeometryReader { geometry in
            let frames = nodeFrames(columns, size: geometry.size)
            ZStack(alignment: .topLeading) {
                Canvas { context, _ in
                    // Draw the selected step last so a dimmed relationship cannot cover it.
                    for isActive in [false, true] {
                        for edge in graph.edges where active.contains(edge.id) == isActive {
                            guard let from = frames[edge.id.from], let to = frames[edge.id.to] else { continue }
                            draw(edge.id, from: from, to: to, active: isActive, in: context)
                        }
                    }
                }
                .accessibilityHidden(true)
                .allowsHitTesting(false)
                ForEach(columns.flatMap { $0 }, id: \.self) { node in
                    if let frame = frames[node] {
                        nodeButton(node, active: selectedNodes.contains(node))
                            .frame(width: frame.width, height: frame.height)
                            .position(x: frame.midX, y: frame.midY)
                    }
                }
            }
        }
        .frame(height: height)
    }

    private func nodeFrames(_ columns: [[Graph.Node]], size: CGSize) -> [Graph.Node: CGRect] {
        let gap = min(40, size.width * 0.075)
        let usedColumns = columns.filter { !$0.isEmpty }
        let width = min(205, max(0, (size.width - CGFloat(usedColumns.count - 1) * gap) / CGFloat(max(1, usedColumns.count))))
        let usedWidth = CGFloat(usedColumns.count) * (width + gap) - gap
        var frames: [Graph.Node: CGRect] = [:]
        for (column, nodes) in usedColumns.enumerated() {
            let rowsHeight = CGFloat(nodes.count) * (rowHeight + verticalGap) - verticalGap
            for (row, node) in nodes.enumerated() {
                let x = (size.width - usedWidth) / 2 + CGFloat(column) * (width + gap)
                let y = (size.height - rowsHeight) / 2 + CGFloat(row) * (rowHeight + verticalGap)
                frames[node] = CGRect(x: x, y: y, width: width, height: rowHeight)
            }
        }
        return frames
    }

    private func draw(_ edge: Graph.Relationship, from: CGRect, to: CGRect,
                      active: Bool, in context: GraphicsContext) {
        let color = active ? FL.accent : FL.muted.opacity(0.56)
        let lineWidth: CGFloat = active ? 2 : 1
        if edge.kind == .lifecycle {
            var loop = Path()
            loop.move(to: CGPoint(x: from.midX - 12, y: from.minY))
            loop.addQuadCurve(to: CGPoint(x: from.midX + 12, y: from.minY),
                              control: CGPoint(x: from.midX, y: from.minY - 21))
            context.stroke(loop, with: .color(color), style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
            return
        }
        let forward = to.midX > from.midX
        let direction: CGFloat = forward ? 1 : -1
        let yOffset: CGFloat = edge.kind.isAssociation ? 0 : -direction * 6
        let start = CGPoint(x: forward ? from.maxX : from.minX, y: from.midY + yOffset)
        let end = CGPoint(x: forward ? to.minX : to.maxX, y: to.midY + yOffset)
        let midX = (start.x + end.x) / 2
        var path = Path()
        path.move(to: start)
        path.addCurve(to: end, control1: CGPoint(x: midX, y: start.y), control2: CGPoint(x: midX, y: end.y))
        if !edge.kind.isAssociation {
            path.move(to: CGPoint(x: end.x - direction * 5, y: end.y - 3))
            path.addLine(to: end)
            path.addLine(to: CGPoint(x: end.x - direction * 5, y: end.y + 3))
        }
        let dash: [CGFloat] = edge.kind.isAssociation ? [3, 3] : []
        context.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round, dash: dash))
    }

    private func nodeButton(_ node: Graph.Node, active: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: Radius.chip)
        let title = node.title(agentName: agentName)
        let longTitle = node.longTitle(agentName: agentName)
        return Button {
            if let step = graph.nextStep(for: node, after: position) { select(step) }
        } label: {
            HStack(spacing: Spacing.s) {
                Image(systemName: node.icon).foregroundStyle(active ? FL.accent : FL.muted)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.caption.weight(.semibold)).foregroundStyle(FL.ink)
                    if let role = node.role {
                        Text(role).font(.caption2).foregroundStyle(FL.muted)
                    }
                }
                .lineLimit(1)
                .truncationMode(.middle)
                Spacer(minLength: 0)
                if active {
                    Image(systemName: "record.circle.fill").font(.caption2).foregroundStyle(FL.accent)
                }
            }
            .padding(.horizontal, Spacing.s)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .background(active ? FL.surface2 : FL.surface, in: shape)
            .overlay { shape.strokeBorder(active ? FL.accent : FL.muted.opacity(0.23), lineWidth: active ? 2 : 1) }
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(longTitle)
        .accessibilityHint(L("Jump to the next step for this entity"))
        .accessibilityAddTraits(active ? .isSelected : [])
        .help(L("%@. Jump to the next step for this entity.", longTitle))
    }

    private func relationshipList(active: Set<Graph.Relationship>) -> some View {
        ScrollView {
            LazyVStack(spacing: 2) {
                ForEach(graph.edges) { edge in
                    let isActive = active.contains(edge.id)
                    let next = edge.step(after: position)
                    let from = edge.id.from.longTitle(agentName: agentName)
                    let to = edge.id.to.longTitle(agentName: agentName)
                    let title = edge.id.from == edge.id.to ? from : L("%@  →  %@", from, to)
                    Button { select(next) } label: {
                        HStack(spacing: Spacing.s) {
                            Image(systemName: isActive ? "record.circle.fill" : edge.id.kind.icon)
                                .foregroundStyle(isActive ? FL.accent : FL.muted)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(title).font(.caption.weight(.semibold))
                                Text(edge.id.kind.title).font(.caption2).foregroundStyle(FL.muted)
                            }
                            Spacer()
                            Text(L("%lld steps", edge.steps.count)).font(.caption).foregroundStyle(FL.muted)
                            Label(L("Step %lld", start + next + 1), systemImage: "arrow.down.right")
                                .font(.caption.monospacedDigit())
                        }
                        .padding(.horizontal, Spacing.s)
                        .padding(.vertical, 4)
                        .background(isActive ? FL.accent.opacity(0.10) : .clear,
                                    in: RoundedRectangle(cornerRadius: Radius.chip))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint(L("Jump to the next recorded step for this relationship"))
                    .accessibilityAddTraits(isActive ? .isSelected : [])
                }
            }
        }
        .frame(maxHeight: 180)
    }
}

private extension ReplayRelationshipGraph.Node {
    func title(agentName: String) -> String {
        switch self {
        case .user: L("User")
        case .agent: agentName
        case .entity(let entity, _): entity.label
        case .unnamedTool(let family): family.map { L("Unnamed %@ tool", $0.displayTitle) } ?? L("Unnamed tool")
        }
    }

    var role: String? {
        switch self {
        case .user: nil
        case .agent: L("Agent")
        case .entity(let entity, let scope): scope.map { L("Tool on %@", $0) } ?? entity.kind.displayTitle
        case .unnamedTool: nil
        }
    }

    func longTitle(agentName: String) -> String {
        let title = title(agentName: agentName)
        return role.map { L("%@: %@", $0, title) } ?? title
    }

    var icon: String {
        switch self {
        case .user: "person.crop.circle"
        case .agent: "cpu"
        case .entity(let entity, _): entity.kind.icon
        case .unnamedTool: "wrench.and.screwdriver"
        }
    }
}

private extension ReplayRelationshipGraph.Relationship.Kind {
    var isAssociation: Bool {
        switch self {
        case .namedServer, .requestedApplication, .requestedDomain: true
        default: false
        }
    }

    var icon: String {
        switch self {
        case .lifecycle: "arrow.clockwise"
        case .namedServer, .requestedApplication, .requestedDomain: "link"
        default: "arrow.right"
        }
    }

    var title: String {
        switch self {
        case .userMessage: L("User message")
        case .agentMessage: L("Assistant response")
        case .toolRequest: L("Tool requested")
        case .toolResult: L("Tool result recorded")
        case .namedServer: L("MCP server named")
        case .requestedApplication: L("Requested application")
        case .requestedDomain: L("Requested domain")
        case .lifecycle: L("Turn lifecycle")
        }
    }
}
