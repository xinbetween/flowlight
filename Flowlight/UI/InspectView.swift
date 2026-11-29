import SwiftUI

/// HTTPS inspection: setup while it's off, then the decrypted requests and the tool calls read from them.
struct InspectView: View {
    @EnvironmentObject var monitor: TrafficMonitor

    var body: some View {
        InspectContent(inspection: monitor.inspection, plugins: monitor.plugins)
    }
}

struct InspectExchangeQuery: Sendable {
    var since: Date
    var until: Date? = nil
    var search = ""
    var focus: FocusScope = .none
    var app: String? = nil
    var apps: [String] = []
    var host: String? = nil
    var hostIncludesSubdomains = true
    var includeAttributedChildren = false
    var agentParent: String? = nil
    var mcpServer: String? = nil
    var potentialHarmOnly = false

    var needsSupportingRows: Bool {
        if !search.isEmpty { return true }
        if agentParent?.isEmpty == false { return true }
        return (app?.isEmpty == false || !apps.isEmpty)
            && (includeAttributedChildren || mcpServer?.isEmpty == false)
    }

    func load(from database: TrafficDatabase) throws -> [HTTPExchange] {
        try database.exchanges(
            since: since, search: search, focus: focus, app: app, apps: apps, host: host,
            hostIncludesSubdomains: hostIncludesSubdomains,
            includeAttributedChildren: includeAttributedChildren,
            agentParent: agentParent, mcpServer: mcpServer,
            potentialHarmOnly: potentialHarmOnly, until: until
        )
    }

    func loadSupportingRows(from database: TrafficDatabase) throws -> [HTTPExchange] {
        var query = self
        // Support tool links across search and risk filters without broadening the visible list.
        query.search = ""
        query.potentialHarmOnly = false
        let visible = try query.load(from: database)
        let roots: [String]
        if let agentParent, !agentParent.isEmpty {
            roots = [agentParent]
        } else if includeAttributedChildren || mcpServer != nil {
            roots = ([app].compactMap { $0 } + apps).filter { !$0.isEmpty }
        } else {
            roots = []
        }
        guard !roots.isEmpty else { return visible }

        // A child request's initiating tool call is recorded on a root agent's LLM exchange, which naturally has
        // a different app, host and MCP scope. These rows support linking only; `exchanges` remains the visible list.
        var linked = visible
        var includedIDs = Set(visible.compactMap(\.id))
        for root in Set(roots).sorted() {
            for exchange in try database.exchanges(since: since, app: root, until: until) {
                if let id = exchange.id, !includedIDs.insert(id).inserted { continue }
                linked.append(exchange)
            }
        }
        return linked
    }
}

enum InspectScopeSummary {
    static func text(appName: String?, host: String?, potentialHarmOnly: Bool) -> String {
        var parts: [String] = []
        if let appName { parts.append(L("Showing only traffic from %@", appName)) }
        if let host { parts.append(L("Showing only traffic to %@", host)) }
        if potentialHarmOnly { parts.append(L("Showing only requests with medium or high potential harm")) }
        return parts.joined(separator: " · ")
    }
}

private struct InspectContent: View {
    @EnvironmentObject var monitor: TrafficMonitor
    @EnvironmentObject var focus: FocusStore
    @EnvironmentObject var nav: AppNavigation
    @ObservedObject var inspection: InspectionController
    @ObservedObject var plugins: PluginStore
    @State private var exchanges: [HTTPExchange] = []
    @State private var links: [Int64: ToolCallLinks.Link] = [:]
    @State private var results: [String: ToolResult] = [:]
    @State private var selection: HTTPExchange.ID?
    @State private var requestedExchangeID: Int64?
    @State private var search = ""
    /// Scoped to one app or one destination, arrived at from a row elsewhere. Shown as a chip beside the list so
    /// it is as visible and as removable as a search term, which is what the search field was chosen for.
    @State private var scopeApp: (id: String, name: String)?
    @State private var scopeAppIDs: [String] = []
    @State private var scopeAppName: String?
    @State private var scopeHost: String?
    @State private var scopeHostIncludesSubdomains = true
    @State private var scopeIncludesChildren = false
    @State private var scopeAgentParent: String?
    @State private var scopeMCPServer: String?
    @State private var potentialHarmOnly = false
    @State private var assessments: [Int64: RiskAssessment] = [:]
    @State private var pluginFindings: [Int64: [PluginFinding]] = [:]
    @State private var window: AgentWindow = .day
    @State private var fixedInterval: DateInterval?
    @State private var fixedRequestID: UUID?
    @State private var showSetup = false
    /// Plugin-originated guardrails are reviewed before they become settings.
    @State private var guardrailReview: GuardrailReview?
    /// Plugin-originated network rules are reviewed in the normal rule editor.
    @State private var ruleReview: RuleReview?
    /// A rule plus safe, temporary captured context waiting in the mock editor.
    @State private var mockDraft: MockRuleDraft?
    /// A rewrite rule plus safe, temporary captured context waiting in the rewrite editor.
    @State private var rewriteDraft: RewriteRuleDraft?
    /// A response-transform rule is created only after its selected exchange's stored response has been read.
    @State private var responseTransformDraft: ResponseTransformDraft?
    /// Setup was opened to look at one contextual policy editor, so it opens on that section.
    @State private var openMocks = false
    @State private var openRewrites = false
    @State private var openResponseTransforms = false
    @State private var policyMock: MockRule?
    @State private var policyRewrite: RewriteRule?
    @State private var policyResponseTransform: ResponseTransformRule?
    @State private var showPlugins = false

