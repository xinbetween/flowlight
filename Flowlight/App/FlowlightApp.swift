import SwiftUI

/// Handles the one thing SwiftUI's scene lifecycle doesn't give cleanly: a hook that runs as the app quits, used to
/// strip the proxy routing Flowlight persisted into agents' settings files so a clean quit never leaves one pointing
/// at a proxy that is about to stop. A crash skips this; `ProxyJanitor` covers that.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private static var didFinishLaunching = false
    private static var didStart = false
    private static var startup: (() -> Void)?

    static func installStartup(_ action: @escaping () -> Void) {
        guard !didStart else { return }
        startup = action
        runStartupIfReady()
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        // Screenshot runs need a deterministic appearance even when the reviewing Mac itself uses Dark Mode.
        // Keep the override demo-only so no launch argument can change the appearance of a real user's app.
        guard DemoData.isEnabled,
              UserDefaults.standard.bool(forKey: "FLForceLightAppearance") else { return }
        NSApp.appearance = NSAppearance(named: .aqua)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Self.didFinishLaunching = true
        Self.runStartupIfReady()
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        // The user can enable a disabled filter in System Settings even after closing the setup window.
        guard !FlowlightApp.runningTests, !DemoData.isEnabled else { return }
        ExtensionManager.current?.refresh()
    }

    private static func runStartupIfReady() {
        guard didFinishLaunching, !didStart, let startup else { return }
        didStart = true
        self.startup = nil
        startup()
    }

    #if DEBUG
    static func resetStartupForTests(didFinishLaunching: Bool = false) {
        guard FlowlightApp.runningTests else { return }
        self.didFinishLaunching = didFinishLaunching
        didStart = false
        startup = nil
    }
    #endif

    func applicationWillTerminate(_ notification: Notification) {
        // Not in tests (they share this process), and not in a demo or screenshot run: that is a throwaway instance
        // with its own database, and it must never strip the enforcement the real running app owns.
        guard !FlowlightApp.runningTests, !DemoData.isEnabled else { return }
        SettingsEnforcer.shared.relaxAll()
        UpdateLaunchPolicy.markCleanExit()
    }
}

/// Owns the actual main AppKit window so menu-bar actions can restore it without guessing by title. Opening a
/// SwiftUI scene and activating the process are separate operations; activation is deliberately last so a restored
/// background-only app has a real key window by the time it becomes active.
@MainActor
final class MainWindowPresenter: ObservableObject {
    private final class WindowReference {
        weak var value: NSWindow?

        init(_ value: NSWindow) {
            self.value = value
        }
    }

    private var windows: [ObjectIdentifier: WindowReference] = [:]
    private var registrationOrder: [ObjectIdentifier] = []
    private var primaryWindowID: ObjectIdentifier?
    private let suppressInitialPresentation: () -> Bool
    private var didHandleInitialRegistration = false
    private(set) var presentationPending = false

    init(suppressInitialPresentation: @escaping () -> Bool = { false }) {
        self.suppressInitialPresentation = suppressInitialPresentation
    }

    func register(_ window: NSWindow) {
        removeReleasedWindows()
        let identifier = ObjectIdentifier(window)
        window.isReleasedWhenClosed = false
        if !didHandleInitialRegistration {
            didHandleInitialRegistration = true
            if !presentationPending, suppressInitialPresentation() {
                window.orderOut(nil)
            }
        }
        if windows[identifier] == nil {
            windows[identifier] = WindowReference(window)
            registrationOrder.append(identifier)
        }
        if primaryWindowID == nil || !primaryWindowIsDirectlyPresentable {
            // SwiftUI may replace a transient hidden window while constructing one scene. Until one is visibly
            // canonical, prefer the latest registration; presentation retires the superseded objects.
            primaryWindowID = identifier
        }
        if presentationPending {
            primaryWindowID = identifier
            retireOtherWindows(keeping: window)
            focus(window)
        }
    }

    func unregister(_ window: NSWindow) {
        let identifier = ObjectIdentifier(window)
        windows.removeValue(forKey: identifier)
        registrationOrder.removeAll { $0 == identifier }
        if primaryWindowID == identifier {
            primaryWindowID = registrationOrder.first
        }
    }

