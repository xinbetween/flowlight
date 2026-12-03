import os
import SwiftUI

struct AgentPolicyDeepLinkState: Equatable {
    var request: AgentPolicyRequest?

    func section(for agentID: String) -> AgentPolicySection? {
        section(for: [agentID])
    }

    func section(for identities: [String]) -> AgentPolicySection? {
        guard let request,
              identities.contains(where: { AgentCatalog.sameAgentIdentity($0, request.agentID) }) else {
            return nil
        }
        return request.section
    }

    func guardrailID(for identities: [String]) -> UUID? {
        guard let request, request.section == .guardrails,
              identities.contains(where: { AgentCatalog.sameAgentIdentity($0, request.agentID) }) else {
            return nil
        }
        return request.guardrailID
    }

    mutating func consume() {
        request = nil
    }
}

enum AgentWindow: String, CaseIterable, Identifiable, Sendable {
    case hour, day, week
    var id: String { rawValue }
    var title: String {
        switch self {
        case .hour: return L("Last hour")
        case .day: return L("24 hours")
        case .week: return L("7 days")
        }
    }
    var interval: TimeInterval { self == .hour ? 3600 : self == .day ? 86400 : 7 * 86400 }
    var granularity: Granularity { self == .week ? .hour : .minute }
}

private extension ContinuousClock.Instant {
    func milliseconds(to end: Self) -> Double {
        let components = duration(to: end).components
        return Double(components.seconds) * 1_000 + Double(components.attoseconds) / 1e15
    }
}

/// The scroll view can grow past the viewport when the summary wraps or the window is short.
/// Otherwise the Activity flow receives the viewport space left after the summary and recent sessions.
private struct AgentOverviewLayout: Layout {
    let viewportHeight: CGFloat
    private let minimumActivityHeight: CGFloat = 242

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.replacingUnspecifiedDimensions().width
        let summaryHeight = subviews[0].sizeThatFits(.init(width: width, height: nil)).height
        return CGSize(width: width, height: max(viewportHeight, summaryHeight + Spacing.m + minimumActivityHeight))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let summaryProposal = ProposedViewSize(width: bounds.width, height: nil)
        let summaryHeight = subviews[0].sizeThatFits(summaryProposal).height
        subviews[0].place(at: bounds.origin, anchor: .topLeading, proposal: summaryProposal)
        let graphY = bounds.minY + summaryHeight + Spacing.m
        let graphHeight = max(minimumActivityHeight, bounds.maxY - graphY)
        subviews[1].place(at: CGPoint(x: bounds.minX, y: graphY), anchor: .topLeading,
                         proposal: .init(width: bounds.width, height: graphHeight))
    }
}

/// Every AI agent Flowlight can account for on this Mac, whether installed, configured, or observed.
struct AgentsView: View {
    @EnvironmentObject var monitor: TrafficMonitor
    @EnvironmentObject var nav: AppNavigation
    @EnvironmentObject var focus: FocusStore
    @AppStorage("agents.window") private var window: AgentWindow = .day
    @State private var snapshot = AgentsViewSnapshot()
    @State private var publishedScope: LoadScope?
    @State private var requestedScope: LoadScope?
    @State private var reloader = AgentsReloadCoordinator<LoadScope>()
    @State private var loadStatus = LoadStatus.loading
    @State private var policyEdits = AgentPolicyEdits()
    @ObservedObject private var workspaceStore = AgentWorkspaceStore.shared
    @State private var policyDeepLink = AgentPolicyDeepLinkState()
    @State private var sortOrder = [
        KeyPathComparator(\AgentInventoryItem.healthRank),
        KeyPathComparator(\AgentInventoryItem.name),
    ]
    @State private var inventoryRebuildTask: Task<Void, Never>?
    @State private var lastInspectionInventoryState: InspectionInventoryState?
    @State private var lastInstalledAppScan = Date.distantPast

    private static let loadLog = OSLog(subsystem: "com.flowlight.agents", category: .pointsOfInterest)
    private enum LoadStatus { case loading, ready, failed }
    private struct LoadScope: Equatable { var window: AgentWindow; var focus: FocusScope }
    private var scope: LoadScope { LoadScope(window: window, focus: focus.scope) }
    private var loaded: Bool { publishedScope == scope }
    private var inventory: [AgentInventoryItem] { loaded ? snapshot.inventory : [] }
    private var coverage: AgentDataCoverage { loaded ? snapshot.coverage : AgentDataCoverage() }
    @State private var didOpenScreenshotDetail = false

    var body: some View {
        Group {
            if let route = nav.replaySessionRoute {
                replayPlayer(route)
            } else if let id = nav.agentDetailPath.last {
                agentDetailPage(id)
            } else {
                inventoryPage
                    .navigationTitle(L("AI Agents"))
                    .mainPageActions(for: .agents)
            }
        }
        .onChange(of: nav.agentPolicyRequest, initial: true) { _, request in
            guard let request else { return }
            policyDeepLink.request = request
            resolvePolicyDeepLink()
            nav.agentPolicyRequest = nil
        }
        .onChange(of: RefreshKey(scope: scope, revision: monitor.dataVersion,
                                 workspaces: workspaceStore.workspaces, guardrailIDs: monitor.guardrails.guardrails.map(\.agent)),
                  initial: true) { _, key in requestLoad(key) }
        .onReceive(monitor.inspection.objectWillChange) { _ in scheduleInventoryRebuildIfNeeded() }
        .onDisappear {
            requestedScope = nil
            reloader.cancel()
            inventoryRebuildTask?.cancel()
            inventoryRebuildTask = nil
        }
    }

    private var inventoryPage: some View {
        // Size the inventory from its pane. The native table can otherwise advertise a
        // taller ideal size as rows arrive and displace both columns of the split view.
        GeometryReader { viewport in
            inventoryContent
                .frame(width: viewport.size.width, height: viewport.size.height, alignment: .topLeading)
        }
    }

    private var inventoryContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            AlwaysMonitorBanner(inspection: monitor.inspection, candidates: loaded ? snapshot.monitorCandidates : [],
                                demo: DemoData.isEnabled && UserDefaults.standard.bool(forKey: "FLDemoBanner"))
            ViewThatFits(in: .horizontal) {
                HStack(spacing: Spacing.m) {
                    inventoryCounts
                    Spacer(minLength: 0)
                    windowPicker
                }
                VStack(alignment: .leading, spacing: Spacing.s) {
                    inventoryCounts
                    windowPicker
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            if loadStatus != .ready {
                Text(loadStatus == .failed ? L("Could not load agent activity.")
                     : L("Loading agent activity…"))
                    .font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("agents.reload-status")
            }
            if coverage.isIncomplete {
                VStack(alignment: .leading, spacing: 2) {
                    if coverage.relationshipsShown < coverage.relationshipsTotal {
                        Label(L("Showing %lld of %lld agent traffic relationships. Traffic totals are complete.",
                                coverage.relationshipsShown, coverage.relationshipsTotal),
                              systemImage: "exclamationmark.triangle")
                    }
                    if coverage.inspectionExchangesLimited {
                        Label(L("Inspection detail is partial for this window."), systemImage: "exclamationmark.triangle")
                    }
                }
                .font(.caption).foregroundStyle(FL.warning)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("agents.coverage-warning")
            }
            if inventory.isEmpty && loaded {
                ContentUnavailableView {
                    Label(L("No AI agents found"), systemImage: "sparkles")
                } description: {
                    Text(L("Flowlight inventories supported apps and configured command-line agents, and discovers non-browser clients that contact a known AI provider."))
                }
                .frame(maxHeight: .infinity)
            } else {
                GeometryReader { geometry in
                    inventoryTable(compact: geometry.size.width < 950)
                        .frame(width: geometry.size.width, height: geometry.size.height)
                }
            }
        }
        .padding()
    }

    private func inventoryItem(for id: AgentInventoryItem.ID) -> AgentInventoryItem? {
        if let item = snapshot.inventory.first(where: { $0.id == id }) { return item }
        guard AgentCatalog.knownAgent(identity: id) != nil else { return nil }
        return snapshot.inventory.first { AgentCatalog.sameAgentIdentity($0.id, id) }
    }

    private func replayPlayer(_ route: ReplaySessionRoute) -> some View {
        Group {
            if let id = nav.agentDetailPath.last, let layout = nav.agentReplayLayout {
                let identities = inventoryItem(for: id)?.trafficIdentities ?? []
                SessionReplayView(route: route, trafficIdentities: identities)
                    .environmentObject(monitor.replayService(for: layout))
                    .id(route)
            } else {
                ContentUnavailableView(L("Session unavailable"), systemImage: "clock.badge.xmark")
            }
        }
        .navigationTitle(L("Session Replay"))
        .mainPageActions(for: .agents)
    }

