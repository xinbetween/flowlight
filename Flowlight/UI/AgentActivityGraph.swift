import SwiftUI

@Observable final class AgentActivityPresentation {
    enum Mode: Hashable { case map, list }

    struct Snapshot: Sendable {
        var graph: TrafficGraphBuild
        var sampled: Bool
    }

    var agentName = ""
    var windowTitle = ""
    var snapshot: Snapshot?
    var failed = false
    var mode = Mode.map
    var selectedNode: TrafficGraphNodeID?
    var selectedEdge: TrafficGraphEdgeID?
    var visibleCount = TrafficGraphListPager.pageSize

    func update(_ snapshot: Snapshot) {
        self.snapshot = snapshot
        if let selectedNode, !snapshot.graph.map.nodes.contains(where: { $0.id == selectedNode }) {
            self.selectedNode = nil
        }
        if let selectedEdge, !snapshot.graph.map.edges.contains(where: { $0.id == selectedEdge }) {
            self.selectedEdge = nil
        }
    }
}

extension EnvironmentValues {
    @Entry var expandedAgentActivity: Binding<AgentActivityPresentation?>?
}

struct AgentActivityGraph: View {
    var agentName: String
    var identities: [String]
    var window: AgentWindow
    var focus: FocusScope
    var gateways: [AgentGatewayConfig]

    @EnvironmentObject private var monitor: TrafficMonitor
    @Environment(\.expandedAgentActivity) private var expandedActivity
    @State private var presentation = AgentActivityPresentation()

    private struct Scope: Equatable, Sendable {
        var identities: [String]
        var window: AgentWindow
        var focus: FocusScope
        var gateways: [AgentGatewayConfig]
    }

    private var scope: Scope { Scope(identities: identities, window: window, focus: focus, gateways: gateways) }

    var body: some View {
        Panel(presentation: presentation, empty: identities.isEmpty,
              isVisible: expandedActivity?.wrappedValue !== presentation) {
            if let expandedActivity {
                Button {
                    expandedActivity.wrappedValue = presentation
                } label: {
                    Label(L("Expand Activity flow"), systemImage: "arrow.up.left.and.arrow.down.right")
                        .labelStyle(.iconOnly)
                }
                .help(L("Expand Activity flow"))
                .accessibilityIdentifier("agents.activity-expand")
                .disabled(presentation.snapshot?.graph.complete.nodes.isEmpty != false)
            }
        }
        .accessibilityIdentifier("agents.activity-flow")
        .task(id: scope) { await refreshGraph(scope) }
        .onChange(of: agentName, initial: true) { _, name in presentation.agentName = name }
        .onDisappear {
            if expandedActivity?.wrappedValue === presentation { expandedActivity?.wrappedValue = nil }
        }
    }

