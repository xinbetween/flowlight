import AppKit
import ServiceManagement
import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    typealias K = AnomalySettings.Keys
    @AppStorage(K.notifications) private var notifications = true
    @AppStorage(K.menuBarRates) private var menuBarRates = true
    @AppStorage(K.backgroundOnly) private var backgroundOnly = false
    // Read once the pane is on screen, never in the property's default expression: that
    // expression re-runs every time this struct is constructed, and `Settings { }` is
    // rebuilt whenever the App body is invalidated — which TrafficMonitor does every
    // second. SMAppService.status is a synchronous XPC round trip to smd, so the default
    // form put blocking IPC on the main thread at 1 Hz for the life of the process.
    @State private var launchAtLogin = false
    @State private var loginItemError: String?

    var body: some View {
        TabView {
            Form {
                LanguageRow()
                Toggle(L("Launch at login"), isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { _, enabled in setLaunchAtLogin(enabled) }
                    .task { launchAtLogin = SMAppService.mainApp.status == .enabled }
                if let loginItemError { Text(loginItemError).font(.caption).foregroundStyle(FL.critical) }
                Toggle(isOn: $backgroundOnly) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L("Run in the background"))
                        Text(L("No Dock icon and no Cmd-Tab entry. Flowlight keeps recording and stays reachable from the menu bar."))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Toggle(L("Show live rates in the menu bar"), isOn: $menuBarRates)
                NotificationSettingsRow(enabled: $notifications)
                UpdateSettingsRow()
            }
            .formStyle(.grouped)
            .frame(height: 340)
            .tabItem { Label(L("General"), systemImage: "gearshape") }

            DataPrivacySettingsTab()
                .tabItem { Label(L("Data & Privacy"), systemImage: "hand.raised.square") }
        }
        .frame(width: 540)
    }

    private func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            loginItemError = nil
        } catch {
            loginItemError = error.localizedDescription
            launchAtLogin = SMAppService.mainApp.status == .enabled
        }
    }
}

/// Durable local-data choices stay in Settings; source operation and alert tuning live where their effects appear.
struct DataPrivacySettingsTab: View {
    @EnvironmentObject var monitor: TrafficMonitor
    @AppStorage(AnomalySettings.Keys.retentionHours) private var retentionHours = 6.0
    @State private var confirmClear = false