    private func agentDetailPage(_ id: AgentInventoryItem.ID) -> some View {
        // Identity is safe to reuse during traffic reloads, but summaries and policy evidence are scope-specific.
        let routeItem = inventoryItem(for: id)
        let item = loaded ? routeItem : nil
        let layout = nav.agentReplayLayout
        let showingSessions = nav.agentDetailTab == .sessions
        let showingLocalActivity = nav.agentDetailTab == .localActivity
        let showPinnedDetail = pinnedDetail && !showingSessions && !showingLocalActivity
        return Group {
            if showPinnedDetail {
                trafficDetail(item, tab: .details, layout: layout)
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    detailControls(item, showsSessionsTab: AgentCatalog.knownAgent(identity: id) != nil)
                    Divider()
                    if showingSessions {
                        if let layout {
                            AgentSessionsPage(layout: layout, select: { nav.openAgentSession($0, from: layout) })
                                .environmentObject(monitor.replayService(for: layout))
                                .id(id)
                        } else {
                            ContentUnavailableView(L("Local session replay is unavailable for this agent."), systemImage: "clock.badge.xmark")
                        }
                    } else if showingLocalActivity {
                        LocalActivityView(agentID: id, agentName: routeItem?.name ?? layout?.displayName ?? id,
                                          observedIdentities: routeItem?.trafficIdentities ?? [],
                                          replay: layout.map { monitor.replayService(for: $0) })
                            .id(id)
                    } else {
                        trafficDetail(item, tab: nav.agentDetailTab, layout: layout)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .navigationTitle(showPinnedDetail ? L("AI Agents") : routeItem?.name ?? layout?.displayName ?? L("AI Agents"))
        .mainPageActions(for: .agents)
    }

    @ViewBuilder private func trafficDetail(_ item: AgentInventoryItem?, tab: AgentDetailTab,
                                            layout: ReplaySourceKind?) -> some View {
        if let item {
            if tab == .details {
                details(item).id(item.id).padding()
            } else {
                overview(item, layout: layout).id(item.id)
            }
        } else if loadStatus == .failed {
            ContentUnavailableView(L("Could not load agent activity."), systemImage: "exclamationmark.triangle")
        } else if !loaded {
            ProgressView(L("Loading agent activity…")).padding(Spacing.l)
        } else {
            ContentUnavailableView(L("No AI agents found"), systemImage: "sparkles")
        }
    }

    private func details(_ item: AgentInventoryItem) -> some View {
        let policy = policy(for: item)
        return AgentDetail(agent: detailSummary(for: item), window: window,
                           toolCalls: snapshot.inspection.toolUsage[item.id] ?? [],
                           activity: snapshot.inspection.activity[item.id] ?? [],
                           servers: snapshot.inspection.mcpServers[item.id] ?? [],
                           profile: snapshot.inspection.profiles[item.id],
                           inspected: snapshot.inspection.inspectedAgents.contains(item.id),
                           workspaces: detailWorkspaces(for: item), policy: policy,
                           policyCoverage: item.policy, inspectionDetailLimited: coverage.inspectionExchangesLimited,
                           policyUpdatePending: policyEdits.hasOverlay(for: policy.agentID),
                           policySaving: policyEdits.isSaving(policy.agentID), historyFilter: historyFilter(for: item),
                           requestedPolicySection: policyDeepLink.section(for: item.identities),
                           requestedGuardrailID: policyDeepLink.guardrailID(for: item.identities),
                           consumeRequestedPolicySection: { policyDeepLink.consume() }) { updated in
            guard let token = policyEdits.begin(updated) else { return }
            monitor.savePolicy(updated) { result in
                policyEdits.finish(result, agentID: updated.agentID, token: token)
            }
        }
    }

    private var pinnedDetail: Bool {
        DemoData.isEnabled && UserDefaults.standard.bool(forKey: "FLPinScreenshotScreen")
    }

    private func detailControls(_ item: AgentInventoryItem?, showsSessionsTab: Bool) -> some View {
        let tab = nav.agentDetailTab
        let picker = Picker(L("Agent page"), selection: $nav.agentDetailTab) {
            Text(AgentDetailTab.overview.title).tag(AgentDetailTab.overview)
            if showsSessionsTab || tab == .sessions { Text(AgentDetailTab.sessions.title).tag(AgentDetailTab.sessions) }
            Text(AgentDetailTab.localActivity.title).tag(AgentDetailTab.localActivity)
            Text(AgentDetailTab.details.title).tag(AgentDetailTab.details)
        }
        .labelsHidden().compactSegmentedPicker()
        .accessibilityIdentifier("agents.overview-tabs")

        return ViewThatFits(in: .horizontal) {
            HStack(spacing: Spacing.m) {
                picker
                Spacer(minLength: 0)
                trafficControls(item, tab: tab)
            }
            VStack(alignment: .leading, spacing: Spacing.s) {
                picker
                trafficControls(item, tab: tab)
            }
        }
        .padding(.horizontal, Spacing.l).padding(.vertical, Spacing.s)
    }

    @ViewBuilder private func trafficControls(_ item: AgentInventoryItem?, tab: AgentDetailTab) -> some View {
        if tab == .overview || tab == .details {
            HStack(spacing: Spacing.m) {
                windowPicker
                if tab == .overview {
                    Button(L("Open in History")) {
                        guard let item else { return }
                        let to = Date()
                        nav.showReport(filter: historyFilter(for: item), granularity: window.granularity,
                                       start: to.addingTimeInterval(-window.interval), end: to)
                    }
                    .controlSize(.small)
                    .disabled(item?.trafficIdentities.isEmpty ?? true)
                }
            }
            .fixedSize(horizontal: true, vertical: false)
        }
    }

    private var windowPicker: some View {
        Picker(L("Window"), selection: $window) {
            ForEach(AgentWindow.allCases) { Text($0.title).tag($0) }
        }
        .labelsHidden().compactSegmentedPicker()
        .accessibilityIdentifier("agents.window")
    }

    private func overview(_ item: AgentInventoryItem, layout: ReplaySourceKind?) -> some View {
        let summary = detailSummary(for: item)
        let gateways = DemoData.isEnabled
            ? DemoData.agentGateways.filter { gateway in
                item.identities.contains { AgentCatalog.sameAgentIdentity($0, gateway.agent) }
            }
            : detailWorkspaces(for: item).flatMap(\.gateways)
        return GeometryReader { viewport in
            ScrollView {
                AgentOverviewLayout(viewportHeight: max(0, viewport.size.height - 2 * Spacing.l)) {
                    VStack(alignment: .leading, spacing: Spacing.m) {
                        overviewCard(item, summary: summary, gateways: gateways, wide: viewport.size.width >= 860)
                        if let layout {
                            AgentSessionsSection(onShowAll: { nav.agentDetailTab = .sessions },
                                                 select: { nav.openAgentSession($0, from: layout) })
                                .environmentObject(monitor.replayService(for: layout))
                        } else {
                            Text(L("Local session replay is unavailable for this agent."))
                                .font(.callout).foregroundStyle(.secondary)
                        }
                        Divider()
                    }
                    AgentActivityGraph(agentName: item.name, identities: item.trafficIdentities, window: window,
                                       focus: focus.scope, gateways: gateways)
                }
                .padding(Spacing.l)
            }
        }
        .accessibilityIdentifier("agents.overview")
    }

    private func overviewCard(_ item: AgentInventoryItem, summary: AgentSummary, gateways: [AgentGatewayConfig],
                              wide: Bool) -> some View {
        let metrics = VStack(alignment: .leading, spacing: Spacing.s) {
            HStack(alignment: .top, spacing: Spacing.m) {
                overviewMetric(L("Observed model endpoints"), value: summary.modelEndpoints.count.formatted(),
                               detail: summary.modelEndpoints.isEmpty ? L("None in this window")
                                   : summary.modelEndpoints.map(\.host).joined(separator: ", "))
                overviewMetric(L("Traffic"), value: ByteFormat.string(summary.total.total),
                               detail: L("%@ sent", ByteFormat.string(summary.total.bytesOut)))
                overviewMetric(L("Open alerts"), value: item.unresolvedAlerts.formatted())
            }
            if !item.providerNames.isEmpty {
                Text(L("Vendor-associated destinations: %@", item.providerNames))
                    .accessibilityIdentifier("agents.vendor-destinations")
            }
            if !gateways.isEmpty {
                configuredModelGateways(gateways, matching: summary.modelEndpoints)
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)

        let health = VStack(alignment: .leading, spacing: Spacing.xs) {
            AgentHealthBadge(state: item.health)
            ForEach(item.reasons, id: \.self) { reason in
                Text(reason).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("agents.health-reasons")

        return Group {
            if wide {
                HStack(alignment: .top, spacing: Spacing.l) {
                    metrics
                    Divider()
                    health
                }
            } else {
                VStack(alignment: .leading, spacing: Spacing.s) {
                    metrics
                    Divider()
                    health
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(Spacing.m)
        .background(FL.surfaceDeep, in: RoundedRectangle(cornerRadius: Radius.panel))
    }

    @ViewBuilder private func configuredModelGateways(_ gateways: [AgentGatewayConfig],
                                                       matching observed: [AgentModelEndpoint]) -> some View {
        let configured = Set(gateways.filter(\.isModelGateway).map(\.endpoint)).sorted { $0.description < $1.description }
        let labels = configured.map { address in
            let contacted = observed.contains { $0.host == address.host && $0.ports.contains(address.port) }
            return contacted ? L("%@ (observed)", address.description) : address.description
        }
        if !labels.isEmpty {
            Text(L("Configured model gateways: %@", labels.joined(separator: ", ")))
        }
    }

    private func overviewMetric(_ label: String, value: String, detail: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            Text(value).font(.title2.weight(.semibold)).monospacedDigit().foregroundStyle(.primary)
            if let detail {
                Text(detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private struct RefreshKey: Equatable {
        var scope: LoadScope
        var revision: Int
        var workspaces: [AgentWorkspace]
        var guardrailIDs: [String]
    }

    @ViewBuilder private var inventoryCounts: some View {
        if loaded {
            HStack(spacing: Spacing.m) {
                inventoryCount(L("Agents inventoried"), count: inventory.count)
                inventoryCount(L("Active in window"), count: inventory.filter(\.observed).count)
            }
            .font(.callout)
        }
    }

    private func inventoryCount(_ label: String, count: Int) -> some View {
        HStack(spacing: Spacing.xs) {
            Text(label).foregroundStyle(.secondary)
            Text(count.formatted()).fontWeight(.semibold).monospacedDigit()
        }
        .accessibilityElement(children: .combine)
    }

    private func inventoryTable(compact: Bool) -> some View {
        let selection = Binding(get: { loaded ? nav.agentInventorySelection : nil }, set: { id in
            if loaded { nav.agentInventorySelection = id }
        })
        return Table(inventory.sorted(using: sortOrder), selection: selection, sortOrder: $sortOrder) {
            TableColumn(L("Agent"), value: \.name) { item in
                Button { openAgent(item.id) } label: {
                    HStack(spacing: 8) {
                        AppIconView(path: item.appPath, size: 20)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(item.name).lineLimit(1)
                            Text(item.vendor ?? L("Detected: calls an AI API"))
                                .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.forward")
                            .font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(item.name)
                .accessibilityLabel(item.name)
                .accessibilityIdentifier("agents.open.\(item.id)")
            }
            .width(min: 168, ideal: compact ? 175 : 250)
            TableColumn(L("Health"), value: \.healthRank) { item in
                AgentHealthBadge(state: item.health, selected: nav.agentInventorySelection == item.id)
                    .help(([item.health.title] + item.reasons).joined(separator: "\n"))
            }
            .width(min: 168, ideal: compact ? 168 : 208, max: 255)
            TableColumn(L("AI providers")) { item in
                Text(item.providerNames.isEmpty ? "–" : item.providerNames).lineLimit(1).foregroundStyle(.secondary)
                    .help(item.providerNames)
            }
            .width(min: 88, ideal: compact ? 98 : 130, max: 240)
            TableColumn(L("Traffic"), value: \.trafficTotal) { item in
                Text(item.observed ? ByteFormat.string(item.trafficTotal) : "–").monospacedDigit()
            }
            .width(min: 76, ideal: compact ? 76 : 86, max: 125)
            TableColumn(L("Policy")) { item in
                let updating = policyEdits.hasOverlay(for: policy(for: item).agentID)
                Text(updating ? L("Updating policy…") : policyLabel(item.policy))
                    .font(.caption).foregroundStyle(nav.agentInventorySelection == item.id ? Color.primary
                        : (!updating && item.policy.uncoveredDestinations > 0 ? TrafficColors.anomaly : .secondary))
            }
            .width(min: 65, ideal: compact ? 65 : 90, max: 155)
            TableColumn(L("Alerts"), value: \.unresolvedAlerts) { item in
                Text(item.unresolvedAlerts == 0 ? "–" : item.unresolvedAlerts.formatted()).monospacedDigit()
                    .foregroundStyle(nav.agentInventorySelection == item.id
                        ? Color.primary
                        : (item.unresolvedAlerts > 0 ? TrafficColors.anomaly : .secondary))
            }
            .width(min: 58, ideal: compact ? 58 : 65, max: 100)
        }
        .contextMenu(forSelectionType: AgentInventoryItem.ID.self) { ids in
            if let id = ids.first, let item = inventory.first(where: { $0.id == id }) {
                Button(L("Open %@", item.name)) { openAgent(id) }
                Button(L("Show Traffic in History")) {
                    nav.showReport(filter: historyFilter(for: item), granularity: window.granularity)
                }
                InspectMenuItems(filter: historyFilter(for: item), app: (id, item.name))
                focusMenu(for: item)
                Divider()
                RuleMenuItems(app: (id, item.name))
                if let known = AgentCatalog.knownAgent(bundleID: id, appName: item.name), known.configRecipe != nil {
                    Divider()
                    if monitor.inspection.monitoredAgents.contains(known.name) {
                        Button(L("Stop Monitoring %@", known.name)) {
                            monitor.inspection.setAlwaysMonitor(false, agent: known.name)
                            rebuildInventory()
                        }
                    } else {
                        Button(L("Always Monitor %@", known.name)) {
                            monitor.inspection.setAlwaysMonitor(true, agent: known.name)
                            rebuildInventory()
                        }
                    }
                }
            }
        } primaryAction: { ids in
            if let id = ids.first { openAgent(id) }
        }
        .accessibilityIdentifier("agents.inventory")
    }

    private func openAgent(_ id: AgentInventoryItem.ID) {
        guard inventory.contains(where: { $0.id == id }) else { return }
        nav.openAgentDetail(id)
    }

    @ViewBuilder private func focusMenu(for item: AgentInventoryItem) -> some View {
        let targets = item.trafficIdentities.compactMap { FocusTarget.app($0, name: item.name) }
        if !targets.isEmpty {
            let allFocused = targets.allSatisfy(focus.contains)
            Button(allFocused ? L("Remove %@ from Focus", item.name) : L("Focus on %@", item.name)) {
                if allFocused {
                    targets.forEach(focus.remove)
                } else {
                    targets.forEach(focus.add)
                }
            }
        }
    }

    private func policyLabel(_ coverage: AgentInventoryPolicyCoverage) -> String {
        guard coverage.enabled else { return L("Not set") }
        if coverage.isPartial { return L("Partial") }
        if coverage.uncoveredDestinations > 0 { return L("Review") }
        return coverage.enforcing ? L("Enforcing") : L("Reporting")
    }

    private func inspectionDiagnostics() -> AgentInspectionDiagnostics {
        let inspection = monitor.inspection
        return AgentInspectionDiagnostics(
            enabled: inspection.enabled,
            running: inspection.running,
            certificateTrusted: inspection.trusted,
            setupFailed: inspection.enabled && (inspection.lastError != nil
                || inspection.diagnosis != nil && !inspection.diagnosisIsGood)
        )
    }

    private struct InspectionInventoryState: Equatable {
        var enabled: Bool
        var running: Bool
        var trusted: Bool
        var lastError: String?
        var diagnosis: String?
        var diagnosisIsGood: Bool
        var monitoredAgents: [String]
    }

    private var inspectionInventoryState: InspectionInventoryState {
        let inspection = monitor.inspection
        return InspectionInventoryState(
            enabled: inspection.enabled,
            running: inspection.running,
            trusted: inspection.trusted,
            lastError: inspection.lastError,
            diagnosis: inspection.diagnosis,
            diagnosisIsGood: inspection.diagnosisIsGood,
            monitoredAgents: inspection.monitoredAgents.sorted()
        )
    }

    private func scheduleInventoryRebuildIfNeeded() {
        inventoryRebuildTask?.cancel()
        inventoryRebuildTask = Task { @MainActor in
            await Task.yield()
            guard !Task.isCancelled else { return }
            let state = inspectionInventoryState
            guard state != lastInspectionInventoryState else {
                inventoryRebuildTask = nil
                return
            }
            rebuildInventory()
            inventoryRebuildTask = nil
        }
    }

    private func rebuildInventory() {
        guard requestedScope != nil else { return }
        requestLoad(RefreshKey(scope: scope, revision: monitor.dataVersion, workspaces: workspaceStore.workspaces,
                               guardrailIDs: monitor.guardrails.guardrails.map(\.agent)))
    }

    private func publishInventory(_ result: AgentsViewSnapshot, scope: LoadScope, policyRevision: Int) {
        snapshot = result
        publishedScope = scope
        policyEdits.reconcile(snapshotRevision: policyRevision)
        if let selectedID = nav.agentInventorySelection, !result.inventory.contains(where: { $0.id == selectedID }) {
            nav.agentInventorySelection = nil
        }
        resolvePolicyDeepLink()
        if !didOpenScreenshotDetail, nav.agentDetailPath.isEmpty, DemoData.isEnabled,
           DemoData.launchFlag("FLPinScreenshotScreen"), DemoData.launchFlag("FLShowAgentDetail"),
           let first = result.inventory.first {
            didOpenScreenshotDetail = true
            openAgent(first.id)
        }
    }

    private func resolvePolicyDeepLink() {
        guard policyDeepLink.request != nil,
              let item = inventory.first(where: { policyDeepLink.section(for: $0.identities) != nil }) else { return }
        nav.openAgentDetail(item.id, tab: .details)
    }

    private func detailSummary(for item: AgentInventoryItem) -> AgentSummary {
        item.summary ?? AgentSummary(
            bundleID: item.id, name: item.name, vendor: item.vendor, isKnown: !item.autoDiscovered,
            appPath: item.appPath, ai: FlowCounters(), egress: FlowCounters(), providers: [],
            destinations: [], tools: [], alerts: item.unresolvedAlerts
        )
    }

    private func detailWorkspaces(for item: AgentInventoryItem) -> [AgentWorkspace] {
        let keys = AgentWorkspaceStore.keys(bundleID: item.id, name: item.name)
        return snapshot.workspaces.filter { keys.contains($0.agent) }
            .sorted { ($0.isProject ? 1 : 0, $0.root) < ($1.isProject ? 1 : 0, $1.root) }
    }

    private func policy(for item: AgentInventoryItem) -> AgentPolicy {
        policyEdits.resolved(over: snapshot.policies, identities: item.identities)
            ?? AgentPolicy(agentID: item.id, enabled: false)
    }

    private func historyFilter(for item: AgentInventoryItem) -> TrafficFilter {
        TrafficFilter(bundleIDs: item.trafficIdentities, includeAttributedChildren: true)
    }

    private func requestLoad(_ key: RefreshKey) {
        requestedScope = key.scope
        lastInspectionInventoryState = inspectionInventoryState
        let monitored = monitor.inspection.monitoredAgents
        let diagnostics = inspectionDiagnostics()
        reloader.submit(scope: key.scope) { cancellation in
            let started = ContinuousClock.now
            let signpostID = OSSignpostID(log: Self.loadLog)
            os_signpost(.begin, log: Self.loadLog, name: "Agents load", signpostID: signpostID,
                        "%{public}@", key.scope.window.rawValue)
            var disposition = "cancelled"
            defer {
                os_signpost(.end, log: Self.loadLog, name: "Agents load", signpostID: signpostID,
                            "%{public}@", disposition)
            }
            let cold = !loaded
            if cold { loadStatus = .loading }
            let scanApps = Date().timeIntervalSince(lastInstalledAppScan) >= 300
            if scanApps { workspaceStore.refresh() }
            let input = AgentsLoadInput(installedApps: snapshot.installedApps, scanInstalledApps: scanApps,
                                        workspaces: key.workspaces, monitoredAgentNames: monitored,
                                        inspection: diagnostics, guardrailAgentIDs: key.guardrailIDs)
            let to = Date()
            let from = to.addingTimeInterval(-key.scope.window.interval)
            let granularity = key.scope.window.granularity
            let focusScope = key.scope.focus
            let stress = DemoData.isAgentsStress
            let policyRevision = monitor.agentPolicyRevision
            // A mounted Agents page can be waiting on its first snapshot or a refresh while macOS
            // throttles the app. Mark only the in-flight load as user-facing and still allow system sleep.
            let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
                                                                 reason: "Loading AI Agents activity")
            defer { ProcessInfo.processInfo.endActivity(activity) }
            var result: AgentsViewSnapshot?
            var timings: [String] = []
            do {
                let queued = ContinuousClock.now
                let (read, readStart, readEnd, readCPU) = try await monitor.read { db in
                    let readStart = ContinuousClock.now
                    let cpuStart = stress ? clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) : 0
                    let result = try AgentsModel.read(db, granularity: granularity, from: from, to: to, focus: focusScope,
                                                      stress: stress, cancellation: cancellation)
                    let cpu = stress ? Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - cpuStart) / 1e6 : 0
                    return (result, readStart, ContinuousClock.now, cpu)
                }
                let readResumed = ContinuousClock.now
                try cancellation.check()
                let (derived, deriveStart, deriveEnd, deriveCPU) = try await Task.detached(priority: .utility) {
                    let deriveStart = ContinuousClock.now
                    let cpuStart = stress ? clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) : 0
                    let result = try AgentsModel.derive(read, input: input, stress: stress, cancellation: cancellation)
                    let cpu = stress ? Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - cpuStart) / 1e6 : 0
                    return (result, deriveStart, ContinuousClock.now, cpu)
                }.value
                let deriveResumed = ContinuousClock.now
                try cancellation.check()
                result = derived
                if stress {
                    timings = ["queueMs=\(queued.milliseconds(to: readStart))",
                               "readMs=\(readStart.milliseconds(to: readEnd))",
                               "readCPUMs=\(readCPU)",
                               "readResumeMs=\(readEnd.milliseconds(to: readResumed))",
                               "deriveQueueMs=\(readResumed.milliseconds(to: deriveStart))",
                               "deriveMs=\(deriveStart.milliseconds(to: deriveEnd))",
                               "deriveCPUMs=\(deriveCPU)",
                               "deriveResumeMs=\(deriveEnd.milliseconds(to: deriveResumed))"]
                }
            } catch is CancellationError {
                return
            } catch {
                // The scope guard also covers a new view update before the onChange callback has run.
            }
            guard !cancellation.isCancelled, requestedScope == key.scope, scope == key.scope,
                  policyRevision == monitor.agentPolicyRevision else { return }
            if let result {
                publishInventory(result, scope: key.scope, policyRevision: policyRevision)
                if scanApps { lastInstalledAppScan = to }
                loadStatus = .ready
                disposition = "published"
            } else {
                loadStatus = .failed
                disposition = "failed"
            }
            if stress {
                let ms = started.milliseconds(to: .now)
                let quiet = result?.inventory.first { $0.id == "com.example.flowlight.quiet" }?.summary?.total
                let watermark = Int64(result?.watermark?.timeIntervalSince1970 ?? 0)
                let fields = ["status=\(disposition)", "cold=\(cold ? 1 : 0)", "ms=\(ms)",
                              "window=\(key.scope.window.rawValue)", "granularity=\(granularity.rawValue)",
                              "revision=\(key.revision)", "from=\(Int64(from.timeIntervalSince1970))",
                              "to=\(Int64(to.timeIntervalSince1970))", "watermark=\(watermark)",
                              "focusApps=\(focusScope.bundleIDs.count)", "focusHosts=\(focusScope.hosts.count)",
                              "agents=\(result?.inventory.count ?? 0)", "quietBytesIn=\(quiet?.bytesIn ?? 0)",
                              "quietBytesOut=\(quiet?.bytesOut ?? 0)", "quietFlows=\(quiet?.flows ?? 0)",
                              "linkedCalls=\(result?.linkedDemoCalls ?? 0)"]
                print("FLOWLIGHT_AGENTS_LOAD " + (fields + timings).joined(separator: " "))
            }
        }
    }
}

private struct AgentHealthBadge: View {
    var state: AgentHealthState
    var selected = false

    var body: some View {
        Label(state.title, systemImage: icon)
            .font(.caption.weight(.medium))
            // Semantic colors identify unselected rows. The system selection fill supplies state by itself and needs
            // the native selected-content color for readable contrast in every accent color and appearance.
            .foregroundStyle(selected ? Color.primary : tint)
    }

    private var icon: String {
        switch state {
        case .healthy: return "checkmark.circle.fill"
        case .needsSetup: return "wrench.and.screwdriver.fill"
        case .limitedVisibility: return "eye.slash.fill"
        case .attention: return "exclamationmark.triangle.fill"
        case .inactive: return "pause.circle"
        case .notObserved: return "questionmark.circle"
        }
    }

    private var tint: Color {
        switch state {
        case .healthy: return FL.good
        case .attention: return TrafficColors.anomaly
        case .needsSetup, .limitedVisibility: return FL.warning
        case .inactive, .notObserved: return .secondary
        }
    }
}

private struct AgentInventoryStatusDetail: View {
    var item: AgentInventoryItem

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                AppIconView(path: item.appPath, size: 32)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.name).font(.title3.weight(.semibold))
                    AgentHealthBadge(state: item.health)
                }
            }
            Text(L("No traffic detail is available for this agent in the selected window."))
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 7) {
                ForEach(item.reasons, id: \.self) { reason in
                    Label(reason, systemImage: "info.circle").fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(Spacing.m)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .flCard()
    }
}

/// The one-click way to keep a supported agent routed through Flowlight for good.
///
/// When inspection is on but a known, editable agent (today: Claude Code) is reaching its model provider directly —
/// its traffic isn't being decrypted — this offers to add the proxy to the agent's own settings file, so it routes
/// through Flowlight on every launch without being relaunched by hand. It is honest about the two ways this can sit:
/// a suggestion for an agent going direct, and a "still not routed" note for one already asked-for but not yet seen
/// (it may pin its certificates, or a shell variable may be overriding the file).
struct AlwaysMonitorBanner: View {
    @ObservedObject var inspection: InspectionController
    let candidates: [Candidate]
    /// Marketing-screenshot mode: real inspection state doesn't exist under the demo database, so show a
    /// representative banner with sample agents. Set only by the screenshot launch argument.
    var demo: Bool = false
    @State private var dismissedSuggestions: Set<String> = []
    /// The monitored set the "monitoring" tip was last closed for. The tip shows whenever the current set differs
    /// from it — so closing hides it until the set changes (a new agent monitored), then it comes back on its own.
    /// Keyed by the set rather than a flag so no separate change-watching is needed.
    @State private var dismissedFor: Set<String> = []

    struct Candidate: Equatable, Sendable { var name: String; var routed: Bool }

    /// Going direct, not yet asked to be monitored, and not dismissed this session: worth offering.
    private var suggestions: [String] {
        candidates.filter { !$0.routed && !inspection.monitoredAgents.contains($0.name) && !dismissedSuggestions.contains($0.name) }
            .map(\.name)
    }

    /// Every agent the user chose to always monitor, so the tip can always say what is being kept routed.
    private var monitored: [String] { inspection.monitoredAgents.sorted() }

    /// Monitored agents whose traffic still isn't being decrypted — the honest "written, but not routed" note.
    private var notRouted: Set<String> {
        Set(candidates.filter { !$0.routed && inspection.monitoredAgents.contains($0.name) }.map(\.name))
    }

    @ViewBuilder var body: some View {
        if demo {
            card { demoContent }
        } else {
            let showSuggestions = inspection.enabled && inspection.running && !suggestions.isEmpty
            let showMonitoring = inspection.enabled && !monitored.isEmpty && dismissedFor != Set(monitored)
            if showSuggestions || showMonitoring {
                card {
                    if showSuggestions { ForEach(suggestions, id: \.self) { name in suggestion(name) } }
                    if showMonitoring { monitoringTip }
                }
            }
        }
    }

    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: Spacing.m) { content() }
            .padding(Spacing.m)
            .frame(maxWidth: .infinity, alignment: .leading)
            .flCard(accent: true)
    }

    /// A representative banner for the marketing screenshot: one agent to offer, two already monitored (one not yet
    /// routed). Buttons are inert — nothing is really being monitored under the demo database.
    private var demoContent: some View {
        Group {
            suggestion("Windsurf")
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.shield.fill").foregroundStyle(FL.good)
                    Text(L("Flowlight is keeping these agents routed through it on every launch."))
                        .font(.callout.weight(.medium)).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                monitoredRow("Claude Code", notRouted: false)
                monitoredRow("Cursor", notRouted: true)
            }
        }
    }

    /// Always shown while agents are monitored, until closed by hand. Lists each one with a one-click stop, and
    /// flags any that were written to their settings file but still aren't routed.
    private var monitoringTip: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "checkmark.shield.fill").foregroundStyle(FL.good)
                Text(L("Flowlight is keeping these agents routed through it on every launch."))
                    .font(.callout.weight(.medium)).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Button { dismissedFor = Set(monitored) } label: {
                    Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(.plain).foregroundStyle(.secondary)
                .help(L("Hide this until the monitored agents change"))
            }
            ForEach(monitored, id: \.self) { name in
                monitoredRow(name, notRouted: notRouted.contains(name)) { inspection.setAlwaysMonitor(false, agent: name) }
            }
        }
    }

