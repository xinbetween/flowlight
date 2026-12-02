import SwiftUI

/// Collector setup, device channels and coverage share one destination while each keeps enough room for its own
/// controls and evidence. Deep links select the exact segment instead of scrolling a long operational document.
struct SourcesView: View {
    @EnvironmentObject var monitor: TrafficMonitor
    @Binding var selection: SourcesTab

    var body: some View {
        Group {
            switch selection {
            case .collector: CaptureView(liveState: monitor.liveState).mainPageActions(for: .sources)
            case .devices: DevicesView()
            case .coverage: CoverageView().mainPageActions(for: .sources)
            }
        }
        .navigationTitle(L("Sources"))
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("", selection: $selection) {
                    ForEach(SourcesTab.allCases) { Text($0.title).tag($0) }
                }
                .compactSegmentedPicker()
                .labelsHidden()
                .accessibilityLabel(L("Sources"))
            }
        }
    }
}

/// Where Flowlight's data comes from, and everything that decides whether it can come from there.
///
/// The screen is read top down, in the order the questions are asked: which source is chosen, whether anything is
/// arriving from it, and then — only when asked — how that source works and what it cannot see. The long
/// explanations are all still here and all still true, but they are not what someone opens this panel for, so they
/// sit behind a summary row instead of in front of the controls.
struct CaptureView: View {
    var embedded = false
    @ObservedObject var liveState: TrafficLiveState
    @EnvironmentObject var monitor: TrafficMonitor
    @EnvironmentObject var extensionManager: ExtensionManager
    @State private var otherFilters: [InstalledSystemExtension] = []

    /// The dot beside the status line. Three states, because there are three: nothing arriving, arriving from the
    /// source that was chosen, and arriving from the one that stepped in when that source gave up.
    private var statusColor: Color {
        if monitor.usingSamplerFallback { return .yellow }
        return liveState.isReceiving ? FL.good : FL.warning
    }

    @ViewBuilder var body: some View {
        if embedded {
            content
                // Which other content filters exist decides whether ours can work at all, so it's read on arrival.
                .task { otherFilters = SystemExtensionScan.competingFilters(in: await SystemExtensionScan.read()) }
        } else {
            ScrollView { content.padding(Measure.gutter) }
                .task { otherFilters = SystemExtensionScan.competingFilters(in: await SystemExtensionScan.read()) }
        }
    }

    private var content: some View {
        LazyVStack(alignment: .leading, spacing: 18) {
            statusCard
            CaptureWarningBanner()
            if !otherFilters.isEmpty { OtherFiltersNotice(filters: otherFilters) }
            sourceSection
            filterSection
            if monitor.mode == .nettop { HostnameSection() }
        }
    }

    // MARK: Source

