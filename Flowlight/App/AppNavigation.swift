import SwiftUI

enum SidebarItem: String, CaseIterable, Identifiable {
    case live, agents, reports, alerts, rules, ask, inspect, sources, visualize, advisories
    var id: String { rawValue }

    static var availableCases: [SidebarItem] { allCases }

    /// The part of the documentation that explains this screen.
    ///
    /// The docs are laid out in the sidebar's own groups — Traffic, Investigate, Control, Sources — so help
    /// asked for from a screen lands on the section about that screen rather than at the top of a long page
    /// someone then has to search.
    nonisolated var helpAnchor: String {
        switch self {
        case .live: return "views"
        case .agents: return "agents"
        case .reports: return "worth-a-look"
        case .visualize: return "visualize"
        case .alerts: return "alerts"
        case .rules: return "policies"
        case .ask: return "ask"
        case .inspect: return "inspection"
        case .sources: return "sources"
        // The docs' shared Views section is the current landing point until the advisory guide is translated.
        case .advisories: return "views"
        }
    }

    /// The English name, for the places that aren't the interface: the feature guide the Ask panel reads, whose
    /// search index is matched against English words, and anything else the model rather than a person reads.
    nonisolated var englishTitle: String {
        switch self {
        case .live: return "Live"
        case .agents: return "AI Agents"
        case .reports: return "History"
        case .visualize: return "Connections"
        case .alerts: return "Alerts"
        case .rules: return "Policies"
        case .ask: return "Ask"
        case .inspect: return "Inspect"
        case .sources: return "Sources"
        case .advisories: return "Advisories"
        }
    }

    @MainActor var title: String {
        switch self {
        case .live: return L("Live")
        case .agents: return L("AI Agents")
        case .reports: return L("History")
        case .visualize: return L("Connections")
        case .alerts: return L("Alerts")
        case .rules: return L("Policies")
        case .ask: return L("Ask")
        case .inspect: return L("Inspect")
        case .sources: return L("Sources")
        case .advisories: return L("Advisories")
        }
    }
    var icon: String {
        switch self {
        case .live: return "waveform.path.ecg"
        case .agents: return "sparkles"
        case .reports: return "chart.bar.xaxis"
        case .visualize: return "point.3.connected.trianglepath.dotted"
        case .alerts: return "exclamationmark.triangle"
        case .rules: return "hand.raised"
        case .ask: return "text.bubble"
        case .inspect: return "lock.open.display"
        case .sources: return "antenna.radiowaves.left.and.right"
        case .advisories: return "shield.checkered"
        }
    }
    /// The exact visual order of the sidebar. Enum declaration order is an implementation detail and used to
    /// make Connections appear fourth while Alerts still claimed ⌘4. Commands and documentation both promise
    /// positional shortcuts, so derive them from the grouped navigation people can actually see.
    static var sidebarOrder: [SidebarItem] {
        SidebarSection.allCases.flatMap(\.items)
    }

    /// ⌘1…⌘9 and then ⌘0, the way every browser numbers its tabs. Nil past the tenth: there is no eleventh
    /// digit, and the arithmetic that assumed there was turned `10` into a `Character` and trapped the moment
    /// a tenth screen was added.
    var shortcut: KeyEquivalent? {
        guard let index = Self.sidebarOrder.firstIndex(of: self), index < 10 else { return nil }
        return KeyEquivalent(Character("\(index == 9 ? 0 : index + 1)"))
    }

    var section: SidebarSection {
        switch self {
        case .live, .agents, .reports, .visualize, .alerts: return .traffic
        case .ask, .inspect: return .investigate
        case .rules: return .control
        case .sources: return .sources
        case .advisories: return .advisories
        }
    }

    /// Whether the destination can honestly say that the complete active Focus scope is filtering its content.
    /// Alerts can apply app targets but have no destination field, while operational/configuration screens and Ask
    /// do not apply traffic scope at all. They still show the persistent Focus notice, using neutral wording.
    func fullyAppliesFocus(_ scope: FocusScope) -> Bool {
        switch self {
        case .live, .agents, .reports, .visualize, .inspect:
            return true
        case .alerts:
            return scope.hosts.isEmpty
        case .ask, .rules, .sources, .advisories:
            return false
        }
    }
}