    private func monitoredRow(_ name: String, notRouted: Bool, stop: @escaping () -> Void = {}) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "sparkles").font(.caption).foregroundStyle(.secondary)
            Text(name)
            if notRouted {
                Text(L("· not routed yet — it may pin its certificates, or a shell setting may override the file"))
                    .font(.caption).foregroundStyle(FL.warning).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Button(L("Stop Monitoring"), action: stop).controlSize(.small)
        }
    }

    private func suggestion(_ name: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "bolt.horizontal.circle").foregroundStyle(FL.accent)
            VStack(alignment: .leading, spacing: 6) {
                Text(L("%@ is reaching its model provider directly, so Flowlight can't see what it sends.", name))
                    .fixedSize(horizontal: false, vertical: true)
                Text(L("Always monitor it to add the proxy to %@'s own settings, so it routes through Flowlight on every launch. Flowlight removes this again when inspection is off.", name))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Button(L("Always Monitor %@", name)) { inspection.setAlwaysMonitor(true, agent: name) }
                        .controlSize(.small).buttonStyle(.borderedProminent)
                    Button(L("Not Now")) { dismissedSuggestions.insert(name) }
                        .controlSize(.small)
                }
            }
            Spacer(minLength: 0)
        }
    }
}

/// Status badges (icon + label, never color alone) for protocols an agent shouldn't casually use.
struct RiskBadges: View {
    var agent: AgentSummary

