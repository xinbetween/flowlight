import SwiftUI

#if APP_STORE
/// Resolves only explicitly selected bookmarks. Knowing the account home path is not itself permission.
struct StoreAdvisoryRootAccess {
    static let homeBookmarkKey = "agentAdvisoryScan.homeBookmark"

    struct Bookmarks {
        var resolve: (Data) -> (url: URL, stale: Bool)?
        var start: (URL) -> Bool
        var stop: @Sendable (URL) -> Void
        var makeReadOnly: (URL) -> Data?

        static var securityScoped: Self {
            Self(resolve: { data in
                var stale = false
                guard let url = try? URL(resolvingBookmarkData: data,
                                         options: [.withSecurityScope, .withoutUI, .withoutMounting],
                                         relativeTo: nil, bookmarkDataIsStale: &stale) else { return nil }
                return (url, stale)
            }, start: { $0.startAccessingSecurityScopedResource() },
               stop: { $0.stopAccessingSecurityScopedResource() },
               makeReadOnly: { AdvisoryProjectFolderPicker.readOnlyBookmark(for: $0) })
        }
    }

    struct ScanAccess {
        var configuration: AgentAdvisoryScanConfiguration
        var additionalRoots: [AdvisoryInventoryRoot]
        var rejectedSelection: Bool
        var release: @Sendable () -> Void
    }

    let accountHome: URL?
    let defaults: UserDefaults
    let bookmarks: Bookmarks

    init(accountHome: URL? = StoreAccountHome.url, defaults: UserDefaults = .standard,
         bookmarks: Bookmarks = .securityScoped) {
        self.accountHome = accountHome.map(\.standardizedFileURL).flatMap { $0.isFileURL && $0.path != "/" ? $0 : nil }
        self.defaults = defaults
        self.bookmarks = bookmarks
    }

    func isHome(_ url: URL) -> Bool {
        guard let accountHome, url.isFileURL else { return false }
        let path = url.standardizedFileURL.path
        return path == accountHome.path || path == accountHome.resolvingSymlinksInPath().standardizedFileURL.path
    }

    func isHome(_ root: AdvisoryInventoryRoot) -> Bool {
        isHome(URL(fileURLWithPath: root.path))
    }

    func hasSavedHomeGrant(in roots: [AdvisoryInventoryRoot]) -> Bool {
        defaults.data(forKey: Self.homeBookmarkKey) != nil || roots.contains { isHome($0) && $0.bookmarkData != nil }
    }

    func removeHomeGrant(from roots: [AdvisoryInventoryRoot]) -> [AdvisoryInventoryRoot] {
        defaults.removeObject(forKey: Self.homeBookmarkKey)
        let retained = roots.filter { !isHome($0) }
        AgentAdvisoryRootPreferences.save(retained, defaults: defaults)
        return retained
    }

    func beginScan(additionalRoots: [AdvisoryInventoryRoot],
                   requestHomeIfNeeded: ((URL) -> AdvisoryInventoryRoot?)? = nil) -> ScanAccess {
        var home: URL?
        if accountHome != nil, let data = defaults.data(forKey: Self.homeBookmarkKey),
           let grant = begin(data, accepting: { isHome($0) }) {
            home = grant.url
            if grant.stale, let refreshed = bookmarks.makeReadOnly(grant.url) {
                defaults.set(refreshed, forKey: Self.homeBookmarkKey)
            }
        }
        // Older builds could save a manually selected home among additional roots. Upgrade the
        // grant to read-only, close the old scope, and validate the new grant before adopting it.
        if home == nil {
            for root in additionalRoots where isHome(root) {
                guard let data = root.bookmarkData, let legacy = begin(data, accepting: { isHome($0) }) else { continue }
                let readOnly = bookmarks.makeReadOnly(legacy.url)
                bookmarks.stop(legacy.url)
                guard let readOnly, let migrated = begin(readOnly, accepting: { isHome($0) }) else { continue }
                defaults.set(readOnly, forKey: Self.homeBookmarkKey)
                home = migrated.url
                break
            }
        }
        var rejectedSelection = false
        if home == nil, let accountHome, let selection = requestHomeIfNeeded?(accountHome) {
            if isHome(selection), let data = selection.bookmarkData, let grant = begin(data, accepting: { isHome($0) }) {
                defaults.set(data, forKey: Self.homeBookmarkKey)
                home = grant.url
            } else {
                rejectedSelection = true
            }
        }

        var scoped = home.map { [$0] } ?? []
        var readable: [URL] = []
        var unavailable: [URL] = []
        var retained: [AdvisoryInventoryRoot] = []
        for root in additionalRoots {
            if isHome(root) {
                // Retain an invalid legacy grant for retry or removal, but never scan it as a second root.
                if home == nil { retained.append(root) }
                continue
            }
            guard let data = root.bookmarkData, let grant = begin(data, accepting: { !isHome($0) }) else {
                unavailable.append(URL(fileURLWithPath: root.path))
                retained.append(root)
                continue
            }
            readable.append(grant.url)
            scoped.append(grant.url)
            if grant.stale, let refreshed = bookmarks.makeReadOnly(grant.url) {
                retained.append(.init(path: grant.url.standardizedFileURL.path, userSelected: true, bookmarkData: refreshed))
            } else {
                retained.append(root)
            }
        }
        if retained != additionalRoots { AgentAdvisoryRootPreferences.save(retained, defaults: defaults) }
        let configuration = AgentAdvisoryScanConfiguration(roots: readable, unavailableRoots: unavailable,
                                                           homeAccess: home.map { .approved($0) } ?? .unavailable)
        let stop = bookmarks.stop
        return ScanAccess(configuration: configuration, additionalRoots: retained, rejectedSelection: rejectedSelection,
                          release: { [scoped] in scoped.forEach(stop) })
    }