    private var sourceSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            CaptureHeading(L("Source"))
            VStack(spacing: 0) {
                sourceRow(.networkExtension)
                Divider().padding(.leading, 50)
                sourceRow(.nettop)
                samplerNotes
            }
            .background(.quaternary.opacity(0.35))
            .clipShape(RoundedRectangle(cornerRadius: 10))
        }
    }

    /// The filter is not the choice above it. Choosing the Network Extension as the source says where Flowlight
    /// would like its data to come from; installing, enabling and removing a system extension is a separate
    /// thing someone does once, with macOS's approval, and it outlives both the choice and the app.
    private var filterSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            CaptureHeading(L("Content filter"))
            VStack(spacing: 0) {
                extensionControls
                filterNotes
            }
            .background(.quaternary.opacity(0.35))
            .clipShape(RoundedRectangle(cornerRadius: 10))
        }
    }

    /// One source, with the sentence that decides between them. A radio group can only offer the two names, and
    /// the names are not the choice — what each one can see is.
    private func sourceRow(_ mode: CaptureMode) -> some View {
        let chosen = monitor.mode == mode
        return Button { monitor.setMode(mode) } label: { sourceRowLabel(mode, chosen: chosen) }
            .buttonStyle(.plain)
            .accessibilityAddTraits(chosen ? .isSelected : [])
            .help(mode.title)
    }

    private func sourceRowLabel(_ mode: CaptureMode, chosen: Bool) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: chosen ? "largecircle.fill.circle" : "circle")
                .font(.body)
                .foregroundStyle(chosen ? AnyShapeStyle(FL.accent) : AnyShapeStyle(.tertiary))
                .frame(width: 26, height: 26)
            VStack(alignment: .leading, spacing: 3) {
                Text(sourceName(mode)).font(.body.weight(.medium))
                Text(sourceBlurb(mode))
                    .font(.caption).foregroundStyle(.secondary)
                    .prose()
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(chosen ? FL.accent.opacity(0.10) : .clear)
        .contentShape(Rectangle())
    }

    private func sourceName(_ mode: CaptureMode) -> String {
        mode == .networkExtension ? L("Network Extension") : L("nettop sampler")
    }

    private func sourceBlurb(_ mode: CaptureMode) -> String {
        mode == .networkExtension
            ? L("Observes eligible TCP and UDP flows as they open. Requires the Network Extension entitlement and your approval.")
            : L("Samples nettop once per second without a separate entitlement. Connections that begin and end between samples may not be recorded.")
    }

    /// Whether anything is actually arriving. The source rows say what was asked for; this says what happened.
    private var statusCard: some View {
        HStack(alignment: .top, spacing: 12) {
            // Green means "data is arriving from the source you chose". After a fallback the sampler is genuinely
            // receiving, so a plain green dot beside a line explaining that the extension failed would contradict
            // itself. Yellow is that third state: working, but not as asked.
            LiveDot(color: statusColor, active: liveState.isReceiving, size: 10)
                .frame(width: 26, height: 26)
                .background(statusColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 7))
            VStack(alignment: .leading, spacing: 3) {
                Text(statusHeadline).font(.body.weight(.medium))
                Text(monitor.status)
                    .font(.caption).foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .captureCard()
    }

    private var statusHeadline: String {
        if monitor.usingSamplerFallback && liveState.isReceiving { return L("Arriving from nettop, not the extension") }
        if liveState.isReceiving { return L("Data is arriving") }
        return L("Nothing is arriving")
    }

    // MARK: Network Extension

    /// Install, disable, uninstall, refresh: the filter's own lifecycle, in its own section. It is installed
    /// once and stays installed — including after Flowlight quits — whichever source is selected above.
    private var extensionControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                CaptureGlyph(symbol: extensionSymbol, tint: extensionTint)
                VStack(alignment: .leading, spacing: 3) {
                    Text(extensionManager.state.label)
                        .font(.body.weight(.medium))
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text(extensionFacts)
                        .font(.caption.monospaced()).foregroundStyle(.tertiary)
                }
            }
            extensionButtons
            recovery
        }
        .padding(.horizontal, 12).padding(.top, 12).padding(.bottom, 14)
    }

    private var updateIncident: ExtensionUpdateIncident? {
        if let incident = monitor.extensionUpdateIncident { return incident }
        if let expected = extensionManager.heldCopiesExpectedVersion {
            return .init(kind: .heldCopies, actual: nil, expected: expected)
        }
        return nil
    }

    @ViewBuilder private var recovery: some View {
        if extensionManager.state == .needsReboot {
            CaptureNote(text: L("macOS will finish the filter change after you restart. Choose Apple menu › Restart."),
                        icon: "arrow.clockwise.circle")
        } else {
            if let blocker = extensionManager.blocker { CaptureNote(text: blocker) }
            if let incident = updateIncident {
                extensionUpdateTip(incident)
            } else if extensionManager.state.allowsFilterChanges, extensionManager.blocker == nil {
                if monitor.extensionFellBack {
                    CaptureNote(text: L("Flowlight couldn't reach the filter extension and is sampling with nettop so you still get data. Your chosen source is still the extension."),
                                icon: "arrow.uturn.down.circle.fill")
                }
            }
        }
    }

    private func extensionUpdateTip(_ incident: ExtensionUpdateIncident) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(incident.diagnosis).fixedSize(horizontal: false, vertical: true)
            Text(L("You can try reinstalling the filter. macOS may still require a restart."))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            ExtensionReinstallFeedback(state: monitor.extensionReinstallState)
                .font(.caption)
            Button(L("Reinstall Filter")) { monitor.reinstallExtension(using: extensionManager) }
                .buttonStyle(.borderedProminent).controlSize(.small)
                .disabled(!monitor.canReinstallExtension(using: extensionManager))
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(FL.warning.opacity(0.12)))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(FL.warning.opacity(0.35)))
        .accessibilityIdentifier("extension-update-recovery")
    }

    private var extensionButtons: some View {
        HStack(spacing: 8) {
            Button(L("Install & Enable Filter")) { extensionManager.activate() }
                .disabled(!extensionManager.canChangeFilter || extensionManager.state == .enabled)
            Button(L("Disable Filter")) { extensionManager.setFilterEnabled(false) }
                .disabled(!extensionManager.hasEntitlement || extensionManager.state != .enabled)
            Button(L("Uninstall")) { extensionManager.deactivate() }
                .disabled(!extensionManager.canChangeFilter)
            Button(L("Refresh")) {
                extensionManager.refresh()
                if extensionManager.canChangeFilter { monitor.reconnectSource() }
            }
            .help(extensionManager.canChangeFilter && monitor.mode == .networkExtension
                  ? L("Re-check the filter and reconnect to it") : L("Re-check filter settings"))
            if monitor.extensionFellBack {
                Button(L("Try the Extension Again")) { monitor.reconnectSource() }
                    .disabled(!extensionManager.canChangeFilter)
                    .help(L("Stop sampling with nettop and reconnect to the filter extension"))
            }
            Spacer(minLength: 0)
        }
        .controlSize(.small)
    }

    private var extensionTint: Color {
        switch extensionManager.state {
        case .enabled: return FL.good
        case .failed: return FL.critical
        case .awaitingApproval, .installing, .needsReboot: return FL.warning
        case .unknown, .notInstalled, .disabled: return .secondary
        }
    }

    private var extensionSymbol: String {
        switch extensionManager.state {
        case .enabled: return "checkmark.shield.fill"
        case .failed: return "exclamationmark.triangle.fill"
        case .awaitingApproval: return "hourglass"
        case .installing: return "arrow.down.circle"
        case .needsReboot: return "arrow.clockwise.circle"
        case .unknown: return "questionmark.circle"
        case .notInstalled, .disabled: return "shield.slash"
        }
    }

    /// The two facts that decide whether the filter can ever run, stated before anyone presses a button that will
    /// fail because of them.
    private var extensionFacts: String {
        let entitlement = ExtensionManager.isEntitled ? L("entitled") : L("not entitled")
        let location = extensionManager.isInApplications ? L("in /Applications") : L("not in /Applications")
        return "\(entitlement) · \(location)"
    }

    /// What the filter is and what it costs, folded away. Every word of it matters the first time and none of it
    /// matters the twentieth, which is exactly what a disclosure is for.
    private var filterDescription: String {
        L("The content filter (NEFilterDataProvider) attributes eligible TCP and UDP flows to their source apps via audit tokens, extracts TLS SNI, HTTP Host and DNS answers, and sends one-second summaries to this app over XPC. It requires the Network Extension entitlement (content-filter-provider-systemextension) on a paid developer team, and the app must be in the Applications folder. It only refuses a connection where a rule says to; with no enforcing rule it reports and nothing else.")
    }

    private var filterNotes: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(filterDescription)
                .font(.caption).foregroundStyle(.secondary)
            .prose()
            .frame(maxWidth: .infinity, alignment: .leading)
            CaptureFact(icon: "checkmark.seal", tint: FL.good, title: L("Captures short-lived eligible flows"),
                        detail: L("macOS calls the filter when an eligible connection opens, providing better coverage of short requests than periodic sampling. Traffic from before activation is not available, some system traffic is exempt from content filters, and byte counts come from the filter's statistics reports."))
            CaptureFact(icon: "info.circle", tint: .secondary, title: L("It keeps filtering after you quit Flowlight"),
                        detail: L("The system extension runs independently. Disable Filter stops filtering and leaves the extension installed. Uninstall asks macOS to remove it. While Flowlight is closed, the extension buffers summaries for later delivery, subject to its retention limit."))
            CaptureFact(icon: "exclamationmark.triangle", tint: FL.warning,
                        title: L("macOS runs one content filter at a time"),
                        detail: contentFilterConflictDetail)
        }
        .padding(.horizontal, 12).padding(.bottom, 14)
    }

    private var contentFilterConflictDetail: String {
        return L("If a VPN or security agent already has that slot — Palo Alto Networks GlobalProtect, CrowdStrike Falcon and similar all use it — Flowlight's filter installs and connects but is never asked to filter anything, so nothing appears. Use the sampler on those Macs.")
    }

    /// What the sampler costs, under the sampler.
    private var samplerNotes: some View {
        VStack(alignment: .leading, spacing: 10) {
            // One sentence, one key. It used to be three — a localized fragment either side of a monospaced
            // path — and three keys is how a sentence ends up half translated.
            Text(L("Flowlight reads /usr/bin/nettop once per second. You get per-process, per-connection byte counts with no entitlements, and protocols from port heuristics.")).font(.caption)
                .foregroundStyle(.secondary)
                .prose()
                .frame(maxWidth: .infinity, alignment: .leading)
            CaptureFact(icon: "exclamationmark.triangle", tint: FL.warning,
                        title: L("What it misses is whole connections, not bytes"),
                        detail: L("nettop reports running totals, and Flowlight records the difference between one second and the next — so a long transfer is counted exactly, however bursty it was. What never appears is anything that starts and finishes between two readings: a quick DNS lookup, a fast API call, a script that runs curl and exits. The extension sees those."))
        }
        .padding(.horizontal, 12).padding(.bottom, 14).padding(.leading, 38)
    }
}