    var body: some View {
        HStack(spacing: 4) {
            if agent.sensitiveProtocols.isEmpty && !agent.hasUnnamedHost && !agent.hasLargeUpload {
                Text(L("None seen")).font(.caption).foregroundStyle(.secondary)
            }
            ForEach(agent.sensitiveProtocols.prefix(3), id: \.self) { proto in
                badge(proto.uppercased(), icon: icon(for: ProtocolCatalog.category(of: proto)), color: TrafficColors.anomaly)
            }
            if agent.hasLargeUpload {
                badge(L("Large upload"), icon: "arrow.up.doc", color: FL.warning)
                    .help(L("%@ sent to hosts that aren't AI providers", ByteFormat.string(agent.egress.bytesOut)))
            }
            if agent.hasUnnamedHost {
                badge(L("Raw IP"), icon: "questionmark.circle", color: FL.warning)
                    .help(L("Connected to an address with no hostname"))
            }
        }
    }

    private func badge(_ text: String, icon: String, color: Color) -> some View {
        FLPill(text: text, systemImage: icon, color: color)
    }

    private func icon(for category: ProtocolCategory) -> String {
        switch category {
        case .mail: return "envelope"
        case .fileTransfer: return "doc.on.doc"
        case .remoteAccess: return "terminal"
        case .tunnel: return "network.badge.shield.half.filled"
        case .database: return "cylinder"
        case .peerToPeer: return "point.3.connected.trianglepath.dotted"
        default: return "exclamationmark.triangle"
        }
    }
}