    var body: some View {
        Form {
            Section {
                Stepper(value: $retentionHours, in: 1...72, step: 1) {
                    LabeledContent(L("Keep per-second data"), value: L("%lld h", Int(retentionHours)))
                }
            } header: {
                Text(L("Storage"))
            } footer: {
                Text(L("Minute rollups are kept 14 days, hourly 400 days, daily forever. Alerts are kept 90 days."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            HistoryTransferSettingsSection(store: monitor.historyArchives)
            AdvisoryCatalogSettingsSection(updater: monitor.advisoryCatalog)

            Section {
                LabeledContent(L("Database")) {
                    Text(monitor.db.url.path)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .lineLimit(2)
                }
                Button(L("Reveal in Finder")) {
                    NSWorkspace.shared.activateFileViewerSelecting([monitor.db.url])
                }
                Button(L("Clear All Data…"), role: .destructive) { confirmClear = true }
            } header: {
                Text(L("Data & Privacy"))
            }
        }
        .formStyle(.grouped)
        .frame(height: 440)
        .confirmationDialog(L("Delete all recorded traffic, imported History, baselines and alerts?"), isPresented: $confirmClear) {
            Button(L("Delete everything"), role: .destructive) { monitor.clearAllData() }
        }
        // Settings is a separate scene. A database-clear failure must be visible here even when the main window,
        // which has its own monitor error alert, is closed or behind this one.
        .alert(L("Error"), isPresented: Binding(
            get: { monitor.lastError != nil },
            set: { if !$0 { monitor.lastError = nil } }
        )) {
            Button(L("OK")) { monitor.lastError = nil }
        } message: {
            Text(monitor.lastError ?? "")
        }
    }
}

private struct HistoryTransferSettingsSection: View {
    @ObservedObject var store: HistoryArchiveStore
    @State private var busy = false
    @State private var showImportConfirmation = false
    @State private var prepared: HistoryArchiveLibrary.Prepared?
    @State private var removal: HistoryArchive?
    @State private var showRemovalConfirmation = false
    @State private var status: String?
    @State private var failure: String?

    private static let archiveType = UTType(filenameExtension: "flowlight-history", conformingTo: .data) ?? .data

    var body: some View {
        Section {
            HStack {
                Button(L("Export Traffic History…"), action: chooseExport)
                    .accessibilityIdentifier("settings.history-export")
                Button(L("Import Traffic History…"), action: chooseImport)
                    .accessibilityIdentifier("settings.history-import")
            }
            .disabled(busy || prepared != nil)
            if busy {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(L("Processing traffic history…")).foregroundStyle(.secondary)
                    Spacer()
                    Button(L("Cancel")) { store.cancelTransfer() }
                }
            }
            ForEach(store.archives) { archive in
                LabeledContent {
                    Button(L("Remove…"), role: .destructive) {
                        removal = archive
                        showRemovalConfirmation = true
                    }
                    .disabled(busy || prepared != nil)
                    .accessibilityLabel(L("Remove %@", archive.title))
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(archive.title)
                        Text(verbatim: archive.header.bounds.dateLabel)
                        Text(verbatim: archive.header.resolutionLabel)
                    }
                    .font(.caption)
                    .help(archive.header.resolutionDetails)
                }
            }
            if let status { Text(status).font(.caption).foregroundStyle(.secondary) }
            if let failure { Text(failure).font(.caption).foregroundStyle(FL.critical) }
        } header: {
            Text(L("Traffic History Transfer"))
        } footer: {
            Text(L("Exports include this Mac’s retained traffic totals, destinations, routing, and attribution. Captured requests, rules, credentials, settings, and agent sessions stay here. Imported archives keep their resolutions until you remove them and appear as separate datasets in History."))
                .font(.caption).foregroundStyle(.secondary)
        }
        .alert(L("Import traffic history?"), isPresented: $showImportConfirmation, presenting: prepared) { preview in
            Button(L("Cancel"), role: .cancel) { discardPreview() }
            Button(L("Import")) {
                prepared = nil
                perform(success: L("Traffic history is available in the History dataset picker.")) {
                    try await store.publish(preview)
                }
            }
        } message: { preview in
            Text(verbatim: "\(preview.header.resolutionDetails)\n\n\(L("This archive will appear as a separate History dataset."))")
        }
        .confirmationDialog(L("Remove imported History?"), isPresented: $showRemovalConfirmation, presenting: removal) { archive in
            Button(L("Remove %@", archive.title), role: .destructive) {
                removal = nil
                perform(success: L("Imported History removed.")) { try await store.remove(archive) }
            }
        }
        .onDisappear { discardPreview() }
    }

    private func discardPreview() {
        if let prepared { store.discard(prepared) }
        prepared = nil
    }

    private func chooseExport() {
        let panel = NSSavePanel()
        panel.title = L("Export Traffic History")
        panel.allowedContentTypes = [Self.archiveType]
        panel.nameFieldStringValue = "Flowlight-Traffic.flowlight-history"
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            perform(success: L("Traffic history exported.")) { try await store.export(to: url) }
        }
    }