/// The sidebar in task-focused groups rather than one long column.
///
/// A flat list stops being scannable quickly: the eye has to read every label to find the one it wants.
/// The grouping is by what someone is trying to do — see what happened, look closer at it, refuse something, or
/// change where the data comes from — rather than by which part of the app the code lives in.
enum SidebarSection: String, CaseIterable, Identifiable {
    case traffic, investigate, control, sources, advisories

    var id: String { rawValue }

    @MainActor var title: String {
        switch self {
        case .traffic: return L("Traffic")
        case .investigate: return L("Investigate")
        case .control: return L("Control")
        case .sources: return L("Sources")
        case .advisories: return L("Advisories")
        }
    }

    var items: [SidebarItem] {
        let order: [SidebarItem]
        switch self {
        case .traffic: order = [.live, .agents, .reports, .visualize, .alerts]
        case .investigate: order = [.ask, .inspect]
        case .control: order = [.rules]
        case .sources: order = [.sources]
        case .advisories: order = [.advisories]
        }
        return order.filter { SidebarItem.availableCases.contains($0) }
    }
}

/// The three focused views in the single Sources destination. The cases remain navigation state so restored windows,
/// screenshot arguments and deep links select the exact operational segment.
enum SourcesTab: String, CaseIterable, Identifiable, Sendable {
    case collector, devices, coverage

    var id: String { rawValue }

    @MainActor var title: String {
        switch self {
        case .collector: return L("Collector")
        case .devices: return L("Devices")
        case .coverage: return L("Coverage")
        }
    }


    /// `devices` and `coverage` were once standalone screens, then visible tabs. Both old forms still restore to
    /// the corresponding section; an explicit modern section always wins over the legacy screen value.
    static func restored(explicitRawValue: String?, legacyScreenRawValue: String?) -> SourcesTab {
        if let explicitRawValue, let explicit = SourcesTab(rawValue: explicitRawValue) { return explicit }
        switch legacyScreenRawValue {
        case "devices": return .devices
        case "coverage": return .coverage
        default: return .collector
        }
    }
}

/// The two local inventories inside Advisories. Agent is intentionally first: it is the safest and most useful
/// starting point for a new installation, while Software retains the existing signed-catalog inventory.
enum AdvisoriesTab: String, CaseIterable, Identifiable, Equatable, Sendable {
    case agent, software

    var id: String { rawValue }

    @MainActor var title: String {
        switch self {
        case .agent: return L("Agent")
        case .software: return L("Software")
        }
    }
}

/// The two views inside Policies. The raw `rules` value is deliberately retained: restored windows and preferences
/// written before the product rename must keep landing on the inventory rather than silently resetting.
enum RulesTab: String, CaseIterable, Identifiable {
    case rules, activity

    var id: String { rawValue }

    @MainActor var title: String {
        switch self {
        case .rules: return L("Policies")
        case .activity: return L("Activity")
        }
    }

    /// `packs` was a visible tab through 0.17.3. It now restores to the unified inventory, where managed packs have
    /// their own section. Unknown future values take the same conservative path.
    static func restored(from rawValue: String?) -> RulesTab {
        rawValue == RulesTab.activity.rawValue ? .activity : .rules
    }

    static func restoresManagedPackFocus(from rawValue: String?) -> Bool {
        rawValue == "packs"
    }
}

enum AgentDetailTab: Hashable {
    case overview, sessions, localActivity, details

    @MainActor var title: String {
        switch self {
        case .overview: return L("Overview")
        case .sessions: return L("Sessions")
        case .localActivity: return L("Local activity")
        case .details: return L("Details")
        }
    }
}

struct AlertActivityReturn: Equatable {
    let alertID: AlertRecord.ID
    let filter: AlertTriageFilter
    let rule: String
}

enum AgentPolicySection: Equatable, Sendable { case allowlist, guardrails }

struct AgentPolicyRequest: Equatable, Sendable {
    var agentID: String
    var section: AgentPolicySection
    var guardrailID: UUID? = nil
    var id = UUID()
}

enum InspectPolicySection: Equatable, Sendable { case mocks, requestRewrites, responseTransforms }

/// A precise request into the policy inventory. It is intentionally source-shaped rather than carrying an editor:
/// each destination still owns its consent, validation, and save behavior.
enum PolicyDestination: Equatable, Sendable {
    case rule(UUID)
    case allowlist(String)
    case managedPack(String?)
    case guardrail(id: UUID, agentID: String)
    case mock(UUID)
    case requestRewrite(UUID)
    case responseTransform(UUID)
}