/// Edits one agent's allowlist: on/off, AI providers, blocking, patterns, presets.
struct AllowlistEditor: View {
    @EnvironmentObject var monitor: TrafficMonitor
    var agentName: String
    var policy: AgentPolicy
    var save: (AgentPolicy) -> Void
    @State private var draft = ""
    @State private var invalid = false
    @State private var confirmBlocking = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(L("Allowlist")).font(.caption.bold()).foregroundStyle(.secondary)
            Toggle(L("Only allow listed destinations"), isOn: Binding(get: { policy.enabled }, set: { var p = policy; p.enabled = $0; save(p) }))
                .font(.caption)
            Toggle(L("Always allow its AI providers"), isOn: Binding(get: { policy.allowAIProviders }, set: { var p = policy; p.allowAIProviders = $0; save(p) }))
                .font(.caption)
                .disabled(!policy.enabled)
            if monitor.canBlock {
                // Turning this on is asked about; turning it off is not. Blocking is the change that can break
                // the agent, and it is never what an existing allowlist did before the user said so here.
                Toggle(L("Block connections that aren't allowed"), isOn: Binding(
                    get: { policy.enforce },
                    set: { on in
                        if on { confirmBlocking = true } else { var p = policy; p.enforce = false; save(p) }
                    }))
                    .font(.caption)
                    .disabled(!policy.enabled)
                    .confirmationDialog(L("Let Flowlight block %@'s connections?", agentName), isPresented: $confirmBlocking) {
                        Button(L("Block Unlisted Destinations")) { var p = policy; p.enforce = true; save(p) }
                        Button(L("Cancel"), role: .cancel) {}
                    } message: {
                        Text(L("Until now this allowlist only raised alerts. From here on, anything %@ or its tools contact that isn't listed will be refused, which can stop the agent from working. Local network, Apple services and Flowlight's own traffic are never blocked, and every refusal appears in Alerts.", agentName))
                    }
            } else if policy.enabled
                        && !(DemoData.isEnabled && UserDefaults.standard.bool(forKey: "FLPinScreenshotScreen")) {
                // The deterministic screenshot fixture is synthetic and never enforces traffic. Keep the real
                // unavailable-state warning everywhere else, but don't show the unsigned screenshot build's
                // signing state here. The footer still says demo traffic is not blocked.
                BlockingUnavailableNotice(enforcing: policy.enforce)
            }
            if !policy.patterns.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(policy.patterns, id: \.self) { pattern in
                            HStack(spacing: 4) {
                                Image(systemName: "checkmark").font(.caption2).foregroundStyle(FL.good)
                                Text(pattern).font(.caption.monospaced()).lineLimit(1)
                                Spacer()
                                Button { var p = policy; p.patterns.removeAll { $0 == pattern }; save(p) } label: {
                                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(L("Remove %@", pattern))
                            }
                        }
                    }
                }
                .frame(minHeight: min(CGFloat(policy.patterns.count) * 18, 72), maxHeight: 90)
            }
            HStack(spacing: 4) {
                TextField(L("github.com, 10.0.0.0/8…"), text: $draft)
                    .textFieldStyle(.roundedBorder).font(.caption)
                    .onSubmit(add)
                Button(L("Add"), action: add).controlSize(.small).disabled(draft.isEmpty)
                Menu(L("Presets")) {
                    ForEach(AgentPolicy.presets) { preset in
                        Button(preset.localizedName) { add(patterns: preset.patterns) }
                    }
                }
                .controlSize(.small)
                .fixedSize()
            }
            Text(invalid ? L("Enter a domain, IP address or CIDR range.") : footer)
                .font(.caption2).foregroundStyle(invalid ? TrafficColors.anomaly : .secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var footer: String {
        policy.enforce && monitor.canBlock
            ? L("Anything else %@ or its tools contact is refused, and the refusal is listed in Alerts.", agentName)
            : L("Anything else %@ or its tools contact raises an alert. Flowlight doesn't block connections.", agentName)
    }

    private func add() {
        guard let pattern = AgentPolicy.normalize(draft) else { invalid = true; return }
        invalid = false
        draft = ""
        add(patterns: [pattern])
    }

    private func add(patterns: [String]) {
        var p = policy
        for pattern in patterns where !p.patterns.contains(pattern) { p.patterns.append(pattern) }
        if !p.enabled && policy.patterns.isEmpty { p.enabled = true }   // adding the first entry turns it on
        save(p)
    }
}

struct AgentDetail: View {
    @EnvironmentObject var nav: AppNavigation
    @EnvironmentObject var monitor: TrafficMonitor
    var agent: AgentSummary
    var window: AgentWindow
    var toolCalls: [ToolUsage] = []
    var activity: [ToolActivity] = []
    var servers: [MCPServerSummary] = []
    var profile: AgentProfile?
    /// True when at least one of this agent's requests was decrypted in this window.
    var inspected = false
    var workspaces: [AgentWorkspace] = []
    var policy: AgentPolicy
    var policyCoverage: AgentInventoryPolicyCoverage
    var inspectionDetailLimited = false
    var policyUpdatePending = false
    var policySaving = false
    var historyFilter: TrafficFilter
    var requestedPolicySection: AgentPolicySection?
    var requestedGuardrailID: UUID? = nil
    var consumeRequestedPolicySection: () -> Void = {}
    var save: (AgentPolicy) -> Void
    @State private var tab = Tab.fromLaunchArgument
    @State private var focusedGuardrailID: UUID?

    enum Tab: Hashable {
        case destinations, calls, tools, servers, guardrails

        static func policyLanding(_ section: AgentPolicySection) -> Tab {
            section == .guardrails ? .guardrails : .destinations
        }

        /// `-FLAgentTab tools`, for the screenshots. The default is what someone actually opens on.
        static var fromLaunchArgument: Tab {
            switch UserDefaults.standard.string(forKey: "FLAgentTab") {
            case "calls": return .calls
            case "tools": return .tools
            case "servers": return .servers
            case "guardrails": return .guardrails
            default: return .destinations
            }
        }
    }