    struct Panel<Actions: View>: View {
        @Bindable var presentation: AgentActivityPresentation
        var empty = false
        var isVisible = true
        @ViewBuilder var actions: () -> Actions
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        var body: some View {
            VStack(alignment: .leading, spacing: Spacing.s) {
                HStack {
                    Text(L("Activity flow")).font(.headline).accessibilityAddTraits(.isHeader)
                    Spacer()
                    Picker(L("Presentation"), selection: $presentation.mode) {
                        Text(L("Map")).tag(AgentActivityPresentation.Mode.map)
                        Text(L("List")).tag(AgentActivityPresentation.Mode.list)
                    }
                    .labelsHidden().compactSegmentedPicker()
                    .accessibilityIdentifier("agents.activity-presentation")
                    .disabled(presentation.snapshot?.graph.complete.nodes.isEmpty != false)
                    actions()
                }
                Text(L("Observed connections, process relationships, configuration and policy activity for %@. Session attribution is shown separately.", presentation.windowTitle))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if isVisible {
                    activity
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }

        @ViewBuilder private var activity: some View {
            if let snapshot = presentation.snapshot, !snapshot.graph.complete.nodes.isEmpty {
                if presentation.mode == .map {
                    TrafficGraphCanvas(snapshot: snapshot.graph.map, selectedNode: $presentation.selectedNode,
                                       selectedEdge: $presentation.selectedEdge, reduceMotion: reduceMotion || Motion.isStaticFixture) { _ in
                        presentation.mode = .list
                        presentation.selectedEdge = nil
                        presentation.selectedNode = nil
                    }
                    .background(FL.surfaceDeep)
                    .clipShape(RoundedRectangle(cornerRadius: Radius.panel))
                    .accessibilityIdentifier("agents.activity-map")
                    selectionDescription(snapshot.graph.map)
                } else {
                    ScrollView {
                        ActivityRelationshipList(snapshot: snapshot.graph.complete, visibleCount: $presentation.visibleCount)
                    }
                }
                if snapshot.sampled {
                    Label(L("Showing a bounded sample of activity. Some relationships are omitted."),
                          systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(FL.warning)
                }
            } else if empty || presentation.snapshot != nil {
                Label(L("No activity in this window."), systemImage: "point.topleft.down.to.point.bottomright.curvepath")
                    .font(.callout).foregroundStyle(.secondary)
                    .padding(.vertical, Spacing.m)
            } else if presentation.failed {
                Label(L("Could not load agent activity."), systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                ProgressView(L("Loading agent activity…")).controlSize(.small)
            }
        }

        @ViewBuilder private func selectionDescription(_ graph: TrafficGraphSnapshot) -> some View {
            if let selectedEdge = presentation.selectedEdge, let edge = graph.edges.first(where: { $0.id == selectedEdge }) {
                ActivityRelationshipRow(edge: edge, titles: AgentActivityGraph.titles(graph))
            } else if let selectedNode = presentation.selectedNode, let node = graph.nodes.first(where: { $0.id == selectedNode }) {
                LabeledContent(node.title, value: node.detail)
                    .font(.caption)
            } else {
                Text(L("Select a node or connection"))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private static func titles(_ graph: TrafficGraphSnapshot) -> [TrafficGraphNodeID: String] {
        Dictionary(graph.nodes.map { ($0.id, $0.title) }, uniquingKeysWith: { first, _ in first })
    }

    @MainActor private func refreshGraph(_ request: Scope) async {
        presentation.windowTitle = request.window.title
        presentation.snapshot = nil
        presentation.failed = false
        presentation.selectedEdge = nil
        presentation.selectedNode = nil
        presentation.visibleCount = TrafficGraphListPager.pageSize
        guard !request.identities.isEmpty else { return }
        repeat {
            let to = Date()
            let from = to.addingTimeInterval(-request.window.interval)
            let cancellation = TrafficReadCancellation()
            do {
                let limit = 240
                let attemptsLimit = 40
                let (rows, blocked) = try await withTaskCancellationHandler {
                    try await monitor.read { database in
                        try database.readSnapshot(cancellation: cancellation) {
                            let filter = TrafficFilter(bundleIDs: request.identities, includeAttributedChildren: true,
                                                       focus: request.focus)
                            return try (
                                database.aiVisualizationRows(request.window.granularity, from: from, to: to,
                                                             filter: filter, limit: limit + 1),
                                database.blockedAttempts(from: from, to: to, agentIdentities: request.identities,
                                                         limitPerSource: attemptsLimit + 1)
                            )
                        }
                    }
                } onCancel: {
                    cancellation.cancel()
                }
                guard !Task.isCancelled else { return }
                let demo = DemoData.isEnabled
                let worker = Task.detached(priority: .utility) {
                    let resolved = request.gateways.map { config in
                        ResolvedAgentGateway(config: config, identity: demo
                                             ? DemoData.gatewayIdentity(config.endpoint)
                                             : LocalGatewayResolver.resolve(config.endpoint))
                    }
                    let partition = LocalGatewaySupportLegReconciler.partition(Array(rows.prefix(limit)), gateways: resolved)
                    let attempts = VisualizeEvidenceScope.blockedAttempts(blocked, query: "", focus: request.focus)
                    let graph = AITrafficGraphBuilder.buildForPresentation(
                        rows: partition.observed, lineageRows: partition.support,
                        blockedAttempts: Array(attempts.prefix(attemptsLimit)), gateways: request.gateways,
                        resolveGateway: { endpoint in resolved.first { $0.config.endpoint == endpoint }?.identity },
                        includeConfiguredOnlyAgents: request.focus.isEmpty
                    )
                    return AgentActivityPresentation.Snapshot(graph: graph, sampled: rows.count > limit || blocked.count > attemptsLimit)
                }
                let next = await withTaskCancellationHandler {
                    await worker.value
                } onCancel: {
                    worker.cancel()
                }
                guard !Task.isCancelled else { return }
                presentation.update(next)
                presentation.failed = false
            } catch {
                guard !Task.isCancelled else { return }
                presentation.snapshot = nil
                presentation.failed = true
            }
            try? await Task.sleep(for: .seconds(30))
        } while !Task.isCancelled
    }

    private struct ActivityRelationshipList: View {
        var snapshot: TrafficGraphSnapshot
        @Binding var visibleCount: Int

        var body: some View {
            let page = TrafficGraphListPager.page(in: snapshot, visibleCount: visibleCount)
            let titles = AgentActivityGraph.titles(snapshot)
            VStack(alignment: .leading, spacing: Spacing.s) {
                ForEach(page.edges) { ActivityRelationshipRow(edge: $0, titles: titles) }
                ForEach(page.roleItems) { item in
                    LabeledContent(item.node.title, value: item.evidence.detail)
                        .font(.caption)
                }
                if page.hasMore {
                    Button(L("Show more")) {
                        visibleCount = TrafficGraphListPager.nextVisibleCount(current: visibleCount, total: page.totalCount)
                    }.buttonStyle(.link)
                }
            }
        }
    }

    private struct ActivityRelationshipRow: View {
        var edge: TrafficGraphEdge
        var titles: [TrafficGraphNodeID: String]

        var label: String {
            switch edge.relationship {
            case .observed: L("Observed")
            case .runs: L("Runs")
            case .launched: L("Started")
            case .configuredGateway: L("Configured gateway")
            case .routedThrough: L("Observed route")
            case .blocked: L("Blocked")
            case .invoked: L("Invoked")
            }
        }

        var body: some View {
            HStack {
                Text(titles[edge.source] ?? "—").lineLimit(1)
                Image(systemName: "arrow.right").foregroundStyle(.secondary)
                Text(titles[edge.target] ?? "—").lineLimit(1)
                Spacer()
                Text(label).foregroundStyle(.secondary)
                if let enforcement = edge.enforcement {
                    Text(enforcement.count.formatted()).monospacedDigit()
                } else if edge.isTrafficRibbon {
                    Text(ByteFormat.string(edge.displayedCounters.total)).monospacedDigit()
                }
            }
            .font(.caption)
            .accessibilityElement(children: .combine)
        }
    }
}