    private func begin(_ data: Data, accepting: (URL) -> Bool) -> (url: URL, stale: Bool)? {
        guard let grant = bookmarks.resolve(data), grant.url.isFileURL, grant.url.standardizedFileURL.path != "/",
              bookmarks.start(grant.url) else { return nil }
        guard accepting(grant.url), AgentAdvisoryScanner.canOpenStoreRoot(grant.url.standardizedFileURL) else {
            bookmarks.stop(grant.url)
            return nil
        }
        return grant
    }
}
#endif

@MainActor
final class AgentAdvisoryModel: ObservableObject {
    enum Phase: Equatable {
        case idle
        case scanning
        case complete(AgentAdvisoryScanResult)
        case cancelled
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var result: AgentAdvisoryScanResult?
    @Published private(set) var additionalRoots: [AdvisoryInventoryRoot]
    @Published private(set) var analysis: AgentAdvisoryAnalysisState = .idle
    private let analyzer: any AgentAdvisoryAnalyzing
    private var analysisMode = AgentAdvisoryAnalysisMode.defaultMode
    private var analysisTask: Task<Void, Never>?
    private var analysisID = UUID()
    private var worker: Task<AgentAdvisoryScanResult, Never>?
    private var runID = UUID()

    #if APP_STORE
    @Published private(set) var homeAccessGranted = false
    @Published private(set) var homeSelectionRejected = false
    private let storeRoots: StoreAdvisoryRootAccess

    init(analyzer: any AgentAdvisoryAnalyzing = AppleAgentAdvisoryAnalyzer(),
         additionalRoots: [AdvisoryInventoryRoot]? = nil,
         storeRoots: StoreAdvisoryRootAccess = .init()) {
        self.analyzer = analyzer
        self.storeRoots = storeRoots
        self.additionalRoots = additionalRoots ?? AgentAdvisoryRootPreferences.selectedRoots(defaults: storeRoots.defaults)
    }
    #else
    init(analyzer: any AgentAdvisoryAnalyzing = AppleAgentAdvisoryAnalyzer(),
         additionalRoots: [AdvisoryInventoryRoot] = AgentAdvisoryRootPreferences.selectedRoots) {
        self.analyzer = analyzer
        self.additionalRoots = additionalRoots
    }
    #endif

    func selectAnalysisMode(_ mode: AgentAdvisoryAnalysisMode) {
        guard mode != analysisMode else { return }
        analysisMode = mode
        startAnalysis(result)
    }

    @discardableResult
    func startAnalysis(_ result: AgentAdvisoryScanResult?) -> Task<Void, Never>? {
        stopAnalysis()
        guard analysisMode == .appleOnDevice, let result else { return nil }
        let input = AgentAdvisoryAnalysisInput(result: result)
        guard !input.evidence.isEmpty else {
            analysis = .noEvidence
            return nil
        }
        let id = analysisID
        analysis = .analyzing
        let task = Task { [weak self, analyzer] in
            let response = await analyzer.analyze(input)
            guard let self, !Task.isCancelled, self.analysisID == id else { return }
            self.analysis = response
            self.analysisTask = nil
        }
        analysisTask = task
        return task
    }

    private func stopAnalysis() {
        analysisID = UUID()
        analysisTask?.cancel()
        analysisTask = nil
        analysis = .idle
    }

    var isScanning: Bool { if case .scanning = phase { return true }; return false }

    #if APP_STORE
    var homeRoot: URL? { storeRoots.accountHome }
    var visibleAdditionalRoots: [AdvisoryInventoryRoot] { additionalRoots.filter { !storeRoots.isHome($0) } }
    var hasSavedHomeGrant: Bool { storeRoots.hasSavedHomeGrant(in: additionalRoots) }

    func removeHomeGrant() {
        guard !isScanning else { return }
        additionalRoots = storeRoots.removeHomeGrant(from: additionalRoots)
        homeAccessGranted = false
        homeSelectionRejected = false
        clear()
    }
    #else
    var homeRoot: URL { FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL }
    var visibleAdditionalRoots: [AdvisoryInventoryRoot] { additionalRoots }
    #endif

