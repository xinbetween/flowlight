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
    private var rowHeight: CGFloat { compact ? 36 : 42 }
    private let rowGap = Spacing.s
    private let columnGap: CGFloat = 28
    private let groupGap = Spacing.l
    private let groupInset = Spacing.s
    private let columnTop: CGFloat = 46

    private struct ColumnGroup: Identifiable {
        let id: Int
        let columns: [[Graph.Node]]

        var title: String {
            columns.compactMap { column in
                switch column.first?.column {
                case 0: L("User")
                case 1: L("Agent")
                case 2: L("Tools")
                case 3: L("Requested or named entity")
                default: nil
                }
            }.joined(separator: " · ")
        }
    }

    var body: some View {
        let selected = graph.relationships(at: position)
        let active = Set(selected)
        let selectedNodes = Set(selected.flatMap { [$0.from, $0.to] })
        let columns = graph.visibleNodes(active: selectedNodes, perColumn: visiblePerColumn)
        VStack(alignment: .leading, spacing: Spacing.s) {
            HStack(alignment: .firstTextBaseline, spacing: Spacing.s) {
                ReplayDiagramHeading(title: L("Session relationships"), icon: "point.3.connected.trianglepath.dotted")
                    .accessibilityIdentifier("replay.relationships")
                Spacer(minLength: 0)
                HStack(spacing: Spacing.xs) {
                    ReplayDiagramSelection()
                    Text(L("Step %lld", start + position + 1)).monospacedDigit()
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(FL.ink)
                .fixedSize()
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("replay.relationships.position")
            }
            if graph.edges.isEmpty {
                Text(L("No recorded relationships in these steps."))
                    .font(.caption).foregroundStyle(FL.muted)
            } else {
                diagram(columns: columns, active: active, selectedNodes: selectedNodes)
                relationshipLegend
            }
            if start > 0 || loadedCount < totalCount {
                Text(L("Steps %lld through %lld of %lld", start + 1, start + loadedCount, totalCount))
                    .font(.caption).foregroundStyle(FL.muted)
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
        .replayDiagramBoard()
    }

    private var relationshipLegend: some View {
        let marks = Set(graph.edges.map { $0.id.kind.mark })
        return ReplayDiagramLegend {
            if marks.contains(.direction) {
                ReplayDiagramKey(title: L("Recorded action"), mark: .direction)
            }
            if marks.contains(.association) {
                ReplayDiagramKey(title: L("Requested or named entity"), mark: .association)
            }
            if marks.contains(.lifecycle) {
                ReplayDiagramKey(title: L("Turn lifecycle"), mark: .lifecycle)
            }
        }
    }

    private func diagram(columns: [[Graph.Node]], active: Set<Graph.Relationship>,
                         selectedNodes: Set<Graph.Node>) -> some View {
        let groups = [columns.prefix(2), columns.suffix(2)].enumerated().compactMap { index, columns in
            let visible = columns.filter { !$0.isEmpty }
            return visible.isEmpty ? nil : ColumnGroup(id: index, columns: visible)
        }
        let rows = max(1, columns.map(\.count).max() ?? 0)
        let height = columnTop + CGFloat(rows) * (rowHeight + rowGap) - rowGap + groupInset
        let columnCount = groups.reduce(0) { $0 + $1.columns.count }
        let gutters = CGFloat(columnCount - groups.count) * columnGap
            + CGFloat(groups.count) * 2 * groupInset + CGFloat(groups.count - 1) * groupGap
        let minimumWidth = CGFloat(columnCount) * 104 + gutters
        return GeometryReader { geometry in
            let width = max(minimumWidth, geometry.size.width)
            let cardWidth = min(210, (width - gutters) / CGFloat(columnCount))
            let groupWidths = groups.map { group in
                CGFloat(group.columns.count) * cardWidth + CGFloat(group.columns.count - 1) * columnGap + 2 * groupInset
            }
            let diagramWidth = CGFloat(groups.count) * groupGap - groupGap + groupWidths.reduce(0, +)
            let diagram = relationshipMap(groups: groups, groupWidths: groupWidths, cardWidth: cardWidth,
                                          size: CGSize(width: diagramWidth, height: height),
                                          active: active, selectedNodes: selectedNodes)
            if geometry.size.width < minimumWidth {
                ScrollView(.horizontal) { diagram }
            } else {
                diagram.frame(maxWidth: .infinity)
            }
        }
        .frame(height: height)
    }

    private func relationshipMap(groups: [ColumnGroup], groupWidths: [CGFloat], cardWidth: CGFloat, size: CGSize,
                                 active: Set<Graph.Relationship>, selectedNodes: Set<Graph.Node>) -> some View {
        let origins = groupWidths.indices.map { index in
            groupWidths.prefix(index).reduce(0, +) + CGFloat(index) * groupGap
        }
        let columns = groups.flatMap(\.columns)
        var frames: [Graph.Node: CGRect] = [:]
        for (groupIndex, group) in groups.enumerated() {
            for (columnIndex, column) in group.columns.enumerated() {
                let left = origins[groupIndex] + groupInset + CGFloat(columnIndex) * (cardWidth + columnGap)
                for (row, node) in column.enumerated() {
                    let top = columnTop + CGFloat(row) * (rowHeight + rowGap)
                    frames[node] = CGRect(x: left, y: top, width: cardWidth, height: rowHeight)
                }
            }
        }
        let nodeFrames = frames
        let visibleColumns = Set(columns.compactMap { $0.first?.column })
        return ZStack(alignment: .topLeading) {
            ForEach(groups.indices, id: \.self) { index in
                let title = groups[index].title
                Text(title)
                    .font(.caption.weight(.semibold)).foregroundStyle(FL.muted)
                    .lineLimit(1)
                    .padding(.horizontal, groupInset)
                    .padding(.top, Spacing.s)
                    .frame(width: groupWidths[index], height: size.height, alignment: .topLeading)
                    .replayDiagramGroup()
                    .position(x: origins[index] + groupWidths[index] / 2, y: size.height / 2)
                    .accessibilityAddTraits(.isHeader)
                    .help(title)
            }
            Canvas { context, _ in
                // Draw the selected step last so a dimmed relationship cannot cover it.
                for isActive in [false, true] {
                    for edge in graph.edges where active.contains(edge.id) == isActive {
                        guard let from = nodeFrames[edge.id.from], let to = nodeFrames[edge.id.to] else { continue }
                        let bypassesTools = edge.id.from.column == 1 && edge.id.to.column == 3
                            && visibleColumns.contains(2)
                        draw(edge.id, from: from, to: to, active: isActive, bypassesTools: bypassesTools, in: context)
                    }
                }
            }
            .accessibilityHidden(true)
            .allowsHitTesting(false)
            ForEach(columns.flatMap { $0 }, id: \.self) { node in
                if let frame = nodeFrames[node] {
                    nodeButton(node, active: selectedNodes.contains(node))
                        .frame(width: frame.width, height: frame.height)
                        .position(x: frame.midX, y: frame.midY)
                }
            }
        }
        .frame(width: size.width, height: size.height)
    }

    private func draw(_ edge: Graph.Relationship, from: CGRect, to: CGRect, active: Bool,
                      bypassesTools: Bool, in context: GraphicsContext) {
        let mark = edge.kind.mark
        let color = active ? FL.accent : FL.muted.opacity(0.76)
        let style = StrokeStyle(lineWidth: active ? 2 : 1.25, lineCap: .round, lineJoin: .round,
                                dash: mark == .association ? [3, 3] : [])
        if mark == .lifecycle {
            let loop = ReplayDiagramMark.arch(from: CGPoint(x: from.midX - 12, y: from.minY),
                                              to: CGPoint(x: from.midX + 12, y: from.minY), top: from.minY - 16)
            context.stroke(loop, with: .color(color), style: style)
            return
        }
        let forward = to.midX > from.midX
        let direction: CGFloat = forward ? 1 : -1
        let yOffset: CGFloat = mark == .direction ? -direction * 6 : 0
        let start = CGPoint(x: forward ? from.maxX : from.minX, y: from.midY + yOffset)
        let end = CGPoint(x: forward ? to.minX : to.maxX, y: to.midY + yOffset)
        var path = Path()
        path.move(to: start)
        if bypassesTools {
            // An association recorded directly on the agent must not run through a tool card.
            let lane = columnTop - 8
            let left = start.x + 10
            let right = end.x - 10
            path.addQuadCurve(to: CGPoint(x: left, y: start.y - 8), control: CGPoint(x: left, y: start.y))
            path.addLine(to: CGPoint(x: left, y: lane + 5))
            path.addQuadCurve(to: CGPoint(x: left + 5, y: lane), control: CGPoint(x: left, y: lane))
            path.addLine(to: CGPoint(x: right - 5, y: lane))
            path.addQuadCurve(to: CGPoint(x: right, y: lane + 5), control: CGPoint(x: right, y: lane))
            path.addLine(to: CGPoint(x: right, y: end.y - 8))
            path.addQuadCurve(to: end, control: CGPoint(x: right, y: end.y))
        } else {
            let midX = (start.x + end.x) / 2
            path.addCurve(to: end, control1: CGPoint(x: midX, y: start.y), control2: CGPoint(x: midX, y: end.y))
            if mark == .direction { ReplayDiagramMark.addArrowhead(to: &path, at: end, direction: direction) }
        }
        context.stroke(path, with: .color(color), style: style)
    }

    private func nodeButton(_ node: Graph.Node, active: Bool) -> some View {
        let title = node.title(agentName: agentName)
        let longTitle = node.longTitle(agentName: agentName)
        return Button {
            if let step = graph.nextStep(for: node, after: position) { select(step) }
        } label: {
            HStack(spacing: Spacing.xs) {
                ReplayDiagramIcon(name: node.icon, highlighted: active, size: compact ? 19 : 23)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.caption.weight(.semibold)).foregroundStyle(FL.ink)
                        .padding(.trailing, active ? Spacing.m : 0)
                    if let role = node.role {
                        Text(role).font(.caption2).foregroundStyle(FL.muted)
                    }
                }
                .lineLimit(1)
                .truncationMode(.middle)
            }
            .padding(.horizontal, Spacing.xs)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .overlay(alignment: .topTrailing) {
                if active {
                    ReplayDiagramSelection()
                        .padding(.horizontal, Spacing.xs)
                        .padding(.top, Spacing.xs)
                }
            }
            .replayDiagramCard(selected: active)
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
                    let mark = edge.id.kind.mark
                    let title = edge.id.from == edge.id.to ? from
                        : (mark == .association ? L("%@: %@", from, to) : L("%@  →  %@", from, to))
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
    var mark: ReplayDiagramMark {
        switch self {
        case .namedServer, .requestedApplication, .requestedDomain: .association
        case .lifecycle: .lifecycle
        default: .direction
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

// The two Replay diagrams share chrome and a visual vocabulary, not a data model.
struct ReplayDiagramHeading: View {
    let title: String
    let icon: String

    var body: some View {
        HStack(spacing: Spacing.s) {
            ReplayDiagramIcon(name: icon, highlighted: true)
            Text(title).font(.headline).foregroundStyle(FL.ink)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

struct ReplayDiagramIcon: View {
    let name: String
    let highlighted: Bool
    var size: CGFloat = 23

    var body: some View {
        Image(systemName: name)
            .font(.caption.weight(.semibold))
            .foregroundStyle(highlighted ? FL.accent : FL.muted)
            .frame(width: size, height: size)
            .background((highlighted ? FL.accent.opacity(0.15) : FL.surface2),
                        in: RoundedRectangle(cornerRadius: Radius.chip - 2))
            .accessibilityHidden(true)
    }
}

struct ReplayDiagramSelection: View {
    var body: some View {
        Image(systemName: "record.circle.fill").font(.caption2.weight(.semibold))
            .foregroundStyle(FL.accent)
            .accessibilityHidden(true)
    }
}

struct ReplayDiagramLegend<Content: View>: View {
    @ViewBuilder var content: () -> Content

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Spacing.m, content: content).fixedSize(horizontal: true, vertical: false)
            VStack(alignment: .leading, spacing: Spacing.xs, content: content)
        }
    }
}

struct ReplayDiagramKey: View {
    let title: String
    let mark: ReplayDiagramMark

    var body: some View {
        HStack(spacing: Spacing.xs) {
            mark.symbol.accessibilityHidden(true)
            Text(title)
        }
        .font(.caption).foregroundStyle(FL.muted)
    }
}

enum ReplayDiagramMark: Hashable {
    case direction, association, lifecycle, pair, branch

    var symbol: some View {
        Canvas { context, size in
            let left: CGFloat = 1.5
            let right = size.width - left
            let center = size.height / 2
            var path = Path()
            var dash: [CGFloat] = []
            switch self {
            case .direction, .association:
                let end = CGPoint(x: right, y: center)
                path.move(to: CGPoint(x: left, y: center))
                path.addLine(to: end)
                if self == .direction { Self.addArrowhead(to: &path, at: end, direction: 1) }
                else { dash = [3, 3] }
            case .lifecycle, .pair:
                let base = self == .lifecycle ? center + 3 : center + 4
                let inset: CGFloat = self == .lifecycle ? 4 : 0
                path = Self.arch(from: CGPoint(x: left + inset, y: base),
                                 to: CGPoint(x: right - inset, y: base), top: 1)
            case .branch:
                // The two capped rails deliberately do not touch.
                for x in [left + 3, right - 3] {
                    path.move(to: CGPoint(x: x, y: center - 4))
                    path.addLine(to: CGPoint(x: x, y: center + 4))
                }
                path.move(to: CGPoint(x: left, y: center))
                path.addLine(to: CGPoint(x: left + 3, y: center))
                path.move(to: CGPoint(x: right - 3, y: center))
                path.addLine(to: CGPoint(x: right, y: center))
            }
            context.stroke(path, with: .color(FL.muted),
                           style: StrokeStyle(lineWidth: 1.25, lineCap: .round, lineJoin: .round, dash: dash))
        }
        .frame(width: 18, height: 13)
        .allowsHitTesting(false)
    }

    static func addArrowhead(to path: inout Path, at end: CGPoint, direction: CGFloat) {
        path.move(to: CGPoint(x: end.x - direction * 5, y: end.y - 3))
        path.addLine(to: end)
        path.addLine(to: CGPoint(x: end.x - direction * 5, y: end.y + 3))
    }

    static func arch(from start: CGPoint, to end: CGPoint, top: CGFloat) -> Path {
        var path = Path()
        path.move(to: start)
        path.addCurve(to: end, control1: CGPoint(x: start.x, y: top), control2: CGPoint(x: end.x, y: top))
        return path
    }
}

extension View {
    func replayDiagramBoard() -> some View {
        self.frame(maxWidth: .infinity, alignment: .leading)
            .padding(Spacing.m)
            .replayDiagramSurface(FL.surfaceDeep, outline: FL.line, radius: Radius.panel)
    }

    func replayDiagramGroup() -> some View {
        self.replayDiagramSurface(FL.ground, outline: FL.line, radius: Radius.card)
    }

    func replayDiagramCard(selected: Bool = false) -> some View {
        self.background {
            if selected { FL.accent.opacity(0.12).clipShape(RoundedRectangle(cornerRadius: Radius.chip)) }
        }
        .replayDiagramSurface(FL.surface, outline: selected ? FL.accent : FL.line,
                              radius: Radius.chip, lineWidth: selected ? 2 : 1)
        .contentShape(RoundedRectangle(cornerRadius: Radius.chip))
    }

    private func replayDiagramSurface(_ fill: Color, outline: Color, radius: CGFloat, lineWidth: CGFloat = 1) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius)
        return self.background(fill, in: shape)
            .overlay { shape.strokeBorder(outline, lineWidth: lineWidth).allowsHitTesting(false) }
    }
}