    func present(openWindow: () -> Void) {
        presentationPending = true
        if !FlowlightApp.runningTests {
            NSApp.setActivationPolicy(.regular)
        }
        if let window = preferredWindow() {
            primaryWindowID = ObjectIdentifier(window)
            retireOtherWindows(keeping: window)
            focus(window)
            return
        }

        openWindow()
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  self.presentationPending,
                  let window = self.preferredWindow() else { return }
            self.primaryWindowID = ObjectIdentifier(window)
            self.retireOtherWindows(keeping: window)
            self.focus(window)
        }
    }

    private func canPresentDirectly(_ window: NSWindow) -> Bool {
        window.isVisible || window.isMiniaturized
    }

    private var primaryWindowIsDirectlyPresentable: Bool {
        guard let primaryWindowID,
              let window = windows[primaryWindowID]?.value else { return false }
        return canPresentDirectly(window)
    }

    private func preferredWindow() -> NSWindow? {
        removeReleasedWindows()
        let registered = registrationOrder.compactMap { windows[$0]?.value }
        if let active = registered.first(where: { $0.isKeyWindow || $0.isMainWindow }) {
            return active
        }
        if let primaryWindowID,
           let primary = windows[primaryWindowID]?.value,
           canPresentDirectly(primary) {
            return primary
        }
        if let visible = registered.first(where: canPresentDirectly) {
            return visible
        }
        if let primaryWindowID,
           let primary = windows[primaryWindowID]?.value {
            return primary
        }
        return registered.first
    }

    private func retireOtherWindows(keeping window: NSWindow) {
        let identifier = ObjectIdentifier(window)
        guard let reference = windows[identifier] else { return }
        let duplicates = registrationOrder.compactMap { candidate -> NSWindow? in
            guard candidate != identifier else { return nil }
            return windows[candidate]?.value
        }
        windows = [identifier: reference]
        registrationOrder = [identifier]
        primaryWindowID = identifier
        duplicates.forEach { $0.close() }
    }

    private func removeReleasedWindows() {
        let released = windows.compactMap { identifier, reference in
            reference.value == nil ? identifier : nil
        }
        guard !released.isEmpty else { return }
        for identifier in released {
            windows.removeValue(forKey: identifier)
        }
        registrationOrder.removeAll { released.contains($0) }
        if let primaryWindowID, released.contains(primaryWindowID) {
            self.primaryWindowID = registrationOrder.first
        }
    }

    private func focus(_ window: NSWindow) {
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        if !FlowlightApp.runningTests { NSApp.activate() }
        presentationPending = false
    }
}

/// Remember an interrupted disk-image launch until the installed copy is opened. A database created by an
/// earlier release keeps existing installations out of the first-launch flow.
enum InstallSetupOffer: String {
    case pending, waitingForApplications, shown

    static let key = "onboarding.installSetup"

    static func prepare(defaults: UserDefaults, inApplications: Bool, hasExistingData: @autoclosure () -> Bool) -> Bool {
        if let value = defaults.string(forKey: key), let offer = Self(rawValue: value) {
            return inApplications && offer != .shown
        }
        guard !hasExistingData() else { return false }
        defaults.set(Self.pending.rawValue, forKey: key)
        return inApplications
    }

    static func complete(defaults: UserDefaults) {
        guard defaults.string(forKey: key) != nil else { return }
        defaults.set(Self.shown.rawValue, forKey: key)
    }

    static func applyNewInstallationDefaults(_ defaults: UserDefaults, domain: String) {
        guard defaults.string(forKey: key).flatMap(Self.init(rawValue:)) != nil else { return }
        // Registered defaults are visible across suites, including before the user has saved a choice.
        let saved = defaults.persistentDomain(forName: domain)
        if saved?[AnomalySettings.Keys.captureMode] == nil {
            defaults.set(CaptureMode.networkExtension.rawValue, forKey: AnomalySettings.Keys.captureMode)
        }
        if saved?[InspectionController.Keys.scope] == nil {
            defaults.set(InspectionController.Scope.all.rawValue, forKey: InspectionController.Keys.scope)
        }
    }
}