struct PolicyRequest: Equatable, Sendable {
    var destination: PolicyDestination
    var id = UUID()
}

/// A rule the user started writing somewhere else — a table row, an alert — waiting for the Rules screen to open
/// its editor. The rule travels rather than its ingredients, so every "Block this" writes the same object.
struct RuleRequest: Equatable {
    var rule: Rule
    var id = UUID()
}

/// A request from another screen to open Reports with a given scope.
struct ReportRequest: Equatable {
    var filter: TrafficFilter
    var granularity: Granularity?
    var start: Date? = nil
    var end: Date?
    var duration: TimeInterval? = nil
    var preset: HistoryRangePreset? = nil
    var id = UUID()
}

enum AlertReviewTarget: Equatable, Sendable {
    case new
    case alert(AlertRecord.ID)
}

/// A one-shot request to show the alert list in a reviewable state. The identity is as important as the target:
/// database loads finish asynchronously, so an older load must never consume a newer click from the menu bar.
struct AlertReviewRequest: Equatable, Sendable {
    var target: AlertReviewTarget
    var id = UUID()
}

/// Shared navigation state so screens can link to each other (Live/Alerts → Reports).
@MainActor
final class AppNavigation: ObservableObject {
    @Published private(set) var selection: SidebarItem = {
        let raw = UserDefaults.standard.string(forKey: "FLScreen") ?? ""
        // Preserve restored windows and screenshot arguments from before Devices, Coverage and Capture became tabs.
        let restored = ["devices", "coverage", "capture"].contains(raw)
            ? SidebarItem.sources
            : SidebarItem(rawValue: raw) ?? .live
        return SidebarItem.availableCases.contains(restored) ? restored : .live
    }()
    @Published var sourcesTab: SourcesTab = {
        let defaults = UserDefaults.standard
        return SourcesTab.restored(explicitRawValue: defaults.string(forKey: "FLSourcesTab"),
                                   legacyScreenRawValue: defaults.string(forKey: "FLScreen"))
    }() {
        didSet { UserDefaults.standard.set(sourcesTab.rawValue, forKey: "FLSourcesTab") }
    }
    @Published var advisoriesTab: AdvisoriesTab = {
        let raw = UserDefaults.standard.string(forKey: "FLAdvisoriesTab")
        return AdvisoriesTab(rawValue: raw ?? "") ?? .agent
    }() {
        didSet { UserDefaults.standard.set(advisoriesTab.rawValue, forKey: "FLAdvisoriesTab") }
    }
    @Published var rulesTab: RulesTab = {
        RulesTab.restored(from: UserDefaults.standard.string(forKey: "FLRulesTab"))
    }()
    @Published var reportRequest: ReportRequest?
    @Published var inspectRequest: InspectRequest?
    @Published var ruleRequest: RuleRequest?
    @Published var policyRequest: PolicyRequest? = {
        RulesTab.restoresManagedPackFocus(from: UserDefaults.standard.string(forKey: "FLRulesTab"))
            ? PolicyRequest(destination: .managedPack(nil)) : nil
    }()
    @Published var agentPolicyRequest: AgentPolicyRequest?
    @Published var agentInventorySelection: String?
    @Published var agentDetailPath: [String] = []
    @Published var agentDetailTab: AgentDetailTab = .overview
    @Published private(set) var replaySessionRoute: ReplaySessionRoute?
    @Published private(set) var replayProjectRoute: ReplayProjectRoute?
    @Published var replayReturnStepID: String?
    @Published private(set) var localActivityAlertID: AlertRecord.ID?
    @Published var localActivityRowID: LocalActivityRowID?
    @Published private(set) var alertActivityReturn: AlertActivityReturn?

    func openAgentDetail(_ id: String, tab: AgentDetailTab = .overview) {
        localActivityAlertID = nil
        localActivityRowID = nil
        replayProjectRoute = nil
        replayReturnStepID = nil
        replaySessionRoute = nil
        agentDetailTab = tab
        agentDetailPath = [id]
        agentInventorySelection = id
    }

    func openLocalActivity(agentID: String, origin: AlertActivityReturn) {
        guard selection == .alerts, SidebarItem.availableCases.contains(.agents) else { return }
        alertReviewTarget = nil
        alertReviewRequest = nil
        alertReviewSelectionID = nil
        followLink(to: .agents, alertReturn: origin)
        openAgentDetail(agentID, tab: .localActivity)
        localActivityAlertID = origin.alertID
    }