    var body: some View {
        GroupBox {
            HStack(alignment: .top, spacing: 16) {
                VStack(alignment: .leading, spacing: 6) {
                    if !agent.tools.isEmpty || !toolCalls.isEmpty {
                        Text(L("Tools & MCP servers")).font(.caption.bold()).foregroundStyle(.secondary)
                        ForEach(toolCalls.prefix(6)) { usage in
                            Button { tab = .calls } label: {
                                HStack {
                                    Image(systemName: usage.isMCP ? "puzzlepiece.extension" : "wrench.and.screwdriver").foregroundStyle(FL.tool)
                                        .frame(width: 16)
                                    Text(usage.name).lineLimit(1)
                                    Spacer()
                                    if usage.errors > 0 {
                                        Text(L("%lld failed", usage.errors)).foregroundStyle(TrafficColors.anomaly)
                                    }
                                    Text("×\(usage.count)").monospacedDigit().foregroundStyle(.secondary)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .font(.caption)
                            .help(usage.lastSummary.map { L("Model asked for %@ %lld×. Most recent: %@", usage.name, usage.count, $0) } ?? usage.name)
                        }
                        ForEach(agent.tools.prefix(8)) { tool in
                            HStack {
                                Image(systemName: tool.isMCP ? "puzzlepiece.extension" : "terminal").foregroundStyle(.secondary)
                                    .frame(width: 16)
                                Text(tool.displayName).lineLimit(1)
                                Spacer()
                                Text("↑ \(ByteFormat.string(tool.counters.bytesOut))  ↓ \(ByteFormat.string(tool.counters.bytesIn))")
                                    .monospacedDigit().foregroundStyle(.secondary)
                            }
                            .font(.caption)
                            .help(tool.isMCP ? L("MCP server started by %@", agent.name)
                                             : L("Process started by %@, e.g. from a shell tool", agent.name))
                        }
                        Divider().padding(.vertical, 2)
                    }
                    Text(L("AI providers")).font(.caption.bold()).foregroundStyle(.secondary)
                    if agent.providers.isEmpty {
                        Text(L("None in this window")).font(.caption).foregroundStyle(.secondary)
                    }
                    ForEach(agent.providers, id: \.name) { provider in
                        HStack {
                            Image(systemName: "brain").foregroundStyle(.secondary)
                            Text(provider.name)
                            Spacer()
                            Text("↑ \(ByteFormat.string(provider.counters.bytesOut))  ↓ \(ByteFormat.string(provider.counters.bytesIn))")
                                .monospacedDigit().foregroundStyle(.secondary)
                        }
                        .font(.caption)
                    }
                    Divider().padding(.vertical, 2)
                    AllowlistEditor(agentName: agent.name, policy: policy, save: save)
                        .disabled(policySaving)
                }
                .frame(width: 220, alignment: .leading)

                Divider()

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        ViewThatFits(in: .horizontal) {
                            segmentedDetailPicker
                            compactDetailPicker
                                .frame(maxWidth: 180, alignment: .leading)
                        }
                        Spacer()
                        Button(L("Open in History")) {
                            nav.showReport(filter: historyFilter, granularity: window.granularity)
                        }
                        .controlSize(.small)
                    }
                    if agent.omittedRelationships > 0 {
                        Text(L("%lld traffic relationships omitted for this agent. Destination and tool detail is partial.",
                               agent.omittedRelationships))
                            .font(.caption).foregroundStyle(FL.warning)
                            .accessibilityIdentifier("agents.detail-coverage")
                    }
                    switch tab {
                    case .destinations:
                        let destinations = reviewDestinations
                        if policyUpdatePending {
                            Text(L("Updating policy…")).font(.caption).foregroundStyle(.secondary)
                        } else if policy.enabled {
                            if policyCoverage.isPartial {
                                Text(L("Destination policy coverage is partial.")).font(.caption).foregroundStyle(FL.warning)
                            }
                            if policyCoverage.uncoveredDestinations > 0 {
                                Text(policyCoverage.uncoveredDestinations == 1
                                     ? L("One observed destination is outside its policy.")
                                     : L("%lld observed destinations are outside its policy.", policyCoverage.uncoveredDestinations))
                                    .font(.caption).foregroundStyle(TrafficColors.anomaly)
                            } else if !policyCoverage.isPartial {
                                Text(L("All allowed")).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        if destinations.isEmpty && agent.omittedRelationships == 0 {
                            Text(agent.providers.isEmpty
                                 ? L("No traffic was observed in the selected window.")
                                 : L("Only AI providers. Nothing else was contacted."))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        if destinations.count > 50 {
                            Text(L("Showing %lld of %lld destinations.", 50, destinations.count))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        ScrollView {
                            LazyVStack(spacing: 3) {
                                ForEach(destinations.prefix(50)) { destination in
                                    destinationRow(destination)
                                }
                            }
                        }
                    case .calls:
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 8) {
                                if activity.count > 300 {
                                    Text(L("Showing %lld of %lld tool calls.", 300, activity.count))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                if activity.isEmpty && !inspectionDetailLimited {
                                    InspectionHint(inspection: monitor.inspection, agent: agent.name,
                                                   what: L("the tool calls its model asks for"), subject: L("tool calls"),
                                                   seen: inspected, reaching: agent.providers.first?.name,
                                                   bundleID: agent.bundleID, appPath: agent.appPath)
                                }
                                ForEach(activity.prefix(300)) { ToolActivityRow(activity: $0) }
                            }
                            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                            .padding(.trailing, 6)
                        }
                        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .accessibilityIdentifier("agents.detail.tool-calls")
                    case .tools:
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 6) {
                                let tools = profile?.tools ?? []
                                if !tools.isEmpty {
                                    Text(L("Declared to the model · %lld of %lld used in this window",
                                           tools.filter { $0.used > 0 }.count, tools.count))
                                        .font(.caption.bold()).foregroundStyle(.secondary)
                                    ForEach(Array(tools.enumerated()), id: \.offset) { _, entry in
                                        DeclaredToolRow(tool: entry.tool, used: entry.used)
                                    }
                                }
                                ForEach(AgentCapability.Kind.allCases, id: \.self) { kind in
                                    let items = capabilities(kind)
                                    if !items.isEmpty {
                                        Divider().padding(.vertical, 2)
                                        HStack {
                                            Text(Self.sectionTitle(kind, count: items.count)).font(.caption.bold()).foregroundStyle(.secondary)
                                            Spacer()
                                            if kind == .permission, let summary = permissionSummary() {
                                                Text(summary).font(.caption).foregroundStyle(.secondary)
                                            }
                                        }
                                        ForEach(items.prefix(kind == .permission ? 12 : 40)) { CapabilityRow(capability: $0) }
                                        if items.count > (kind == .permission ? 12 : 40) {
                                            Text(L("+%lld more", items.count - (kind == .permission ? 12 : 40)))
                                                .font(.caption).foregroundStyle(.tertiary)
                                        }
                                    }
                                }
                                Divider().padding(.vertical, 2)
                                AgentSetupBar(agent: agent.name)
                            }
                            .padding(.trailing, 6)
                        }
                    case .servers:
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 10) {
                                if servers.isEmpty && unusedServers.isEmpty && !inspectionDetailLimited {
                                    AgentSetupBar(agent: agent.name)
                                    InspectionHint(inspection: monitor.inspection, agent: agent.name,
                                                   what: L("the MCP servers it calls over the network"),
                                                   subject: L("MCP servers reached over the network"),
                                                   seen: inspected, reaching: agent.providers.first?.name,
                                                   bundleID: agent.bundleID, appPath: agent.appPath)
                                }
                                ForEach(servers) { MCPServerRow(server: $0) }
                                ForEach(unusedServers, id: \.server.name) { entry in
                                    ConfiguredServerRow(server: entry.server, scope: entry.scope)
                                }
                                // After the servers, because the question "what can I stop it reaching?" only
                                // arises once you have seen what it is.
                                if !servers.isEmpty || !unusedServers.isEmpty {
                                    Divider().padding(.vertical, 4)
                                    MCPDomainsSection(
                                        agent: agent,
                                        entries: MCPDomains.collect(seen: servers,
                                                                    configured: unusedServers.map(\.server),
                                                                    destinations: agent.otherDestinations))
                                }
                            }
                            .padding(.trailing, 6)
                        }
                    case .guardrails:
                        GuardrailsPane(store: monitor.guardrails, agentKey: agent.bundleID, agentName: agent.name,
                                       declared: profile?.tools.map(\.tool) ?? [],
                                       servers: Array(Set(servers.map(\.name) + unusedServers.map(\.server.name))).sorted(),
                                       focus: focusedGuardrailID)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        } label: {
            HStack(spacing: 6) {
                // Not lowercased: the title is already translated, and lowercasing a translated word is an English habit
// that German nouns don't survive. It is a no-op in Chinese, Japanese and Korean anyway.
                Text(L("%@ · %@ in %@", agent.name, ByteFormat.string(agent.total.total), window.title))
                if let profile, profile.requests > 0 {
                    Text("·").foregroundStyle(.tertiary)
                    Text(modelLine(profile)).foregroundStyle(.secondary)
                        .help(L("From inspected calls to %@", profile.providerName ?? L("the model provider")))
                    if profile.failures > 0 {
                        Text("· " + L("%lld failed", profile.failures)).foregroundStyle(TrafficColors.anomaly)
                    }
                }
            }
            .lineLimit(1)
        }
        .onChange(of: requestedPolicySection, initial: true) { _, section in
            guard let section else { return }
            // The allowlist is always visible in the left column; returning the right column to Destinations keeps
            // it in the normal overview instead of preserving a Guardrails tab from a previous deep link.
            focusedGuardrailID = section == .guardrails ? requestedGuardrailID : nil
            tab = Tab.policyLanding(section)
            consumeRequestedPolicySection()
        }
    }

    private var segmentedDetailPicker: some View {
        Picker(L("Show"), selection: $tab) { detailTabOptions }
            .compactSegmentedPicker()
            .labelsHidden()
            .controlSize(.small)
    }

    private var compactDetailPicker: some View {
        Picker(L("Show"), selection: $tab) { detailTabOptions }
            .pickerStyle(.menu)
            .labelsHidden()
            .controlSize(.small)
    }

    private var reviewDestinations: [AgentDestination] {
        guard policy.enabled else { return agent.otherDestinations }
        return agent.destinations.sorted { lhs, rhs in
            policyCoverage.uncoveredKeys.contains(lhs.policyKey) && !policyCoverage.uncoveredKeys.contains(rhs.policyKey)
        }
    }

    @ViewBuilder private var detailTabOptions: some View {
        let destinationCount = policy.enabled ? agent.destinations.count : agent.otherDestinations.count
        Text(L("Destinations (%lld)", destinationCount)).tag(Tab.destinations)
        Text(activity.isEmpty ? L("Tool calls") : L("Tool calls (%lld)", activity.count)).tag(Tab.calls)
        Text(toolCount > 0 ? L("Tools (%lld)", toolCount) : L("Tools")).tag(Tab.tools)
        let mcpCount = servers.count + unusedServers.count
        Text(mcpCount > 0 ? L("MCP servers (%lld)", mcpCount) : L("MCP servers")).tag(Tab.servers)
        Text(L("Guardrails")).tag(Tab.guardrails)
    }

    /// Tools declared to the model, plus everything configured on disk.
    private var toolCount: Int {
        (profile?.tools.count ?? 0) + workspaces.reduce(0) { $0 + $1.capabilities.filter { $0.kind != .permission }.count }
    }

    /// Capabilities of one kind, the agent's own configuration before any project's.
    private func capabilities(_ kind: AgentCapability.Kind) -> [AgentCapability] {
        let all = workspaces.flatMap { $0.capabilities }.filter { $0.kind == kind }
        var seen = Set<String>()
        return all.filter { seen.insert($0.name + ($0.detail ?? "")).inserted }
            .sorted { a, b in
                // The agent's own configuration first, then anything sensitive, then by name.
                if a.isProject != b.isProject { return !a.isProject }
                if a.isSensitive != b.isSensitive { return a.isSensitive }
                return a.name < b.name
            }
    }

    private func permissionSummary() -> String? {
        let rules = workspaces.flatMap { $0.capabilities }.filter { $0.kind == .permission }
        guard !rules.isEmpty else { return nil }
        let counts = Dictionary(grouping: rules, by: { $0.detail ?? "allow" }).mapValues(\.count)
        return ["allow", "ask", "deny"].compactMap { decision in
            counts[decision].map { "\($0) \(decision)" }
        }.joined(separator: " · ")
    }

    /// MCP servers configured for this agent that haven't been seen in traffic.
    private var unusedServers: [(server: MCPServerConfig, scope: String)] {
        let known = Set(servers.map(\.id))
        var seen = Set<String>()
        return workspaces.flatMap { workspace in
            workspace.mcpServers.map { (server: $0, scope: workspace.root) }
        }
        .filter { !known.contains($0.server.name.lowercased()) && seen.insert($0.server.name.lowercased()).inserted }
    }

    static func sectionTitle(_ kind: AgentCapability.Kind, count: Int) -> String {
        switch kind {
        case .skill: return L("Skills (%lld)", count)
        case .subagent: return L("Subagents (%lld)", count)
        case .command: return L("Slash commands (%lld)", count)
        case .hook: return L("Hooks (%lld)", count)
        case .plugin: return L("Plugins (%lld)", count)
        case .permission: return L("Permission rules (%lld)", count)
        case .instructions: return L("Instructions (%lld)", count)
        }
    }

    /// "claude-sonnet · 18 calls · 1.2M in / 24k out" from the agent's inspected requests.
    private func modelLine(_ profile: AgentProfile) -> String {
        var parts: [String] = []
        if let model = profile.models.max(by: { $0.requests < $1.requests })?.name {
            parts.append(profile.models.count > 1 ? "\(model) +\(profile.models.count - 1)" : model)
        }
        parts.append(profile.requests == 1 ? L("%lld call", profile.requests) : L("%lld calls", profile.requests))
        if !profile.usage.isEmpty {
            let input = Self.count(profile.usage.input), output = Self.count(profile.usage.output)
            parts.append(profile.usage.cacheRead > 0
                ? L("%@ tokens in / %@ out · %@ cached", input, output, Self.count(profile.usage.cacheRead))
                : L("%@ tokens in / %@ out", input, output))
        }
        return parts.joined(separator: " · ")
    }

    static func count(_ value: Int) -> String {
        switch value {
        case 1_000_000...: return String(format: "%.1fM", Double(value) / 1_000_000)
        case 10_000...: return "\(value / 1000)k"
        case 1_000...: return String(format: "%.1fk", Double(value) / 1000)
        default: return "\(value)"
        }
    }

    private func destinationRow(_ d: AgentDestination) -> some View {
        HStack(spacing: 6) {
            Image(systemName: d.isSensitive ? "exclamationmark.shield.fill" : d.isUnnamed ? "questionmark.circle" : "globe")
                .foregroundStyle(d.isSensitive ? TrafficColors.anomaly : d.isUnnamed ? FL.warning : .secondary)
            Text(d.label).lineLimit(1).truncationMode(.middle)
            if d.isUnnamed && d.label != d.ip { Text(d.ip).foregroundStyle(.secondary) }
            Text(d.protocols.joined(separator: ", ") + (d.ports.isEmpty ? "" : " · " + d.ports))
                .foregroundStyle(d.isSensitive ? TrafficColors.anomaly : .secondary).lineLimit(1)
            if !d.via.isEmpty {
                Text(L("via %@", d.via.prefix(2).joined(separator: ", ")))
                    .padding(.horizontal, 5).padding(.vertical, 1)
                    .background(.quaternary, in: Capsule())
                    .lineLimit(1)
                    .help(L("Opened by %@", d.via.joined(separator: ", ")))
            }
            Spacer()
            if policy.enabled && !policyUpdatePending, let status = policyCoverage.status(for: d), status != .allowed {
                Text(status == .mixed ? L("Partly allowed") : L("Not allowed"))
                    .font(.caption2.bold()).foregroundStyle(TrafficColors.anomaly)
                if !d.allowPattern.isEmpty && !policy.patterns.contains(d.allowPattern) {
                    Button(L("Allow")) {
                        var p = policy
                        p.patterns.append(d.allowPattern)
                        save(p)
                    }
                    .controlSize(.mini)
                    .help(L("Add %@ to %@'s allowlist", d.allowPattern, agent.name))
                }
            }
            Text("↑ \(ByteFormat.string(d.counters.bytesOut))  ↓ \(ByteFormat.string(d.counters.bytesIn))").monospacedDigit().foregroundStyle(.secondary)
        }
        .font(.caption)
    }
}

/// How often the model asked an agent to run each tool, from inspected LLM responses.
struct ToolUsage: Identifiable, Equatable, Sendable {
    var name: String
    var isMCP: Bool
    var count: Int
    var errors: Int
    var lastSummary: String?
    var lastAt: Date
    var id: String { name }

    /// Agent id → its tools, most used first.
    static func build(_ activities: [String: [ToolActivity]]) -> [String: [ToolUsage]] {
        activities.mapValues { list in
            var byName: [String: ToolUsage] = [:]
            for a in list.reversed() {   // oldest first, so "last" ends up newest
                var u = byName[a.call.displayName]
                    ?? ToolUsage(name: a.call.displayName, isMCP: a.call.mcpServer != nil, count: 0, errors: 0, lastSummary: nil, lastAt: a.at)
                u.count += 1
                if a.outcome == .error { u.errors += 1 }
                u.lastAt = a.at
                if let summary = a.call.summary { u.lastSummary = summary }
                byName[a.call.displayName] = u
            }
            return byName.values.sorted { ($0.count, $0.lastAt) > ($1.count, $1.lastAt) }
        }
    }
}

/// One tool call: what the model asked for, what came back, and the requests its tool made.
struct ToolActivityRow: View {
    let activity: ToolActivity
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            FullWidthDisclosureHeader(isExpanded: $expanded) {
                HStack(spacing: 6) {
                    outcomeIcon
                    Image(systemName: activity.call.mcpServer == nil ? "wrench.and.screwdriver" : "puzzlepiece.extension")
                        .foregroundStyle(FL.tool)
                    Text(activity.call.displayName).bold().lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                    Text(activity.at, format: .dateTime.hour().minute().second())
                        .monospacedDigit().foregroundStyle(.secondary)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            .accessibilityIdentifier("agents.detail.tool-call.\(activity.id)")
            .help(expanded ? L("Click to collapse") : L("Click to show more of the command and output"))
            if let summary = activity.call.summary ?? (activity.call.input.isEmpty ? nil : activity.call.input) {
                Text(summary).font(.caption.monospaced()).foregroundStyle(.primary.opacity(0.85))
                    .lineLimit(expanded ? 12 : 2).textSelection(.enabled)
            }
            if let result = activity.result, !result.output.isEmpty {
                Text(result.output.trimmingCharacters(in: .whitespacesAndNewlines))
                    .font(.caption.monospaced())
                    .foregroundStyle(result.isError ? TrafficColors.anomaly : .secondary)
                    .lineLimit(expanded ? 20 : 2).textSelection(.enabled)
                    .padding(.leading, 8)
                    .overlay(alignment: .leading) { Rectangle().fill(.quaternary).frame(width: 2) }
            }
            if !activity.requests.isEmpty {
                FlowLayout(spacing: 4, lineSpacing: 4) {
                    ForEach(activity.requests.prefix(4), id: \.exchangeID) { request in
                        HStack(spacing: 3) {
                            Text("→ \(request.method)")
                            Text(request.host).truncationMode(.middle)
                            if let status = request.status { Text(status.formatted()).monospacedDigit() }
                        }
                        .lineLimit(1)
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .frame(maxWidth: 240, alignment: .leading)
                        .background(.quaternary, in: Capsule())
                        .accessibilityElement(children: .combine)
                        .help("\(request.via.map { "\($0): " } ?? "")\(request.method) \(request.host)\(request.path)")
                    }
                    if activity.requests.count > 4 { Text("+\(activity.requests.count - 4)").foregroundStyle(.secondary) }
                }
            }
        }
        .font(.caption)
    }

    @ViewBuilder private var outcomeIcon: some View {
        switch activity.outcome {
        case .ok: Image(systemName: "checkmark.circle.fill").foregroundStyle(FL.good).help(L("Completed"))
        case .error: Image(systemName: "xmark.octagon.fill").foregroundStyle(TrafficColors.anomaly).help(L("The tool reported an error"))
        case .pending: Image(systemName: "circle.dotted").foregroundStyle(.secondary).help(L("No result seen yet"))
        }
    }
}

/// One tool an agent declared to the model, and how often the model asked for it.
struct DeclaredToolRow: View {
    let tool: DeclaredTool
    let used: Int

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: icon).foregroundStyle(used > 0 ? FL.tool : .secondary).frame(width: 14)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Text(tool.name).bold(used > 0)
                    if tool.kind != .function {
                        Text(tool.kind == .provider ? L("runs at the provider") : L("MCP server"))
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(.quaternary, in: Capsule())
                    }
                }
                if let detail = tool.detail, !detail.isEmpty {
                    Text(detail).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                }
            }
            Spacer(minLength: 8)
            Text(used > 0 ? "×\(used)" : L("unused")).monospacedDigit()
                .foregroundStyle(used > 0 ? .primary : .tertiary)
        }
        .font(.caption)
        .opacity(used > 0 ? 1 : 0.75)
        .help(tool.kind == .provider ? L("%@ runs on the provider's servers, not on this Mac", tool.name)
                                     : (tool.detail ?? tool.name))
    }

    private var icon: String {
        switch tool.kind {
        case .function: return "wrench.and.screwdriver"
        case .provider: return "cloud"
        case .mcpToolset: return "puzzlepiece.extension"
        }
    }
}