/// Where hostnames come from in nettop mode, with the one-time packet-capture setup.
struct HostnameSection: View {
    @EnvironmentObject var monitor: TrafficMonitor
    @AppStorage(AnomalySettings.Keys.packetCapture) private var packetCapture = true
    @State private var working = false
    @State private var message: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            CaptureHeading(L("Hostnames"))
            coverageCard
            packetCaptureCard
            NetworkOwnerLookupCard()
        }
    }

    /// How well it is going, before any of the switches that decide it. Two numbers rather than a sentence: this
    /// is the one place on the panel where a figure is the whole answer.
    private var coverageCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 40) {
                figure(L("Named"), monitor.coverage.named)
                figure(L("Named or owner known"), monitor.coverage.owned)
                Spacer(minLength: 0)
            }
            Text(L("Of the connections seen in the last hour. Order of preference: TLS server name, DNS answer, reverse DNS, network owner."))
                .font(.caption).foregroundStyle(.tertiary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .captureCard()
    }

    private func figure(_ title: String, _ value: Double) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(value.formatted(.percent.precision(.fractionLength(0))))
                .font(.title2.monospacedDigit().weight(.semibold))
                .contentTransition(.numericText())
                .motion(Motion.value, value: value)
            Text(title).font(.caption).foregroundStyle(.secondary)
        }
    }

    private var packetCaptureCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            captureToggleHeader(L("Learn hostnames from DNS and TLS"),
                                L("Reads DNS answers and TLS server names (SNI) on the primary network interface. Packet contents are not stored."),
                                isOn: $packetCapture)
                .onChange(of: packetCapture) { monitor.updatePacketCapture() }
            if packetCapture {
                Divider()
                HStack(spacing: 8) {
                    LiveDot(color: captureColor, active: isCapturing)
                    Text(statusText).font(.caption).foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    if monitor.captureState != .noPermission, CaptureAccess.isInstalled {
                        Button(L("Remove Access…")) { run(.uninstall) }
                            .controlSize(.small).disabled(working)
                    }
                }
                if monitor.captureState == .noPermission { permissionPrompt }
                if let message {
                    Text(message).font(.caption).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .captureCard()
    }

    /// The one step that needs an administrator. It keeps its own strip because it is the difference between a
    /// screen full of IP addresses and a screen full of names.
    private var permissionPrompt: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "key.fill").font(.caption)
                Text(CaptureAccess.isInstalled
                     ? L("Setup is installed, but this login session doesn't have access yet. Log out and back in, or restart your Mac.")
                     : L("macOS only lets administrators read network packets. A one-time setup grants your account read access, as Wireshark does. It asks for your password once."))
                    .font(.caption)
                Spacer(minLength: 0)
            }
            .foregroundStyle(FL.warning)
            HStack(spacing: 8) {
                Button(CaptureAccess.isInstalled ? L("Run Setup Again…") : L("Enable Packet Capture…")) { run(.install) }
                    .controlSize(.small).disabled(working)
                if working { ProgressView().controlSize(.small) }
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 6)
        .background(FL.warning.opacity(0.12), in: RoundedRectangle(cornerRadius: 7))
    }

    private var isCapturing: Bool {
        if case .running = monitor.captureState { return true }
        return false
    }

    private var captureColor: Color {
        switch monitor.captureState {
        case .running: return FL.good
        case .noPermission, .stopped: return FL.warning
        case .failed: return FL.critical
        }
    }

    private var statusText: String {
        switch monitor.captureState {
        case .running(let interface):
            return L("Capturing on %@ · %@ hostnames learned this session", interface, monitor.hostnamesLearned.formatted())
        case .noPermission: return L("Needs one-time setup")
        case .stopped: return L("Stopped")
        case .failed(let reason): return L("Failed: %@", reason)
        }
    }

    private func run(_ action: CaptureAccess.Action) {
        working = true
        message = nil
        // Let the button redraw before the modal admin prompt blocks the main thread.
        DispatchQueue.main.async {
            message = monitor.performCaptureSetup(action)
            working = false
        }
    }
}

