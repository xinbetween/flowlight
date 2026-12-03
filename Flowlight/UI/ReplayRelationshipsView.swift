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
    let stepTitle: String
    let select: (Int) -> Void
    let compact: Bool
    let viewportWidth: CGFloat
    @State private var showsRecordedRelationships = false

    private var visiblePerColumn: Int { compact ? 3 : 4 }
    private var rowHeight: CGFloat { compact ? 36 : 42 }
    private let rowGap = Spacing.s
    private let groupGap = Spacing.l
    private let groupInset = Spacing.s
    private let columnTop: CGFloat = 46
    private let minimumCardWidth: CGFloat = 104
    private let maximumCardWidth: CGFloat = 210
    private let recordsWidth: CGFloat = 320
    private let scrollbarAllowance: CGFloat = 18

    private var showsRecordsBesideMap: Bool {
        // Reserve four readable columns even when this step's map shows fewer. Playback should not flip the layout.
        let mapWidth = columnRow(count: 4, cardWidth: 124).width
        return viewportWidth >= mapWidth + recordsWidth + Spacing.l + 2 * Spacing.m + scrollbarAllowance
    }

    private struct Column {
        let index: Int
        let nodes: [Graph.Node]

        var title: String {
            switch index {
            case 0: L("User")
            case 1: L("Agent")
            case 2: L("Tools")
            default: L("Requested or named entity")
            }
        }

        var role: ReplayDiagramRole? {
            let roles = Set(nodes.map(\.diagramRole))
            return roles.count == 1 ? roles.first : nil
        }
    }

    var body: some View {
        let selected = graph.relationships(at: position)
        let active = Set(selected)
        let selectedNodes = Set(selected.flatMap { [$0.from, $0.to] })
        let columns = graph.visibleNodes(active: selectedNodes, perColumn: visiblePerColumn)
            .enumerated().compactMap { index, nodes in
                nodes.isEmpty ? nil : Column(index: index, nodes: nodes)
            }
        let roles = Set(columns.flatMap(\.nodes).map(\.diagramRole))
        VStack(alignment: .leading, spacing: Spacing.s) {
            boardHeader
            if let branchTransition {
                Label(branchTransition.displayTitle, systemImage: branchTransition.icon)
                    .font(.caption).foregroundStyle(FL.muted)
            }
            if graph.edges.isEmpty {
                Text(L("No recorded relationships in these steps."))
                    .font(.caption).foregroundStyle(FL.muted)
            } else if showsRecordsBesideMap {
                HStack(alignment: .top, spacing: Spacing.l) {
                    mapAndLegends(columns: columns, roles: roles, active: active, selectedNodes: selectedNodes)
                        .frame(maxWidth: .infinity, alignment: .center)
                    VStack(alignment: .leading, spacing: Spacing.s) {
                        Text(L("Recorded relationships"))
                            .font(.subheadline.weight(.semibold))
                            .accessibilityAddTraits(.isHeader)
                        recordContents(active: active)
                    }
                    .padding(.leading, Spacing.m)
                    .frame(width: recordsWidth, alignment: .leading)
                    .overlay(alignment: .leading) {
                        Rectangle().fill(FL.line).frame(width: 1).accessibilityHidden(true)
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("replay.relationships.records")
                }
            } else {
                mapAndLegends(columns: columns, roles: roles, active: active, selectedNodes: selectedNodes)
                VStack(alignment: .leading, spacing: 0) {
                    DisclosureGroup(L("Recorded relationships"), isExpanded: $showsRecordedRelationships) {
                        if showsRecordedRelationships { recordContents(active: active) }
                    }
                    .font(.caption)
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("replay.relationships.records")
            }
        }
        .replayDiagramBoard()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("replay.relationships.board")
    }

    private var boardHeader: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: Spacing.m) {
                boardHeading.fixedSize()
                Spacer(minLength: 0)
                stepStatus.fixedSize()
            }
            VStack(alignment: .leading, spacing: Spacing.xs) {
                boardHeading
                stepStatus
            }
        }
    }

    private var boardHeading: some View {
        ReplayDiagramHeading(title: L("Session relationships"), icon: "point.3.connected.trianglepath.dotted")
            .accessibilityIdentifier("replay.relationships")
    }

    private var stepStatus: some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.s) {
            HStack(spacing: Spacing.xs) {
                ReplayDiagramSelection()
                Text(L("Step %lld", start + position + 1))
            }
            .fontWeight(.semibold)
            .foregroundStyle(FL.ink)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("replay.relationships.position")
            if start > 0 || loadedCount < totalCount {
                Text(L("Steps %lld through %lld of %lld", start + 1, start + loadedCount, totalCount))
                    .foregroundStyle(FL.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(.caption.monospacedDigit())
    }

    private func mapAndLegends(columns: [Column], roles: Set<ReplayDiagramRole>, active: Set<Graph.Relationship>,
                               selectedNodes: Set<Graph.Node>) -> some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            diagram(columns: columns, active: active, selectedNodes: selectedNodes)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("replay.relationships.map")
            ReplayDiagramRoleLegend(roles: roles)
            relationshipLegend
        }
        .frame(maxWidth: columnRow(count: columns.count, cardWidth: maximumCardWidth).width, alignment: .leading)
    }

    private func recordContents(active: Set<Graph.Relationship>) -> some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            VStack(alignment: .leading, spacing: 2) {
                Text(L("Current step")).font(.caption.weight(.semibold)).foregroundStyle(FL.muted)
                Text(stepTitle).font(.callout.weight(.medium)).lineLimit(2)
                if active.isEmpty {
                    Text(L("No recorded relationships for this step."))
                        .font(.caption).foregroundStyle(FL.muted)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("replay.relationships.current-step")
            relationshipList(active: active)
        }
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

    private func columnRow(count: Int, cardWidth: CGFloat) -> ReplayDiagramRow {
        ReplayDiagramRow(count: count, itemWidth: cardWidth + 2 * groupInset, spacing: groupGap)
    }

    private func diagram(columns: [Column], active: Set<Graph.Relationship>,
                         selectedNodes: Set<Graph.Node>) -> some View {
        let rows = max(1, columns.map { $0.nodes.count }.max() ?? 0)
        let height = columnTop + CGFloat(rows) * (rowHeight + rowGap) - rowGap + groupInset
        let minimumWidth = columnRow(count: columns.count, cardWidth: minimumCardWidth).width
        let gutters = columnRow(count: columns.count, cardWidth: 0).width
        return GeometryReader { geometry in
            let width = max(minimumWidth, geometry.size.width)
            let cardWidth = min(maximumCardWidth, (width - gutters) / CGFloat(max(1, columns.count)))
            let row = columnRow(count: columns.count, cardWidth: cardWidth)
            let diagram = relationshipMap(columns: columns, row: row, height: height,
                                          active: active, selectedNodes: selectedNodes)
            if geometry.size.width < minimumWidth {
                ScrollView(.horizontal) { diagram }
            } else {
                diagram.frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(height: height)
    }

    private func relationshipMap(columns: [Column], row: ReplayDiagramRow, height: CGFloat,
                                 active: Set<Graph.Relationship>, selectedNodes: Set<Graph.Node>) -> some View {
        var frames: [Graph.Node: CGRect] = [:]
        for (index, column) in columns.enumerated() {
            let group = row.frame(at: index, height: height).insetBy(dx: groupInset, dy: 0)
            for (nodeIndex, node) in column.nodes.enumerated() {
                let top = columnTop + CGFloat(nodeIndex) * (rowHeight + rowGap)
                frames[node] = CGRect(x: group.minX, y: top, width: group.width, height: rowHeight)
            }
        }
        let nodeFrames = frames
        let hasToolColumn = columns.contains { $0.index == 2 }
        return ZStack(alignment: .topLeading) {
            ForEach(columns.indices, id: \.self) { index in
                let column = columns[index]
                let frame = row.frame(at: index, height: height)
                Text(column.title)
                    .font(.caption.weight(.semibold)).foregroundStyle(FL.muted)
                    .lineLimit(1)
                    .padding(.horizontal, groupInset)
                    .padding(.top, Spacing.s)
                    .frame(width: frame.width, height: frame.height, alignment: .topLeading)
                    .replayDiagramGroup(role: column.role)
                    .position(x: frame.midX, y: frame.midY)
                    .accessibilityAddTraits(.isHeader)
                    .help(column.title)
            }
            Canvas { context, _ in
                // Draw the selected step last so a dimmed relationship cannot cover it.
                for isActive in [false, true] {
                    for edge in graph.edges where active.contains(edge.id) == isActive {
                        guard let from = nodeFrames[edge.id.from], let to = nodeFrames[edge.id.to] else { continue }
                        let bypassesTools = edge.id.from.column == 1 && edge.id.to.column == 3 && hasToolColumn
                        draw(edge.id, from: from, to: to, active: isActive, bypassesTools: bypassesTools, in: context)
                    }
                }
            }
            .accessibilityHidden(true)
            .allowsHitTesting(false)
            ForEach(columns.flatMap(\.nodes), id: \.self) { node in
                if let frame = nodeFrames[node] {
                    nodeButton(node, active: selectedNodes.contains(node))
                        .frame(width: frame.width, height: frame.height)
                        .position(x: frame.midX, y: frame.midY)
                }
            }
        }
        .frame(width: row.width, height: height)
    }

    private func draw(_ edge: Graph.Relationship, from: CGRect, to: CGRect, active: Bool,
                      bypassesTools: Bool, in context: GraphicsContext) {
        let mark = edge.kind.mark
        let color = active ? FL.ink : mark.color
        let style = mark.strokeStyle(emphasized: active)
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
                ReplayDiagramIcon(name: node.icon, role: node.diagramRole, size: compact ? 19 : 23)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.caption.weight(.semibold)).foregroundStyle(FL.ink)
                        .padding(.trailing, active ? Spacing.m : 0)
                    if let subtitle = node.laneSubtitle {
                        Text(subtitle).font(.caption2).foregroundStyle(FL.muted)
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
            .diagramRoleCard(node.diagramRole.color, selected: active)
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
                        HStack(alignment: .top, spacing: Spacing.s) {
                            Image(systemName: isActive ? "record.circle.fill" : edge.id.kind.icon)
                                .font(.caption)
                                .foregroundStyle(isActive ? FL.ink : mark.color)
                                .frame(width: 16)
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(title)
                                    .font(.caption.weight(.semibold))
                                    .lineLimit(2)
                                    .truncationMode(.middle)
                                Text(edge.id.kind.title).font(.caption2).foregroundStyle(FL.muted)
                                HStack(spacing: Spacing.s) {
                                    Text(edge.steps.count == 1 ? L("1 step") : L("%lld steps", edge.steps.count))
                                        .foregroundStyle(FL.muted)
                                    Label(L("Step %lld", start + next + 1), systemImage: "arrow.down.right")
                                }
                                .font(.caption.monospacedDigit())
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(.horizontal, Spacing.s)
                        .padding(.vertical, 4)
                        .background(isActive ? FL.surface : .clear,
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

    var laneSubtitle: String? {
        if case .entity(let entity, nil) = self, entity.kind == .tool { return nil }
        return role
    }

    func longTitle(agentName: String) -> String {
        let title = title(agentName: agentName)
        return role.map { L("%@: %@", $0, title) } ?? title
    }

    var diagramRole: ReplayDiagramRole {
        switch self {
        case .user: .user
        case .agent: .agent
        case .entity(let entity, _): entity.kind.replayDiagramRole
        case .unnamedTool: .tool
        }
    }

    var icon: String {
        if case .entity(let entity, _) = self { return entity.kind.icon }
        return diagramRole.icon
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

struct ReplayDiagramRow {
    let count: Int
    let itemWidth: CGFloat
    let spacing: CGFloat

    var width: CGFloat { CGFloat(count) * itemWidth + CGFloat(max(0, count - 1)) * spacing }

    func frame(at index: Int, height: CGFloat) -> CGRect {
        CGRect(x: CGFloat(index) * (itemWidth + spacing), y: 0, width: itemWidth, height: height)
    }
}

enum ReplayDiagramRole: CaseIterable, Hashable {
    case user, agent, tool, requested, named

    var title: String {
        switch self {
        case .user: L("User")
        case .agent: L("Agent")
        case .tool: L("Tool")
        case .requested: L("Requested entity")
        case .named: L("MCP server")
        }
    }

    var icon: String {
        switch self {
        case .user: "person.crop.circle"
        case .agent: "cpu"
        case .tool: "wrench.and.screwdriver"
        case .requested: "globe"
        case .named: "puzzlepiece.extension"
        }
    }

    var color: Color {
        switch self {
        case .user: FL.replayUser
        case .agent: FL.replayAgent
        case .tool: FL.replayTool
        case .requested: FL.replayRequested
        case .named: FL.replayNamed
        }
    }
}

struct ReplayDiagramRoleLegend: View {
    let roles: Set<ReplayDiagramRole>

    var body: some View {
        if roles.count > 1 {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: Spacing.m) { items }.fixedSize(horizontal: true, vertical: false)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 110), spacing: Spacing.s, alignment: .leading)],
                          alignment: .leading, spacing: Spacing.xs) { items }
            }
        }
    }

    private var items: some View {
        ForEach(ReplayDiagramRole.allCases.filter { roles.contains($0) }, id: \.self) { role in
            HStack(spacing: Spacing.xs) {
                ReplayDiagramIcon(name: role.icon, role: role, size: 18)
                Text(role.title).font(.caption).foregroundStyle(FL.muted)
            }
            .accessibilityElement(children: .combine)
        }
    }
}

struct ReplayDiagramHeading: View {
    let title: String
    let icon: String

    var body: some View {
        HStack(spacing: Spacing.s) {
            ReplayDiagramIcon(name: icon)
                .background(FL.surface2, in: RoundedRectangle(cornerRadius: Radius.chip - 2))
            Text(title).font(.headline).foregroundStyle(FL.ink)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

struct ReplayDiagramIcon: View {
    let name: String
    var role: ReplayDiagramRole? = nil
    var size: CGFloat = 23

    var body: some View {
        Image(systemName: name)
            .font(.caption.weight(.semibold))
            .foregroundStyle(role?.color ?? FL.muted)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

struct ReplayDiagramSelection: View {
    var body: some View {
        Image(systemName: "record.circle.fill").font(.caption2.weight(.semibold))
            .foregroundStyle(FL.ink)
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

    var color: Color { self == .pair ? FL.replayTool : FL.muted }

    func strokeStyle(emphasized: Bool = false) -> StrokeStyle {
        StrokeStyle(lineWidth: emphasized ? 2 : 1.5, lineCap: .round, lineJoin: .round,
                    dash: self == .association ? [3, 3] : [])
    }

    var symbol: some View {
        Canvas { context, size in
            let left: CGFloat = 1.5
            let right = size.width - left
            let center = size.height / 2
            var path = Path()
            switch self {
            case .direction, .association:
                let end = CGPoint(x: right, y: center)
                path.move(to: CGPoint(x: left, y: center))
                path.addLine(to: end)
                if self == .direction { Self.addArrowhead(to: &path, at: end, direction: 1) }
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
            context.stroke(path, with: .color(color), style: strokeStyle())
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

    func replayDiagramGroup(role: ReplayDiagramRole? = nil) -> some View {
        self.replayDiagramSurface(FL.ground, outline: role?.color.opacity(0.35) ?? FL.line, radius: Radius.card)
    }

    func diagramRoleCard(_ color: Color?, selected: Bool = false, hovered: Bool = false) -> some View {
        let shape = RoundedRectangle(cornerRadius: Radius.chip)
        return self.background {
            if let color { shape.fill(color.opacity(FL.replayCardTintOpacity)) }
        }
        .replayDiagramSurface(FL.surface, outline: selected ? FL.ink : (color ?? FL.muted),
                              radius: Radius.chip, lineWidth: selected || hovered ? 2 : 1)
        .contentShape(shape)
    }

    private func replayDiagramSurface(_ fill: Color, outline: Color, radius: CGFloat, lineWidth: CGFloat = 1) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius)
        return self.background(fill, in: shape)
            .overlay { shape.strokeBorder(outline, lineWidth: lineWidth).allowsHitTesting(false) }
    }
}