/// An MCP server: where it runs, what it offers, what was used, and what the agent allowed.
struct MCPServerRow: View {
    let server: MCPServerSummary

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: "puzzlepiece.extension").foregroundStyle(FL.tool)
                Text(server.name).bold()
                if let version = server.version { Text(version).foregroundStyle(.secondary) }
                Text(kindLabel)
                    .padding(.horizontal, 5).padding(.vertical, 1)
                    .background(.quaternary, in: Capsule())
                    .help(kindHelp)
                if server.authorized {
                    Image(systemName: "key.fill").foregroundStyle(.secondary).help(L("The agent sent the provider a token for this server"))
                }
                Spacer()
                if server.errors > 0 { Text(L("%lld failed", server.errors)).foregroundStyle(TrafficColors.anomaly) }
                Text(server.calls == 0 ? L("no calls seen")
                     : server.calls == 1 ? L("%lld call", server.calls) : L("%lld calls", server.calls))
                    .foregroundStyle(.secondary)
            }
            if let endpoint = server.endpoint {
                Text(endpoint).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            if let approval = server.approval {
                Text(L("Approval: %@", approval)).foregroundStyle(approval == "never" ? TrafficColors.anomaly : .secondary)
                    .help(approval == "never" ? L("The agent told the provider to run this server's tools without asking") : "")
            }
            if let allowed = server.allowedTools, !allowed.isEmpty {
                Text(L("Allowed: %@", allowed.joined(separator: " · "))).foregroundStyle(.secondary).lineLimit(2)
            }
            if !server.tools.isEmpty {
                Text(toolList).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(3)
                    .help(L("Tools this server offers; the ones with a count were called in this window"))
            }
        }
        .font(.caption)
    }

    private var kindLabel: String {
        switch server.kind {
        case .local: return L("local")
        case .remote: return L("remote")
        case .provider: return L("via provider")
        }
    }

    private var kindHelp: String {
        switch server.kind {
        case .local: return L("Runs as a process on this Mac, started by the agent")
        case .remote: return L("This Mac talks to it over HTTPS")
        case .provider: return L("The provider connects to it for the agent; that traffic never reaches this Mac")
        }
    }

    private var toolList: String {
        let names = server.tools.prefix(24).map { name in server.used[name].map { "\(name) ×\($0)" } ?? name }
        var list = names.joined(separator: " · ")
        if server.tools.count > 24 { list += " · " + L("+%lld more", server.tools.count - 24) }
        return list
    }
}

extension AgentCapability.Kind: CaseIterable {
    /// The order sections appear in the Tools tab.
    public static var allCases: [AgentCapability.Kind] { [.hook, .skill, .subagent, .command, .plugin, .instructions, .permission] }
}

/// One thing an agent is configured to do, read from its files on this Mac.
struct CapabilityRow: View {
    let capability: AgentCapability

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: icon).foregroundStyle(capability.isSensitive ? TrafficColors.anomaly : .secondary).frame(width: 14)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Text(capability.name).bold(capability.kind == .hook)
                    if capability.isProject {
                        Text(L("project")).padding(.horizontal, 5).padding(.vertical, 1).background(.quaternary, in: Capsule())
                    }
                }
                if let detail = capability.detail {
                    Text(detail).font(capability.kind == .hook ? .caption.monospaced() : .caption)
                        .foregroundStyle(capability.isSensitive ? TrafficColors.anomaly : .secondary)
                        .lineLimit(2).truncationMode(.middle)
                }
            }
            Spacer(minLength: 0)
        }
        .font(.caption)
        .help(capability.kind == .hook ? L("%@ — runs automatically when this event fires", capability.source)
                                       : capability.source)
    }

    private var icon: String {
        switch capability.kind {
        case .skill: return "book.closed"
        case .subagent: return "person.2"
        case .command: return "chevron.left.forwardslash.chevron.right"
        case .hook: return "bolt.horizontal.circle"
        case .plugin: return "shippingbox"
        case .permission: return "hand.raised"
        case .instructions: return "doc.text"
        }
    }
}