/// Separate from the setup-window offer: an existing 0.19.6 marker is not a fresh-install grant.
final class StarterPackOffer {
    static let key = "onboarding.managedPackDefaults"
    private static let pending = "0.19.7-pending"
    private let defaults: UserDefaults

    private init(defaults: UserDefaults) { self.defaults = defaults }

    static func prepare(defaults: UserDefaults, hasExistingData: Bool) -> StarterPackOffer? {
        if let marker = defaults.object(forKey: key) {
            return marker as? String == pending ? StarterPackOffer(defaults: defaults) : nil
        }
        guard !hasExistingData, defaults.object(forKey: InstallSetupOffer.key) == nil else { return nil }
        defaults.set(pending, forKey: key)
        return StarterPackOffer(defaults: defaults)
    }

    func complete() { defaults.set("resolved", forKey: Self.key) }
}

@main
struct FlowlightApp: App {
    /// True while the XCTest bundle is being hosted by this app.
    static let runningTests = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @AppStorage(AnomalySettings.Keys.backgroundOnly) private var backgroundOnly = false

    /// `.accessory` drops the Dock icon and the Cmd-Tab entry, which is the point of running in the background.
    /// What it also drops is the menu bar: an accessory app never becomes the active application, so bringing a
    /// window forward left another app's name next to the Apple logo and Flowlight's own menus unreachable.
    ///
    /// So the policy follows the windows rather than the setting alone. While a window is open the app is
    /// `.regular` and owns the menu bar; once the last one closes it goes back to `.accessory` and leaves only
    /// the menu bar item behind.
    private static func applyActivationPolicy(backgroundOnly: Bool) {
        guard !runningTests else { return }
        let hasWindow = NSApp.windows.contains { $0.isVisible && $0.canBecomeMain }
        NSApp.setActivationPolicy(backgroundOnly && !hasWindow ? .accessory : .regular)
        if !backgroundOnly || hasWindow { NSApp.activate() }
    }

    /// Re-applies the policy after windows open or close, since the answer depends on how many are left.
    static func windowsChanged() {
        DispatchQueue.main.async {
            applyActivationPolicy(backgroundOnly: UserDefaults.standard.bool(forKey: AnomalySettings.Keys.backgroundOnly))
        }
    }

    @StateObject private var monitor: TrafficMonitor
    @StateObject private var extensionManager: ExtensionManager
    @StateObject private var nav: AppNavigation
    @StateObject private var updater: UpdateChecker
    @StateObject private var focus: FocusStore
    @StateObject private var mainWindowPresenter: MainWindowPresenter
    @Environment(\.openWindow) private var openWindow
    @State private var openedInstallSetup = false
    private let offerInstallSetup: Bool