    private var capabilities: ProductCapabilities { .current }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let fixedInterval { fixedWindow(fixedInterval) }
            if (showSetup || (!inspection.enabled && fixedInterval == nil)) && !DemoData.isEnabled {
                ScrollView {
                    InspectionSetup(inspection: inspection, openMocks: openMocks, openRewrites: openRewrites,
                                    openResponseTransforms: openResponseTransforms,
                                    retryPolicy: monitor.retryRulePackSynchronization,
                                    done: { showSetup = false })
                        .padding(.bottom, 20)
                }
            } else {
                statusBar
                scopeChip
                if exchanges.isEmpty {
                    ContentUnavailableView {
                        Label(L("Nothing inspected yet"), systemImage: "lock.open.display")
                    } description: {
                        VStack(spacing: 10) {
                            if fixedInterval != nil {
                                Text(L("No inspected requests match this time range and scope."))
                            } else if !capabilities.automaticExternalAppConfiguration {
                                Text(L("Open Setup to route an app or a Terminal session through Flowlight. Only requests routed through the proxy and captured in this scope appear here."))
                            } else {
                                Text(L("Apps that follow the system proxy — browsers, most Mac apps — appear here on their own. Command-line agents don't: they need the environment from an inspected Terminal."))
                            }
                            if let diagnosis = inspection.diagnosis {
                                Text(diagnosis)
                                    .font(.callout)
                                    .foregroundStyle(inspection.diagnosisIsGood ? .secondary : FL.warning)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .frame(maxWidth: 460)
                    } actions: {
                        if capabilities.automaticExternalAppConfiguration {
                            Button(L("Open Inspected Terminal")) { inspection.openInspectedTerminal() }
                        }
                        Button(L("Check Setup")) { Task { await inspection.checkSetup() } }
                    }
                    .frame(maxHeight: .infinity)
                    .task { if inspection.diagnosis == nil { await inspection.checkSetup() } }
                } else {
                    HSplitView {
                        table.frame(minWidth: 520, maxHeight: .infinity)
                        detail.padding(.leading, 12).frame(minWidth: 340, idealWidth: 440, maxWidth: 480, maxHeight: .infinity)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .padding()
        .navigationTitle(L("Inspect"))
        // Inspection is off by default, so an empty list means either "nothing happened" or "nothing is being
        // decrypted". Only one of those is worth acting on.
        .navigationSubtitle(navigationStatus)
        .searchable(text: $search, placement: .flowlightToolbar, prompt: Text(L("Host, path, app, tool or anything in a body")))
        .mainPageActions(for: .inspect) {
            Button { showPlugins = true } label: {
                Label(capabilities.providerProfiles ? L("Plugins & Providers") : L("Inspection Plugins"),
                      systemImage: "puzzlepiece.extension")
            }
            .help(capabilities.providerProfiles ? L("Manage inspection plugins and local provider profiles")
                                            : L("Manage built-in inspection plugins and their findings"))
            .accessibilityIdentifier("inspect.plugins")
        }
        .sheet(isPresented: $showPlugins) {
            PluginSettingsView(plugins: plugins, providerProfiles: monitor.providerProfiles)
        }
        .onChange(of: nav.inspectRequest, initial: true) {
            guard let request = nav.inspectRequest else { return }
            if fixedInterval != nil || request.interval != nil { clearLoadedExchanges() }
            search = request.search
            scopeApp = request.appID.map { (id: $0, name: request.appName ?? $0) }
            scopeAppIDs = request.appIDs
            scopeAppName = request.appName ?? (request.appIDs.isEmpty ? nil : request.appIDs.joined(separator: ", "))
            scopeHost = request.host
            scopeHostIncludesSubdomains = request.hostIncludesSubdomains
            scopeIncludesChildren = request.includeAttributedChildren
            scopeAgentParent = request.agentParent
            scopeMCPServer = request.mcpServer
            potentialHarmOnly = request.potentialHarmOnly
            window = request.window
            fixedInterval = request.interval
            fixedRequestID = request.interval == nil ? nil : request.id
            requestedExchangeID = request.exchangeID
            if request.interval != nil { showSetup = false }
            if request.opensSetup {
                openMocks = false
                openRewrites = false
                openResponseTransforms = false
                showSetup = true
            }
            if let section = request.policySection {
                showSetup = true
                openMocks = section == .mocks
                openRewrites = section == .requestRewrites
                openResponseTransforms = section == .responseTransforms
                if let policyID = request.policyID {
                    switch section {
                    case .mocks:
                        policyMock = inspection.mockRules.first { $0.id == policyID }
                    case .requestRewrites:
                        policyRewrite = inspection.rewriteRules.first { $0.id == policyID }
                    case .responseTransforms:
                        policyResponseTransform = inspection.responseTransformRules.first { $0.id == policyID }
                    }
                }
            }
            nav.inspectRequest = nil
        }
        .onChange(of: monitor.localRiskVersion) {
            // A retained finding is deliberately hidden when the feature is off. Do not leave the visible filter
            // applied then, or a person would see an unexplained empty request list.
            if !LocalRiskSettings.isActive { potentialHarmOnly = false }
        }
        .sheet(item: $guardrailReview) { review in
            GuardrailReviewSheet(review: review) { monitor.guardrails.save($0) }
        }
        .sheet(item: $ruleReview) { review in
            RuleEditor(rule: review.rule, isNew: true) { monitor.rules.save($0) }
        }
        .sheet(item: $mockDraft) { draft in
            MockRuleEditor(rule: draft.rule, isNew: true, draft: draft) { inspection.mockRules.append($0) }
        }
        .sheet(item: $rewriteDraft) { draft in
            RewriteRuleEditor(rule: draft.rule, isNew: true, draft: draft) { inspection.rewriteRules.append($0) }
        }
        .sheet(item: $responseTransformDraft) { draft in
            ResponseTransformRuleEditor(rule: draft.rule, isNew: true, draft: draft) { inspection.responseTransformRules.append($0) }
        }
        .sheet(item: $policyMock) { rule in
            MockRuleEditor(rule: rule, isNew: false) { saved in
                guard let index = inspection.mockRules.firstIndex(where: { $0.id == saved.id }) else { return }
                inspection.mockRules[index] = saved
            }
        }
        .sheet(item: $policyRewrite) { rule in
            RewriteRuleEditor(rule: rule, isNew: false) { saved in
                guard let index = inspection.rewriteRules.firstIndex(where: { $0.id == saved.id }) else { return }
                inspection.rewriteRules[index] = saved
            }
        }
        .sheet(item: $policyResponseTransform) { rule in
            ResponseTransformRuleEditor(rule: rule, isNew: false) { saved in
                guard let index = inspection.responseTransformRules.firstIndex(where: { $0.id == saved.id }) else {
                    return
                }
                inspection.responseTransformRules[index] = saved
            }
        }
        .task(id: loadKey) { [key = loadKey] in
            // Coalesce bursts of new exchanges.
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            await load(key)
        }
    }

    private var loadKey: LoadKey {
        LoadKey(version: monitor.inspectionVersion, localRiskVersion: monitor.localRiskVersion,
                pluginVersion: plugins.version, search: search, window: window, interval: fixedInterval,
                fixedRequestID: fixedRequestID, enabled: inspection.enabled, potentialHarmOnly: potentialHarmOnly,
                focus: focus.scope, app: scopeApp?.id, apps: scopeAppIDs, host: scopeHost,
                hostIncludesSubdomains: scopeHostIncludesSubdomains, includeChildren: scopeIncludesChildren,
                parent: scopeAgentParent, mcp: scopeMCPServer)
    }

    private struct LoadKey: Equatable {
        var version: Int; var localRiskVersion: Int; var pluginVersion: Int; var search: String; var window: AgentWindow
        var interval: DateInterval?; var fixedRequestID: UUID?; var enabled: Bool; var potentialHarmOnly: Bool
        var focus: FocusScope; var app: String?; var apps: [String]; var host: String?
        var hostIncludesSubdomains: Bool; var includeChildren: Bool; var parent: String?; var mcp: String?
    }

    private func canModifyResponse(_ exchange: HTTPExchange) -> Bool {
        ProductCapabilities.current.responseTransforms
            && !DemoData.isEnabled && exchange.note == nil && exchange.mockRule == nil
            && exchange.status != nil && !exchange.responseTruncated
    }

    private func prepareMock(from exchange: HTTPExchange) {
        Task {
            let bodies: (request: Data, response: Data)?
            if let id = exchange.id {
                bodies = try? await monitor.read { try $0.exchangeBodies(id: id) }
            } else {
                bodies = nil
            }
            mockDraft = MockRuleDraft(exchange: exchange, requestBody: bodies?.request, responseBody: bodies?.response)
        }
    }

    private func prepareResponseTransform(from exchange: HTTPExchange) {
        Task {
            let body: Data?
            if let id = exchange.id {
                body = try? await monitor.read { try $0.exchangeBodies(id: id)?.response }
            } else {
                body = nil
            }
            responseTransformDraft = ResponseTransformDraft(exchange: exchange, responseBody: body)
        }
    }

    private func reviewPluginAction(_ action: PluginSuggestedAction, for exchange: HTTPExchange) {
        switch action.kind {
        case .guardrail:
            guard let guardrail = action.guardrail else { return }
            guardrailReview = GuardrailReview(action: action, guardrail: guardrail)
        case .networkRule:
            guard let rule = action.networkRule else { return }
            ruleReview = RuleReview(rule: rule)
        case .mockResponse:
            guard let suggestion = action.mock else { return }
            Task {
                let bodies: (request: Data, response: Data)?
                if let id = exchange.id {
                    bodies = try? await monitor.read { try $0.exchangeBodies(id: id) }
                } else {
                    bodies = nil
                }
                var draft = MockRuleDraft(exchange: exchange, requestBody: bodies?.request, responseBody: bodies?.response)
                draft.rule.apply(suggestion)
                mockDraft = draft
            }
        case .requestRewrite:
            guard let suggestion = action.rewrite else { return }
            var rule = RewriteRule(name: suggestion.name, host: suggestion.host, path: suggestion.path, method: suggestion.method,
                                   headers: suggestion.headers, body: suggestion.body)
            if rule.host.isEmpty { rule.host = exchange.host }
            if rule.path.isEmpty { rule.path = exchange.path.split(separator: "?", maxSplits: 1).first.map(String.init) ?? "/" }
            if rule.method.isEmpty { rule.method = exchange.method }
            rewriteDraft = RewriteRuleDraft(exchange: exchange, rule: rule)
        case .responseTransform:
            guard ProductCapabilities.current.responseTransformMode == .script,
                  let suggestion = action.responseTransform else { return }
            Task {
                let body: Data?
                if let id = exchange.id {
                    body = try? await monitor.read { try $0.exchangeBodies(id: id)?.response }
                } else {
                    body = nil
                }
                var draft = ResponseTransformDraft(exchange: exchange, responseBody: body)
                draft.rule.apply(suggestion)
                responseTransformDraft = draft
            }
        }
    }

    private func load(_ key: LoadKey) async {
        let query = InspectExchangeQuery(
            since: key.interval?.start ?? Date().addingTimeInterval(-key.window.interval), until: key.interval?.end,
            search: key.search, focus: key.focus, app: key.app, apps: key.apps, host: key.host,
            hostIncludesSubdomains: key.hostIncludesSubdomains, includeAttributedChildren: key.includeChildren,
            agentParent: key.parent, mcpServer: key.mcp, potentialHarmOnly: key.potentialHarmOnly
        )
        let loaded = (try? await monitor.read { try query.load(from: $0) }) ?? []
        guard !Task.isCancelled, key == loadKey else { return }
        let ids = loaded.compactMap(\.id)
        let risk = (try? await monitor.read {
            try $0.localRiskAssessments(exchangeIDs: ids)
        }) ?? [:]
        let findings = (try? await monitor.read {
            try $0.pluginFindings(exchangeIDs: ids)
        }) ?? [:]
        let all = query.needsSupportingRows
            ? ((try? await monitor.read { try query.loadSupportingRows(from: $0) }) ?? [])
            : loaded
        guard !Task.isCancelled, key == loadKey else { return }
        assessments = risk
        pluginFindings = findings
        exchanges = loaded
        if let requestedExchangeID {
            self.requestedExchangeID = nil
            if selection == nil, ids.contains(requestedExchangeID) {
                selection = requestedExchangeID
            }
        } else if selection == nil, let wanted = UserDefaults.standard.string(forKey: "FLInspectSelect"), !wanted.isEmpty {
            // Keep the published screenshot deterministic when there is no navigation target.
            selection = exchanges.first { $0.host.localizedCaseInsensitiveContains(wanted) }?.id
        }
        links = ToolCallLinks.link(all)
        var found: [String: ToolResult] = [:]
        for e in all { for r in e.toolResults where found[r.callID] == nil { found[r.callID] = r } }
        results = found
    }

    private func clearLoadedExchanges() {
        exchanges = []
        links = [:]
        results = [:]
        assessments = [:]
        pluginFindings = [:]
        selection = nil
        requestedExchangeID = nil
    }

    private func fixedWindow(_ interval: DateInterval) -> some View {
        let format = Date.FormatStyle.dateTime.year().month(.abbreviated).day().hour()
            .minute(.twoDigits).second(.twoDigits).timeZone()
        return HStack(spacing: 6) {
            Label(L("Window"), systemImage: "calendar").foregroundStyle(.secondary)
            Text("\(interval.start.formatted(format)) – \(interval.end.formatted(format))")
                .monospacedDigit()
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("inspect.fixedWindow")
            Button {
                clearLoadedExchanges()
                fixedInterval = nil
                fixedRequestID = nil
            } label: {
                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L("Clear"))
            .help(L("Clear"))
        }
        .font(.callout)
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
    }

    private var statusBar: some View {
        HStack(spacing: 10) {
            Circle().fill(DemoData.isEnabled || inspection.running && inspection.trusted ? FL.good : FL.warning).frame(width: 8, height: 8)
            Text(statusText).font(.callout)
            // A mock left on looks exactly like an agent misbehaving, so it says so on every screen that shows
            // inspected traffic, not only in the setup page where it was switched on.
            if !DemoData.isEnabled, inspection.activeMockRules > 0 {
                Button { openMocks = true; showSetup = true } label: {
                    Label(inspection.activeMockRules == 1 ? L("1 mock rule on")
                                                          : L("%lld mock rules on", inspection.activeMockRules),
                          systemImage: "wand.and.stars")
                }
                .buttonStyle(.plain).font(.callout.bold()).foregroundStyle(FL.tool)
                .help(L("Flowlight is answering some requests itself instead of forwarding them. Click to review the rules."))
            }
            Spacer()
            Toggle(isOn: $potentialHarmOnly) {
                Label(L("Potential harm"), systemImage: "exclamationmark.triangle")
            }
            .toggleStyle(.button)
            .disabled(!LocalRiskSettings.isActive)
            .help(LocalRiskSettings.isActive ? L("Show only medium and high local risk assessments")
                                             : L("Turn on Local risk analysis in History or Settings to use this filter"))
            if fixedInterval == nil {
                Picker(L("Window"), selection: $window) {
                    ForEach(AgentWindow.allCases) { Text($0.title).tag($0) }
                }
                .compactSegmentedPicker()
                .labelsHidden()
                .accessibilityLabel(L("Inspection time window"))
                .accessibilityValue(window.title)
                .accessibilityIdentifier("inspect.window")
            }
            if !DemoData.isEnabled {
                if capabilities.automaticExternalAppConfiguration {
                    Button(L("Open Inspected Terminal")) { inspection.openInspectedTerminal() }
                        .help(L("A Terminal window whose agents and tools go through Flowlight"))
                }
                Button(L("Setup…")) { openMocks = false; showSetup = true }
            }
        }
    }

    private var navigationStatus: String {
        guard inspection.enabled else { return L("Off") }
        guard inspection.running else { return L("Starting…") }
        return capabilities.automaticSystemProxy ? L("Decrypting · %lld shown", exchanges.count)
                                                 : L("Proxy listening · %lld shown", exchanges.count)
    }

    private var statusText: String {
        if DemoData.isEnabled { return L("Demo data: a synthetic Claude Code session, decrypted by the local proxy") }
        guard inspection.enabled else { return L("HTTPS inspection is off") }
        guard inspection.running, let port = inspection.port else { return L("Starting the proxy…") }
        var parts = [L("Proxy on 127.0.0.1:%lld", Int(port))]
        if !inspection.trusted { parts.append(L("certificate not trusted yet")) }
        if capabilities.automaticSystemProxy {
            parts.append(inspection.scope == .agents ? L("decrypting AI agents only") : L("decrypting every app"))
            if inspection.systemProxyOn { parts.append(L("system proxy on")) }
        }
        return parts.joined(separator: " · ")
    }

    /// The scope arrived at from another screen, shown so it can be seen and dropped. Without it a filtered list
    /// is indistinguishable from a quiet one, which is the way this feature first went wrong.
    @ViewBuilder private var scopeChip: some View {
        if scopeApp != nil || !scopeAppIDs.isEmpty || scopeHost != nil || potentialHarmOnly {
            HStack(spacing: 6) {
                Image(systemName: "line.3.horizontal.decrease.circle.fill").foregroundStyle(.tint)
                Text(InspectScopeSummary.text(
                    appName: scopeApp?.name ?? scopeAppName,
                    host: scopeHost,
                    potentialHarmOnly: potentialHarmOnly
                ))
                .font(.callout)
                .help(scopeApp.map { L("Exact application scope: %@", $0.id) } ?? L("Structured inspection scope"))
                .accessibilityIdentifier("inspect.scope")
                Button {
                    scopeApp = nil
                    scopeAppIDs = []
                    scopeAppName = nil
                    scopeHost = nil
                    scopeHostIncludesSubdomains = true
                    scopeIncludesChildren = false
                    scopeAgentParent = nil
                    scopeMCPServer = nil
                    potentialHarmOnly = false
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help(L("Show every inspected request again"))
                Spacer()
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
        }
    }

    private var table: some View {
        Table(exchanges, selection: $selection) {
            TableColumn(L("Time")) { e in
                Text(e.started, format: .dateTime.hour().minute().second()).monospacedDigit().foregroundStyle(.secondary)
            }
            .width(min: 70, ideal: 76)
            TableColumn(L("App")) { e in
                VStack(alignment: .leading, spacing: 1) {
                    Text(e.agentName ?? e.appName).lineLimit(1)
                    if let via = e.via {
                        Text(L("via %@", via)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
            }
            .width(min: 80, ideal: 104)
            TableColumn(L("Request")) { e in
                VStack(alignment: .leading, spacing: 1) {
                    if e.note != nil {
                        Label(L("Not inspected: %@", e.host), systemImage: "lock").foregroundStyle(FL.warning).lineLimit(1)
                    } else {
                        HStack(spacing: 5) {
                            Text("\(e.method) \(e.host)").lineLimit(1)
                            if e.mockRule != nil {
                                Label(L("Mocked"), systemImage: "wand.and.stars").font(.caption2.bold()).foregroundStyle(FL.tool)
                                    .labelStyle(.titleAndIcon)
                                    .help(L("Flowlight answered this itself; the request never reached %@", e.host))
                            }
                            if let guardrail = e.guardrail {
                                Label(L("Guarded"), systemImage: "shield.lefthalf.filled").font(.caption2.bold())
                                    .foregroundStyle(.teal).labelStyle(.titleAndIcon)
                                    .help(L("A guardrail changed this request before it left: %@",
                                            InspectionPolicyReference.display(guardrail)))
                            }
                            if let rewrite = e.requestRewrite {
                                Label(L("Request changed before sending"), systemImage: "slider.horizontal.3")
                                    .font(.caption2.bold()).foregroundStyle(FL.tool).labelStyle(.titleAndIcon)
                                    .help(InspectionPolicyReference.display(rewrite))
                            }
                            if let transform = e.responseTransform {
                                Label(L("Response modified"), systemImage: "arrow.left.arrow.right").font(.caption2.bold())
                                    .foregroundStyle(.purple).labelStyle(.titleAndIcon)
                                    .help(L("%@ answered, then Flowlight changed the response using %@ before the app received it",
                                            e.host, InspectionPolicyReference.display(transform)))
                            }
                        }
                        Text(e.path).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    }
                }
            }
            .width(min: 150, ideal: 220)
            TableColumn(L("Potential harm")) { e in
                RiskBadge(assessment: e.id.flatMap { assessments[$0] })
            }
            .width(min: 76, ideal: 96)
            TableColumn(L("Plugins")) { e in
                PluginFindingBadge(findings: e.id.flatMap { pluginFindings[$0] } ?? [])
            }
            .width(min: 58, ideal: 68)
            TableColumn(L("Status")) { e in
                Text(e.status.map(String.init) ?? "–").monospacedDigit()
                    .foregroundStyle((e.status ?? 0) >= 400 ? FL.critical : .primary)
            }
            .width(min: 40, ideal: 46)
            TableColumn(L("Size")) { e in
                Text(ByteFormat.string(Int64(e.requestSize + e.responseSize))).monospacedDigit().foregroundStyle(.secondary)
            }
            .width(min: 60, ideal: 68)
            TableColumn(L("Tool calls")) { e in
                if !e.toolCalls.isEmpty {
                    Text(e.toolCalls.map(\.displayName).joined(separator: ", ")).lineLimit(1).foregroundStyle(FL.tool)
                } else if let id = e.id, let link = links[id] {
                    Text("← \(link.call.displayName): \(link.call.summary ?? "")").lineLimit(1).foregroundStyle(.secondary)
                        .help(L("Made by the tool the model asked for: %@", link.call.summary ?? link.call.input))
                }
            }
            .width(min: 80, ideal: 150)
        }
        .contextMenu(forSelectionType: HTTPExchange.ID.self) { ids in
            if !DemoData.isEnabled, let id = ids.first, let e = exchanges.first(where: { $0.id == id }), e.note == nil {
                Button(L("Mock This Endpoint…")) { prepareMock(from: e) }
                if canModifyResponse(e) {
                    Button(L("Modify This Response…")) { prepareResponseTransform(from: e) }
                }
                Divider()
                // Inspect is the one screen that can offer a URL rather than a whole host, because it is the one
                // place the path was ever visible.
                Button(L("Block This Endpoint…")) {
                    var rule = RuleStore.block(app: e.bundleID, destination: e.host,
                                               name: L("Block %@", "\(e.method) \(e.host)\(e.path.split(separator: "?").first.map(String.init) ?? "")"))
                    rule.path = e.path.split(separator: "?").first.map(String.init) ?? "/"
                    rule.method = e.method
                    nav.writeRule(rule)
                }
                RuleMenuItems(app: (e.bundleID, e.appName), host: e.host)
            }
        }
    }

    @ViewBuilder private var detail: some View {
        if let selected = exchanges.first(where: { $0.id == selection }) {
            ExchangeDetail(exchange: selected, assessment: selected.id.flatMap { assessments[$0] },
                           pluginFindings: selected.id.flatMap { pluginFindings[$0] } ?? [],
                           cause: selected.id.flatMap { links[$0] }, results: results, highlight: search,
                           mockThis: DemoData.isEnabled ? nil : { prepareMock(from: selected) },
                           modifyResponse: canModifyResponse(selected) ? { prepareResponseTransform(from: selected) } : nil,
                           reviewPluginAction: { reviewPluginAction($0, for: selected) })
                .id(selected.id)
        } else {
            ContentUnavailableView(L("Select a request"), systemImage: "doc.text.magnifyingglass")
        }
    }
}

/// Setup: one switch that does everything, with the details tucked away for people who want them.
private struct InspectionSetup: View {
    @ObservedObject var inspection: InspectionController
    var openMocks = false
    var openRewrites = false
    var openResponseTransforms = false
    var retryPolicy: () -> Void
    var done: () -> Void
    @State private var newPattern = ""
    @State private var confirmRemove = false
    @State private var showAdvanced = false
    @State private var showMocks = false
    @State private var showRewrites = false
    @State private var showResponseTransforms = false
    @State private var confirmTurnOn = false
    private var capabilities: ProductCapabilities { .current }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: "lock.open.display").font(.system(size: 34)).foregroundStyle(FL.accent)
                VStack(alignment: .leading, spacing: 6) {
                    Text(L("HTTPS inspection")).font(.title2.bold())
                    Text(L("Inspect HTTP requests and responses for applications routed through Flowlight, including supported model tool calls. Flowlight uses a local proxy and a certificate authority created on this Mac. Inspection is off by default, and recorded data is stored locally."))
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }

            GroupBox {
                VStack(alignment: .leading, spacing: 10) {
                    Toggle(isOn: Binding(get: { inspection.enabled }, set: { wanted in
                        if wanted { confirmTurnOn = true } else { inspection.setEnabled(false) }
                    })) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(L("Turn on HTTPS inspection")).font(.headline)
                            Text(capabilities.automaticSystemProxy
                                 ? L("Creates the certificate, asks for your password once to trust it, and sends apps through Flowlight. Turning it off puts everything back.")
                                 : L("Starts a local proxy. You choose which apps or Terminal sessions use it and manage their settings yourself."))
                                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .toggleStyle(.switch)
                    .disabled(inspection.working)

                    if inspection.working {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text(L("Waiting for your password…")).font(.caption).foregroundStyle(.secondary)
                        }
                    } else if inspection.enabled {
                        #if APP_STORE
                        manualClientSetup
                        #else
                        VStack(alignment: .leading, spacing: 4) {
                            ready(L("Certificate trusted on this Mac"), ok: inspection.trusted)
                            ready(L("Apps routed through Flowlight"), ok: inspection.systemProxyOn)
                            ready(inspection.scope == .all ? L("Decrypting every app that uses the proxy")
                                                           : L("Decrypting AI agents and their tools"), ok: inspection.running)
                        }
                        .font(.caption)
                        #endif
                        HStack {
                            if capabilities.automaticExternalAppConfiguration {
                                Button(L("Open Inspected Terminal")) { inspection.openInspectedTerminal() }
                                    .help(L("Command-line agents ignore system proxy settings; start them from this window instead"))
                            } else {
                                Button(L("Check Setup")) { Task { await inspection.checkSetup() } }
                                    .help(L("Checks the local proxy, certificate trust, and app attribution. To verify app routing, send a request from that app."))
                                    .accessibilityIdentifier("inspect.checkSetup")
                            }
                            Spacer()
                            Button(L("Done")) { done() }.keyboardShortcut(.defaultAction)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(6)
            }

            if !inspection.policyStateReady {
                HStack(alignment: .top, spacing: 8) {
                    Label(inspection.lastError ?? L("HTTPS inspection is waiting for policy synchronization."),
                          systemImage: "arrow.triangle.2.circlepath")
                        .foregroundStyle(FL.warning)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Button(L("Retry synchronization")) { retryPolicy() }
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("inspect.retry-policy")
                }
                .font(.caption)
                .padding(10)
                .background(FL.warning.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
                .accessibilityIdentifier("inspect.policy-pending")
            } else if let error = inspection.lastError {
                Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(FL.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }

            DisclosureGroup(isExpanded: $showAdvanced) {
                VStack(alignment: .leading, spacing: 14) {
                    Picker(L("Decrypt"), selection: Binding(get: { inspection.scope }, set: { inspection.scope = $0 })) {
                        ForEach(InspectionController.Scope.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.radioGroup)
                    Text(L("With AI agents only, other apps still go through the proxy but are passed through encrypted and not recorded."))
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)

                    VStack(alignment: .leading, spacing: 8) {
                        Text(L("Never decrypted")).font(.caption.bold()).foregroundStyle(.secondary)
                        Text(L("These hosts and their subdomains always pass through encrypted. Apps that pin their certificates are detected and passed through automatically."))
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 6, alignment: .leading)], alignment: .leading, spacing: 6) {
                            ForEach(inspection.neverInspect, id: \.self) { pattern in
                                HStack(spacing: 4) {
                                    Text(pattern).font(.caption.monospaced())
                                    Button { inspection.neverInspect.removeAll { $0 == pattern } } label: {
                                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel(L("Remove %@", pattern))
                                }
                                .padding(.horizontal, 8).padding(.vertical, 4)
                                .background(.quaternary.opacity(0.6), in: Capsule())
                            }
                        }
                        HStack {
                            TextField(L("bank.example"), text: $newPattern).textFieldStyle(.roundedBorder).frame(maxWidth: 260)
                                .onSubmit(add)
                            Button(L("Add"), action: add).disabled(newPattern.trimmingCharacters(in: .whitespaces).isEmpty)
                            Spacer()
                            Button(L("Restore Defaults")) { inspection.neverInspect = InspectionController.defaultNeverInspect }
                        }
                    }

                    HStack {
                        if capabilities.automaticExternalAppConfiguration {
                            Button(L("Copy Shell Setup")) { inspection.copyShellSetup() }
                                .help(L("Environment variables that send one shell's tools through Flowlight"))
                        }
                        if capabilities.automaticSystemProxy || !inspection.enabled {
                            Button(L("Show Certificate in Finder")) { inspection.revealCertificate() }
                                .disabled(!inspection.caExists)
                        }
                        Spacer()
                        Button(L("Remove Certificate & Recorded Data…"), role: .destructive) { confirmRemove = true }
                            .disabled(!inspection.caExists)
                    }
                    Divider()
                    // This used to be one sentence claiming requests are kept for 3 days and credential headers
                    // are never stored. Both were wrong: the period had become a setting, and what happens to a
                    // credential is that its length is stored. The section says what the settings actually are.
                    InspectionBudgetSection(inspection: inspection)
                }
                .padding(.top, 10)
            } label: {
                Text(L("Advanced"))
                    .font(.headline)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }

            DisclosureGroup(isExpanded: $showMocks) {
                MockRulesSection(inspection: inspection).padding(.top, 10)
            } label: {
                HStack(spacing: 8) {
                    Text(L("Mock responses")).font(.headline)
                    if inspection.activeMockRules > 0 {
                        Label(inspection.activeMockRules == 1 ? L("1 on") : L("%lld on", inspection.activeMockRules),
                              systemImage: "wand.and.stars")
                            .font(.caption.bold()).foregroundStyle(FL.tool)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }

            DisclosureGroup(isExpanded: $showRewrites) {
                RewriteRulesSection(inspection: inspection).padding(.top, 10)
            } label: {
                HStack(spacing: 8) {
                    Text(L("Modify requests")).font(.headline)
                    if inspection.activeRewriteRules > 0 {
                        Label(inspection.activeRewriteRules == 1 ? L("1 on") : L("%lld on", inspection.activeRewriteRules),
                              systemImage: "slider.horizontal.3")
                            .font(.caption.bold()).foregroundStyle(FL.tool)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }

            if ProductCapabilities.current.responseTransforms {
                DisclosureGroup(isExpanded: $showResponseTransforms) {
                    ResponseTransformRulesSection(inspection: inspection).padding(.top, 10)
                } label: {
                    HStack(spacing: 8) {
                        Text(L("Modify responses")).font(.headline)
                        if inspection.activeResponseTransformRules > 0 {
                            Label(inspection.activeResponseTransformRules == 1 ? L("1 on") : L("%lld on", inspection.activeResponseTransformRules),
                                  systemImage: "arrow.left.arrow.right")
                                .font(.caption.bold()).foregroundStyle(FL.tool)
                        }
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
            }
        }
        .measured(Measure.prose)
        #if APP_STORE
        .confirmationDialog(L("Turn on HTTPS inspection?"), isPresented: $confirmTurnOn) {
            Button(L("Create Certificate and Proxy")) { inspection.setEnabled(true) }
            Button(L("Cancel"), role: .cancel) {}
        } message: {
            Text(L("Flowlight creates a private local certificate authority and listens only on this Mac. You will trust the public certificate and choose which apps use the proxy in the next step."))
        }
        .confirmationDialog(L("Remove HTTPS inspection?"), isPresented: $confirmRemove) {
            Button(L("Remove"), role: .destructive) { inspection.removeEverything() }
        } message: {
            Text(L("Turns inspection off, deletes Flowlight's private keys and recorded requests. If you trusted the public certificate in macOS, remove that certificate from Keychain Access separately."))
        }
        #else
        .confirmationDialog(L("macOS will ask you twice"), isPresented: $confirmTurnOn) {
            Button(L("Continue")) { inspection.setEnabled(true) }
            Button(L("Cancel"), role: .cancel) {}
        } message: {
            Text(L("First to trust Flowlight's certificate (Touch ID or your password), then for an administrator password to send apps through the proxy. Turning inspection off undoes both."))
        }
        .confirmationDialog(L("Remove HTTPS inspection?"), isPresented: $confirmRemove) {
            Button(L("Remove"), role: .destructive) { inspection.removeEverything() }
        } message: {
            Text(L("Turns inspection off, removes the certificate and its trust setting, and deletes every recorded request."))
        }
        #endif
        #if APP_STORE
        .task {
            if inspection.enabled { await inspection.checkSetup() }
        }
        #endif
        .onAppear {
            inspection.refreshStatus()
            showMocks = showMocks || openMocks
            showRewrites = showRewrites || openRewrites
            showResponseTransforms = showResponseTransforms || openResponseTransforms
        }
        .onChange(of: openMocks) { _, open in if open { showMocks = true } }
        .onChange(of: openRewrites) { _, open in if open { showRewrites = true } }
        .onChange(of: openResponseTransforms) { _, open in if open { showResponseTransforms = true } }
    }

    #if APP_STORE
    private var manualClientSetup: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                ready(L("Local proxy listening at %@", inspection.proxyURL), ok: inspection.running)
                ready(L("Certificate trusted on this Mac"), ok: inspection.trusted)
                ready(L("Trusted app attribution"), ok: inspection.attributionReady)
            }
            if let diagnosis = inspection.diagnosis, !inspection.diagnosisIsGood {
                Label(diagnosis, systemImage: "exclamationmark.triangle").foregroundStyle(FL.warning)
            }

            Text(L("For apps that use macOS certificate trust, import the public Flowlight certificate into Keychain Access and trust it for SSL."))
                .foregroundStyle(.secondary)
            Button(L("Show Certificate in Finder")) { inspection.revealCertificate() }
                .disabled(!inspection.caExists)

            Text(L("For an app with its own proxy settings, use %@ as its HTTP proxy for both HTTP and HTTPS. If the app asks for a host and port, enter 127.0.0.1 and %lld.",
                   inspection.proxyURL, Int(inspection.port ?? inspection.configuredPort)))
                .foregroundStyle(.secondary)
            Button(L("Copy Proxy Address")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(inspection.proxyURL, forType: .string)
            }
            .disabled(!inspection.running)

            Text(L("For a command-line tool, paste the shell setup into a fresh Terminal window before starting the tool. It applies only to tools that honor those environment variables."))
                .foregroundStyle(.secondary)
            Button(L("Copy Shell Setup")) { inspection.copyShellSetup() }
                .disabled(!inspection.running || !inspection.caExists)

            if inspection.scope == .agents {
                Text(L("To inspect an ordinary app, change Decrypt under Advanced. AI agents only limits routine inspection to recognized agents and their tools."))
                    .foregroundStyle(.secondary)
            }
            Text(L("To verify routing, send a request from the app or tool and look for it in Inspect."))
                .foregroundStyle(.secondary)
            Text(L("When you finish, remove the proxy from the app's settings or close the Terminal session. Flowlight does not change or restore those settings."))
                .foregroundStyle(.secondary)
        }
        .font(.caption)
        .fixedSize(horizontal: false, vertical: true)
    }
    #endif

    private func ready(_ text: String, ok: Bool) -> some View {
        Label(text, systemImage: ok ? "checkmark.circle.fill" : "circle.dotted")
            .foregroundStyle(ok ? FL.good : .secondary)
    }

    private func add() {
        let p = newPattern.trimmingCharacters(in: .whitespaces).lowercased()
        guard !p.isEmpty, !inspection.neverInspect.contains(p) else { return }
        inspection.neverInspect.append(p)
        newPattern = ""
    }
}

private struct GuardrailReview: Identifiable {
    var id = UUID()
    var action: PluginSuggestedAction
    var guardrail: Guardrail
}

private struct RuleReview: Identifiable {
    var id = UUID()
    var rule: Rule
}

private extension MockRule {
    mutating func apply(_ suggestion: PluginSuggestedAction.MockSuggestion) {
        if !suggestion.name.isEmpty { name = suggestion.name }
        if !suggestion.host.isEmpty { host = suggestion.host }
        if !suggestion.path.isEmpty { path = suggestion.path }
        if !suggestion.method.isEmpty { method = suggestion.method }
        status = suggestion.status
        delay = suggestion.delay
        if !suggestion.headers.isEmpty { headers = suggestion.headers }
        if !suggestion.body.isEmpty {
            body = suggestion.body
            bodyEncoding = .text
        }
    }
}

private extension ResponseTransformRule {
    mutating func apply(_ suggestion: PluginSuggestedAction.ResponseTransformSuggestion) {
        if !suggestion.name.isEmpty { name = suggestion.name }
        if !suggestion.host.isEmpty { host = suggestion.host }
        if !suggestion.path.isEmpty { path = suggestion.path }
        if !suggestion.method.isEmpty { method = suggestion.method }
        if !suggestion.script.isEmpty { script = suggestion.script }
    }
}

private struct GuardrailReviewSheet: View {
    @State var review: GuardrailReview
    var save: (Guardrail) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(L("Review guardrail")).font(.title3.bold())
            Text(review.action.reason).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 8) {
                GridRow { Text(L("Name")).gridColumnAlignment(.trailing).foregroundStyle(.secondary); TextField(L("Optional"), text: $review.guardrail.name) }
                GridRow { Text(L("Agent")).gridColumnAlignment(.trailing).foregroundStyle(.secondary); TextField(L("Any agent"), text: $review.guardrail.agent) }
                GridRow { Text(L("Server")).gridColumnAlignment(.trailing).foregroundStyle(.secondary); TextField(L("Any server"), text: $review.guardrail.server) }
                GridRow { Text(L("Tool")).gridColumnAlignment(.trailing).foregroundStyle(.secondary); TextField(L("Any tool"), text: $review.guardrail.tool) }
                GridRow { Text(L("Resource")).gridColumnAlignment(.trailing).foregroundStyle(.secondary); TextField(L("Any resource"), text: $review.guardrail.resource) }
            }
            Label(L("Saving creates a normal Flowlight guardrail. The plugin cannot save or enforce it by itself."), systemImage: "info.circle")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button(L("Cancel"), role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button(L("Add Guardrail")) { save(review.guardrail); dismiss() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!review.guardrail.isComplete)
            }
        }
        .padding(20)
        .frame(width: 520)
    }
}

private struct PluginFindingBadge: View {
    var findings: [PluginFinding]

    var body: some View {
        if findings.isEmpty {
            Text(L("None")).font(.caption2).foregroundStyle(.tertiary)
        } else {
            Label("\(findings.count)", systemImage: topSeverity.symbol)
                .labelStyle(.titleAndIcon)
                .font(.caption2.bold())
                .foregroundStyle(topSeverity.color)
                .help(findings.map(\.title).joined(separator: " · "))
        }
    }

    private var topSeverity: PluginFinding.Severity {
        findings.map(\.severity).max(by: { $0.rank < $1.rank }) ?? .info
    }
}

private struct PluginFindingsCard: View {
    var findings: [PluginFinding]
    var reviewAction: (PluginSuggestedAction) -> Void

    var body: some View {
        if !findings.isEmpty {
            GroupBox(L("Plugins")) {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(findings) { finding in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Label(finding.title, systemImage: finding.severity.symbol)
                                    .font(.callout.bold()).foregroundStyle(finding.severity.color)
                                Spacer()
                                Text(finding.kind.title).font(.caption2.bold()).foregroundStyle(.secondary)
                            }
                            Text(finding.summary).font(.caption).fixedSize(horizontal: false, vertical: true)
                            if !finding.evidence.isEmpty {
                                VStack(alignment: .leading, spacing: 2) {
                                    ForEach(Array(finding.evidence.enumerated()), id: \.offset) { _, evidence in
                                        Text("\(evidence.label): \(evidence.value)")
                                            .font(.caption2.monospaced()).foregroundStyle(.secondary).lineLimit(3)
                                    }
                                }
                            }
                            HStack(spacing: 6) {
                                Text(L("%@ · %@", finding.pluginID, finding.pluginVersion))
                                    .font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
                                if !finding.suggestedActions.isEmpty {
                                    Spacer()
                                }
                                ForEach(finding.suggestedActions) { action in
                                    Button(action.buttonTitle) { reviewAction(action) }
                                        .buttonStyle(.link).font(.caption)
                                        .help(action.helpText)
                                }
                            }
                        }
                        .padding(.vertical, 2)
                        if finding.id != findings.last?.id { Divider() }
                    }
                    Text(L("Plugin findings are advisory. They did not block or change this request."))
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(4)
            }
        }
    }
}

private extension PluginSuggestedAction {
    var buttonTitle: String {
        switch kind {
        case .guardrail: return L("Review Guardrail")
        case .networkRule: return L("Review Rule")
        case .mockResponse: return L("Review Mock")
        case .requestRewrite: return L("Review Rewrite")
        case .responseTransform: return L("Review Transform")
        }
    }

    var helpText: String {
        switch kind {
        case .guardrail: return L("Open this suggestion as a normal Flowlight guardrail before saving")
        case .networkRule: return L("Open this suggestion as a normal Flowlight rule before saving")
        case .mockResponse: return L("Open this suggestion in the mock response editor before saving")
        case .requestRewrite: return L("Open this suggestion in the request rewrite editor before saving")
        case .responseTransform: return L("Open this suggestion in the response transform editor before saving")
        }
    }
}

private extension PluginFinding.Severity {
    var rank: Int {
        switch self { case .info: return 0; case .low: return 1; case .medium: return 2; case .high: return 3 }
    }

    var symbol: String {
        switch self {
        case .info: return "info.circle"
        case .low: return "exclamationmark.circle"
        case .medium: return "exclamationmark.triangle.fill"
        case .high: return "xmark.octagon.fill"
        }
    }

    var color: Color {
        switch self {
        case .info: return .secondary
        case .low: return FL.warning
        case .medium: return .orange
        case .high: return FL.critical
        }
    }
}

/// One request and response: tool calls first, then headers and bodies.
private struct ExchangeDetail: View {
    @EnvironmentObject var monitor: TrafficMonitor
    let exchange: HTTPExchange
    var assessment: RiskAssessment?
    var pluginFindings: [PluginFinding] = []
    var cause: ToolCallLinks.Link?
    var results: [String: ToolResult] = [:]
    /// The toolbar's search term, so matches inside a body are marked where they appear.
    var highlight: String = ""
    /// Starts a mock rule from this request, when mocking is available (it isn't in demo mode).
    var mockThis: (() -> Void)?
    /// Starts a response transform from this real upstream exchange.
    var modifyResponse: (() -> Void)?
    /// Opens a normal Flowlight editor for a plugin-suggested action.
    var reviewPluginAction: ((PluginSuggestedAction) -> Void)?
    @State private var bodies: (request: Data, response: Data)?
    @State private var tab = 0
    @State private var headersOpen: Bool?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text(exchange.note == nil ? "\(exchange.method) \(exchange.url)" : exchange.host)
                    .font(.headline).textSelection(.enabled).lineLimit(3)
                HStack(spacing: 8) {
                    Text(subtitle).font(.caption).foregroundStyle(.secondary)
                    if let mockThis, exchange.note == nil, exchange.mockRule == nil {
                        Button(L("Mock This…"), action: mockThis).buttonStyle(.link).font(.caption)
                            .help(L("Answer this endpoint from Flowlight instead of letting the request through"))
                    }
                    if let modifyResponse {
                        Button(L("Modify This Response…"), action: modifyResponse).buttonStyle(.link).font(.caption)
                            .help(L("Let the request reach %@, then change its eligible response before this app receives it", exchange.host))
                    }
                }
            }
            if LocalRiskSettings.isActive {
                PotentialHarmCard(assessment: assessment)
            }
            PluginFindingsCard(findings: pluginFindings, reviewAction: { action in reviewPluginAction?(action) })
            if let note = exchange.note {
                Label(note, systemImage: "lock").foregroundStyle(FL.warning).fixedSize(horizontal: false, vertical: true)
            }
            if let mock = exchange.mockRule {
                // The whole point of the feature is that this answer is a fiction; say so before anything below is read.
                Label(L("Answered by Flowlight, not by %@ — mock rule “%@”. The request was never sent.", exchange.host,
                        InspectionPolicyReference.display(mock)), systemImage: "wand.and.stars")
                    .foregroundStyle(FL.tool).fixedSize(horizontal: false, vertical: true)
            }
            if let guardrail = exchange.guardrail {
                // The exchange really happened and really was sent — but not quite as the agent wrote it, and
                // anyone reading it has to be told which part Flowlight took out.
                Label(L("A guardrail changed this request before it left: %@. Everything below is what %@ was actually sent.",
                        InspectionPolicyReference.display(guardrail), exchange.host), systemImage: "shield.lefthalf.filled")
                    .foregroundStyle(.teal).fixedSize(horizontal: false, vertical: true)
            }
            if let rewrite = exchange.requestRewrite {
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L("Request changed before sending"))
                        Text(InspectionPolicyReference.display(rewrite)).font(.caption).foregroundStyle(.secondary)
                    }
                } icon: {
                    Image(systemName: "slider.horizontal.3")
                }
                .foregroundStyle(FL.tool).fixedSize(horizontal: false, vertical: true)
            }
            if let transform = exchange.responseTransform {
                Label(L("%@ answered this request. Flowlight then changed the response with “%@” before the app received it.",
                        exchange.host, InspectionPolicyReference.display(transform)), systemImage: "arrow.left.arrow.right")
                    .foregroundStyle(.purple).fixedSize(horizontal: false, vertical: true)
            }
            if let cause {
                GroupBox(L("Made by a tool call")) {
                    VStack(alignment: .leading, spacing: 2) {
                        Label(cause.call.displayName, systemImage: "arrow.turn.down.right").font(.callout.bold())
                        Text(cause.call.summary ?? cause.call.input).font(.caption.monospaced()).textSelection(.enabled).lineLimit(6)
                            .foregroundStyle(.secondary)
                        Text(L("Requested by the model %@, then run by %@ for %@.",
                               cause.requestedAt.formatted(.relative(presentation: .numeric, unitsStyle: .abbreviated)),
                               exchange.appName, exchange.agentName ?? L("the agent")))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(4)
                }
            }
            if !exchange.toolCalls.isEmpty {
                GroupBox(L("Tool calls the model asked for")) {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(Array(exchange.toolCalls.enumerated()), id: \.offset) { _, call in
                            VStack(alignment: .leading, spacing: 2) {
                                Label(call.displayName, systemImage: call.mcpServer == nil ? "wrench.and.screwdriver" : "puzzlepiece.extension")
                                    .font(.callout.bold())
                                Text(call.summary ?? call.input).font(.caption.monospaced()).textSelection(.enabled)
                                    .lineLimit(6).foregroundStyle(.secondary)
                                if let result = call.callID.flatMap({ results[$0] }) {
                                    resultView(result)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .padding(4)
                }
            }
            if !exchange.toolResults.isEmpty {
                GroupBox(L("Tool results sent to the model (%lld)", exchange.toolResults.count)) {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(exchange.toolResults.prefix(20).enumerated()), id: \.offset) { _, result in
                            resultView(result)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(4)
                }
            }
            if !exchange.mcp.isEmpty {
                GroupBox("MCP") {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(exchange.mcp.enumerated()), id: \.offset) { _, m in
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Image(systemName: m.isError ? "xmark.octagon.fill" : "puzzlepiece.extension")
                                        .foregroundStyle(m.isError ? TrafficColors.anomaly : FL.tool)
                                    Text("\(m.server)\(m.version.map { " \($0)" } ?? "") · \(m.method)\(m.tool.map { " · \($0)" } ?? "")")
                                        .font(.callout.bold())
                                }
                                if let summary = m.summary { Text(summary).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(4) }
                                if let tools = m.tools {
                                    Text(L("%lld tools: %@", tools.count, tools.joined(separator: " · ")))
                                        .font(.caption).foregroundStyle(.secondary).lineLimit(4)
                                }
                                if let output = m.output, !output.isEmpty {
                                    Text(output).font(.caption.monospaced()).lineLimit(6).textSelection(.enabled)
                                        .foregroundStyle(m.isError ? TrafficColors.anomaly : .secondary)
                                }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(4)
                }
            }
            Picker(L("Part"), selection: $tab) {
                Text(L("Request")).tag(0)
                Text(L("Response")).tag(1)
            }
            .compactSegmentedPicker().labelsHidden()
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    let headers = tab == 0 ? exchange.requestHeaders : exchange.responseHeaders
                    let data = tab == 0 ? bodies?.request : bodies?.response
                    if !headers.isEmpty {
                        DisclosureGroup(isExpanded: Binding(get: { headersOpen ?? (data?.isEmpty ?? true) }, set: { headersOpen = $0 })) {
                            VStack(alignment: .leading, spacing: 2) {
                                ForEach(Array(headers.enumerated()), id: \.offset) { _, h in
                                    (Text(h.name + ": ").bold() + Text(h.value)).font(.caption.monospaced())
                                }
                            }
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.top, 4)
                        } label: {
                            Text(L("Headers (%lld)", headers.count)).font(.caption.bold()).foregroundStyle(.secondary)
                        }
                    }
                    Divider()
                    if let data, !data.isEmpty {
                        BodyView(data: data, truncated: tab == 0 ? exchange.requestTruncated : exchange.responseTruncated,
                                 highlight: highlight)
                            .id("\(tab)-\(exchange.id ?? 0)")
                    } else {
                        Text(bodies == nil ? L("Loading…") : emptyReason).font(.caption).foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.trailing, 8)
            }
        }
        .task {
            guard let id = exchange.id else { return }
            bodies = (try? await monitor.read { try $0.exchangeBodies(id: id) }) ?? (Data(), Data())
        }
    }

    private func resultView(_ result: ToolResult) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Label(result.isError ? L("Error") : L("Result"), systemImage: result.isError ? "xmark.octagon.fill" : "checkmark.circle.fill")
                .font(.caption.bold()).foregroundStyle(result.isError ? TrafficColors.anomaly : FL.good)
            Text(result.output.isEmpty ? L("(empty)") : result.output.trimmingCharacters(in: .whitespacesAndNewlines))
                .font(.caption.monospaced()).lineLimit(6).textSelection(.enabled).foregroundStyle(.secondary)
            if result.outputSize > result.output.count {
                Text(L("%lld characters in total", result.outputSize)).font(.caption2).foregroundStyle(.tertiary)
            }
        }
        .padding(.leading, 8)
        .overlay(alignment: .leading) { Rectangle().fill(.quaternary).frame(width: 2) }
    }

    private var emptyReason: String {
        if tab == 1, exchange.status == 304 { return L("No body: 304 Not Modified means the app's cached copy is still current.") }
        if tab == 1, exchange.status == 204 { return L("No body: 204 No Content.") }
        if tab == 0, ["GET", "HEAD", "DELETE", "OPTIONS"].contains(exchange.method) {
            return L("No body (a %@ request normally has none).", exchange.method)
        }
        return L("No body")
    }

    private var subtitle: String {
        var parts = [exchange.agentName ?? exchange.appName]
        if let via = exchange.via { parts.append(L("via %@", via)) }
        if exchange.pid > 0 { parts.append(L("pid %lld", Int(exchange.pid))) }
        if let status = exchange.status { parts.append("HTTP \(status)") }
        parts.append(L("%@ s", String(format: "%.2f", exchange.duration)))
        parts.append("↑ \(ByteFormat.string(Int64(exchange.requestSize))) ↓ \(ByteFormat.string(Int64(exchange.responseSize)))")
        return parts.joined(separator: " · ")
    }
}