/// An MCP server an agent is configured to run, but which hasn't appeared in traffic.
struct ConfiguredServerRow: View {
    let server: MCPServerConfig
    let scope: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: "puzzlepiece.extension").foregroundStyle(.secondary)
                Text(server.name).bold()
                Text(server.url == nil ? L("local") : L("remote"))
                    .padding(.horizontal, 5).padding(.vertical, 1).background(.quaternary, in: Capsule())
                Spacer()
                Text(L("configured, no calls seen")).foregroundStyle(.secondary)
            }
            Text(server.url?.absoluteString ?? ([server.command].compactMap { $0 } + server.args).joined(separator: " "))
                .font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            Text(scope).font(.caption2).foregroundStyle(.tertiary)
        }
        .font(.caption)
        .opacity(0.85)
    }
}

/// Explains what Flowlight reads on disk, and puts the person in charge of when and where.
struct AgentSetupBar: View {
    let agent: String
    @ObservedObject private var store = AgentWorkspaceStore.shared
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if store.scanning {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(L("Reading agent configuration…")).foregroundStyle(.secondary)
                }
            } else if !store.hasScanned {
                Text(L("Flowlight can also list what %@ is set up with: its skills, subagents, slash commands, hooks and MCP servers. It reads those config files on this Mac and keeps only their names; nothing is sent anywhere.", agent))
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Button(L("Look for agent configuration")) { store.refresh(force: true) }
                    Button(L("Why?")) { openURL(Help.agentConfiguration) }.buttonStyle(.link)
                }
            } else {
                HStack(spacing: 8) {
                    Text(summary).foregroundStyle(.secondary)
                    Spacer()
                    if store.isStale { Text(L("out of date")).foregroundStyle(FL.warning) }
                    Button(L("Rescan")) { store.refresh(force: true) }.controlSize(.small)
                    Button(L("Add project folder…")) { pickFolder() }.controlSize(.small)
                }
                if !store.roots.isEmpty {
                    ForEach(store.roots, id: \.self) { root in
                        HStack(spacing: 4) {
                            Image(systemName: "folder").foregroundStyle(.secondary)
                            Text(root.path.replacingOccurrences(of: FileManager.default.homeDirectoryForCurrentUser.path, with: "~"))
                                .lineLimit(1).truncationMode(.middle)
                            Button { store.removeRoot(root) } label: { Image(systemName: "xmark.circle.fill") }
                                .buttonStyle(.plain).foregroundStyle(.secondary)
                                .accessibilityLabel(L("Stop scanning %@", root.lastPathComponent))
                        }
                        .font(.caption2)
                    }
                }
            }
        }
        .font(.caption)
    }

    private var summary: String {
        let folders = store.workspaces.count
        let when = store.scannedAt.map { $0.formatted(.relative(presentation: .named)) } ?? L("never")
        return folders == 1
            ? L("%lld configuration folder found · scanned %@", folders, when)
            : L("%lld configuration folders found · scanned %@", folders, when)
    }

    /// Project folders are opened through a picker, so macOS grants access to that folder alone.
    private func pickFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = L("Scan")
        panel.message = L("Pick a folder where your projects live. Flowlight looks for agent configuration inside it.")
        if panel.runModal() == .OK, let url = panel.url { store.addRoot(url) }
    }
}

enum Help {
    static let base = URL(string: "https://flowlight.xinbetween.com/docs/")!

    /// The documentation for one screen. The docs page is grouped the way the sidebar is, so this is a real
    /// mapping rather than a guess: each screen has a section named after it.
    static func forScreen(_ item: SidebarItem) -> URL {
        URL(string: "https://flowlight.xinbetween.com/docs/#\(item.helpAnchor)") ?? base
    }
    static let agentConfiguration = URL(string: "https://flowlight.xinbetween.com/docs/#agent-configuration")!
    static let faq = URL(string: "https://flowlight.xinbetween.com/docs/#faq")!
    static let privacy = URL(string: "https://flowlight.xinbetween.com/privacy/")!
    static let issues = URL(string: "https://github.com/xinbetween/flowlight/issues")!
}

/// Shown where inspected data would be, saying which of the three reasons there is nothing to show.
///
/// Telling someone to turn on a setting they already turned on is worse than saying nothing: it reads as the app
/// not knowing its own state, and it hides the step that would actually help. Inspection being on is not enough —
/// a command-line agent only goes through the proxy once its own shell has been pointed at it.
struct InspectionHint: View {
    @ObservedObject var inspection: InspectionController
    let agent: String
    /// The long form, for the "inspection is off" sentence: "the tool calls its model asks for".
    let what: String
    /// The short noun, for the other two: "tool calls".
    let subject: String
    /// Whether anything of this agent's has actually been decrypted in this window.
    var seen: Bool = false
    /// The model provider it has been talking to, when it has. Naming it turns "nothing arrived" into the
    /// actual finding: the agent reached its provider directly, past the proxy.
    var reaching: String?
    /// What to start again, and what to quit first.
    var bundleID: String = ""
    var appPath: String = ""
    @State private var confirmingRelaunch = false
    @State private var relaunchError: String?
    @EnvironmentObject private var nav: AppNavigation

    private var inspecting: Bool { inspection.enabled && inspection.running }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(message)
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if !inspecting {
                Button(L("Set up HTTPS inspection")) { nav.show(.inspect) }
                    .controlSize(.small)
            } else if !seen {
                HStack(spacing: 8) {
                    // Offered first, because when something else is starting the agents it is the only one of
                    // the three that changes anything: a new window is a shell no agent will ever descend from.
                    if let supervisor, supervisor.kind == .supervisor {
                        Button(L("Restart %@ Through the Proxy", supervisor.name)) { confirmingSupervisor = true }
                            .controlSize(.small)
                    }
                    if relaunchTarget != nil {
                        Button(L("Relaunch Through the Proxy")) { confirmingRelaunch = true }
                            .controlSize(.small)
                    }
                    Button(L("Open Inspected Terminal")) { nav.show(.inspect) }
                        .controlSize(.small)
                }
                if let relaunchError {
                    Text(relaunchError).font(.caption).foregroundStyle(FL.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(.bottom, 4)
        .confirmationDialog(L("Quit %@ and start it again through the proxy?", agent),
                            isPresented: $confirmingRelaunch, titleVisibility: .visible) {
            Button(L("Quit and Relaunch")) { relaunch() }
            Button(L("Cancel"), role: .cancel) { confirmingRelaunch = false }
        } message: {
            // The honest description of what this does, because it closes someone else's editor.
            Text(L("A program reads its proxy settings once, when it starts, so there is no way to route one that is already running. %@ is asked to quit — an unsaved document will refuse, and nothing is discarded — and started again with its HTTPS pointed at Flowlight.", agent))
        }
        .confirmationDialog(supervisor.map { L("Restart %@ through the proxy?", $0.name) } ?? "",
                            isPresented: $confirmingSupervisor, titleVisibility: .visible) {
            Button(L("Restart and End Its Sessions"), role: .destructive) { restartSupervisor() }
            Button(L("Cancel"), role: .cancel) { confirmingSupervisor = false }
        } message: {
            // Said outright, because it is the part someone would only discover by losing work to it.
            Text(L("%@ starts %@, so the proxy settings have to reach %@ rather than a new window — a shell opened now would never be any agent's parent. Restarting it ends every session it is currently running, including this one. It is started again with the same command and its HTTPS pointed at Flowlight.",
                   supervisor?.name ?? "", agent, supervisor?.name ?? ""))
        }
    }

    /// What is actually starting this agent, when it is something other than a terminal.
    ///
    /// Looked up from a live process rather than from the traffic rows: the question is what will start the
    /// *next* agent, which a pid from an old flow cannot answer.
    private var supervisor: AgentLauncher.Launcher? {
        guard let pid = ProxyRelaunch.runningPID(bundleID: bundleID, name: agent) else { return nil }
        let launcher = ProxyRelaunch.launcher(forAgentPID: pid)
        // A terminal is not a supervisor, but knowing which one it is means the relaunch opens there instead
        // of in Terminal.app.
        ProxyRelaunch.rememberTerminal(launcher)
        return launcher
    }

    private func restartSupervisor() {
        confirmingSupervisor = false
        relaunchError = nil
        guard let supervisor else { return }
        if let error = ProxyRelaunch.restartSupervisor(supervisor, environment: inspection.proxyEnvironment) {
            relaunchError = error.localizedDescription
        }
    }

    /// What starting this agent again would mean, if anything. An agent Flowlight only ever saw as traffic —
    /// no path, no name it recognises — has nothing to relaunch, and the terminal is the way in.
    @State private var confirmingSupervisor = false

    private var relaunchTarget: ProxyRelaunch.Target? {
        ProxyRelaunch.target(bundleID: bundleID, name: agent, appPath: appPath)
    }

    private func relaunch() {
        confirmingRelaunch = false
        relaunchError = nil
        guard let relaunchTarget else { return }
        ProxyRelaunch.relaunch(relaunchTarget, bundleID: bundleID, name: agent,
                               environment: inspection.proxyEnvironment, proxyURL: inspection.proxyURL) { error in
            Task { @MainActor in relaunchError = error?.localizedDescription }
        }
    }

    private var message: String {
        if AgentCatalog.knownAgent(bundleID: bundleID, appName: agent) == AgentCatalog.pi, !seen {
            return L("Inspect shows %@ requests that reach Flowlight’s HTTPS proxy. Review Inspect setup for your provider or launcher.", agent)
        }
        if !inspecting {
            return L("Flowlight sees %@'s connections, but not what's inside them. Turn on HTTPS inspection to see %@.", agent, what)
        }
        if !seen {
            guard let reaching else {
                return L("HTTPS inspection is on, but nothing of %@'s has gone through it in this window. A command-line agent has to be started with the proxy set in its own shell — Inspect › Open Inspected Terminal.", agent)
            }
            // The traffic is right there in the table above, which is what makes the empty tab look like a bug.
            return L("%1$@ reached %2$@ directly, not through the proxy, so there was nothing to read. Tool calls are taken from the model's own replies, and those arrived encrypted. A command-line agent only uses the proxy if it was started with it set in its own shell — Inspect › Open Inspected Terminal, then run %1$@ from there.", agent, reaching)
        }
        return L("No %@ in this window. Flowlight is decrypting %@'s traffic; its model just hasn't asked for any.", subject, agent)
    }
}