    func consumeAlertActivityReturn() {
        alertActivityReturn = nil
    }

    func pinLocalActivityAlert(_ id: AlertRecord.ID) {
        localActivityAlertID = id
    }

    /// Inventory routes use the canonical catalog identity. Resolve it independently of the session route
    /// and of traffic snapshots, which can be absent when the window or Focus changes.
    var agentReplayLayout: ReplaySourceKind? {
        guard let id = agentDetailPath.last else { return nil }
        return ReplaySourceKind.resolve(identities: [id])
    }

    func openAgentSession(_ route: ReplaySessionRoute, from layout: ReplaySourceKind) {
        guard selection == .agents, agentReplayLayout == layout else { return }
        replayReturnStepID = nil
        replaySessionRoute = route
    }

    func openReplayProject(_ project: ReplayProjectRoute) {
        guard selection == .agents, agentReplayLayout == .claudeCode, replaySessionRoute == nil else { return }
        replayProjectRoute = project
        agentDetailTab = .sessions
    }

    func showReplayProjects() {
        replayProjectRoute = nil
    }

    func goBackInAgents() {
        if replaySessionRoute != nil {
            replayReturnStepID = nil
            replaySessionRoute = nil
        } else if agentDetailTab == .sessions, replayProjectRoute != nil {
            showReplayProjects()
        } else if trail.last?.alertReturn != nil {
            goBack()
        } else {
            resetAgentRoute()
        }
    }

    private func resetAgentRoute() {
        localActivityAlertID = nil
        localActivityRowID = nil
        replayProjectRoute = nil
        replayReturnStepID = nil
        replaySessionRoute = nil
        agentDetailPath.removeAll()
        agentDetailTab = .overview
    }

    func fullyAppliesFocus(_ scope: FocusScope) -> Bool {
        // Local sessions and their replay events come from the approved folder, independently of traffic Focus.
        if selection == .agents, !agentDetailPath.isEmpty,
           replaySessionRoute != nil || agentDetailTab == .sessions { return false }
        return selection.fullyAppliesFocus(scope)
    }
    @Published private(set) var alertReviewRequest: AlertReviewRequest?
    /// Retains the active review target across multiple main-window scene instances and asynchronous loads.
    @Published private(set) var alertReviewTarget: AlertReviewTarget?
    /// Retains the resolved review row across multiple main-window scene instances and native Table rebuilds.
    @Published private(set) var alertReviewSelectionID: AlertRecord.ID?

    private struct TrailEntry {
        var item: SidebarItem
        var report: ReportRequest?
        var agentDetailPath: [String]
        var agentDetailTab: AgentDetailTab
        var replaySessionRoute: ReplaySessionRoute?
        var replayProjectRoute: ReplayProjectRoute?
        var replayReturnStepID: String?
        var localActivityAlertID: AlertRecord.ID?
        var localActivityRowID: LocalActivityRowID?
        var alertReturn: AlertActivityReturn?
    }

    private var trail: [TrailEntry] = []
    private var currentReportScope: ReportRequest?

    var backDestination: SidebarItem? { trail.last?.item }

    /// Sidebar choices start a new task. In-content links use `followLink` below so their exact origin can be restored.
    func show(_ item: SidebarItem) {
        guard SidebarItem.availableCases.contains(item) else { return }
        if item != .alerts {
            alertReviewTarget = nil
            alertReviewSelectionID = nil
        }
        trail.removeAll()
        alertActivityReturn = nil
        resetAgentRoute()
        if item == .rules { rulesTab = .rules }
        selection = item
    }

    func updateCurrentReportScope(filter: TrafficFilter, granularity: Granularity,
                                  startDate: Date, endDate: Date, followNow: Bool,
                                  preset: HistoryRangePreset?) {
        currentReportScope = ReportRequest(filter: filter, granularity: granularity,
                                           start: followNow ? nil : startDate,
                                           end: followNow ? nil : endDate,
                                           duration: endDate.timeIntervalSince(startDate),
                                           preset: preset)
    }