    init() {
        let extensionManager = ExtensionManager()
        let defaults = UserDefaults.standard
        let liveDatabase = !DemoData.isEnabled && !Self.runningTests ? TrafficDatabase.installationDatabase() : nil
        let starterPacks = liveDatabase.flatMap {
            StarterPackOffer.prepare(defaults: defaults, hasExistingData: $0.hasExistingData)
        }
        if DemoData.isEnabled {
            offerInstallSetup = extensionManager.isInApplications && DemoData.launchFlag("FLDemoInstallSetup")
        } else {
            offerInstallSetup = !Self.runningTests && InstallSetupOffer.prepare(
                defaults: defaults, inApplications: extensionManager.isInApplications,
                hasExistingData: liveDatabase?.hasExistingData ?? true
            )
        }
        let isNewInstallation = !DemoData.isEnabled && !Self.runningTests
            && defaults.string(forKey: InstallSetupOffer.key).flatMap(InstallSetupOffer.init(rawValue:)) != nil
        if isNewInstallation, let domain = Bundle.main.bundleIdentifier {
            InstallSetupOffer.applyNewInstallationDefaults(defaults, domain: domain)
        }
        let requestStartupNotifications = !DemoData.isEnabled && !isNewInstallation
        let monitor = TrafficMonitor(databaseURL: liveDatabase?.url, waitForFilterSetup: isNewInstallation)
        let starterPackCompletion: (() -> Void)? = if let starterPacks, monitor.db.url == liveDatabase?.url {
            { starterPacks.complete() }
        } else {
            nil
        }
        let nav = AppNavigation()
        let updater = UpdateChecker()
        let focus = FocusStore()
        let mainWindowPresenter = MainWindowPresenter {
            // Disposable demo sessions need an observable initial scene so XCTest can exercise minimize/close before
            // invoking the production presenter path. Real background-only launches retain the hidden-window
            // behavior; the focused AppKit lifecycle tests cover that suppression independently of automation.
            UserDefaults.standard.bool(forKey: AnomalySettings.Keys.backgroundOnly) && !DemoData.isEnabled
        }
        _monitor = StateObject(wrappedValue: monitor)
        _extensionManager = StateObject(wrappedValue: extensionManager)
        _nav = StateObject(wrappedValue: nav)
        _updater = StateObject(wrappedValue: updater)
        _focus = StateObject(wrappedValue: focus)
        _mainWindowPresenter = StateObject(wrappedValue: mainWindowPresenter)

        // Refresh scans can discover reboot-held copies before the reconnect ladder asks for version properties. Keep
        // that evidence attached to the monitor so an actual outage can present the existing restart recovery window.
        extensionManager.onHeldCopiesChanged = { [weak monitor] expectedVersion in
            monitor?.heldCopiesEvidenceChanged(expectedVersion)
        }
        extensionManager.onRebootDeferred = { [weak monitor] in monitor?.extensionRebootDeferred() }
        if isNewInstallation {
            extensionManager.onStateChanged = { [weak monitor] state in monitor?.filterSetupChanged(state) }
        }

        // SwiftUI may restore a background-only launch with no window and without rendering the menu-bar label yet.
        // Core services belong to the application lifecycle, not to either presentation path.
        guard !Self.runningTests else { return }
        AppDelegate.installStartup {
            monitor.start(requestStartupNotifications: requestStartupNotifications, starterPackCompletion: starterPackCompletion)
            monitor.applyFocus(focus.scope)
            extensionManager.refresh()
            extensionManager.matchExtensionToApp { check in
                Task { @MainActor in monitor.extensionVersionCheckCompleted(check) }
            }
            updater.start()
        }
    }