private struct NetworkOwnerLookupCard: View {
    @AppStorage(AnomalySettings.Keys.ownerLookup) private var enabled = true

    var body: some View {
        captureToggleHeader(L("Identify network owners"),
                            L("When no hostname is known, look up who operates the IP (e.g. Cloudflare, Google) using Team Cymru's DNS service. Public IPs are sent to that service; private addresses never are."),
                            isOn: $enabled)
            .captureCard()
    }
}

private func captureToggleHeader(_ title: String, _ detail: String, isOn: Binding<Bool>) -> some View {
    HStack(alignment: .top, spacing: 12) {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.body.weight(.medium))
            Text(detail)
                .font(.caption).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        Toggle("", isOn: isOn)
            .toggleStyle(.switch).controlSize(.small).labelsHidden()
            .accessibilityLabel(title)
            .padding(.top, 1)
    }
}

struct InstallSetupProgress {
    enum Step: Hashable { case filter, inspection }
    var skipped: Set<Step> = []

    func canFinish(installed: Bool, filter: Bool, inspection: Bool) -> Bool {
        installed && (filter || skipped.contains(.filter)) && (inspection || skipped.contains(.inspection))
    }
}

struct InstallSetupView: View {
    @EnvironmentObject private var monitor: TrafficMonitor
    @EnvironmentObject private var extensionManager: ExtensionManager
    @EnvironmentObject private var nav: AppNavigation
    @EnvironmentObject private var mainWindowPresenter: MainWindowPresenter
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.openWindow) private var openWindow
    @ObservedObject var inspection: InspectionController
    @ObservedObject var rulePacks: RulePackStore
    @State private var confirmInspection = false
    @State private var checkingInspection = false
    @State private var progress = InstallSetupProgress()

    private var installed: Bool { extensionManager.isInApplications }
    private var filterEnabled: Bool { installed && extensionManager.hasEntitlement && extensionManager.state == .enabled }
    private var inspectionScope: InspectionController.Scope { DemoData.isEnabled ? .all : inspection.scope }
    private var inspectionReady: Bool {
        inspection.enabled && inspection.running && inspection.trusted && inspection.systemProxyOn && inspection.diagnosisIsGood
    }
    private var canFinish: Bool {
        progress.canFinish(installed: installed, filter: filterEnabled || !extensionManager.hasEntitlement,
                           inspection: inspectionReady)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 14) {
                Image(nsImage: NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath))
                    .resizable().frame(width: 52, height: 52)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(L("Set Up Flowlight")).font(.title2.bold())
                    Text(L("Review these settings to finish your installation."))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            VStack(spacing: 0) {
                setupRow("shield.lefthalf.filled", title: L("Network Extension"),
                         detail: extensionManager.hasEntitlement
                            ? L("Preferred for monitoring and required to block connections. The sampler works until you approve it.")
                            : L("This build uses the nettop sampler. To enable the Network Extension, install a signed, notarized Flowlight build with the Network Extension entitlement."),
                         status: stepStatus(.filter, complete: filterEnabled, status: filterStatus), complete: filterEnabled) {
                    if installed, extensionManager.hasEntitlement, !filterEnabled {
                        stepActions(.filter, canSkip: extensionManager.state != .installing) { filterAction }
                    } else {
                        filterAction
                    }
                }
                Divider().padding(.leading, 50)
                setupRow("lock.open.display", title: L("HTTPS inspection"),
                         detail: L("Review supported HTTPS requests and responses. Scope: %@.", inspectionScope.title),
                         status: stepStatus(.inspection, complete: inspectionReady, status: inspectionStatus), complete: inspectionReady) {
                    if installed, !inspectionReady {
                        stepActions(.inspection, canSkip: !inspection.working) { inspectionAction }
                    }
                }
            }
            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 12))
            HStack(alignment: .top, spacing: 12) {
                Text(L("New installs select Advertising (Balanced), Privacy and telemetry, and Cross-site tracking. These packs can block only after the Network Extension is ready."))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button(L("Managed packs")) {
                    nav.showPackReviews()
                    dismissWindow(id: "install-setup")
                    mainWindowPresenter.present { openWindow(id: "main") }
                }
                .controlSize(.small)
                .accessibilityIdentifier("install-setup.managed-packs")
            }
            HStack(alignment: .center) {
                if !canFinish {
                    Text(L("Finish or skip each step before continuing.")).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button(L("Continue")) {
                    if !DemoData.isEnabled, !FlowlightApp.runningTests { InstallSetupOffer.complete(defaults: .standard) }
                    dismissWindow(id: "install-setup")
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(!canFinish)
                .accessibilityIdentifier("install-setup.continue")
            }
        }
        .padding(24)
        .frame(width: 600)
        .confirmationDialog(L("Turn on HTTPS inspection"), isPresented: $confirmInspection) {
            Button(L("Turn on HTTPS inspection")) {
                guard inspection.policyStateReady, !inspection.working else { return }
                inspection.setEnabled(true)
            }
            Button(L("Cancel"), role: .cancel) {}
        } message: {
            Text(L("macOS asks you to trust a local certificate and approve changes to network proxy settings. Flowlight can then read and record supported requests and responses on this Mac. Scope: %@.", inspectionScope.title))
        }
        .task(id: inspection.running) {
            if !DemoData.isEnabled, !FlowlightApp.runningTests, inspection.running, inspection.enabled, !inspection.working {
                await inspection.checkSetup()
            }
        }
        .task {
            guard !DemoData.isEnabled, !FlowlightApp.runningTests else { return }
            extensionManager.refresh()
        }
    }

    private func stepStatus(_ step: InstallSetupProgress.Step, complete: Bool, status: String) -> String {
        !complete && progress.skipped.contains(step) ? L("Skipped") : status
    }

    private func stepActions<Action: View>(_ step: InstallSetupProgress.Step, canSkip: Bool,
                                           @ViewBuilder action: () -> Action) -> some View {
        VStack(alignment: .trailing, spacing: 5) {
            if progress.skipped.contains(step) {
                Button(L("Set Up")) { progress.skipped.remove(step) }
            } else {
                action()
                if canSkip {
                    Button(L("Not Now")) { progress.skipped.insert(step) }
                        .buttonStyle(.borderless)
                        .accessibilityIdentifier("install-setup.\(step).skip")
                }
            }
        }
    }

    private var inspectionStatus: String {
        if !installed { return L("Open from Applications first") }
        if inspection.working { return L("Waiting for your password…") }
        if checkingInspection { return L("Checking…") }
        if inspectionReady { return L("Active") }
        if !inspection.policyStateReady, rulePacks.hasEnabledPacks, monitor.usingSamplerFallback || monitor.mode == .nettop {
            return L("For inspection without the Network Extension, turn off enabled packs in Managed Packs, or skip inspection for now.")
        }
        if let error = inspection.lastError { return error }
        if inspection.enabled, let diagnosis = inspection.diagnosis, !inspection.diagnosisIsGood { return diagnosis }
        if !inspection.policyStateReady && !DemoData.isEnabled {
            return L("Waiting for network policies to load…")
        }
        return inspection.enabled ? L("Not verified") : L("Off")
    }

    @ViewBuilder private var inspectionAction: some View {
        if !DemoData.isEnabled {
            if inspection.working || checkingInspection {
                ProgressView().controlSize(.small)
            } else if inspection.enabled {
                Button(L("Check Setup")) {
                    checkingInspection = true
                    Task {
                        await inspection.checkSetup()
                        checkingInspection = false
                    }
                }
            } else {
                Button(L("Turn on HTTPS inspection")) { confirmInspection = true }
                    .disabled(!inspection.policyStateReady)
            }
        }
    }

    private var filterStatus: String {
        if !extensionManager.hasEntitlement { return L("Unavailable in this build") }
        if !extensionManager.isInApplications { return L("Open from Applications first") }
        if extensionManager.state == .unknown { return L("Checking…") }
        return extensionManager.state.label
    }

    @ViewBuilder private var filterAction: some View {
        if !DemoData.isEnabled, extensionManager.hasEntitlement, extensionManager.isInApplications {
            switch extensionManager.state {
            case .awaitingApproval:
                Button(L("Open System Settings")) {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension") {
                        NSWorkspace.shared.open(url)
                    }
                }
            case .enabled:
                if monitor.mode != .networkExtension {
                    Button(L("Use for Capture")) { monitor.setMode(.networkExtension) }
                }
            case .notInstalled, .disabled, .failed:
                Button(L("Install & Enable Filter")) { [weak monitor] in
                    guard let monitor else { return }
                    let wasWaitingForSetup = monitor.waitingForFilterSetup
                    extensionManager.activate { [weak monitor] in
                        monitor?.filterActivationCompleted(wasWaitingForSetup: wasWaitingForSetup)
                    }
                }
            case .unknown, .installing:
                ProgressView().controlSize(.small)
            case .needsReboot:
                EmptyView()
            }
        }
    }

    private func setupRow<Action: View>(_ icon: String, title: String, detail: String, status: String,
                                        complete: Bool, @ViewBuilder action: () -> Action) -> some View {
        HStack(alignment: .top, spacing: 12) {
            CaptureGlyph(symbol: icon, tint: FL.accent)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.body.weight(.semibold))
                Text(detail).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Label(status, systemImage: complete ? "checkmark.circle.fill" : "circle.dotted")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(complete ? FL.good : .secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            action()
                .fixedSize()
                .controlSize(.small)
                .padding(.top, 2)
        }
        .padding(12)
    }
}
