import Foundation
@preconcurrency import NetworkExtension
import Security
import SystemExtensions

/// Coalesces callers that ask the same in-flight system question. Every waiter receives the one authoritative reply;
/// an overlapping retry must not be handed an empty placeholder and consume the only version probe it will make.
struct InFlightResultWaiters<Value> {
    private var completions: [(Value) -> Void] = []

    mutating func join(_ completion: @escaping (Value) -> Void) {
        completions.append(completion)
    }

    mutating func finish(with value: Value) {
        let waiting = completions
        completions.removeAll(keepingCapacity: true)
        for completion in waiting { completion(value) }
    }
}

/// Installs the system extension and enables the content filter configuration.
@MainActor
final class ExtensionManager: NSObject, ObservableObject {
    enum ReinstallResult: Equatable {
        case started
        case rebootRequired
        case failed(String)
    }

    private enum FilterChangeResult {
        case succeeded(State)
        case failed(String)
    }

    enum ActivationPurpose {
        case installAndEnable, replaceInstalledExtension

        /// A nil value leaves the saved Network Extension preference untouched.
        var requestedFilterEnabled: Bool? {
            switch self {
            case .installAndEnable: true
            case .replaceInstalledExtension: nil
            }
        }
    }

    enum State: Equatable {
        case unknown, notInstalled, awaitingApproval, installing, enabled, disabled, failed(String)
        /// macOS returned `willCompleteAfterReboot` for a lifecycle request.
        case needsReboot
        var showsMenuBarNotice: Bool { self == .needsReboot }
        var isChangingFilter: Bool { self == .installing || self == .awaitingApproval }
        var allowsFilterChanges: Bool { !isChangingFilter && self != .needsReboot }

        var label: String {
            switch self {
            case .unknown: return L("Unknown")
            case .notInstalled: return L("Filter not configured")
            case .awaitingApproval: return L("Waiting for approval in System Settings › General › Login Items & Extensions")
            case .installing: return L("Applying filter change…")
            case .enabled: return L("Filter enabled")
            case .disabled: return L("Filter disabled")
            case .needsReboot: return L("Restart your Mac to finish the filter change")
            case .failed(let m): return L("Failed: %@", m)
            }
        }
    }

    /// A lifecycle request takes precedence over earlier preference and properties reads. An explicit deferral
    /// is terminal for this boot: preference values and an extension that can still answer say nothing about
    /// whether the deferred install, replacement, or removal finished.
    struct Lifecycle {
        private(set) var state: State = .unknown
        private(set) var revision = 0

        mutating func begin() {
            revision += 1
            state = .installing
        }

        mutating func finish(_ state: State) {
            if !state.isChangingFilter { revision += 1 }
            self.state = state
        }

        func acceptsRead(startedAt revision: Int) -> Bool {
            self.revision == revision && state.allowsFilterChanges
        }

        mutating func applyPreferences(_ state: State, startedAt revision: Int) {
            guard acceptsRead(startedAt: revision) else { return }
            self.state = state
        }
    }

    /// What a version check found. `installed` holds the versions macOS reports for the enabled copies of the
    /// extension — usually one, occasionally two while a replacement is pending.
    struct VersionCheck: Equatable {
        var installed: [String] = []
        /// The version the installed extension is expected to be: the version of the extension *embedded in this
        /// app bundle*. The release keeps that identity equal to the app's version and build.
        var expectedVersion: String = ""
        /// Whether a re-activation was started to put the two back in step.
        var repairing = false
        /// Copies reported as uninstalling or found by the Developer ID reboot scan. This evidence does not
        /// establish that macOS has deferred a request from this app until reboot.
        var awaitingReboot: [String] = []
        var installedDescription: String { installed.isEmpty ? L("unknown") : installed.joined(separator: ", ") }
        var hasHeldCopies: Bool {
            !expectedVersion.isEmpty
                && installed.contains { ExtensionVersion.compare($0, expectedVersion) == .orderedSame }
                && awaitingReboot.contains { ExtensionVersion.compare($0, expectedVersion) != .orderedSame }
        }