    var body: some Scene {
        // Flowlight owns one app-wide navigation model and one main-window presenter. Keep WindowGroup's reliable
        // scene construction, but opt the main scene out of macOS restoration so legacy copies and stale sidebar
        // state cannot compete with menu-bar deep links. The scene is always created; the presenter orders it out at
        // background launch so menu actions retain a real AppKit window they can foreground without scene reopening.
        WindowGroup("Flowlight", id: "main") {
            ContentView(rulePacks: monitor.rulePacks)
                .defaultAppStorage(DemoData.appStorage)
                .environmentObject(monitor)
                .environmentObject(monitor.replay)
                .environmentObject(extensionManager)
                .environmentObject(nav)
                .environmentObject(updater)
                .environmentObject(focus)
                .environmentObject(mainWindowPresenter)
                .frame(minWidth: 1000, minHeight: 660)
                .onChange(of: backgroundOnly, initial: true) { _, on in Self.applyActivationPolicy(backgroundOnly: on) }
                .onAppear {
                    Self.windowsChanged()
                    guard offerInstallSetup, !openedInstallSetup, !backgroundOnly else { return }
                    openedInstallSetup = true
                    DispatchQueue.main.async { openWindow(id: "install-setup") }
                }
                .onDisappear { Self.windowsChanged() }
        }
        .windowToolbarStyle(.unified)
        .restorationBehavior(.disabled)
        .defaultLaunchBehavior(.presented)
        .commands {
            SidebarCommands()
            CommandGroup(replacing: .appInfo) {
                Button(L("About Flowlight")) { AboutPanel.show() }
            }
            CommandGroup(after: .appInfo) {
                CheckForUpdatesButton().environmentObject(updater)
            }
            CommandGroup(replacing: .help) {
                // Help for wherever you are, first: someone who presses ⌘? on the Rules screen wants the part
                // about rules, not the top of a page they then have to search.
                Button(L("Help for %@", nav.selection.title)) { NSWorkspace.shared.open(Help.forScreen(nav.selection)) }
                    .keyboardShortcut("?", modifiers: .command)
                if extensionManager.isInApplications {
                    Button(L("Set Up Flowlight")) { openWindow(id: "install-setup") }
                }
                Divider()
                Button(L("Flowlight Help")) { NSWorkspace.shared.open(Help.base) }
                Button(L("Questions & Answers")) { NSWorkspace.shared.open(Help.faq) }
                Divider()
                Button(L("What Flowlight Reads on This Mac")) { NSWorkspace.shared.open(Help.agentConfiguration) }
                Button(L("Privacy")) { NSWorkspace.shared.open(Help.privacy) }
                Divider()
                Button(L("Report an Issue")) { NSWorkspace.shared.open(Help.issues) }
            }
            CommandGroup(before: .sidebar) {
                ForEach(SidebarItem.sidebarOrder) { item in
                    if let shortcut = item.shortcut {
                        Button(item.title) { nav.show(item) }
                            .keyboardShortcut(shortcut, modifiers: .command)
                    } else {
                        Button(item.title) { nav.show(item) }
                    }
                }
                Divider()
                Button(focus.isOn ? L("Turn Focus Off") : L("Turn Focus On")) { focus.isOn.toggle() }
                    .keyboardShortcut("f", modifiers: [.command, .shift])
                    .disabled(focus.targets.isEmpty && !focus.isOn)
                Divider()
            }
        }

        Window(L("Filter Update Needs Attention"), id: "extension-recovery") {
            ExtensionUpdateRecoveryView()
                .environmentObject(monitor)
                .environmentObject(extensionManager)
                .environmentObject(nav)
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)
        .restorationBehavior(.disabled)

        Window(L("Software Update"), id: "update") {
            UpdateView().environmentObject(updater)
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)
        .restorationBehavior(.disabled)

        Window(L("Set Up Flowlight"), id: "install-setup") {
            InstallSetupView(inspection: monitor.inspection, rulePacks: monitor.rulePacks)
                .environmentObject(monitor)
                .environmentObject(extensionManager)
                .environmentObject(nav)
                .environmentObject(mainWindowPresenter)
        }
        .windowResizability(.contentSize)
        .windowStyle(.hiddenTitleBar)
        .defaultPosition(.center)
        .restorationBehavior(.disabled)

        MenuBarExtra {
            MenuBarContent(liveState: monitor.liveState)
                .environmentObject(monitor)
                .environmentObject(extensionManager)
                .environmentObject(nav)
                .environmentObject(updater)
                .environmentObject(focus)
                .environmentObject(mainWindowPresenter)
        } label: {
            MenuBarLabel(liveState: monitor.liveState)
                .environmentObject(monitor)
                .environmentObject(extensionManager)
                .environmentObject(updater)
                .environmentObject(focus)
                .environmentObject(nav)
                .environmentObject(mainWindowPresenter)
                .onAppear {
                    // The newest Xcode UI host does not always honor WindowGroup's presented launch behavior for a
                    // menu-bar app. The disposable UI fixture must still expose the real main scene before tests
                    // exercise close/minimize recovery; production launches remain presenter-controlled.
                    guard DemoData.isUITesting else { return }
                    DispatchQueue.main.async {
                        mainWindowPresenter.present { openWindow(id: "main") }
                    }
                }
        }

        Settings {
            SettingsView()
                .environmentObject(monitor)
                .environmentObject(updater)
                .disclosureGroupStyle(FullWidthDisclosureStyle())
        }
    }
}