    func goBack() {
        guard let entry = trail.popLast() else { return }
        if entry.item == .reports { reportRequest = entry.report }
        agentDetailPath = entry.agentDetailPath
        agentDetailTab = entry.agentDetailTab
        replayReturnStepID = entry.replayReturnStepID
        replayProjectRoute = entry.replayProjectRoute
        replaySessionRoute = entry.replaySessionRoute
        localActivityAlertID = entry.localActivityAlertID
        localActivityRowID = entry.localActivityRowID
        alertActivityReturn = entry.alertReturn
        selection = entry.item
    }

    private func followLink(to item: SidebarItem, alertReturn: AlertActivityReturn? = nil) {
        guard SidebarItem.availableCases.contains(item), selection != item else { return }
        trail.append(TrailEntry(item: selection,
                                report: selection == .reports ? currentReportScope : nil,
                                agentDetailPath: selection == .agents ? agentDetailPath : [],
                                agentDetailTab: selection == .agents ? agentDetailTab : .overview,
                                replaySessionRoute: selection == .agents ? replaySessionRoute : nil,
                                replayProjectRoute: selection == .agents ? replayProjectRoute : nil,
                                replayReturnStepID: selection == .agents ? replayReturnStepID : nil,
                                localActivityAlertID: selection == .agents ? localActivityAlertID : nil,
                                localActivityRowID: selection == .agents ? localActivityRowID : nil,
                                alertReturn: alertReturn))
        resetAgentRoute()
        selection = item
    }

    func writeRule(_ rule: Rule) {
        ruleRequest = RuleRequest(rule: rule)
        showRules()
    }

    func showAlerts() {
        show(.alerts)
    }

    func reviewAlerts(_ target: AlertReviewTarget = .new) {
        alertReviewTarget = target
        alertReviewSelectionID = nil
        alertReviewRequest = AlertReviewRequest(target: target)
        show(.alerts)
    }

    func publishAlertReviewSelection(_ id: AlertRecord.ID, for requestID: UUID? = nil) {
        if let requestID {
            guard alertReviewRequest?.id == requestID else { return }
        } else {
            guard alertReviewTarget != nil else { return }
        }
        alertReviewSelectionID = id
    }

    func consumeAlertReviewRequest(id: UUID) {
        guard alertReviewRequest?.id == id else { return }
        alertReviewRequest = nil
    }

    func showRules() {
        show(.rules)
    }

    func showSources(_ tab: SourcesTab = .collector) {
        sourcesTab = tab
        show(.sources)
    }

    func showPackReviews() {
        show(.rules)
        policyRequest = PolicyRequest(destination: .managedPack(nil))
    }

    func showPolicyPack(_ packID: String) {
        show(.rules)
        policyRequest = PolicyRequest(destination: .managedPack(packID))
    }

    func showPolicy(_ destination: PolicyDestination) {
        show(.rules)
        policyRequest = PolicyRequest(destination: destination)
    }

    func showAgentPolicy(agentID: String, section: AgentPolicySection, guardrailID: UUID? = nil) {
        agentPolicyRequest = AgentPolicyRequest(agentID: agentID, section: section, guardrailID: guardrailID)
        followLink(to: .agents)
    }

    func showInspectionSetup() {
        guard SidebarItem.availableCases.contains(.inspect) else { return }
        inspectRequest = InspectRequest(search: "", opensSetup: true)
        followLink(to: .inspect)
    }

    func showInspectionPolicy(_ section: InspectPolicySection, policyID: UUID? = nil) {
        guard SidebarItem.availableCases.contains(.inspect) else { return }
        inspectRequest = InspectRequest(search: "", policySection: section, policyID: policyID)
        followLink(to: .inspect)
    }

    func showReport(filter: TrafficFilter, granularity: Granularity? = nil,
                    start: Date? = nil, end: Date? = nil) {
        reportRequest = ReportRequest(filter: filter, granularity: granularity,
                                      start: start, end: end)
        followLink(to: .reports)
    }

    /// Open Inspect already looking at one app, host or address.
    ///
    /// Inspect searches one field across hosts, paths, app names, tools and bodies, so "show me this row's
    /// traffic" is that field pre-filled rather than a second filtering mechanism. It also means the search
    /// stays visible and editable: someone who arrives here can widen or narrow it without going back.
    func showInspect(search: String, potentialHarmOnly: Bool = false) {
        guard SidebarItem.availableCases.contains(.inspect) else { return }
        inspectRequest = InspectRequest(search: search, potentialHarmOnly: potentialHarmOnly)
        followLink(to: .inspect)
    }