        var recoveryIncident: ExtensionUpdateIncident? {
            if hasHeldCopies { return .init(kind: .heldCopies, actual: nil, expected: expectedVersion) }
            guard !repairing, ExtensionVersion.isStale(installed: installed, appVersion: expectedVersion) else {
                return nil
            }
            return .init(kind: .identityMismatch, actual: installedDescription, expected: expectedVersion)
        }
    }

    @Published private var lifecycle = Lifecycle() {
        didSet {
            if state != oldValue.state { onStateChanged?(state) }
        }
    }
    var state: State { lifecycle.state }
    var onStateChanged: ((State) -> Void)?
    var onRebootDeferred: (() -> Void)?
    var canChangeFilter: Bool { blocker == nil && state.allowsFilterChanges }

    func recoveryNotice(for incident: ExtensionUpdateIncident? = nil) -> String? {
        if state == .needsReboot { return state.label }
        guard incident != nil || heldCopiesExpectedVersion != nil else { return nil }
        return L("The filter update needs attention")
    }
    /// Ground-truth held-copy evidence from systemextensionsctl. The version-properties API can omit these copies,
    /// so capture keeps this fact long enough for an outage probe to turn it into an actionable restart incident.
    @Published private(set) var heldCopiesExpectedVersion: String?
    var onHeldCopiesChanged: ((String?) -> Void)?

    /// The instance the app owns. Capture has to be able to ask for a version repair when the connection to the
    /// extension keeps being refused, and it doesn't sit in the view tree where this manager is handed around.
    /// One app, one manager — nothing makes a second, and a test process makes none at all.
    private(set) static weak var current: ExtensionManager?

    override init() {
        super.init()
        Self.current = self
    }

    /// The properties request in flight, if any. The delegate callbacks are shared with installation requests
    /// and a version check is otherwise indistinguishable from one.
    private var versionCheck: OSSystemExtensionRequest?
    private var versionCheckRevision = 0
    private var versionCheckWaiters = InFlightResultWaiters<VersionCheck>()
    /// The in-flight deactivation, so its completion can be told apart from an activation's or a version check's.
    private var deactivation: OSSystemExtensionRequest?
    /// Set while `reinstall()` is deactivating, so the deactivation's completion re-activates instead of stopping.
    private var reinstalling = false
    private var activation: (request: OSSystemExtensionRequest, purpose: ActivationPurpose, onEnabled: (() -> Void)?)?
    private var reinstallApprovalRequired: (() -> Void)?
    private var reinstallCompletion: ((ReinstallResult) -> Void)?