private struct ExtensionUpdateRecoveryView: View {
    @EnvironmentObject private var monitor: TrafficMonitor
    @EnvironmentObject private var extensionManager: ExtensionManager
    @EnvironmentObject private var nav: AppNavigation
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.title2)
                    .foregroundStyle(FL.warning)
                VStack(alignment: .leading, spacing: 5) {
                    Text(L("The filter update needs attention"))
                        .font(.headline)
                        .accessibilityIdentifier("extension-update-warning")
                    Text(message)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("extension-update-warning.message")
                }
            }
            if extensionManager.state != .needsReboot {
                ExtensionReinstallFeedback(state: monitor.extensionReinstallState)
                    .font(.callout)
            }
            HStack {
                if extensionManager.state != .needsReboot {
                    Button(L("Reinstall Filter")) { monitor.reinstallExtension(using: extensionManager) }
                        .buttonStyle(.borderedProminent)
                        .disabled(!monitor.canReinstallExtension(using: extensionManager))
                }
                Button(L("Open Capture Settings")) {
                    nav.showSources(.collector)
                    openWindow(id: "main")
                    NSApp.activate()
                    dismissWindow(id: "extension-recovery")
                }
                Spacer()
                Button(L("Later")) { dismissWindow(id: "extension-recovery") }
            }
        }
        .padding(20)
        .frame(width: 520)
        .onChange(of: monitor.extensionUpdateIncident?.id, initial: true) { _, incidentID in
            if incidentID == nil { dismissWindow(id: "extension-recovery") }
        }
        .onChange(of: monitor.extensionReinstallState, initial: true) { _, state in
            if state == .started || state == .rebootRequired {
                dismissWindow(id: "extension-recovery")
            }
        }
    }

    private var message: String {
        if extensionManager.state == .needsReboot { return extensionManager.state.label }
        guard let incident = monitor.extensionUpdateIncident else {
            return L("Flowlight is checking the content filter again.")
        }
        return L("%@ You can try reinstalling the filter. macOS may still require a restart.", incident.diagnosis)
    }
}

struct ExtensionReinstallFeedback: View {
    var state: ExtensionReinstallState

    var body: some View {
        switch state {
        case .reinstalling:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(L("Reinstalling the filter, then reconnecting…"))
            }
            .foregroundStyle(.secondary)
        case .awaitingApproval:
            Label(L("Approve the filter update in System Settings, then return to Flowlight."),
                  systemImage: "gearshape.fill")
                .foregroundStyle(FL.warning)
        case .failed(let message):
            Label(L("Could not reinstall the filter: %@", message), systemImage: "xmark.circle.fill")
                .foregroundStyle(FL.critical)
                .accessibilityIdentifier("extension-update-reinstall-error")
        case .started:
            Label(L("Filter reinstalled. Checking whether it can receive traffic…"), systemImage: "arrow.clockwise")
                .foregroundStyle(.secondary)
        case .idle, .rebootRequired:
            EmptyView()
        }
    }
}

struct MenuBarLabel: View {
    @ObservedObject var liveState: TrafficLiveState
    @EnvironmentObject var monitor: TrafficMonitor
    @EnvironmentObject var extensionManager: ExtensionManager
    @EnvironmentObject var updater: UpdateChecker
    @EnvironmentObject var focus: FocusStore
    @EnvironmentObject var nav: AppNavigation
    @EnvironmentObject var mainWindowPresenter: MainWindowPresenter
    @Environment(\.openWindow) private var openWindow
    @AppStorage(AnomalySettings.Keys.backgroundOnly) private var backgroundOnly = false
    @AppStorage(AnomalySettings.Keys.menuBarRates) private var showRates = true
    @State private var didAutoReviewAlerts = false

    var body: some View {
        label
            .onAppear {
                guard DemoData.autoReviewsAlerts, !didAutoReviewAlerts else { return }
                didAutoReviewAlerts = true
                reviewNewAlerts()
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didMiniaturizeNotification)) { note in
                guard DemoData.autoReviewsAlerts,
                      (note.object as? NSWindow)?.canBecomeMain == true else { return }
                reviewNewAlerts()
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { note in
                guard DemoData.autoReviewsAlerts,
                      (note.object as? NSWindow)?.canBecomeMain == true else { return }
                // Let AppKit finish ordering out the retained window before presenting it again.
                DispatchQueue.main.async { reviewNewAlerts() }
            }
            .onChange(of: focus.scope) { _, scope in monitor.applyFocus(scope) }
            .onChange(of: backgroundOnly, initial: true) { _, _ in FlowlightApp.windowsChanged() }
            .onChange(of: monitor.extensionUpdatePresentation?.id, initial: true) { _, incidentID in
                guard incidentID != nil else { return }
                openWindow(id: "extension-recovery")
                NSApp.activate()
                monitor.consumeExtensionUpdatePresentation()
            }
            // The menu bar item always exists, so a found update opens its window even with the main window closed.
            .onChange(of: updater.showWindow) { _, show in
                if show { openWindow(id: "update"); updater.showWindow = false }
            }
    }

