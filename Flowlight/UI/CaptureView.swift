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
    #if !APP_STORE
    @State private var otherFilters: [InstalledSystemExtension] = []
    #endif

    /// The dot beside the status line. Three states, because there are three: nothing arriving, arriving from the
    /// source that was chosen, and arriving from the one that stepped in when that source gave up.
    private var statusColor: Color {
        #if APP_STORE
        if monitor.coverageCapture == .fellBack { return .yellow }
        #else
        if monitor.extensionFellBack { return .yellow }
        #endif
        return liveState.isReceiving ? FL.good : FL.warning
    }

    @ViewBuilder var body: some View {
        if embedded {
            content
                #if !APP_STORE
                // Which other content filters exist decides whether ours can work at all, so it's read on arrival.
                .task { otherFilters = SystemExtensionScan.competingFilters(in: await SystemExtensionScan.read()) }
                #endif
        } else {
            ScrollView { content.padding(Measure.gutter) }
                #if !APP_STORE
                .task { otherFilters = SystemExtensionScan.competingFilters(in: await SystemExtensionScan.read()) }
                #endif
        }
    }

    private var content: some View {
        LazyVStack(alignment: .leading, spacing: 18) {
            statusCard
            #if !APP_STORE
            CaptureWarningBanner()
            if !otherFilters.isEmpty { OtherFiltersNotice(filters: otherFilters) }
            #endif
            sourceSection
            filterSection
            #if APP_STORE
            VStack(alignment: .leading, spacing: 8) {
                CaptureHeading(L("Destination names"))
                NetworkOwnerLookupCard()
            }
            #else
            if monitor.mode == .nettop { HostnameSection() }
            #endif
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
                Text(statusDetail)
                    .font(.caption).foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .captureCard()
    }

    private var statusDetail: String {
        #if APP_STORE
        guard monitor.mode == .networkExtension else { return monitor.status }
        if extensionManager.state == .needsReboot { return extensionManager.state.label }
        if liveState.isReceiving { return monitor.status }
        if extensionManager.state.isChangingFilter { return extensionManager.state.label }
        if let blocker = extensionManager.blocker { return blocker }
        if let incident = monitor.extensionUpdateIncident { return incident.diagnosis }
        #endif
        return monitor.status
    }

    private var statusHeadline: String {
        #if APP_STORE
        if monitor.coverageCapture == .fellBack { return L("Sampling with nettop because the filter is unavailable") }
        if liveState.isReceiving { return L("Data is arriving") }
        if monitor.extensionFellBack { return L("The content filter is unavailable") }
        #else
        if monitor.extensionFellBack { return L("Arriving from nettop, not the extension") }
        if liveState.isReceiving { return L("Data is arriving") }
        #endif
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
            #if APP_STORE
            if monitor.mode == .networkExtension && monitor.coverageCapture != .filter {
                Button(L("Use nettop sampler")) { monitor.setMode(.nettop) }
                    .controlSize(.small)
            }
            #endif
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
                #if APP_STORE
                if let warning = monitor.captureWarning {
                    CaptureNote(text: warning, icon: "exclamationmark.triangle.fill")
                } else if monitor.extensionFellBack {
                    CaptureNote(text: L("Check that Flowlight's content filter is enabled and approved in System Settings, then press Refresh."),
                                icon: "exclamationmark.triangle.fill")
                }
                #else
                if monitor.extensionFellBack {
                    CaptureNote(text: L("Flowlight couldn't reach the filter extension and is sampling with nettop so you still get data. Your chosen source is still the extension."),
                                icon: "arrow.uturn.down.circle.fill")
                }
                #endif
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
            #if !APP_STORE
            if monitor.extensionFellBack {
                Button(L("Try the Extension Again")) { monitor.reconnectSource() }
                    .disabled(!extensionManager.canChangeFilter)
                    .help(L("Stop sampling with nettop and reconnect to the filter extension"))
            }
            #endif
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
        #if APP_STORE
        L("The content filter (NEFilterDataProvider) attributes eligible TCP and UDP flows to their source apps via audit tokens, extracts TLS SNI, HTTP Host and DNS answers, and sends one-second summaries to this app over XPC. It is installed as a system extension from the App Store app in /Applications and uses the Network Extension entitlement (content-filter-provider). It only refuses a connection where a rule says to; with no enforcing rule it reports and nothing else.")
        #else
        L("The content filter (NEFilterDataProvider) attributes eligible TCP and UDP flows to their source apps via audit tokens, extracts TLS SNI, HTTP Host and DNS answers, and sends one-second summaries to this app over XPC. It requires the Network Extension entitlement (content-filter-provider-systemextension) on a paid developer team, and the app must be in the Applications folder. It only refuses a connection where a rule says to; with no enforcing rule it reports and nothing else.")
        #endif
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
        #if APP_STORE
        return L("If a VPN or security agent already has that slot — Palo Alto Networks GlobalProtect, CrowdStrike Falcon and similar all use it — Flowlight's filter cannot receive traffic until that filter is disabled.")
        #else
        return L("If a VPN or security agent already has that slot — Palo Alto Networks GlobalProtect, CrowdStrike Falcon and similar all use it — Flowlight's filter installs and connects but is never asked to filter anything, so nothing appears. Use the sampler on those Macs.")
        #endif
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
            #if !APP_STORE
            CaptureFact(icon: "exclamationmark.triangle", tint: FL.warning,
                        title: L("What it misses is whole connections, not bytes"),
                        detail: L("nettop reports running totals, and Flowlight records the difference between one second and the next — so a long transfer is counted exactly, however bursty it was. What never appears is anything that starts and finishes between two readings: a quick DNS lookup, a fast API call, a script that runs curl and exits. The extension sees those."))
            #endif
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

/// Shown once on first launch when packet capture has not been set up.
struct CaptureOnboardingView: View {
    @EnvironmentObject var monitor: TrafficMonitor
    @AppStorage(AnomalySettings.Keys.ownerLookup) private var ownerLookup = true
    @State private var working = false
    @State private var message: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 14) {
                Image(systemName: "network.badge.shield.half.filled")
                    .font(.system(size: 38)).foregroundStyle(FL.accent)
                VStack(alignment: .leading, spacing: 4) {
                    Text(L("See which sites your apps talk to")).font(.title2.bold())
                    Text(L("Without this, most traffic shows only an IP address or network owner."))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            VStack(alignment: .leading, spacing: 10) {
                point("text.magnifyingglass", L("Flowlight reads DNS answers and TLS server names on your primary network interface to name connections."))
                point("lock.shield", L("Packet contents are never stored or sent anywhere. Only hostnames are kept."))
                point("key", L("macOS only lets administrators read packets, so this asks for your password once. You can remove it any time in Sources › Collector."))
            }

            Toggle(isOn: $ownerLookup) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L("Identify network owners when no hostname is available"))
                    Text(L("On by default. Sends public destination IPs to Team Cymru's DNS service. Turn off to keep these lookups on your Mac."))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }

            if let message { Text(message).font(.callout).foregroundStyle(.secondary) }

            HStack {
                Button(L("Not Now")) { monitor.dismissCaptureOnboarding() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                if working { ProgressView().controlSize(.small) }
                Button(L("Enable Hostnames…")) {
                    working = true
                    DispatchQueue.main.async {
                        message = monitor.performCaptureSetup(.install)
                        working = false
                        if case .running = monitor.captureState { monitor.dismissCaptureOnboarding() }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(working)
            }
        }
        .padding(24)
        .frame(width: 480)
    }

    private func point(_ icon: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon).frame(width: 20).foregroundStyle(.secondary)
            Text(text).fixedSize(horizontal: false, vertical: true)
        }
    }
}