    /// The host app version, used for app and catalog compatibility.
    nonisolated static var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    }

    /// The version of the extension embedded in this app bundle — what the installed one should match.
    ///
    /// The Developer filter can retain its identity across host releases. An unreadable or incomplete embedded
    /// identity cannot establish that the installed filter needs replacement.
    nonisolated static var expectedExtensionVersion: String {
        let directory = "Contents/Library/SystemExtensions"
        let product = "\(FlowlightConstants.extensionBundleIdentifier).systemextension"
        let url = Bundle.main.bundleURL
            .appendingPathComponent(directory, isDirectory: true)
            .appendingPathComponent(product, isDirectory: true)
        return extensionIdentity(Bundle(url: url)?.infoDictionary)
    }

    nonisolated static func extensionIdentity(_ info: [String: Any]?) -> String {
        guard let version = info?["CFBundleShortVersionString"] as? String, !version.isEmpty,
              let build = info?["CFBundleVersion"] as? String, !build.isEmpty else { return "" }
        return "\(version)/\(build)"
    }

    /// Whether this build carries the content-filter entitlement (false for ad-hoc/local builds).
    static let isEntitled: Bool = {
        guard let task = SecTaskCreateFromSelf(nil) else { return false }
        let value = SecTaskCopyValueForEntitlement(task, "com.apple.developer.networking.networkextension" as CFString, nil)
        let required = "content-filter-provider-systemextension"
        return (value as? [String])?.contains(required) == true
    }()

    var hasEntitlement: Bool { Self.isEntitled }

    /// Flowlight installs its system extension from /Applications.
    var isInApplications: Bool {
        Bundle.main.bundlePath.hasPrefix("/Applications/")
    }

    /// Why activation cannot work right now, if anything.
    var blocker: String? {
        if !hasEntitlement {
            return L("This build isn't signed with the Network Extension entitlement. Build with scripts/build-signed.sh using a team that Apple has granted content-filter-provider-systemextension.")
        }
        if !isInApplications { return L("Move Flowlight to /Applications. macOS only activates system extensions from there.") }
        return nil
    }

    /// Ask macOS which filter is installed and request a replacement when its identity differs.
    func matchExtensionToApp(completion: ((VersionCheck) -> Void)? = nil) {
        guard canChangeFilter else { completion?(VersionCheck()); return }
        // One request at a time. Startup, Refresh, and the retry ladder can converge here; every caller waits for
        // the same authoritative answer instead of receiving an empty placeholder that consumes its only probe.
        if let completion { versionCheckWaiters.join(completion) }
        guard versionCheck == nil else { return }
        versionCheckRevision = lifecycle.revision
        let request = OSSystemExtensionRequest.propertiesRequest(forExtensionWithIdentifier: FlowlightConstants.extensionBundleIdentifier,
                                                                 queue: .main)
        request.delegate = self
        versionCheck = request
        OSSystemExtensionManager.shared.submitRequest(request)
    }

    private func finishVersionCheck(_ result: VersionCheck) {
        versionCheck = nil
        var waiters = InFlightResultWaiters<VersionCheck>()
        swap(&waiters, &versionCheckWaiters)
        waiters.finish(with: result)
    }

    private func completeVersionCheck(_ request: OSSystemExtensionRequest, check: VersionCheck) {
        let revision = versionCheckRevision
        Task { @MainActor in
            var check = check
            if !check.expectedVersion.isEmpty {
                let scanned = Self.pendingRebootVersions(in: await SystemExtensionScan.read(), expected: check.expectedVersion)
                check.awaitingReboot = Array(Set(check.awaitingReboot + scanned)).sorted()
            }
            guard self.versionCheck === request else { return }
            guard self.lifecycle.acceptsRead(startedAt: revision) else {
                self.finishVersionCheck(VersionCheck())
                return
            }
            if !check.hasHeldCopies && ExtensionVersion.isStale(installed: check.installed, appVersion: check.expectedVersion) {
                check.repairing = true
                self.activate(for: .replaceInstalledExtension)
            }
            self.finishVersionCheck(check)
        }
    }

    func refresh() {
        guard !state.isChangingFilter else { return }
        let revision = lifecycle.revision
        guard hasEntitlement else { lifecycle.applyPreferences(.notInstalled, startedAt: revision); return }
        NEFilterManager.shared().loadFromPreferences { [weak self] error in
            Task { @MainActor in
                guard let self, self.lifecycle.acceptsRead(startedAt: revision) else { return }
                if let error {
                    self.lifecycle.applyPreferences(.failed(error.localizedDescription), startedAt: revision)
                    return
                }
                let manager = NEFilterManager.shared()
                let state: State = manager.providerConfiguration == nil ? .notInstalled
                    : manager.isEnabled ? .enabled : .disabled
                self.lifecycle.applyPreferences(state, startedAt: revision)
                if state == .enabled { self.updateHeldCopiesEvidence(startedAt: revision) }
            }
        }
    }

    private func updateHeldCopiesEvidence(startedAt revision: Int) {
        Task { @MainActor in
            let extensions = await SystemExtensionScan.read()
            guard self.lifecycle.acceptsRead(startedAt: revision), self.state == .enabled else { return }
            let expected = Self.expectedExtensionVersion
            let held = !Self.pendingRebootVersions(in: extensions, expected: expected).isEmpty
            let evidence = held ? expected : nil
            if self.heldCopiesExpectedVersion != evidence {
                self.heldCopiesExpectedVersion = evidence
                self.onHeldCopiesChanged?(evidence)
            }
        }
    }

    /// Whether the scan shows *our* previous copies holding the slot until a restart: the current build enabled and
    /// at least one earlier copy "waiting to uninstall on reboot". This is the reliable signal — read from what
    /// `systemextensionsctl list` actually prints — rather than the `OSSystemExtensionProperties` uninstalling flag,
    /// which does not mark copies deferred to a reboot. Pure, so the decision is tested against parsed output.
    nonisolated static func pendingRebootVersions(in extensions: [InstalledSystemExtension], expected: String) -> [String] {
        let ours = extensions.filter(\.isOurs)
        guard ours.contains(where: {
            $0.state.contains("activated") && ExtensionVersion.compare($0.version, expected) == .orderedSame
        }) else { return [] }
        return ours
            .filter { $0.state.lowercased().contains("reboot") }
            .map(\.version)
            .filter { ExtensionVersion.compare($0, expected) != .orderedSame }
    }

    nonisolated static func isHoldingSlotPendingReboot(_ extensions: [InstalledSystemExtension], expected: String) -> Bool {
        !pendingRebootVersions(in: extensions, expected: expected).isEmpty
    }

    func activate(onEnabled: (() -> Void)? = nil) {
        activate(for: .installAndEnable, onEnabled: onEnabled)
    }

    private func activate(for purpose: ActivationPurpose, onEnabled: (() -> Void)? = nil) {
        guard canChangeFilter else { return }
        lifecycle.begin()
        submitActivation(for: purpose, onEnabled: onEnabled)
    }

    private func submitActivation(for purpose: ActivationPurpose, onEnabled: (() -> Void)? = nil) {
        let request = OSSystemExtensionRequest.activationRequest(
            forExtensionWithIdentifier: FlowlightConstants.extensionBundleIdentifier, queue: .main
        )
        request.delegate = self
        activation = (request, purpose, onEnabled)
        OSSystemExtensionManager.shared.submitRequest(request)
    }

    func deactivate() {
        guard canChangeFilter else { return }
        lifecycle.begin()
        disableAndSubmitDeactivation()
    }

    /// Try to clear an earlier copy by deactivating and activating. macOS may defer either operation until reboot.
    func reinstall(
        approvalRequired: @escaping () -> Void = {},
        completion: @escaping (ReinstallResult) -> Void = { _ in }
    ) {
        if state == .needsReboot { completion(.rebootRequired); return }
        if let blocker { completion(.failed(blocker)); return }
        guard state.allowsFilterChanges else {
            completion(.failed(L("A filter change is already in progress.")))
            return
        }
        lifecycle.begin()
        reinstalling = true
        reinstallApprovalRequired = approvalRequired
        reinstallCompletion = completion
        disableAndSubmitDeactivation()
    }

    private func disableAndSubmitDeactivation() {
        resolveFilterPreference(enabled: false) { [weak self] result in
            guard let self else { return }
            switch result {
            case .succeeded:
                let request = OSSystemExtensionRequest.deactivationRequest(
                    forExtensionWithIdentifier: FlowlightConstants.extensionBundleIdentifier, queue: .main
                )
                request.delegate = self
                self.deactivation = request
                OSSystemExtensionManager.shared.submitRequest(request)
            case .failed(let message):
                self.lifecycle.finish(.failed(message))
                self.finishReinstall(.failed(message))
            }
        }
    }

    private func finishReinstall(_ result: ReinstallResult) {
        reinstalling = false
        let completion = reinstallCompletion
        reinstallApprovalRequired = nil
        reinstallCompletion = nil
        completion?(result)
    }

    private func recordRebootDeferral() {
        lifecycle.finish(.needsReboot)
        onRebootDeferred?()
        finishReinstall(.rebootRequired)
    }

    func setFilterEnabled(_ enabled: Bool) {
        guard hasEntitlement, state.allowsFilterChanges else { return }
        lifecycle.begin()
        resolveFilterPreference(enabled: enabled) { [weak self] result in
            switch result {
            case .succeeded(let state): self?.lifecycle.finish(state)
            case .failed(let message): self?.lifecycle.finish(.failed(message))
            }
        }
    }

    private func resolveFilterPreference(enabled: Bool?, completion: @escaping (FilterChangeResult) -> Void) {
        let manager = NEFilterManager.shared()
        manager.loadFromPreferences { loadError in
            Task { @MainActor in
                if let loadError { completion(.failed(loadError.localizedDescription)); return }
                guard let enabled else {
                    let savedState: State = manager.providerConfiguration == nil ? .notInstalled
                        : manager.isEnabled ? .enabled : .disabled
                    completion(.succeeded(savedState))
                    return
                }
                if !enabled && !manager.isEnabled { completion(.succeeded(.disabled)); return }
                let config = manager.providerConfiguration ?? NEFilterProviderConfiguration()
                config.filterDataProviderBundleIdentifier = FlowlightConstants.extensionBundleIdentifier
                config.filterSockets = true
                config.filterPackets = false
                manager.providerConfiguration = config
                manager.localizedDescription = "Flowlight"
                manager.isEnabled = enabled
                manager.saveToPreferences { saveError in
                    Task { @MainActor in
                        completion(saveError.map { .failed($0.localizedDescription) }
                                   ?? .succeeded(enabled ? .enabled : .disabled))
                    }
                }
            }
        }
    }
}