    /// Scope Inspect to one app or one destination, rather than searching for its name.
    ///
    /// The first version of this put the name in the search field, which reads well — visible, editable — but
    /// Inspect searches response bodies too, so "Claude Code" matched every page whose HTML happens to contain
    /// those words. The scope is still shown and still removable; it is just no longer a text match.
    func showInspect(app: (bundleID: String, name: String)? = nil,
                     appIDs: [String] = [], appName: String? = nil, host: String? = nil,
                     hostIncludesSubdomains: Bool = true,
                     includeAttributedChildren: Bool = false, agentParent: String? = nil,
                     mcpServer: String? = nil, potentialHarmOnly: Bool = false,
                     window: AgentWindow = .day, interval: DateInterval? = nil, exchangeID: Int64? = nil) {
        guard SidebarItem.availableCases.contains(.inspect) else { return }
        inspectRequest = InspectRequest(search: "", appID: app?.bundleID,
                                       appIDs: app == nil ? appIDs : [], appName: app?.name ?? appName, host: host,
                                       hostIncludesSubdomains: hostIncludesSubdomains,
                                       includeAttributedChildren: includeAttributedChildren,
                                       agentParent: agentParent, mcpServer: mcpServer,
                                       potentialHarmOnly: potentialHarmOnly, window: window, interval: interval,
                                       exchangeID: interval == nil ? nil : exchangeID)
        followLink(to: .inspect)
    }
}

@MainActor
enum InspectNavigationScope {
    static func canInspect(_ filter: TrafficFilter, requireDestination: Bool = true) -> Bool {
        if filter.owner != nil || filter.domainSuffix != nil || filter.appProtocol != nil || filter.channel != nil {
            return false
        }
        // Inspected exchanges retain the requested host but not its resolved address. An address-only Reports row
        // therefore cannot be represented honestly; a host row may still carry its observed address as evidence.
        if filter.remoteIP != nil, filter.domain == nil { return false }
        guard let domain = filter.domain else { return !requireDestination }
        return HostCanonicalizer.host(domain) != nil && HostCanonicalizer.address(domain) == nil
    }

    static func showInspect(_ nav: AppNavigation, filter: TrafficFilter, sourceTitle: String? = nil,
                            requireDestination: Bool = true, potentialHarmOnly: Bool = false,
                            window: AgentWindow = .day) {
        guard canInspect(filter, requireDestination: requireDestination) else { return }
        let app = filter.bundleIDs.isEmpty
            ? filter.bundleID.flatMap { $0.isEmpty ? nil : ($0, sourceTitle ?? $0) }
            : nil
        let host = filter.domain.flatMap(HostCanonicalizer.host)
        nav.showInspect(app: app, appIDs: filter.bundleIDs, appName: sourceTitle,
                        host: host, hostIncludesSubdomains: false,
                        includeAttributedChildren: filter.includeAttributedChildren,
                        agentParent: filter.agentParent, mcpServer: filter.mcpServer,
                        potentialHarmOnly: potentialHarmOnly, window: window)
    }
}

/// A request from another screen to open Inspect scoped to something.
struct InspectRequest: Equatable {
    var search: String
    /// The exact app identity or merged alias set to scope to, and the name to show on the chip that says so.
    var appID: String? = nil
    var appIDs: [String] = []
    var appName: String? = nil
    var host: String? = nil
    var hostIncludesSubdomains = true
    var includeAttributedChildren = false
    var agentParent: String? = nil
    var mcpServer: String? = nil
    /// Explicitly displayed and removable in Inspect; Reports uses it for the potential-harm drill-in.
    var potentialHarmOnly = false
    /// Opens the general setup page without selecting a policy editor.
    var opensSetup = false
    /// Opens setup on the contextual editor that owns this kind of policy.
    var policySection: InspectPolicySection? = nil
    /// The exact retained policy to edit. Nil keeps section-level navigation for generic setup links.
    var policyID: UUID? = nil
    /// The relative inspection window to use when the request has no fixed bounds.
    var window: AgentWindow = .day
    /// A fixed investigation range, with an inclusive start and exclusive end.
    var interval: DateInterval? = nil
    /// Select only if this exchange is still present in the visible, scoped result.
    var exchangeID: Int64? = nil
    var id = UUID()
}