    func displayPath(_ path: String) -> String {
        let canonical = URL(fileURLWithPath: path).standardizedFileURL.path
        #if APP_STORE
        let home = homeRoot?.path
        #else
        let home: String? = homeRoot.path
        #endif
        if let home {
            if canonical == home { return "~" }
            if canonical.hasPrefix(home + "/") {
                return "~/" + canonical.dropFirst(home.count + 1)
            }
        }
        let components = canonical.split(separator: "/", omittingEmptySubsequences: true)
        if let index = components.firstIndex(of: "Users"), components.count > index + 1 {
            var redacted = components.map(String.init)
            redacted[index + 1] = "<user>"
            return "/" + redacted.joined(separator: "/")
        }
        return canonical
    }

    func addRoot(_ root: AdvisoryInventoryRoot) {
        guard !isScanning else { return }
        let canonical = URL(fileURLWithPath: root.path).resolvingSymlinksInPath().standardizedFileURL
        #if APP_STORE
        guard canonical.path != "/", !storeRoots.isHome(canonical) else { return }
        #else
        guard canonical.path != "/", canonical.path != homeRoot.path else { return }
        #endif
        guard !additionalRoots.contains(where: {
            URL(fileURLWithPath: $0.path).resolvingSymlinksInPath().standardizedFileURL.path == canonical.path
        }) else { return }
        additionalRoots.append(AdvisoryInventoryRoot(path: canonical.path, userSelected: true,
                                                       bookmarkData: root.bookmarkData))
        additionalRoots.sort { $0.path.localizedCaseInsensitiveCompare($1.path) == .orderedAscending }
        saveAdditionalRoots()
        clear()
    }

    func removeRoot(_ root: AdvisoryInventoryRoot) {
        guard !isScanning else { return }
        additionalRoots.removeAll { $0.id == root.id }
        saveAdditionalRoots()
        clear()
    }

    private func saveAdditionalRoots() {
        #if APP_STORE
        AgentAdvisoryRootPreferences.save(additionalRoots, defaults: storeRoots.defaults)
        #else
        AgentAdvisoryRootPreferences.save(additionalRoots)
        #endif
    }

    #if APP_STORE
    func startConfiguredScan(requestHomeIfNeeded: ((URL) -> AdvisoryInventoryRoot?)? = nil) {
        cancel()
        let access = storeRoots.beginScan(additionalRoots: additionalRoots, requestHomeIfNeeded: requestHomeIfNeeded)
        additionalRoots = access.additionalRoots
        homeAccessGranted = access.configuration.homeAccess != .unavailable
        homeSelectionRejected = access.rejectedSelection
        startWorker(configuration: access.configuration, release: access.release)
    }
    #else
    func startConfiguredScan() {
        cancel()
        let access = beginSecurityScopedAccess()
        let configuration = AgentAdvisoryScanConfiguration(roots: [homeRoot] + access.readable,
                                                            unavailableRoots: access.unavailable)
        startWorker(configuration: configuration) { access.scoped.forEach { $0.stopAccessingSecurityScopedResource() } }
    }
    #endif

    private func startWorker(configuration: AgentAdvisoryScanConfiguration, release: @escaping @Sendable () -> Void) {
        let token = UUID()
        runID = token
        phase = .scanning
        result = nil
        let worker = Task.detached(priority: .utility) {
            defer { release() }
            return AgentAdvisoryScanner(configuration: configuration).scan()
        }
        self.worker = worker
        Task { @MainActor [weak self] in
            let value = await worker.value
            guard let self, self.runID == token, !Task.isCancelled else { return }
            #if APP_STORE
            if value.homeUnavailable { self.homeAccessGranted = false }
            #endif
            self.result = value
            self.phase = .complete(value)
            self.worker = nil
            self.startAnalysis(value)
        }
    }

    func cancel() {
        runID = UUID()
        worker?.cancel()
        worker = nil
        stopAnalysis()
        if isScanning { phase = .cancelled }
    }

    func clear() {
        cancel()
        result = nil
        phase = .idle
    }

