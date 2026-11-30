import SwiftUI

private struct AlertsSidebarLabel: View {
    let badge: TrafficAlertBadge

    var body: some View {
        Label(SidebarItem.alerts.title, systemImage: SidebarItem.alerts.icon)
            .badge(badge.count)
    }
}

struct ContentView: View {
    @ObservedObject private var localization = Localization.shared
    @ObservedObject var rulePacks: RulePackStore
    @EnvironmentObject var monitor: TrafficMonitor
    @EnvironmentObject var nav: AppNavigation
    @EnvironmentObject var updater: UpdateChecker
    @EnvironmentObject var focus: FocusStore
    @EnvironmentObject var mainWindowPresenter: MainWindowPresenter
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    @State private var demoPluginReview: PluginPackageReview?
    @State private var expandedAgentActivity: AgentActivityPresentation?

    var body: some View {
        NavigationSplitView {
            List(selection: Binding(get: { nav.selection }, set: { value in
                guard let value, value != nav.selection else { return }
                // AppKit can replay a restored sidebar row after screenshot launch arguments have selected a screen.
                // Pin only deterministic demo captures; ordinary demo sessions remain navigable.
                guard !(DemoData.isEnabled && UserDefaults.standard.bool(forKey: "FLPinScreenshotScreen")) else { return }
                // AppKit reports selection from inside NSTableView's delegate callback. A main-actor Task can begin
                // before that callback unwinds, so dispatch explicitly to the next run-loop turn before publishing
                // navigation. AppKit warns about the reentrant reload today and will assert on it in the future.
                DispatchQueue.main.async {
                    guard value != nav.selection else { return }
                    nav.show(value)
                }
            })) {
                ForEach(SidebarSection.allCases) { section in
                    Section(section.title) {
                        ForEach(section.items) { item in
                            if item == .alerts {
                                AlertsSidebarLabel(badge: monitor.alertBadge)
                                    .tag(item)
                            } else {
                                Label(item.title, systemImage: item.icon)
                                    .badge(item == .rules ? rulePacks.pendingReviewCount : 0)
                                    .tag(item)
                            }
                        }
                    }
                }
            }
            .navigationSplitViewColumnWidth(min: 170, ideal: 190)
            .tint(FL.accent)
            .safeAreaInset(edge: .bottom) {
              VStack(spacing: 0) {
                if let update = updater.pendingUpdate {
                    Button { openWindow(id: "update") } label: {
                        Label(L("Flowlight %@ is available", update.version), systemImage: "arrow.down.circle.fill")
                            .font(.caption.bold())
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 10).padding(.vertical, 7)
                            .background(FL.accent.opacity(0.14), in: RoundedRectangle(cornerRadius: Radius.chip))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal, 10)
                    .help(L("See what's new and download the update"))
                }
                FocusBar()
                CaptureSourceStatus(liveState: monitor.liveState)
              }
            }
        } detail: {
            Group {
                switch nav.selection {
                case .live: LiveView(liveState: monitor.liveState)
                case .agents: AgentsView()
                case .reports: ReportsView()
                case .visualize: VisualizeView()
                case .alerts: AlertsView()
                case .rules: RulesView()
                case .inspect: InspectView()
                case .ask: AskView()
                case .sources: SourcesView(selection: $nav.sourcesTab)
                case .advisories:
                    AdvisoriesView(store: monitor.advisories, updater: monitor.advisoryCatalog)
                }
            }
            // Keep native navigation sections under the sidebar's own style.
            .disclosureGroupStyle(FullWidthDisclosureStyle())
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .safeAreaInset(edge: .top, spacing: 0) {
                VStack(spacing: 0) {
                    if focus.isActive {
                        FocusScopeNotice(isFiltering: nav.fullyAppliesFocus(focus.scope))
                    }
                    if rulePacks.pendingReviewCount > 0 { packReviewBanner }
                }
            }
            // The shell owns cross-page Back. Each destination owns its trailing actions and Help.
            .toolbar {
                if nav.selection == .agents, !nav.agentDetailPath.isEmpty {
                    ToolbarItem(placement: .navigation) {
                        Button { nav.goBackInAgents() } label: {
                            Label(L("Back"), systemImage: "chevron.backward")
                        }
                        .help(nav.replaySessionRoute == nil ? L("AI Agents") : nav.agentDetailTab.title)
                        .accessibilityIdentifier("agents.back")
                    }
                } else if let destination = nav.backDestination {
                    ToolbarItem(placement: .navigation) {
                        Button { nav.goBack() } label: {
                            Label(L("Back"), systemImage: "chevron.backward")
                        }
                        .help("\(L("Back")): \(destination.title)")
                        .accessibilityLabel("\(L("Back")): \(destination.title)")
                        .accessibilityIdentifier("toolbar.back")
                    }
                }
            }
        }
        .environment(\.expandedAgentActivity, $expandedAgentActivity)
        .disabled(expandedAgentActivity != nil)
        .accessibilityHidden(expandedAgentActivity != nil)
        .overlay {
            if let presentation = expandedAgentActivity {
                VStack(alignment: .leading, spacing: Spacing.m) {
                    Text(presentation.agentName).font(.title2.weight(.semibold))
                    AgentActivityGraph.Panel(presentation: presentation) {
                        Button(L("Close"), systemImage: "xmark") { expandedAgentActivity = nil }
                            .keyboardShortcut(.cancelAction)
                            .accessibilityIdentifier("agents.activity-close")
                    }
                }
                .padding(Spacing.l)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(Color(nsColor: .windowBackgroundColor))
                .accessibilityIdentifier("agents.activity-expanded")
                .onExitCommand { expandedAgentActivity = nil }
            }
        }
        .id(localization.revision)
        .onAppear {
            // UI-test demos must expose the same main scene that menu-bar recovery presents. This is intentionally
            // limited to the disposable fixture; production background-only launches remain presenter-controlled.
            guard DemoData.isUITesting else { return }
            DispatchQueue.main.async {
                mainWindowPresenter.present { openWindow(id: "main") }
            }
        }
        .task {
            guard demoPluginReview == nil, let url = DemoData.pluginReviewURL else { return }
            if let data = try? Data(contentsOf: url) {
                demoPluginReview = try? monitor.plugins.reviewPackage(data: data)
            }
        }
        .sheet(item: $demoPluginReview) { review in
            PluginPackageReviewSheet(review: review) { _ in demoPluginReview = nil }
        }
        .onReceive(NotificationCenter.default.publisher(for: .flowlightOpenUpdate)) { _ in openWindow(id: "update") }
        .background(WindowSizer())
        .background(MainWindowReporter(presenter: mainWindowPresenter))
        .background(WindowVisibilityReporter { window, visible in
            monitor.windowVisibility(window, isVisible: visible)
        })
        .onChange(of: updater.showWindow) { _, show in
            if show { openWindow(id: "update"); updater.showWindow = false }
        }
        .onChange(of: monitor.showCaptureOnboarding, initial: true) { was, show in
            // A single Window scene, so several restored main windows don't compete to present it.
            if show { openWindow(id: "capture-onboarding") } else if was { dismissWindow(id: "capture-onboarding") }
        }
        .alert(L("Error"), isPresented: Binding(get: { monitor.lastError != nil }, set: { if !$0 { monitor.lastError = nil } })) {
            Button(L("OK")) { monitor.lastError = nil }
        } message: {
            Text(monitor.lastError ?? "")
        }
    }

    private var packReviewBanner: some View {
        Button { nav.showPackReviews() } label: {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(FL.warning)
                Text(rulePacks.pendingReviewCount == 1
                     ? L("One pack needs review")
                     : L("%lld packs need review", rulePacks.pendingReviewCount))
                Spacer(minLength: 8)
                Text(L("Review…"))
                    .foregroundStyle(FL.accent)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .font(.callout)
            .padding(.horizontal, 16).padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .background(.bar)
            .overlay(alignment: .bottom) { Divider() }
        }
        .buttonStyle(.plain)
        .help(L("Review…"))
    }
}

/// The one-second capture indicator owns the live-state observation so it can update without rebuilding ContentView
/// and whichever full-screen destination is currently retained in its navigation hierarchy.
private struct CaptureSourceStatus: View {
    @ObservedObject var liveState: TrafficLiveState
    @EnvironmentObject var monitor: TrafficMonitor
    @EnvironmentObject var nav: AppNavigation

    var body: some View {
        Button { nav.showSources(.collector) } label: {
            HStack(alignment: .top, spacing: 8) {
                LiveDot(color: liveState.isReceiving ? FL.good : FL.warning,
                        active: liveState.isReceiving)
                    .padding(.top, 4)
                VStack(alignment: .leading, spacing: 2) {
                    Text(DemoData.isEnabled ? L("Demo data")
                         : monitor.mode == .networkExtension ? L("Network Extension") : L("nettop sampler"))
                        .font(.caption.bold())
                    Text(monitor.status).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(10)
        .help(L("Capture source status — click to configure"))
        .accessibilityLabel(L("Capture status: %@", monitor.status))
    }
}