    private func chooseImport() {
        let panel = NSOpenPanel()
        panel.title = L("Import Traffic History")
        panel.allowedContentTypes = [Self.archiveType]
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = false
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            perform {
                prepared = try await store.prepare(url)
                showImportConfirmation = true
            }
        }
    }

    private func perform(success: String? = nil, _ action: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        failure = nil
        status = nil
        busy = true
        Task { @MainActor in
            defer { busy = false }
            do {
                try await action()
                status = success
            } catch is CancellationError {
                status = L("Traffic history transfer cancelled.")
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}

struct AdvisoryCatalogSettingsSection: View {
    @ObservedObject var updater: AdvisoryCatalogUpdater
    var foldersDisabled = false
    @State private var changingAutomaticRefresh = false
    @State private var showClearConfirmation = false
    @State private var projectRoots: [AdvisoryInventoryRoot] = []

    private var automaticRefresh: Binding<Bool> {
        Binding(get: { updater.catalogState.update.automaticRefresh }, set: { enabled in
            changingAutomaticRefresh = true
            Task {
                await updater.setAutomaticRefresh(enabled)
                changingAutomaticRefresh = false
            }
        })
    }

    var body: some View {
        Section {
            Toggle(isOn: automaticRefresh) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L("Check for advisory updates automatically"))
                    Text(L("Only a signed catalog is downloaded; your software inventory never leaves this Mac."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .disabled(changingAutomaticRefresh)
            LabeledContent(L("Catalog source"), value: "flowlight.xinbetween.com")
                .font(.caption)
            LabeledContent(L("Catalog status"), value: updater.advisoryStatusTitle)
                .font(.caption)

            VStack(alignment: .leading, spacing: 6) {
                Text(L("Selected project folders"))
                if projectRoots.isEmpty {
                    Text(L("None selected. The Advisories page also performs a bounded home-folder package scan."))
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    ForEach(projectRoots) { root in
                        HStack {
                            Image(systemName: "folder")
                            Text(root.path).font(.caption.monospaced()).lineLimit(1)
                            Spacer()
                            Button(L("Remove")) { removeProjectRoot(root) }
                                .buttonStyle(.borderless)
                                .disabled(foldersDisabled)
                                .accessibilityLabel(L("Remove scan folder %@", root.path))
                        }
                    }
                }
                Button { chooseProjectRoot() } label: {
                    Label(L("Add project folder…"), systemImage: "plus")
                }
                .disabled(foldersDisabled)
                .accessibilityIdentifier("advisories.add-project-folder")
                .help(L("Choose a project folder to inspect bounded package metadata"))
            }

            Button(L("Refresh advisory catalog now")) {
                Task { await updater.checkNow() }
            }
            .disabled(updater.status == .checking)
            .accessibilityIdentifier("advisories.refresh-catalog")
            Button(L("Clear downloaded advisory data…"), role: .destructive) {
                showClearConfirmation = true
            }
        } header: {
            Text(L("Software advisories"))
        } footer: {
            Text(L("Matching is local and advisory-only. Standard application, executable, Homebrew, and home-folder package locations are bounded; system, generated, and cache folders are skipped. Clearing this data removes the cached catalog and its local matches."))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .task { reloadProjectRoots() }
        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)) { _ in
            reloadProjectRoots()
        }
        .confirmationDialog(L("Clear the cached advisory catalog and local matches?"), isPresented: $showClearConfirmation,
                            titleVisibility: .visible) {
            Button(L("Clear advisory data"), role: .destructive) {
                Task { await updater.clearLocalCatalog() }
            }
        }
    }

    private func reloadProjectRoots() {
        let roots = AdvisoryInventoryPreferences.selectedProjectRoots
        if projectRoots != roots { projectRoots = roots }
    }

    @MainActor
    private func chooseProjectRoot() {
        guard let root = AdvisoryProjectFolderPicker.choose() else { return }
        projectRoots = AdvisoryInventoryPreferences.selectedProjectRoots
        guard !projectRoots.contains(where: { $0.id == root.id }) else { return }
        projectRoots.append(root)
        projectRoots.sort { $0.path.localizedCaseInsensitiveCompare($1.path) == .orderedAscending }
        AdvisoryInventoryPreferences.saveSelectedProjectRoots(projectRoots)
    }

    private func removeProjectRoot(_ root: AdvisoryInventoryRoot) {
        projectRoots = AdvisoryInventoryPreferences.selectedProjectRoots.filter { $0.id != root.id }
        AdvisoryInventoryPreferences.saveSelectedProjectRoots(projectRoots)
    }
}

extension AdvisoryCatalogUpdater {
    var advisoryStatusTitle: String {
        switch status {
        case .idle: return L("Not checked")
        case .checking: return L("Checking…")
        case .current: return L("Current")
        case .stale: return L("Stale; using last verified catalog")
        case .recovery: return L("Recovery required")
        case .failed(_, let usingLastKnownGood):
            return usingLastKnownGood ? L("Update failed; using last verified catalog") : L("Update failed")
        }
    }
}

/// Alert sensitivity is edited beside the alerts it produces instead of in a remote Settings tab.
struct DetectionSettingsView: View {
    @EnvironmentObject var monitor: TrafficMonitor
    typealias K = AnomalySettings.Keys
    @AppStorage(K.sigma) private var sigma = 3.0
    @AppStorage(K.learningHours) private var learningHours = 24.0
    @AppStorage(K.minAlertMB) private var minAlertMB = 1.0
    @AppStorage(K.idleMinutes) private var idleMinutes = 10.0
    @AppStorage(K.idleUploadMB) private var idleUploadMB = 5.0
    @AppStorage(K.firstContact) private var firstContact = true
    @AppStorage(K.nonStandardPorts) private var nonStandardPorts = true
    @AppStorage(K.ignoreAppleApps) private var ignoreAppleApps = true
    @AppStorage(K.agentSensitive) private var agentSensitive = true
    @AppStorage(K.agentUnnamed) private var agentUnnamed = true
    @AppStorage(K.agentEgressMB) private var agentEgressMB = 100.0
    @AppStorage(K.agentAway) private var agentAway = true
    @AppStorage(K.agentAwayMinutes) private var agentAwayMinutes = 15.0
    @State private var showClearLocalRiskConfirmation = false

    var body: some View {
        Form {
            Section {
                Stepper(value: $sigma, in: 1.5...10, step: 0.5) {
                    LabeledContent(L("Z-score threshold"), value: "\(sigma.formatted())σ")
                }
                Stepper(value: $learningHours, in: 0...336, step: 6) {
                    LabeledContent(L("Learning period per app"), value: L("%lld h", Int(learningHours)))
                }
                Stepper(value: $minAlertMB, in: 0...1000, step: 1) {
                    LabeledContent(L("Ignore hours below"), value: L("%@ MB", minAlertMB.formatted()))
                }
            } footer: {
                Text(L("Hourly traffic and daily destination counts are compared with each app's rolling baseline."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section(L("Rules")) {
                Toggle(L("First contact with a new domain"), isOn: $firstContact)
                Toggle(L("Connections to non-standard ports"), isOn: $nonStandardPorts)
                Toggle(L("Ignore Apple's own apps"), isOn: $ignoreAppleApps)
                Text(L("macOS talks to Apple constantly — updates, iCloud, push, time — and reporting all of it buries the one line that matters. Their traffic is still recorded, still shown in Live and History, and still subject to every rule and guardrail."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                Toggle(L("Agent uses email, file transfer, SSH, tunnels or databases"), isOn: $agentSensitive)
                Toggle(L("Agent connects to a raw IP on an unusual port"), isOn: $agentUnnamed)
                Stepper(value: $agentEgressMB, in: 1...10_000, step: 10) {
                    LabeledContent(L("Uploads to non-AI hosts above"), value: L("%lld MB/h", Int(agentEgressMB)))
                }
                Toggle(L("Agent active while you're away"), isOn: $agentAway)
                Stepper(value: $agentAwayMinutes, in: 1...240, step: 1) {
                    LabeledContent(L("Away after"), value: L("%lld min without input", Int(agentAwayMinutes)))
                }
                .disabled(!agentAway)
            } header: {
                Text(L("AI agents"))
            } footer: {
                Text(L("Agents include recognized tools such as Claude Code, Codex and Cursor, plus non-browser apps that contact a known LLM API provider. Their learning period is 1 hour instead of 24 hours."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section(L("Traffic without UI activity")) {
                Stepper(value: $idleMinutes, in: 1...240, step: 1) {
                    LabeledContent(L("App idle for at least"), value: L("%lld min", Int(idleMinutes)))
                }
                Stepper(value: $idleUploadMB, in: 0.5...1000, step: 0.5) {
                    LabeledContent(L("Uploading more than"), value: L("%@ MB/min", idleUploadMB.formatted()))
                }
            }
            LocalRiskSettingsSection(showClearConfirmation: $showClearLocalRiskConfirmation)
        }
        .formStyle(.grouped)
        .confirmationDialog(L("Clear local analyses?"), isPresented: $showClearLocalRiskConfirmation,
                            titleVisibility: .visible) {
            Button(L("Clear analyses"), role: .destructive) { monitor.clearLocalRiskAnalyses() }
        } message: {
            Text(L("This removes only local potential-harm scores and explanations. Recorded requests, response bodies, alerts, rules, and inspection settings stay in place."))
        }
    }
}

private struct NotificationSettingsRow: View {
    @Binding var enabled: Bool
    @State private var authorization: NotificationAuthorizationState = .unknown

    var body: some View {
        Toggle(isOn: $enabled) {
            VStack(alignment: .leading, spacing: 2) {
                Text(L("Show notifications for warnings"))
                Text(statusTitle)
                    .font(.caption)
                    .foregroundStyle(authorization == .denied ? FL.warning : .secondary)
            }
        }
        .onChange(of: enabled) { _, value in
            guard value else { return }
            Task { authorization = await Notifier.requestAuthorizationAndWait() }
        }
        .task { authorization = await Notifier.authorizationState() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { authorization = await Notifier.authorizationState() }
        }
        if authorization == .denied {
            Button(L("Open System Settings")) { Notifier.openSystemNotificationSettings() }
        } else if enabled && authorization == .notRequested {
            Button(L("Allow")) {
                Task { authorization = await Notifier.requestAuthorizationAndWait() }
            }
            .accessibilityIdentifier("settings.notifications.allow")
        }
    }

    private var statusTitle: String {
        switch authorization {
        case .active: return L("Active")
        case .denied: return L("Not allowed")
        case .notRequested: return L("Not requested")
        case .unknown: return L("Unknown")
        }
    }
}

struct MenuBarContent: View {
    @ObservedObject var liveState: TrafficLiveState
    @AppStorage(AnomalySettings.Keys.backgroundOnly) private var backgroundOnly = false
    @EnvironmentObject var monitor: TrafficMonitor
    @EnvironmentObject var extensionManager: ExtensionManager
    @EnvironmentObject var nav: AppNavigation
    @EnvironmentObject var updater: UpdateChecker
    @EnvironmentObject var focus: FocusStore
    @EnvironmentObject var mainWindowPresenter: MainWindowPresenter
    @Environment(\.openWindow) private var openWindow

    private var reviewAlertCount: Int {
        max(monitor.unacknowledgedAlerts,
            DemoData.showsAlertReview ? DemoData.alertReviewNewCount : 0)
    }

    var body: some View {
        if let notice = extensionManager.recoveryNotice() {
            Button {
                nav.showSources(.collector)
                mainWindowPresenter.present { openWindow(id: "main") }
            } label: {
                Label(notice, systemImage: "exclamationmark.triangle.fill")
            }
            .help(L("Open the filter update notice in Flowlight"))
            Divider()
        }
        Text("↓ \(ByteFormat.rate(liveState.currentIn))   ↑ \(ByteFormat.rate(liveState.currentOut))")
        if focus.isActive { Text(L("Focus: %@", focus.summary)) }
        Divider()
        ForEach(liveState.talkers.prefix(5)) { t in
            Text("\(t.name): ↓ \(ByteFormat.rate(t.rateIn))  ↑ \(ByteFormat.rate(t.rateOut))")
        }
        Divider()
        Button {
            reviewNewAlerts()
        } label: {
            // Keep the review affordance present even when the count is zero. The warning/status item is still the
            // visual signal for new work, but an always-available menu action is more reliable across asynchronous
            // count refreshes and lets a user open the New filter without waiting for the badge to settle.
            let title = reviewAlertCount == 0
                ? L("Review new alerts in Flowlight")
                : reviewAlertCount == 1
                    ? L("%lld unacknowledged alert", reviewAlertCount)
                    : L("%lld unacknowledged alerts", reviewAlertCount)
            Label(title, systemImage: "exclamationmark.triangle.fill")
                .accessibilityIdentifier("menu.review-new-alerts.label")
        }
        // Combine the Label into the action element before MenuBarExtra bridges it to AppKit. Without this, some
        // Xcode/macOS hosts expose only a non-clickable text child and discard the Button's identifier.
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("menu.review-new-alerts")
        // MenuBarExtra promotes this Button to an NSMenuItem. Keep a stable spoken label when the host drops
        // SwiftUI's identifier during that promotion; the count remains visible in the menu title.
        .accessibilityLabel(L("Review new alerts in Flowlight"))
        .help(L("Review new alerts in Flowlight"))
        Divider()
        Button(L("Open Flowlight")) {
            mainWindowPresenter.present { openWindow(id: "main") }
        }
        .keyboardShortcut("o")
        if backgroundOnly {
            Button(L("Show Dock Icon")) { backgroundOnly = false }
        }
        if !focus.targets.isEmpty {
            Button(focus.isOn ? L("Turn Focus Off") : L("Turn Focus On")) { focus.isOn.toggle() }
        }
        if let update = updater.pendingUpdate {
            Button(L("Update Available: Flowlight %@…", update.version)) {
                openWindow(id: "update")
                NSApp.activate()
            }
        } else {
            CheckForUpdatesButton()
        }
        Button(L("Quit")) { NSApp.terminate(nil) }.keyboardShortcut("q")
    }

    private func reviewNewAlerts() {
        monitor.prepareAlertReviewDemo()
        nav.reviewAlerts(.new)
        mainWindowPresenter.present { openWindow(id: "main") }
    }
}

/// Automatic update checks: the toggle, the last result, and a manual check.
struct UpdateSettingsRow: View {
    @EnvironmentObject var updater: UpdateChecker
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Toggle(isOn: Binding(get: { updater.automatic }, set: { updater.automatic = $0 })) {
            VStack(alignment: .leading, spacing: 2) {
                Text(L("Check for updates automatically"))
                Text(L("Once a day, Flowlight asks GitHub for the latest release. The request carries only your IP address and Flowlight's version."))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        LabeledContent(L("Version %@", updater.currentVersion)) {
            HStack(spacing: 8) {
                Text(status).font(.caption).foregroundStyle(.secondary)
                Button(L("Check Now")) {
                    openWindow(id: "update")
                    Task { await updater.check(userInitiated: true) }
                }
                .disabled(updater.state == .checking)
            }
        }
    }

    private var status: String {
        switch updater.state {
        case .checking: return L("Checking…")
        case .available(let r): return L("%@ available", r.version)
        case .upToDate: return L("Up to date")
        case .failed: return L("Last check failed")
        case .downloading: return L("Downloading…")
        case .ready(let r, _): return L("%@ ready to install", r.version)
        case .installing: return L("Installing…")
        case .idle:
            return updater.lastCheck.map { L("Checked %@", $0.formatted(.relative(presentation: .named))) } ?? L("Not checked yet")
        }
    }
}

/// Choosing the interface language.
///
/// "System" is the default and the honest one, but it leaves someone guessing which language that turned out to
/// be — so when it is chosen the row says underneath what is actually being shown.
private struct LanguageRow: View {
    @ObservedObject private var localization = Localization.shared
    @State private var confirming: AppLanguage?
    @State private var failure: String?

    var body: some View {
        // One Group so the dialogs below attach to something: the rows themselves are a tuple, and a modifier
        // on a tuple is a modifier on nothing.
        Group {
            Picker(L("Language"), selection: Binding(get: { localization.language },
                                                     set: { confirming = $0 })) {
                Text(L("System")).tag(AppLanguage.system)
                Divider()
                ForEach(AppLanguage.translated) { language in
                    // Each written in its own language: someone looking for theirs is not reading the others.
                    Text(language.title).tag(language)
                }
            }
            if localization.language == .system {
                Text(L("Now showing %@", localization.effective.title))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Text(L("The interface follows your Mac's language when this is set to System, and falls back to English for languages Flowlight hasn't been translated into."))
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text(L("Changing it restarts Flowlight, so the menus macOS draws change too. The Network Extension keeps filtering while it does."))
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .confirmationDialog(L("Restart Flowlight in this language?"), isPresented: Binding(
            get: { confirming != nil }, set: { if !$0 { confirming = nil } })) {
            Button(L("Restart")) {
                // Stored first, so the copy that starts in a moment reads the new choice.
                if let chosen = confirming { localization.language = chosen }
                confirming = nil
                AppRestart.now { failure = $0 }
            }
            Button(L("Cancel"), role: .cancel) { confirming = nil }
        } message: {
            Text(L("The window follows the new language straight away; the application menu, the open and save panels and the standard buttons only change when Flowlight starts again."))
        }
        .alert(L("Flowlight couldn't restart itself"), isPresented: Binding(
            get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button(L("OK")) { failure = nil }
        } message: {
            // The language is already saved either way, so quitting and opening it again finishes the job.
            Text(L("%@ — the language is saved, so quitting and opening Flowlight again will finish the change.",
                   failure ?? ""))
        }
    }
}