    #if !APP_STORE
    private func beginSecurityScopedAccess() -> (readable: [URL], scoped: [URL], unavailable: [URL]) {
        var readable: [URL] = []
        var scoped: [URL] = []
        var unavailable: [URL] = []
        var refreshedRoots = additionalRoots
        for (index, root) in additionalRoots.enumerated() {
            let original = URL(fileURLWithPath: root.path)
            guard let bookmark = root.bookmarkData else {
                readable.append(original)
                continue
            }
            var stale = false
            guard let resolved = try? URL(resolvingBookmarkData: bookmark,
                                          options: [.withSecurityScope, .withoutUI, .withoutMounting],
                                          relativeTo: nil, bookmarkDataIsStale: &stale),
                  resolved.isFileURL, resolved.standardizedFileURL.path != "/",
                  resolved.startAccessingSecurityScopedResource() else {
                unavailable.append(original)
                continue
            }
            readable.append(resolved)
            scoped.append(resolved)
            if stale, let refreshed = try? resolved.bookmarkData(options: [.withSecurityScope],
                                                                includingResourceValuesForKeys: nil, relativeTo: nil) {
                refreshedRoots[index] = .init(path: resolved.path, userSelected: true, bookmarkData: refreshed)
            }
        }
        if refreshedRoots != additionalRoots {
            additionalRoots = refreshedRoots
            AgentAdvisoryRootPreferences.save(refreshedRoots)
        }
        return (readable, scoped, unavailable)
    }
    #endif
}

struct AgentAdvisoriesView: View {
    @Binding var showsSettings: Bool
    @State private var showsCoverage = false
    @StateObject private var model = AgentAdvisoryModel()
    @AppStorage("FLAgentAdvisoryHomeScanConsent") private var homeScanConsent = false
    @AppStorage(AgentAdvisoryAnalysisMode.preferenceKey) private var analysisMode = AgentAdvisoryAnalysisMode.defaultMode
    @State private var requestHomeConsent = false
    @State private var automaticScanRequested = false
    @State private var selectedFindingID: String?
    @State private var severityFilter: SeverityFilter = .all
    @State private var categoryFilter: CategoryFilter = .all

    private enum SeverityFilter: String, CaseIterable, Identifiable {
        case all, high, review
        var id: String { rawValue }
        var title: String {
            switch self {
            case .all: return L("All")
            case .high: return L("High and critical")
            case .review: return L("Needs review")
            }
        }
        func matches(_ finding: AgentAdvisoryFinding) -> Bool {
            switch self {
            case .all: return true
            case .high: return finding.severity >= .high
            case .review: return finding.severity >= .medium
            }
        }
    }

    private enum CategoryFilter: String, CaseIterable, Identifiable {
        case all, instructions, hooks, permissions, mcp, plugins, gateway, credentials
        var id: String { rawValue }
        var title: String {
            switch self {
            case .all: return L("All surfaces")
            case .instructions: return L("Instructions")
            case .hooks: return L("Hooks")
            case .permissions: return L("Permissions")
            case .mcp: return L("MCP")
            case .plugins: return L("Plugins")
            case .gateway: return L("Gateway")
            case .credentials: return L("Credentials")
            }
        }
        func matches(_ finding: AgentAdvisoryFinding) -> Bool {
            self == .all || finding.category.rawValue == rawValue
        }
    }

    private var scanResult: AgentAdvisoryScanResult? { model.result }
    private var findings: [AgentAdvisoryFinding] {
        guard let scanResult else { return [] }
        return scanResult.findings.filter { severityFilter.matches($0) && categoryFilter.matches($0) }
    }
    private var selectedBinding: Binding<AgentAdvisoryFinding?> {
        Binding(
            get: { findings.first { $0.id == selectedFindingID } },
            set: { selectedFindingID = $0?.id }
        )
    }