extension ExtensionManager: OSSystemExtensionRequestDelegate {
    nonisolated private static func versionIdentity(_ properties: OSSystemExtensionProperties) -> String {
        let version = properties.bundleShortVersion
        let build = properties.bundleVersion
        return build.isEmpty ? version : "\(version)/\(build)"
    }

    nonisolated func request(_ request: OSSystemExtensionRequest, actionForReplacingExtension existing: OSSystemExtensionProperties,
                             withExtension ext: OSSystemExtensionProperties) -> OSSystemExtensionRequest.ReplacementAction {
        .replace
    }

    // All requests use the main queue. The properties reply itself completes the lookup.
    nonisolated func request(_ request: OSSystemExtensionRequest, foundProperties properties: [OSSystemExtensionProperties]) {
        let installed = properties.filter { $0.isEnabled && !$0.isUninstalling }.map(Self.versionIdentity)
        let uninstalling = properties.filter(\.isUninstalling).map(Self.versionIdentity)
        MainActor.assumeIsolated {
            guard self.versionCheck === request else { return }
            self.completeVersionCheck(request, check: .init(installed: installed,
                                                           expectedVersion: Self.expectedExtensionVersion,
                                                           awaitingReboot: uninstalling))
        }
    }

    nonisolated func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
        MainActor.assumeIsolated {
            guard self.activation?.request === request || self.deactivation === request else { return }
            self.lifecycle.finish(.awaitingApproval)
            self.reinstallApprovalRequired?()
        }
    }

    nonisolated func request(_ request: OSSystemExtensionRequest, didFinishWithResult result: OSSystemExtensionRequest.Result) {
        MainActor.assumeIsolated {
            if self.versionCheck === request { return }
            if self.deactivation === request {
                self.deactivation = nil
                if result == .willCompleteAfterReboot { self.recordRebootDeferral(); return }
                if self.reinstalling {
                    self.lifecycle.finish(.installing)
                    self.submitActivation(for: .installAndEnable)
                } else {
                    self.lifecycle.finish(.unknown)
                    self.refresh()
                }
                return
            }
            guard let activation = self.activation, activation.request === request else { return }
            self.activation = nil
            if result == .willCompleteAfterReboot { self.recordRebootDeferral(); return }
            self.lifecycle.finish(.installing)
            self.resolveFilterPreference(enabled: activation.purpose.requestedFilterEnabled) { result in
                switch result {
                case .succeeded(let state):
                    self.lifecycle.finish(state)
                    if self.reinstalling { self.finishReinstall(.started) }
                    else if state == .enabled { activation.onEnabled?() }
                case .failed(let message):
                    self.lifecycle.finish(.failed(message))
                    self.finishReinstall(.failed(message))
                }
            }
        }
    }

    nonisolated func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) {
        MainActor.assumeIsolated {
            if self.versionCheck === request { self.finishVersionCheck(VersionCheck()); return }
            guard self.activation?.request === request || self.deactivation === request else { return }
            self.activation = nil
            self.deactivation = nil
            self.lifecycle.finish(.failed(error.localizedDescription))
            self.finishReinstall(.failed(error.localizedDescription))
        }
    }
}