    private func reviewNewAlerts() {
        nav.reviewAlerts(.new)
        mainWindowPresenter.present { openWindow(id: "main") }
    }

    private var hasFilterNotice: Bool {
        extensionManager.recoveryNotice(for: monitor.extensionUpdateIncident) != nil
    }

    private var label: some View {
        HStack(spacing: 4) {
            if hasFilterNotice || monitor.unacknowledgedAlerts > 0 {
                Image(systemName: "exclamationmark.triangle.fill")
                    .accessibilityHidden(true)
            }
            if showRates {
                Text("↓\(ByteFormat.compact(liveState.currentIn)) ↑\(ByteFormat.compact(liveState.currentOut))")
                    .monospacedDigit()
            } else {
                Image(systemName: monitor.unacknowledgedAlerts > 0 ? "exclamationmark.arrow.triangle.2.circlepath" : "arrow.up.arrow.down.circle")
                    .accessibilityHidden(true)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityIdentifier("menu.status")
        .accessibilityLabel(accessibilityTitle)
        .help(helpTitle)
    }

    private var accessibilityTitle: String {
        let count = max(monitor.unacknowledgedAlerts,
                        DemoData.isUITesting ? DemoData.alertReviewNewCount : 0)
        switch (hasFilterNotice, count) {
        case (true, 1): return L("Flowlight, filter update needs attention, 1 new alert")
        case (true, let count) where count > 1:
            return L("Flowlight, filter update needs attention, %lld new alerts", count)
        case (true, _): return L("Flowlight, filter update needs attention")
        case (false, 1): return L("Flowlight, 1 new alert")
        case (false, let count) where count > 1: return L("Flowlight, %lld new alerts", count)
        default: return L("Flowlight network activity")
        }
    }

    private var helpTitle: String {
        if let notice = extensionManager.recoveryNotice(for: monitor.extensionUpdateIncident) { return notice }
        if monitor.unacknowledgedAlerts > 0 { return L("Review new alerts in Flowlight") }
        return L("Open Flowlight")
    }
}

/// "Check for Updates…" in the app menu and menu bar extra.
struct CheckForUpdatesButton: View {
    @EnvironmentObject var updater: UpdateChecker
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button(L("Check for Updates…")) {
            openWindow(id: "update")
            NSApp.activate()
            Task { await updater.check(userInitiated: true) }
        }
    }
}

/// The standard About panel, with the copyright from Info.plist and credits linking to the site, source and license.
enum AboutPanel {
    static func show() {
        let center = NSMutableParagraphStyle()
        center.alignment = .center
        center.paragraphSpacing = 4
        let body: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor,
                                                   .paragraphStyle: center]
        func link(_ title: String, _ url: String) -> NSAttributedString {
            var attrs = body
            attrs[.link] = URL(string: url)
            return NSAttributedString(string: title, attributes: attrs)
        }
        let credits = NSMutableAttributedString(string: L("Every app. Every domain. Every agent.") + "\n", attributes: body)
        credits.append(link("flowlight.xinbetween.com", "https://flowlight.xinbetween.com"))
        credits.append(NSAttributedString(string: "  ·  ", attributes: body))
        credits.append(link(L("Source code"), "https://github.com/xinbetween/flowlight"))
        credits.append(NSAttributedString(string: "  ·  ", attributes: body))
        credits.append(link(L("GPL-3.0 license"), "https://github.com/xinbetween/flowlight/blob/main/LICENSE"))
        credits.append(NSAttributedString(string: "\n" + L("This program comes with ABSOLUTELY NO WARRANTY. It is free software, and you are welcome to redistribute it under the terms of the GPL."), attributes: body))
        NSApp.activate()
        NSApp.orderFrontStandardAboutPanel(options: [.credits: credits])
    }
}