    var body: some View {
        GeometryReader { window in
            VStack(alignment: .leading, spacing: Spacing.m) {
                switch model.phase {
                case .idle:
                    idleCard
                case .scanning:
                    scanningCard
                case .cancelled:
                    cancelledCard
                case .complete(let result):
                    overview(result)
                        .fixedSize(horizontal: false, vertical: true)
                    resultContent(result)
                }
            }
            .padding(Spacing.l)
            .frame(width: window.size.width, height: window.size.height, alignment: .topLeading)
        }
        .task {
            model.selectAnalysisMode(analysisMode)
            if homeScanConsent {
                if model.phase == .idle || model.phase == .cancelled {
                    model.startConfiguredScan()
                } else if let result = model.result, model.analysis == .idle {
                    model.startAnalysis(result)
                }
            } else if !automaticScanRequested {
                automaticScanRequested = true
                requestHomeConsent = true
            }
        }
        .onDisappear { model.cancel() }
        .onChange(of: analysisMode) { _, mode in model.selectAnalysisMode(mode) }
        .alert(L("Allow home folder scans?"), isPresented: $requestHomeConsent) {
            Button(L("Allow scans")) {
                homeScanConsent = true
                #if APP_STORE
                scanRequestingHomeAccess()
                #else
                model.startConfiguredScan()
                #endif
            }
            Button(L("Not now"), role: .cancel) {}
        } message: {
            #if APP_STORE
            Text(L("Flowlight scans bounded Agent metadata locally. To include your home folder, choose it when macOS asks for read-only access. You can still scan additional approved folders without granting home access."))
            #else
            Text(L("Flowlight will inspect bounded Agent metadata under ~ locally. It will not execute files, upload findings, or enter protected media folders. macOS privacy controls may still make coverage incomplete."))
            #endif
        }
        .onChange(of: model.phase) { _, phase in
            if case .complete = phase { return }
            selectedFindingID = nil
        }
        .sheet(isPresented: $showsSettings) { agentSettings }
        .sheet(item: selectedBinding) { finding in
            AgentAdvisoryFindingDetail(finding: finding, category: categoryTitle(finding.category))
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("advisories.agent")
    }

    private var agentSettings: some View {
        PageSettingsSheet(title: AdvisoriesTab.agent.settingsTitle, identifier: "advisories.agent.settings") {
            Form {
                Section {
                    scanScope
                } header: {
                    Text(L("Agent scan folders"))
                }
                Section {
                    Picker(L("Advisory analysis"), selection: $analysisMode) {
                        ForEach(AgentAdvisoryAnalysisMode.allCases) { Text($0.title).tag($0) }
                    }
                    .accessibilityIdentifier("advisories.agent.model")
                }
                if scanResult != nil {
                    Section {
                        Button(L("Clear findings"), role: .destructive) { model.clear() }
                            .accessibilityIdentifier("advisories.agent.clear")
                    }
                }
            }
            .formStyle(.grouped)
        }
    }

    private var scanScope: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            #if APP_STORE
            Text(L("Flowlight scans only folders you've approved. Home access is optional."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            #else
            Text(L("With your consent, Flowlight scans your home folder and any folders you add."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            #endif
            HStack(spacing: Spacing.s) {
                Image(systemName: "house")
                    .foregroundStyle(FL.accent)
                Text(L("Home folder (default)"))
                Text("(~)")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                #if APP_STORE
                Text(model.homeAccessGranted ? L("Access granted") : L("Not available to scan"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                #endif
            }
            #if APP_STORE
            HStack(spacing: Spacing.s) {
                if !model.homeAccessGranted { grantHomeButton }
                if model.hasSavedHomeGrant {
                    Button(L("Remove home access"), role: .destructive) { model.removeHomeGrant() }
                        .buttonStyle(.bordered)
                        .disabled(model.isScanning)
                        .accessibilityIdentifier("advisories.agent.remove-home")
                }
            }
            homeSelectionNotice
            #endif
            ForEach(model.visibleAdditionalRoots) { root in
                HStack(spacing: Spacing.s) {
                    Image(systemName: "folder")
                        .foregroundStyle(FL.accent)
                    Text(verbatim: model.displayPath(root.path))
                        .font(.caption.monospaced())
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(model.displayPath(root.path))
                    Spacer(minLength: 0)
                    Button {
                        model.removeRoot(root)
                    } label: {
                        Image(systemName: "xmark.circle")
                    }
                    .buttonStyle(.borderless)
                    .disabled(model.isScanning)
                    .help(L("Remove scan folder"))
                    .accessibilityLabel(L("Remove scan folder %@", model.displayPath(root.path)))
                    .accessibilityIdentifier("advisories.agent.remove-root")
                }
            }
            Button {
                guard let root = AdvisoryProjectFolderPicker.chooseAgentRoot() else { return }
                model.addRoot(root)
            } label: {
                Label(L("Add scan folder…"), systemImage: "plus")
            }
            .buttonStyle(.bordered)
            .disabled(model.isScanning)
            .accessibilityIdentifier("advisories.agent.add-root")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityIdentifier("advisories.agent.scan-scope")
    }

    private var idleCard: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            Label(L("Scan agent files"), systemImage: "folder.badge.gearshape")
                .font(.callout.weight(.medium))
            #if APP_STORE
            Text(L("Scan bounded agent metadata in approved folders. Hidden agent folders such as .claude and .codex are included where accessible; symlinks, generated folders, and unreadable locations are skipped and reported."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            #else
            Text(L("Start an explicit bounded scan of your home folder and any additional folders you selected. Hidden agent folders such as .claude and .codex are included; symlinks, generated folders, and unreadable locations are skipped and reported."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            #endif
            Button(L("Scan configured folders")) { requestConfiguredScan() }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("advisories.agent.scan")
        }
        .padding(Spacing.m)
        .frame(maxWidth: .infinity, alignment: .leading)
        .flCard(radius: Radius.chip)
        .accessibilityIdentifier("advisories.agent.idle")
    }

    private var scanningCard: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            ProgressView()
            Text(L("Scanning accessible agent metadata in configured folders…"))
                .font(.callout.weight(.medium))
            Text(L("This scan is bounded and can be cancelled. No discovered file is executed."))
                .font(.caption)
                .foregroundStyle(.secondary)
            Button(L("Stop")) { model.cancel() }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("advisories.agent.stop")
        }
        .padding(Spacing.m)
        .frame(maxWidth: .infinity, alignment: .leading)
        .flCard(radius: Radius.chip)
        .accessibilityIdentifier("advisories.agent.scanning")
    }

    private var cancelledCard: some View {
        HStack(spacing: Spacing.s) {
            Image(systemName: "pause.circle").foregroundStyle(FL.warning)
            Text(L("The agent scan was cancelled. No result is treated as a complete assessment."))
                .font(.callout)
            Spacer(minLength: Spacing.s)
            Button(L("Scan again")) { requestConfiguredScan() }
                .buttonStyle(.borderedProminent)
        }
        .padding(Spacing.m)
        .flCard(radius: Radius.chip)
        .accessibilityIdentifier("advisories.agent.cancelled")
    }

    private func resultContent(_ result: AgentAdvisoryScanResult) -> some View {
        let visible = findings
        return VStack(alignment: .leading, spacing: Spacing.s) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: Spacing.m) {
                    findingsTitle
                    Spacer(minLength: 0)
                    filters
                }
                VStack(alignment: .leading, spacing: Spacing.s) {
                    findingsTitle
                    filters
                }
            }
            if visible.isEmpty {
                ContentUnavailableView {
                    Label(result.totalFindingCount == 0 ? L("No findings") : L("No findings in this filter"),
                          systemImage: "doc.text.magnifyingglass")
                } description: {
                    Text(result.totalFindingCount == 0
                         ? L("Review scan coverage for the locations and files that were inspected.")
                         : L("Try another severity or surface filter."))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                GeometryReader { viewport in
                    findingsTable(visible)
                        .frame(width: viewport.size.width, height: viewport.size.height)
                }
            }
        }
    }

    private var findingsTitle: some View {
        Text(L("Findings")).font(.headline).fixedSize().accessibilityAddTraits(.isHeader)
    }

    private var filters: some View {
        HStack(spacing: Spacing.m) {
            Picker(L("Severity"), selection: $severityFilter) {
                ForEach(SeverityFilter.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.menu)
            .fixedSize()
            Picker(L("Surface"), selection: $categoryFilter) {
                ForEach(CategoryFilter.allCases) { Text($0.title).tag($0) }
            }
            .fixedSize()
        }
        .accessibilityIdentifier("advisories.agent.filters")
    }

    private func findingsTable(_ visible: [AgentAdvisoryFinding]) -> some View {
        Table(visible, selection: $selectedFindingID) {
            TableColumn(L("Agent")) { finding in
                Text(verbatim: finding.agent).lineLimit(1)
            }
            .width(min: 76, ideal: 115)
            TableColumn(L("Finding")) { finding in
                VStack(alignment: .leading, spacing: 2) {
                    Text(finding.title).lineLimit(1).help(finding.title)
                    Text(categoryTitle(finding.category))
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            .width(min: 180, ideal: 260)
            TableColumn(L("Severity")) { finding in
                AgentAdvisorySeverityBadge(severity: finding.severity)
            }
            .width(min: 82, ideal: 110)
            TableColumn(L("Source")) { finding in
                Text(verbatim: finding.source).font(.caption.monospaced()).lineLimit(1)
                    .truncationMode(.middle).help(finding.source)
            }
            .width(min: 155, ideal: 260)
        }
        .accessibilityIdentifier("advisories.agent.findings")
    }

    private func overview(_ result: AgentAdvisoryScanResult) -> some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            HStack(spacing: Spacing.m) {
                Text(L("Scan overview"))
                    .font(.title3.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                Button(action: requestConfiguredScan) {
                    Label(L("Scan again"), systemImage: "arrow.clockwise")
                }
                .accessibilityIdentifier("advisories.agent.rescan")
            }
            summary(result)
            Divider()
            resultBanner(result)
            Text(L("Supported settings inspected: %lld of %lld found", result.settingsInspected, result.settingsPresent))
                .font(.caption).foregroundStyle(.secondary)
            if result.omittedFindings > 0 {
                AdvisoryStatusLine(title: L("Findings hidden by the display limit: %lld", result.omittedFindings),
                                   systemImage: "line.3.horizontal.decrease.circle", tint: FL.warning)
            }
            riskSignals(result)
            AdvisoryOverviewDisclosure(title: analysisMode == .appleOnDevice ? L("Scan coverage and analysis") : L("Scan coverage"),
                                       expanded: $showsCoverage, identifier: "advisories.agent.coverage.disclosure") {
                VStack(alignment: .leading, spacing: Spacing.m) {
                    sourceDisclosure(result)
                    if analysisMode == .appleOnDevice { analysisCard }
                    Text(L("The scan is local, bounded, and metadata-only. It treats discovered instructions as untrusted data, never executes them, and never sends inventory to the advisory service."))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .padding(Spacing.m)
        .flCard(radius: Radius.chip)
    }

    private func resultBanner(_ result: AgentAdvisoryScanResult) -> some View {
        let complete = result.complete
        return VStack(alignment: .leading, spacing: Spacing.xs) {
            AdvisoryStatusLine(title: complete ? L("Agent metadata scan complete") : L("Agent metadata scan is incomplete"),
                               systemImage: complete ? "checkmark.shield" : "exclamationmark.triangle",
                               tint: complete ? FL.good : FL.warning)
            if !complete {
                Text(L("Some locations were inaccessible or a scan limit was reached. This is not a safety claim."))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            #if APP_STORE
            if result.homeUnavailable {
                Text(L("Your home folder wasn't scanned. Other approved folders can still be scanned."))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("advisories.agent.home-unavailable")
                grantHomeButton
                homeSelectionNotice
            }
            #endif
        }
        .accessibilityIdentifier("advisories.agent.status")
    }

    private func riskSignals(_ result: AgentAdvisoryScanResult) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Spacing.l) { signalLabels(result) }
            VStack(alignment: .leading, spacing: Spacing.xs) { signalLabels(result) }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("advisories.agent.risk-signals")
    }

    @ViewBuilder
    private func signalLabels(_ result: AgentAdvisoryScanResult) -> some View {
        riskSignal(L("Private data access"), result.privateDataAccess, "lock.document", FL.warning)
        riskSignal(L("Untrusted content"), result.untrustedContent, "text.badge.xmark", FL.warning)
        riskSignal(L("External egress"), result.externalEgress, "arrow.up.right.circle", FL.critical)
    }

    private func riskSignal(_ title: String, _ present: Bool, _ image: String, _ tint: Color) -> some View {
        HStack(spacing: Spacing.xs) {
            Image(systemName: image).foregroundStyle(present ? tint : .secondary).accessibilityHidden(true)
            Text(title).fontWeight(.medium)
            Text(present ? L("Observed") : L("Not observed")).foregroundStyle(.secondary)
        }
        .font(.caption2)
        .fixedSize()
        .accessibilityElement(children: .combine)
    }

    private var analysisCard: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            Label(L("Apple on-device model"), systemImage: "sparkles")
                .font(.callout.weight(.medium))
            switch model.analysis {
            case .idle, .analyzing:
                HStack(spacing: Spacing.xs) {
                    ProgressView().controlSize(.small)
                    Text(L("Reviewing scan evidence on this Mac…"))
                }
            case .noEvidence:
                Text(L("No evidence available for model analysis."))
            case .unavailable(let reason):
                Text(reason)
                Text(L("The inventory is available below."))
            case .failed:
                Text(L("The on-device model couldn't finish this analysis."))
                Text(L("The inventory is available below."))
            case .complete(let summary):
                Text(verbatim: summary.text)
                    .textSelection(.enabled)
                Text(L("Evidence: %@", summary.categories.map(categoryTitle).joined(separator: ", ")))
                    .foregroundStyle(.secondary)
            }
        }
        .font(.caption)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityIdentifier("advisories.agent.model-status")
    }

    private func categoryTitle(_ category: AgentAdvisoryFinding.Category) -> String {
        switch category {
        case .artifact: return L("Artifact")
        case .provenance: return L("Provenance")
        default: return CategoryFilter(rawValue: category.rawValue)?.title ?? L("Agent finding")
        }
    }

    private func summary(_ result: AgentAdvisoryScanResult) -> some View {
        let inspected = result.sources.reduce(0) { $0 + $1.filesRead }
        let high = result.observedEvidence.reduce(0) { $0 + ($1.severity >= .high ? $1.count : 0) }
        let agents = result.inspectedEcosystems.count
        return HStack(spacing: Spacing.m) {
            AdvisoryOverviewMetric(title: L("Findings"), value: result.totalFindingCount)
            Divider().frame(height: 32)
            AdvisoryOverviewMetric(title: L("High / critical"), value: high,
                                   icon: high > 0 ? "exclamationmark.triangle.fill" : nil, tint: FL.critical)
            Divider().frame(height: 32)
            AdvisoryOverviewMetric(title: L("Agent ecosystems"), value: agents)
            Divider().frame(height: 32)
            AdvisoryOverviewMetric(title: L("Files inspected"), value: inspected)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func sourceDisclosure(_ result: AgentAdvisoryScanResult) -> some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            Text(L("Scan coverage")).font(.callout.weight(.semibold))
            if !result.inspectedEcosystems.isEmpty {
                Text(result.inspectedEcosystems.map(ecosystemName).joined(separator: ", "))
                    .font(.caption).foregroundStyle(.secondary)
            }
            ForEach(result.sources) { source in
                HStack(alignment: .top, spacing: Spacing.s) {
                    Image(systemName: source.status == .complete ? "checkmark.circle" : "exclamationmark.triangle")
                        .foregroundStyle(source.status == .complete ? FL.good : FL.warning)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(source.root)
                        Text(L("%lld directories · %lld candidates · %lld bytes", source.directoriesVisited,
                               source.candidateFiles, source.bytesRead))
                            .font(.caption).foregroundStyle(.secondary)
                        if !source.reasons.isEmpty {
                            Text(source.reasons.joined(separator: " · "))
                                .font(.caption2).foregroundStyle(FL.warning)
                        }
                    }
                    Spacer(minLength: 0)
                    Text(source.status == .complete ? L("Complete") : L("Limited"))
                        .font(.caption).foregroundStyle(source.status == .complete ? FL.good : FL.warning)
                }
                .accessibilityElement(children: .combine)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityIdentifier("advisories.agent.coverage")
    }

    private func ecosystemName(_ id: String) -> String {
        switch id {
        case "zed": return "Zed"
        case "vscode": return "Visual Studio Code"
        case "continue": return "Continue"
        case "agents": return "AGENTS.md"
        default: return AgentCatalog.knownAgent(identity: id)?.name ?? id
        }
    }

    private func requestConfiguredScan() {
        if homeScanConsent {
            model.startConfiguredScan()
        } else {
            requestHomeConsent = true
        }
    }

    #if APP_STORE
    private var grantHomeButton: some View {
        Button(L("Grant home access…"), action: scanRequestingHomeAccess)
            .buttonStyle(.bordered)
            .disabled(model.isScanning || model.homeRoot == nil)
            .accessibilityIdentifier("advisories.agent.grant-home")
    }

    @ViewBuilder
    private var homeSelectionNotice: some View {
        if model.homeRoot == nil {
            Text(L("The account home folder couldn't be determined."))
                .font(.caption).foregroundStyle(.secondary)
        } else if model.homeSelectionRejected {
            Text(L("The selected folder couldn't be approved. Choose your account's home folder to grant access."))
                .font(.caption).foregroundStyle(FL.warning)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("advisories.agent.home-selection-rejected")
        }
    }

    private func scanRequestingHomeAccess() {
        guard homeScanConsent else {
            requestHomeConsent = true
            return
        }
        model.startConfiguredScan { AdvisoryProjectFolderPicker.chooseAgentHome($0) }
    }
    #endif
}

private struct AgentAdvisorySeverityBadge: View {
    let severity: AgentAdvisoryFinding.Severity

    var body: some View {
        Label {
            Text(severity.title).foregroundStyle(.primary)
        } icon: {
            Image(systemName: icon).foregroundStyle(tint).accessibilityHidden(true)
        }
        .font(.caption2.weight(.semibold))
        .padding(.horizontal, Spacing.s)
        .padding(.vertical, 2)
        .background(tint.opacity(0.12), in: Capsule())
        .accessibilityElement(children: .combine)
    }

    private var icon: String {
        switch severity {
        case .critical, .high: return "exclamationmark.triangle.fill"
        case .medium: return "questionmark.circle"
        case .low, .info: return "info.circle"
        }
    }

    private var tint: Color {
        switch severity {
        case .critical, .high: return FL.critical
        case .medium: return FL.warning
        case .low: return FL.accent
        case .info: return .secondary
        }
    }
}

private struct AgentAdvisoryFindingDetail: View {
    let finding: AgentAdvisoryFinding
    let category: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: Spacing.l) {
                    header
                    context
                    Divider()
                    VStack(alignment: .leading, spacing: Spacing.l) {
                        guidance(L("Why it matters"), finding.explanation, icon: "info.circle", tint: FL.muted)
                        guidance(L("Recommended action"), finding.remediation, icon: "checklist", tint: FL.accent)
                    }
                    .accessibilityIdentifier("advisories.agent.detail.guidance")
                }
                .padding(Spacing.l)
            }
            Divider()
            HStack {
                Spacer()
                Button(L("Done")) { dismiss() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, Spacing.l)
            .padding(.vertical, Spacing.m)
        }
        .frame(width: 580, height: 360)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("advisories.agent.detail")
    }

    private var header: some View {
        HStack(alignment: .center, spacing: Spacing.m) {
            Image(systemName: "shield.lefthalf.filled")
                .font(.title2.weight(.medium))
                .foregroundStyle(FL.accent)
                .frame(width: 40, height: 40)
                .background(FL.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: Radius.chip))
                .accessibilityHidden(true)
            Text(finding.title)
                .font(.title2.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
                .frame(maxWidth: .infinity, alignment: .leading)
            AgentAdvisorySeverityBadge(severity: finding.severity)
                .fixedSize()
                .accessibilityIdentifier("advisories.agent.detail.severity")
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("advisories.agent.detail.identity")
    }

    private var context: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            HStack(alignment: .top, spacing: Spacing.m) {
                metadata(L("Agent"), finding.agent)
                metadata(L("Category"), category)
                metadata(L("Surface"), finding.surface.title)
            }
            Divider()
            VStack(alignment: .leading, spacing: Spacing.xs) {
                Label(L("Source"), systemImage: "doc.text")
                    .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                Text(verbatim: finding.source)
                    .font(.callout.monospaced())
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("advisories.agent.detail.source")
            }
        }
        .padding(Spacing.m)
        .flCard(radius: Radius.chip)
    }

    private func metadata(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            Text(verbatim: value).font(.callout)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func guidance(_ title: String, _ body: String, icon: String, tint: Color) -> some View {
        HStack(alignment: .top, spacing: Spacing.s) {
            Image(systemName: icon).foregroundStyle(tint).frame(width: 18).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Spacing.xs) {
                Text(title).font(.headline).accessibilityAddTraits(.isHeader)
                Text(verbatim: body).font(.callout).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
