import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct AgentSessionsPage: View {
    @EnvironmentObject private var replay: ReplayService
    @AppStorage private var defaultAccessOffered: Bool
    @State private var requestsDefaultAccess = false
    @State private var showsSettings = false
    let select: (ReplaySessionRoute) -> Void

    init(layout: ReplaySourceKind, select: @escaping (ReplaySessionRoute) -> Void) {
        _defaultAccessOffered = AppStorage(wrappedValue: false, Self.defaultAccessOfferKey(for: layout))
        self.select = select
    }

    static func defaultAccessOfferKey(for layout: ReplaySourceKind) -> String {
        // Keep the existing Codex key so an upgrade does not repeat its first-offer prompt.
        layout == .codex ? "FLReplayDefaultAccessOffered" : "FLReplayDefaultAccessOffered.\(layout.rawValue)"
    }

    var body: some View {
        ScrollView {
            AgentSessionsSection(onRequestAccess: replay.layout.hasDefaultFolder ? requestDefaultAccess : nil,
                                 onShowSettings: { showsSettings = true }, select: select)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(Spacing.l)
        }
        .accessibilityIdentifier("agents.sessions-page")
        .sheet(isPresented: $showsSettings) { ReplaySettingsSheet() }
        .task {
            replay.openSessions()
            offerDefaultAccess()
        }
        .onChange(of: replay.isAddingFolder) { _, _ in offerDefaultAccess() }
        .alert(L("Allow access to %@ sessions?", replay.layout.displayName), isPresented: $requestsDefaultAccess) {
            Button(L("Allow Read Access")) { replay.approveDefaultFolder() }
            Button(L("Not now"), role: .cancel) {}
        } message: {
            Text(ReplayFolderPicker.defaultAccessMessage(using: replay))
        }
    }

    private func offerDefaultAccess() {
        guard !replay.hasDemoLayoutRecording, replay.layout.hasDefaultFolder, !defaultAccessOffered,
              !replay.isAddingFolder, replay.defaultAccess == .unapproved else { return }
        requestDefaultAccess()
    }

    private func requestDefaultAccess() {
        guard !replay.isAddingFolder else { return }
        defaultAccessOffered = true
        if replay.defaultAccess == .needsFolder {
            ReplayFolderPicker.chooseDefault(using: replay)
        } else {
            requestsDefaultAccess = true
        }
    }
}

private enum ReplayFolderPicker {
    @MainActor static func addSourceTitle(using replay: ReplayService) -> String {
        if replay.layout.usesExportFile { return L("Add %@ Export…", replay.layout.displayName) }
        if replay.layout == .aider { return L("Add Aider Project…") }
        return L("Add %@ Folder…", replay.layout.displayName)
    }

    @MainActor static func defaultAccessMessage(using replay: ReplayService) -> String {
        L("Allow Flowlight to index event metadata for saved and new %@ sessions in %@ on this Mac. Recorded content is read on demand and is never uploaded.",
          replay.layout.displayName, replay.defaultFolderDisplayPath)
    }

    @MainActor static func approveDefault(using replay: ReplayService) {
        if replay.defaultAccess == .needsFolder {
            chooseDefault(using: replay)
        } else {
            replay.approveDefaultFolder()
        }
    }

    @MainActor static func chooseDefault(using replay: ReplayService) {
        choose(for: replay.layout, startingAt: replay.defaultFolder, message: defaultAccessMessage(using: replay)) {
            replay.approveDefaultFolder($0)
        }
    }

    @MainActor static func chooseCustom(using replay: ReplayService) {
        if replay.layout.usesExportFile {
            let panel = NSOpenPanel()
            panel.title = L("Choose %@ Session Export", replay.layout.displayName)
            panel.prompt = L("Allow Read Access")
            panel.canChooseFiles = true
            panel.canChooseDirectories = false
            panel.canCreateDirectories = false
            panel.resolvesAliases = false
            panel.allowsMultipleSelection = false
            panel.allowedContentTypes = [.json]
            panel.begin { response in
                guard response == .OK, let url = panel.url else { return }
                replay.addExport(url)
            }
            return
        }
        let message = replay.layout == .aider
            ? L("Choose an Aider project folder containing .aider.chat.history.md.")
            : L("Choose a folder to index saved and new %@ sessions on this Mac.", replay.layout.displayName)
        choose(for: replay.layout, startingAt: nil, message: message) {
            replay.addFolder($0)
        }
    }

    @MainActor private static func choose(for layout: ReplaySourceKind, startingAt folder: URL?, message: String,
                                          select: @escaping @MainActor (URL) -> Void) {
        let panel = NSOpenPanel()
        panel.title = L("Choose %@ Folder", layout.displayName)
        panel.prompt = L("Allow Read Access")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.directoryURL = folder
        panel.message = message
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            select(url)
        }
    }
}

struct ReplaySettingsSheet: View {
    @EnvironmentObject private var replay: ReplayService

    var body: some View {
        PageSettingsSheet(title: L("Session settings"), identifier: "replay.settings") {
            Form {
                Section {
                    if replay.layout.hasDefaultFolder, !replay.sources.contains(where: \.isDefault) {
                        if replay.defaultAccess == .approved {
                            LabeledContent(L("Default %@ folder", replay.layout.displayName), value: replay.defaultFolderDisplayPath)
                            Button(L("Retry default %@ folder", replay.layout.displayName)) { replay.retryDefaultFolder() }
                                .disabled(replay.isAddingFolder)
                                .accessibilityIdentifier("replay.retry-default-root")
                        } else {
                            Text(ReplayFolderPicker.defaultAccessMessage(using: replay))
                                .font(.caption).foregroundStyle(.secondary)
                            Button(replay.defaultAccess == .needsFolder ? L("Choose %@ Folder…", replay.layout.displayName) : L("Allow session access")) {
                                ReplayFolderPicker.approveDefault(using: replay)
                            }
                            .disabled(replay.isAddingFolder)
                            .accessibilityIdentifier("replay.use-default-root")
                        }
                    }
                    Button(ReplayFolderPicker.addSourceTitle(using: replay)) { ReplayFolderPicker.chooseCustom(using: replay) }
                        .disabled(!replay.canAddFolder || replay.isAddingFolder)
                        .accessibilityIdentifier("replay.add-folder")
                    if replay.isAddingFolder { ProgressView().controlSize(.small) }
                    if let error = replay.folderError {
                        Text(error).font(.caption).foregroundStyle(FL.critical)
                    }
                } header: {
                    Text(replay.layout.usesExportFile ? L("Session exports") : L("Session folders"))
                } footer: {
                    if replay.sources.contains(where: { !$0.includesHistory }) {
                        Text(L("Use Include saved sessions to index older records from a source that is set to new activity only."))
                    }
                }
                ForEach(replay.sources) { source in
                    ReplayFolderSection(source: source)
                }
            }
            .formStyle(.grouped)
        }
    }
}

private struct ReplayFolderSection: View {
    @EnvironmentObject private var replay: ReplayService
    let source: ReplayFolderStatus
    @State private var confirmsClear = false
    @State private var confirmsHistory = false
    @State private var confirmsRemoval = false

    private var isExport: Bool { replay.layout.usesExportFile }

    var body: some View {
        Section {
            LabeledContent(isExport ? L("%@ export", replay.layout.displayName) : L("%@ folder", replay.layout.displayName)) {
                Text(verbatim: source.path).textSelection(.enabled)
            }
            LabeledContent(L("Source status"), value: source.state.displayTitle)
            if source.paused {
                Text(L("Paused after clearing replay data")).font(.caption).foregroundStyle(.secondary)
            } else if !source.includesHistory {
                Text(L("New activity only")).font(.caption).foregroundStyle(.secondary)
            }
            if !source.paused || !replay.layout.requiresHistoricalApproval {
                Button(L("Refresh replay index")) { replay.refresh(source.id) }
            }
            if !source.includesHistory || source.paused {
                Button(L("Include saved sessions…")) { confirmsHistory = true }
                    .confirmationDialog(L("Index saved sessions from this source?"), isPresented: $confirmsHistory) {
                        Button(L("Include saved sessions")) { replay.includeHistory(for: source.id) }
                    } message: {
                        Text(L("Flowlight will index existing session metadata from %@ on this Mac.", source.path))
                    }
            }
            Button(L("Clear Replay Data…"), role: .destructive) { confirmsClear = true }
                .confirmationDialog(L("Clear the local replay index for this source?"), isPresented: $confirmsClear) {
                    Button(L("Clear Replay Data"), role: .destructive) { replay.clearReplayData(for: source.id) }
                } message: {
                    if !replay.layout.requiresHistoricalApproval {
                        Text(L("The original session files will stay on disk. Refresh resumes indexing from the latest records."))
                    } else if replay.layout.supportsLivePlayback {
                        Text(L("The original session files will stay on disk. Choose Include saved sessions to index them again."))
                    } else {
                        Text(L("The original file will stay on disk. Choose Include saved sessions to index it again."))
                    }
                }
            if confirmsRemoval {
                VStack(alignment: .leading, spacing: Spacing.s) {
                    Text(L("Remove access and delete indexed sessions for this source?"))
                        .font(.callout)
                    HStack {
                        Button(L("Cancel")) { confirmsRemoval = false }
                        Button(isExport ? L("Remove Export") : L("Remove Folder"), role: .destructive) {
                            replay.removeFolder(source.id)
                        }
                        .accessibilityIdentifier("replay.confirm-remove-folder")
                    }
                }
            } else {
                Button(isExport ? L("Remove Export…") : L("Remove Folder…"), role: .destructive) { confirmsRemoval = true }
                    .accessibilityIdentifier("replay.remove-folder.\(source.id.uuidString)")
            }
        } header: {
            if isExport {
                Text(L("Session export"))
            } else {
                Text(source.isDefault ? L("Default %@ folder", replay.layout.displayName)
                     : L("Additional %@ folder", replay.layout.displayName))
            }
        }
        .disabled(replay.isAddingFolder)
    }
}

struct AgentSessionsSection: View {
    @EnvironmentObject private var replay: ReplayService
    @EnvironmentObject private var nav: AppNavigation
    var onShowAll: (() -> Void)? = nil
    var onRequestAccess: (() -> Void)? = nil
    var onShowSettings: (() -> Void)? = nil
    var select: (ReplaySessionRoute) -> Void
    @State private var visibleCount = 8

    private var isPreview: Bool { onShowAll != nil }
    private var usesProjects: Bool { replay.layout == .claudeCode }

    var body: some View {
        let ordered = isPreview ? replay.sessions : replay.sessions.filter(\.isLive) + replay.sessions.filter { !$0.isLive }
        let projects = usesProjects && !isPreview ? ReplayProjectSessions.grouped(ordered) : []
        let selectedProject = isPreview ? nil : nav.replayProjectRoute
        let project = projects.first { $0.id == selectedProject }
        let showsProjects = !isPreview && usesProjects && selectedProject == nil
        let sessions = !isPreview && usesProjects ? project?.sessions ?? [] : ordered
        VStack(alignment: .leading, spacing: Spacing.s) {
            HStack {
                Text(isPreview ? L("Recent sessions") : (showsProjects ? L("Projects") : L("Sessions")))
                    .font(.headline).accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("agents.sessions")
                Spacer()
                if let onShowAll {
                    Button(L("All sessions")) {
                        if usesProjects { nav.showReplayProjects() }
                        onShowAll()
                    }
                    .buttonStyle(.link)
                    .accessibilityIdentifier("agents.all-sessions")
                } else {
                    if replay.state != .disabled {
                        Text(replay.state.displayTitle).font(.caption).foregroundStyle(.secondary)
                    }
                    if let onShowSettings {
                        PageSettingsButton(title: L("Session settings"), identifier: "replay.open-settings", action: onShowSettings)
                            .buttonStyle(.borderless)
                    }
                }
            }
            if !isPreview {
                if replay.layout.usesExportFile {
                    Text(L("Choose an exported %@ JSON file to replay its saved messages.", replay.layout.displayName))
                        .font(.caption).foregroundStyle(.secondary)
                } else if replay.layout == .aider {
                    Text(L("Aider project history appears as transcript blocks in file order."))
                        .font(.caption).foregroundStyle(.secondary)
                } else if replay.layout == .pi {
                    Text(L("Pi Replay reads v3 session files in append order, including entries from different branches."))
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text(L("Sessions come from approved %@ folders and are independent of traffic filters.", replay.layout.displayName))
                        .font(.caption).foregroundStyle(.secondary)
                }
                if !replay.coverage.issues.isEmpty {
                    Text(replay.coverage.displaySummary).font(.caption).foregroundStyle(.secondary)
                }
                if let error = replay.folderError {
                    Text(error).font(.caption).foregroundStyle(FL.critical)
                }
                if let onRequestAccess, replay.defaultAccess != .approved, !replay.isAddingFolder {
                    let needsFolder = replay.defaultAccess == .needsFolder
                    Button(needsFolder ? L("Choose %@ Folder…", replay.layout.displayName) : L("Allow session access"),
                           action: onRequestAccess)
                        .accessibilityIdentifier(needsFolder ? "replay.choose-root" : "replay.allow-access")
                } else if !replay.layout.hasDefaultFolder, replay.sources.isEmpty, !replay.isAddingFolder {
                    Button(ReplayFolderPicker.addSourceTitle(using: replay)) { ReplayFolderPicker.chooseCustom(using: replay) }
                        .accessibilityIdentifier("replay.choose-root")
                }
            }
            if let selectedProject {
                HStack {
                    Button { nav.showReplayProjects() } label: {
                        Label(L("All projects"), systemImage: "chevron.backward")
                    }
                    .buttonStyle(.link)
                    if let project {
                        Text(verbatim: project.project.folderName)
                            .font(.callout.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                            .accessibilityAddTraits(.isHeader)
                    }
                }
                .id(selectedProject)
            }
            if showsProjects ? projects.isEmpty : sessions.isEmpty {
                if replay.state == .indexing || !isPreview && replay.isAddingFolder {
                    ProgressView(L("Indexing sessions…")).controlSize(.small)
                } else if isPreview {
                    Text(L("Open Sessions to see recorded %@ sessions.", replay.layout.displayName))
                        .font(.callout).foregroundStyle(.secondary)
                } else if replay.sources.isEmpty && replay.defaultAccess != .approved {
                    Text(replay.layout.usesExportFile ? L("No session exports are connected.")
                         : L("No %@ folders are connected. Manage folder access in Session settings.", replay.layout.displayName))
                        .font(.callout).foregroundStyle(.secondary)
                } else {
                    Text(L("No replayable events in the index."))
                        .font(.callout).foregroundStyle(.secondary)
                }
            } else if showsProjects {
                let shown = projects.prefix(visibleCount)
                LazyVStack(spacing: 0) {
                    ForEach(shown) { project in
                        projectRow(project)
                        if project.id != shown.last?.id { Divider().padding(.leading, 34) }
                    }
                }
                if visibleCount < projects.count {
                    Button(L("Show more projects")) { visibleCount += 8 }.buttonStyle(.link)
                }
            } else {
                let shown = sessions.prefix(isPreview ? 5 : visibleCount)
                LazyVStack(spacing: 0) {
                    ForEach(shown, id: \.route) { session in
                        sessionRow(session)
                        if session.route != shown.last?.route { Divider().padding(.leading, 34) }
                    }
                }
                if !isPreview && visibleCount < sessions.count {
                    Button(L("Show more sessions")) { visibleCount += 8 }.buttonStyle(.link)
                }
            }
        }
        .onChange(of: selectedProject) { visibleCount = 8 }
    }

    private func projectRow(_ group: ReplayProjectSessions) -> some View {
        Button { nav.openReplayProject(group.id) } label: {
            HStack(spacing: Spacing.m) {
                Image(systemName: "folder").foregroundStyle(FL.accent)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: group.project.folderName)
                        .font(.callout.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                        .help(group.project.folderName)
                    if let source = group.sessions.first?.sourceName {
                        Text(verbatim: source).font(.caption).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle)
                    }
                }
                Spacer()
                Text(group.sessions.count == 1 ? L("1 session") : L("%lld sessions", group.sessions.count))
                    .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            }
            .padding(.horizontal, Spacing.s)
            .padding(.vertical, isPreview ? Spacing.s : Spacing.m)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("replay.project.\(group.id.sourceID.uuidString).\(group.id.folderID)")
    }

    private func sessionRow(_ session: ReplaySessionSummary) -> some View {
        Button { select(session.route) } label: {
            HStack(spacing: Spacing.m) {
                Image(systemName: "play.rectangle").foregroundStyle(FL.accent)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: Spacing.s) {
                        Text(session.replayTitle(for: replay.layout)).font(.callout.weight(.semibold))
                            .lineLimit(isPreview ? 1 : 2)
                        if session.isLive { ReplayLiveBadge() }
                    }
                    if isPreview {
                        HStack(spacing: Spacing.s) {
                            Label(session.project?.folderName ?? session.sourceName, systemImage: "folder")
                                .lineLimit(1).truncationMode(.middle)
                            if session.metadata?.title != nil {
                                Text(session.replayDateTitle(for: replay.layout)).lineLimit(1)
                            }
                        }
                        .font(.caption).foregroundStyle(.secondary)
                    } else {
                        if session.metadata?.title != nil {
                            Text(session.replayDateTitle(for: replay.layout)).font(.caption).foregroundStyle(.secondary)
                        }
                        Label(session.sourceName, systemImage: "folder")
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    }
                    if !isPreview && !session.coverage.issues.isEmpty {
                        Text(session.coverage.displaySummary)
                            .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
                Spacer()
                Text(L("%lld events", session.eventCount)).font(.caption).monospacedDigit().foregroundStyle(.secondary)
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            }
            .padding(.horizontal, Spacing.s)
            .padding(.vertical, isPreview ? Spacing.s : Spacing.m)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("replay.open.\(session.route.sourceID.uuidString).\(session.id.uuidString)")
    }
}

struct SessionReplayView: View {
    @EnvironmentObject private var replay: ReplayService
    @EnvironmentObject private var nav: AppNavigation
    let route: ReplaySessionRoute
    let trafficIdentities: [String]

    private static let pageSize = ReplayTimelinePaging.pageSize
    private static let maximumCachedPages = 8
    @State private var pages: [Int: [ReplayEvent]] = [:]
    @State private var pairRequestLoaded: PairRequest?
    @State private var indexedPairs: [String: ReplayIndexedCallPair] = [:]
    @State private var failedPages: Set<Int> = []
    @State private var viewportPage = 0
    @State private var selectedIndex = 0
    @State private var playing = false
    @State private var followingLive = false
    @State private var retryID = UUID()
    @State private var displayedRevision: UUID?
    @State private var displayedWindowStart = 0
    @State private var missingReturnStep = false
    @State private var graphStackHeight: CGFloat = 0
    @State private var stepQuery = ""
    @State private var stepKind: ReplayStepFilter.Kind?
    @State private var filterIndex: FilterIndex?
    @State private var filteredPage: FilteredPage?
    @State private var filterPageSelection: FilterPageSelection?
    @State private var filterReadFailure: FilterRequest?
    @FocusState private var stepSearchFocused: Bool

    private var stepFilter: ReplayStepFilter { .init(query: stepQuery, kind: stepKind, stepLabel: L("Step %lld", 0)) }

    private struct SnapshotKey: Equatable {
        let revision: UUID
        let eventWindowStart: Int
        let eventCount: Int
        let pending: Bool
        let retry: UUID
    }

    private struct PairRequest: Equatable {
        let snapshot: SnapshotKey
        let callIDs: [String]
    }

    private var session: ReplaySessionSummary? {
        // The injected service belongs to the open agent detail. Match the source and session together
        // in this index, even when another agent has a session with the same ID.
        replay.sessions.first { $0.route == route }
    }

    var body: some View {
        Group {
            if let session {
                if session.isPendingUpdate || displayedRevision != session.sourceRevision
                    || displayedWindowStart != session.eventWindowStart || nav.replayReturnStepID != nil {
                    ProgressView(L("Loading recorded events…"))
                } else if session.eventCount == 0 {
                    ContentUnavailableView(L("No recorded events"), systemImage: "clock.arrow.circlepath")
                } else {
                    timeline(session)
                }
            } else {
                ContentUnavailableView {
                    Label(L("Session unavailable"), systemImage: "clock.badge.xmark")
                } description: {
                    Text(L("This session is no longer in the local replay index."))
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(Spacing.l)
        .task(id: session.map {
            SnapshotKey(revision: $0.sourceRevision, eventWindowStart: $0.eventWindowStart,
                        eventCount: $0.eventCount, pending: $0.isPendingUpdate, retry: retryID)
        }) {
            guard let session, !session.isPendingUpdate else { return }
            if displayedRevision != session.sourceRevision || displayedWindowStart != session.eventWindowStart {
                let sameRevision = displayedRevision == session.sourceRevision
                let dropped = max(0, session.eventWindowStart - displayedWindowStart)
                selectedIndex = ReplayTimelinePaging.selectionAfterUpdate(selectedIndex, eventCount: session.eventCount,
                                                                          dropped: dropped, sameRevision: sameRevision,
                                                                          followingLive: followingLive && session.isLive)
                viewportPage = selectedIndex / Self.pageSize
                if !sameRevision {
                    playing = false
                    followingLive = false
                    missingReturnStep = false
                }
                pages = [:]
                displayedRevision = session.sourceRevision
                displayedWindowStart = session.eventWindowStart
            }
            failedPages = []
            if let returnID = nav.replayReturnStepID {
                let offset = await replay.eventOffset(for: route, revision: session.sourceRevision, eventID: returnID,
                                                      expectedWindowStart: session.eventWindowStart)
                guard !Task.isCancelled, self.session?.sourceRevision == session.sourceRevision,
                      self.session?.eventWindowStart == session.eventWindowStart,
                      nav.replayReturnStepID == returnID else { return }
                selectedIndex = offset ?? 0
                viewportPage = selectedIndex / Self.pageSize
                missingReturnStep = offset == nil
                nav.replayReturnStepID = nil
            } else {
                selectedIndex = ReplayTimelinePaging.selectionAfterUpdate(selectedIndex, eventCount: session.eventCount,
                                                                          dropped: 0, sameRevision: true,
                                                                          followingLive: followingLive && session.isLive)
            }
        }
        .task(id: pageRequest) {
            guard let session, let request = pageRequest else { return }
            for page in request.pages {
                guard !Task.isCancelled else { return }
                await loadPage(page, snapshot: session)
            }
        }
        .task(id: filterRequest) {
            guard let request = filterRequest else { return }
            await loadFilteredPage(request)
        }
        .onChange(of: stepFilter) { _, filter in
            filterPageSelection = nil
            if !filter.isActive {
                filterIndex = nil
                filteredPage = nil
            }
        }
        .task(id: playing) {
            guard playing else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard let session, selectedIndex < session.eventCount - 1 else { playing = false; return }
                if cachedEvent(at: selectedIndex + 1) != nil { selectedIndex += 1 }
            }
        }
        .onChange(of: session?.isLive) { _, live in
            if live != true { followingLive = false }
        }
        .onDisappear { playing = false; followingLive = false }
    }

    private func timeline(_ session: ReplaySessionSummary) -> some View {
        let position = min(selectedIndex, session.eventCount - 1)
        let (start, events) = playbackWindow(at: position)
        let local = position - start
        let event = events.indices.contains(local) ? events[local] : nil
        let request = pairRequest(for: session, events: events)
        let verified = request != nil && request == pairRequestLoaded ? indexedPairs : [:]
        let pairs = verified.values.compactMap { pair -> ReplayCallPair? in
            let call = pair.callPosition - start
            let result = pair.resultPosition - start
            guard events.indices.contains(call), events[call].id == pair.call.id,
                  events.indices.contains(result), events[result].id == pair.result.id else { return nil }
            return .init(call: call, result: result)
        }.sorted { $0.call < $1.call }
        let counterpart = event.flatMap { selected -> (event: ReplayEvent, position: Int)? in
            guard let id = selected.callID, let pair = verified[id] else { return nil }
            if pair.call.id == selected.id { return (pair.result, pair.resultPosition) }
            if pair.result.id == selected.id { return (pair.call, pair.callPosition) }
            return nil
        }
        return VStack(alignment: .leading, spacing: Spacing.m) {
            sessionHeader(session)
            if missingReturnStep {
                Text(L("The previously selected step is unavailable. Showing the first replayable event."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if session.coverage.issues.contains(.liveOnly) {
                Text(L("This source includes new activity only. Include saved sessions in Session settings to replay earlier records."))
                    .font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("replay.consent-boundary")
            }
            if session.eventWindowStart > 0 {
                Label(L("Showing the latest %lld events. Earlier events remain in the source file.", session.eventCount),
                      systemImage: "clock.arrow.circlepath")
                    .font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("replay.retained-window")
            }
            playbackControls(session, position: position)

            GeometryReader { geometry in
                // Use each graph's intrinsic height. At shorter window sizes the page scrolls
                // instead of shrinking a graph or the timeline into a sliver.
                let compact = geometry.size.width < 780 || geometry.size.height < 560
                ScrollView {
                    VStack(alignment: .leading, spacing: Spacing.m) {
                        graphStack(session, events: events, start: start, position: local,
                                   pairs: pairs, compact: compact, viewportWidth: geometry.size.width)
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { graphStackHeight = $0 }
                        timelineSplit(session, event: event, events: events, start: start, position: position,
                                      counterpart: counterpart)
                            .frame(height: max(260, geometry.size.height - graphStackHeight - Spacing.m))
                    }
                }
            }
        }
        .task(id: request) {
            pairRequestLoaded = nil
            indexedPairs = [:]
            guard let request else { return }
            let pairs = await replay.callPairs(for: route, revision: request.snapshot.revision,
                                               expectedEventCount: request.snapshot.eventCount,
                                               expectedWindowStart: request.snapshot.eventWindowStart,
                                               callIDs: request.callIDs)
            guard !Task.isCancelled else { return }
            indexedPairs = pairs
            pairRequestLoaded = request
        }
    }

    private func pairRequest(for session: ReplaySessionSummary, events: [ReplayEvent]) -> PairRequest? {
        // Pi's append order can interleave sibling branches. Without branch-scoped call IDs,
        // neither the diagrams nor the detail pane should infer a call/result pair.
        guard replay.layout != .pi, session.canPairCalls, !session.isPendingUpdate,
              session.eventWindowStart == 0 else { return nil }
        let ids = Set(events.compactMap(\.callID)).sorted()
        guard !ids.isEmpty else { return nil }
        return PairRequest(snapshot: .init(revision: session.sourceRevision, eventWindowStart: session.eventWindowStart,
                                           eventCount: session.eventCount, pending: false, retry: retryID), callIDs: ids)
    }

    @ViewBuilder private func graphStack(_ session: ReplaySessionSummary, events: [ReplayEvent], start: Int,
                                        position: Int, pairs: [ReplayCallPair], compact: Bool, viewportWidth: CGFloat) -> some View {
        if events.indices.contains(position) {
            let originalStart = session.eventWindowStart + start
            let totalCount = session.eventWindowStart + session.eventCount
            VStack(alignment: .leading, spacing: Spacing.m) {
                ReplayRelationshipsView(graph: ReplayRelationshipGraph(events: events, pairs: pairs),
                                        agentName: replay.layout.displayName, position: position, loadedCount: events.count,
                                        totalCount: totalCount, start: originalStart,
                                        branchTransition: events[position].stepMetadata?.piBranchTransition,
                                        stepTitle: events[position].replayTitle,
                                        select: { selectStep(start + $0) }, compact: compact, viewportWidth: viewportWidth)
                ReplayStepGraph(events: events, position: position, totalCount: totalCount, start: originalStart,
                                callPairs: pairs, select: { selectStep(start + $0) }, compact: compact)
            }
        }
    }

    private func timelineSplit(_ session: ReplaySessionSummary, event: ReplayEvent?, events: [ReplayEvent],
                               start: Int, position: Int,
                               counterpart: (event: ReplayEvent, position: Int)?) -> some View {
        HSplitView {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: Spacing.s) {
                    stepSearchField
                    stepKindMenu
                }
                .padding(.horizontal, Spacing.m).padding(.top, Spacing.s)
                HStack {
                    if let request = filterRequest {
                        if filterReadFailure == request {
                            Text(L("Search incomplete"))
                        } else if filteredPage?.request != request {
                            ProgressView().controlSize(.small).accessibilityLabel(L("Searching steps"))
                        } else if let count = filteredPage?.matchCount {
                            Text(count == 1 ? L("1 match") : L("%lld matches", count))
                        } else {
                            Text(L("Event"))
                        }
                    } else {
                        Text(L("Event"))
                    }
                    Spacer()
                    Text(L("Recorded at"))
                }
                .font(.caption.weight(.medium)).foregroundStyle(FL.muted)
                .padding(.horizontal, Spacing.m).padding(.vertical, Spacing.s)
                Divider()
                if let request = filterRequest {
                    filteredEventList(request)
                } else {
                    eventList(session)
                }
            }
            .frame(minWidth: 290, maxWidth: .infinity, maxHeight: .infinity)
            Group {
                if let event {
                    ScrollView {
                        eventDetail(event, events: events, start: start, position: position, counterpart: counterpart)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(Spacing.m)
                    }
                    .id(event.id)
                } else if failedPages.contains(selectedIndex / Self.pageSize) {
                    Button(L("Retry loading events")) { retryID = UUID() }
                } else {
                    ProgressView(L("Loading recorded events…")).controlSize(.small)
                }
            }
            .frame(minWidth: 250, idealWidth: 330, maxWidth: 440, maxHeight: .infinity)
        }
        .background(FL.surface, in: RoundedRectangle(cornerRadius: Radius.card))
        .overlay { RoundedRectangle(cornerRadius: Radius.card).strokeBorder(FL.line).allowsHitTesting(false) }
    }

    private func playbackControls(_ session: ReplaySessionSummary, position: Int) -> some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            HStack(spacing: Spacing.m) {
                playbackButton(L("Previous event"), icon: "backward.end.fill", id: "replay.previous") { step(-1) }
                    .disabled(position == 0)
                playbackButton(playing ? L("Pause") : L("Play"), icon: playing ? "pause.fill" : "play.fill", id: "replay.play") {
                    followingLive = false
                    if !playing && position == session.eventCount - 1 { selectedIndex = 0 }
                    playing.toggle()
                }.disabled(session.eventCount < 2)
                playbackButton(L("Next event"), icon: "forward.end.fill", id: "replay.next") { step(1) }
                    .disabled(position == session.eventCount - 1)
                if session.eventCount > 1 {
                    // A step parameter gives the macOS slider a tick for each event.
                    // Round the continuous position here to keep selection on whole events.
                    Slider(value: Binding(get: { Double(position) }, set: { value in
                        selectStep(Int(value.rounded()))
                    }), in: 0...Double(session.eventCount - 1)) { Text(L("Event position")) }
                        .labelsHidden()
                        .accessibilityIdentifier("replay.scrubber")
                } else {
                    Spacer()
                }
                Text(L("Event %lld of %lld", session.eventWindowStart + position + 1,
                       session.eventWindowStart + session.eventCount)).monospacedDigit().font(.caption)
                    .accessibilityIdentifier("replay.position")
                if session.isLive {
                    Toggle(isOn: Binding(get: { followingLive }, set: { follow in
                        followingLive = follow
                        if follow {
                            playing = false
                            selectedIndex = session.eventCount - 1
                        }
                    })) {
                        Label(L("Follow live"), systemImage: "arrow.right.to.line")
                    }
                    .toggleStyle(.button)
                    .controlSize(.small)
                    .accessibilityIdentifier("replay.follow-live")
                }
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: Spacing.m) {
                    replayStart(session).fixedSize(horizontal: true, vertical: false)
                    Spacer(minLength: Spacing.m)
                    replayEnd(session).fixedSize(horizontal: true, vertical: false)
                }
                VStack(alignment: .leading, spacing: 4) {
                    replayStart(session)
                    replayEnd(session)
                }
            }
            .font(.caption)
            .foregroundStyle(FL.muted)
            .monospacedDigit()
        }
        .padding(Spacing.m)
        .background(FL.surfaceDeep, in: RoundedRectangle(cornerRadius: Radius.panel))
    }

    private func replayStart(_ session: ReplaySessionSummary) -> some View {
        let timestamp = session.firstObservedAt?.formatted(date: .abbreviated, time: .standard) ?? L("Time unavailable")
        return Text(L("Start: %@", timestamp)).accessibilityIdentifier("replay.session-first-date")
    }

    private func replayEnd(_ session: ReplaySessionSummary) -> some View {
        let timestamp = session.lastObservedAt?.formatted(date: .abbreviated, time: .standard) ?? L("Time unavailable")
        return Text(session.isLive ? L("Latest recorded: %@", timestamp) : L("End: %@", timestamp))
            .accessibilityIdentifier("replay.session-latest-date")
    }

    private func sessionHeader(_ session: ReplaySessionSummary) -> some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            HStack(alignment: .firstTextBaseline) {
                Text(session.replayTitle(for: replay.layout)).font(.title2.weight(.semibold)).lineLimit(2)
                    .accessibilityIdentifier("replay.session-title")
                if session.isLive { ReplayLiveBadge() }
                Spacer()
                Label(L("Read-only"), systemImage: "eye")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: Spacing.m) { sessionFacts(session) }.fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading, spacing: 4) { sessionFacts(session) }
            }
            .font(.caption)
            .foregroundStyle(FL.muted)
            if replay.layout == .pi {
                Text(L("Replay follows file order across recorded branches. Pi keeps its current branch selection in memory. This timeline shows supported messages, tool records, and branch summaries."))
                    .font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("replay.pi-branch-disclosure")
            } else {
                Text(L("Transcript playback. Nearby traffic links open retained Flowlight records."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if !session.coverage.issues.isEmpty {
                Label(session.coverage.displaySummary, systemImage: "info.circle")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private func sessionFacts(_ session: ReplaySessionSummary) -> some View {
        Label(L("%lld events", session.eventCount), systemImage: "list.bullet")
        Label(session.sourceName, systemImage: "folder").lineLimit(1).truncationMode(.middle)
        if let origin = session.metadata?.origin { Label(sessionOrigin(origin), systemImage: "macwindow") }
        if let version = session.metadata?.clientVersion {
            Label(L("Client %@", version), systemImage: "number")
        }
        if let provider = session.metadata?.modelProvider {
            Label(L("Provider: %@", provider == "openai" ? "OpenAI" : provider), systemImage: "cpu")
        }
    }

    private func sessionOrigin(_ origin: String) -> String {
        switch origin {
        case "codex_cli_rs": L("Codex CLI")
        case "codex_exec": L("Codex CLI (non-interactive)")
        case "codex_vscode": L("Codex editor extension")
        case "Codex Desktop": L("Codex Desktop")
        default: origin
        }
    }

    private var stepSearchField: some View {
        HStack(spacing: Spacing.s) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
            TextField(L("Search steps"), text: $stepQuery)
                .textFieldStyle(.plain)
                .focused($stepSearchFocused)
                .accessibilityIdentifier("replay.search")
                .onSubmit {
                    if let page = filteredPage, page.request == filterRequest, let first = page.rows.first {
                        stepSearchFocused = false
                        selectStep(first.offset)
                    }
                }
                .onExitCommand {
                    if !stepQuery.isEmpty { stepQuery = "" }
                    else { stepSearchFocused = false }
                }
            if !stepQuery.isEmpty {
                Button {
                    stepQuery = ""
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L("Clear step search"))
                .accessibilityIdentifier("replay.search.clear")
            }
        }
        .padding(.horizontal, Spacing.s).padding(.vertical, 5)
        .background(FL.surfaceDeep, in: RoundedRectangle(cornerRadius: Radius.chip))
    }

    private var stepKindTitle: String {
        switch stepKind {
        case .none: L("All event kinds")
        case .toolUsage: L("Tool usage")
        case .event(let kind): kind.displayTitle
        }
    }

    private var stepKindMenu: some View {
        Picker(selection: $stepKind) {
            Label(L("All event kinds"), systemImage: "line.3.horizontal.decrease.circle")
                .tag(nil as ReplayStepFilter.Kind?)
            Label(L("Tool usage"), systemImage: ReplayEventKind.toolCall.icon)
                .tag(ReplayStepFilter.Kind.toolUsage as ReplayStepFilter.Kind?)
            ForEach(ReplayEventKind.allCases, id: \.self) { kind in
                Label(kind.displayTitle, systemImage: kind.icon)
                    .tag(ReplayStepFilter.Kind.event(kind) as ReplayStepFilter.Kind?)
            }
        } label: {
            Text(L("Event kind"))
        }
        .pickerStyle(.menu)
        .labelsHidden()
        .fixedSize(horizontal: true, vertical: false)
        .controlSize(.small)
        .accessibilityLabel(L("Event kind"))
        .accessibilityValue(stepKindTitle)
        .accessibilityIdentifier("replay.event-kind")
    }

    private static let filterReadSize = ReplayStepSearch.batchSize
    private static let filterResultSize = 32

    private struct FilterKey: Hashable {
        let filter: ReplayStepFilter
        let revision: UUID
        let windowStart: Int
    }

    private struct FilterPageSelection: Hashable {
        let key: FilterKey
        let number: Int
    }

    private struct FilterRequest: Equatable {
        let selection: FilterPageSelection
        let eventCount: Int
        let retry: UUID
    }

    /// Retain offsets only, never a transcript's worth of events. An append can
    /// extend the index in place; a revision or retention shift needs a new index.
    @MainActor private final class FilterIndex {
        let key: FilterKey
        var nextOffset = 0
        var offsetsByRank: [Int: [Int]] = [:]

        init(key: FilterKey) { self.key = key }

        var count: Int { offsetsByRank.values.reduce(0) { $0 + $1.count } }

        func offsets(in range: Range<Int>) -> [Int] {
            var skipped = 0
            var result: [Int] = []
            for rank in offsetsByRank.keys.sorted(by: >) {
                guard let offsets = offsetsByRank[rank] else { continue }
                let lower = max(0, range.lowerBound - skipped)
                let upper = min(offsets.count, range.upperBound - skipped)
                if lower < upper { result.append(contentsOf: offsets[lower..<upper]) }
                skipped += offsets.count
                if skipped >= range.upperBound { break }
            }
            return result
        }
    }

    private struct FilteredRow: Identifiable {
        let offset: Int
        let event: ReplayEvent
        var id: Int { offset }
    }

    private struct FilteredPage {
        let request: FilterRequest
        let rows: [FilteredRow]
        let matchCount: Int?
        let hasNext: Bool
    }

    private var filterRequest: FilterRequest? {
        let filter = stepFilter
        guard filter.isActive, let session, !session.isPendingUpdate, session.eventCount > 0,
              session.sourceRevision == displayedRevision, session.eventWindowStart == displayedWindowStart,
              nav.replayReturnStepID == nil else { return nil }
        let key = FilterKey(filter: filter, revision: session.sourceRevision, windowStart: session.eventWindowStart)
        let selection = filterPageSelection.flatMap { $0.key == key ? $0 : nil } ?? .init(key: key, number: 0)
        return .init(selection: selection, eventCount: session.eventCount, retry: retryID)
    }

    private func filteredEventList(_ request: FilterRequest) -> some View {
        let selection = request.selection
        let page = filteredPage.flatMap { $0.request.selection == selection ? $0 : nil }
        return VStack(spacing: 0) {
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        if let page {
                            if page.request == request && page.rows.isEmpty {
                                Text(L("No matching steps"))
                                    .font(.callout).foregroundStyle(.secondary).padding(Spacing.m)
                            }
                            ForEach(page.rows) { row in
                                eventRow(row.event, index: row.offset, isResult: true)
                            }
                        }
                        if filterReadFailure == request {
                            Button(L("Retry loading events")) { retryID = UUID() }
                                .buttonStyle(.link).padding(Spacing.m)
                        }
                    }
                    .padding(.trailing, Spacing.s)
                }
                .task(id: selectedIndex) { [index = selectedIndex] in
                    await Task.yield()
                    guard !Task.isCancelled, page?.rows.contains(where: { $0.offset == index }) == true else { return }
                    reader.scrollTo(index, anchor: .center)
                }
            }
            .id(selection)
            if selection.number > 0 || page?.hasNext == true {
                Divider()
                HStack {
                    Button {
                        filterPageSelection = .init(key: selection.key, number: selection.number - 1)
                    } label: {
                        Label(L("Previous page"), systemImage: "chevron.left").labelStyle(.iconOnly)
                    }
                    .disabled(selection.number == 0)
                    .help(L("Previous page"))
                    .accessibilityIdentifier("replay.filter.previous")
                    Spacer()
                    Text(L("Page %lld", selection.number + 1)).monospacedDigit().foregroundStyle(FL.muted)
                    Spacer()
                    Button {
                        filterPageSelection = .init(key: selection.key, number: selection.number + 1)
                    } label: {
                        Label(L("Next page"), systemImage: "chevron.right").labelStyle(.iconOnly)
                    }
                    .disabled(page?.request != request || page?.hasNext != true)
                    .help(L("Next page"))
                    .accessibilityIdentifier("replay.filter.next")
                }
                .font(.caption).controlSize(.small)
                .padding(.horizontal, Spacing.m).padding(.vertical, Spacing.s)
            }
        }
    }

    @MainActor private func loadFilteredPage(_ request: FilterRequest) async {
        let key = request.selection.key
        guard isCurrentFilterRequest(request) else { return }
        filterReadFailure = nil
        let index: FilterIndex
        if let existing = filterIndex, existing.key == key {
            index = existing
        } else {
            if !key.filter.query.isEmpty {
                do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
            }
            guard isCurrentFilterRequest(request) else { return }
            index = FilterIndex(key: key)
            filterIndex = index
        }

        let readRange = key.filter.readRange(windowStart: key.windowStart, eventCount: request.eventCount)
        let first = request.selection.number * Self.filterResultSize
        let resultRange = first..<(first + Self.filterResultSize)
        var reusable: [Int: ReplayEvent] = [:]
        if let previous = filteredPage, previous.request.selection.key == key {
            reusable = Dictionary(uniqueKeysWithValues: previous.rows.map { ($0.offset, $0.event) })
        }
        // Kind-only pages read until the requested page and one lookahead match
        // are known. Fuzzy search scans to the end to retain global rank order.
        while index.nextOffset < readRange.upperBound,
              key.filter.requiresRanking || index.count <= resultRange.upperBound {
            let offset = max(index.nextOffset, readRange.lowerBound)
            let count = min(Self.filterReadSize, readRange.upperBound - offset)
            let events = await filteredEvents(key, offset: offset, count: count)
            guard isCurrentFilterRequest(request) else { return }
            guard events.count == count else { filterReadFailure = request; return }
            let alreadyMatched = index.count
            let matches: [(offset: Int, rank: Int)]
            if key.filter.requiresRanking {
                let eligible = events.indices.filter { key.filter.includes(events[$0].kind) }
                let entries = eligible.map { (id: events[$0].id, metadata: makeSearchEntry(events[$0])) }
                if entries.isEmpty {
                    matches = []
                } else {
                    let ranked = await replay.searchMatches(for: route, revision: key.revision,
                                                            expectedWindowStart: key.windowStart,
                                                            query: key.filter.query, entries: entries)
                    guard isCurrentFilterRequest(request) else { return }
                    guard let ranked else { filterReadFailure = request; return }
                    matches = ranked.map { (offset + eligible[$0.position], $0.rank) }
                }
            } else {
                matches = key.filter.matches(in: events, at: offset, entry: makeSearchEntry)
            }
            for (ordinal, match) in matches.enumerated() {
                index.offsetsByRank[match.rank, default: []].append(match.offset)
                if !key.filter.requiresRanking && resultRange.contains(alreadyMatched + ordinal) {
                    reusable[match.offset] = events[match.offset - offset]
                }
            }
            index.nextOffset = offset + count
        }

        let offsets = index.offsets(in: resultRange)
        for offset in offsets where reusable[offset] == nil { reusable[offset] = cachedEvent(at: offset) }
        let missing = offsets.filter { reusable[$0] == nil }
        let batches = Dictionary(grouping: missing) { $0 / Self.filterReadSize }
        for wanted in batches.values {
            guard let offset = wanted.min(), let last = wanted.max() else { continue }
            let count = last - offset + 1
            let events = await filteredEvents(key, offset: offset, count: count)
            guard isCurrentFilterRequest(request) else { return }
            guard events.count == count else { filterReadFailure = request; return }
            for position in wanted { reusable[position] = events[position - offset] }
        }
        guard isCurrentFilterRequest(request) else { return }
        let rows = offsets.compactMap { offset in reusable[offset].map { FilteredRow(offset: offset, event: $0) } }
        filteredPage = .init(request: request, rows: rows,
                             matchCount: index.nextOffset >= readRange.upperBound ? index.count : nil,
                             hasNext: index.count > resultRange.upperBound)
    }

    private func isCurrentFilterRequest(_ request: FilterRequest) -> Bool {
        !Task.isCancelled && filterRequest == request
    }

    private func filteredEvents(_ key: FilterKey, offset: Int, count: Int) async -> [ReplayEvent] {
        await replay.events(for: route, offset: offset, limit: count,
                            expectedSourceRevision: key.revision, expectedWindowStart: key.windowStart)
    }

    private func makeSearchEntry(_ event: ReplayEvent) -> ReplayStepSearch.Entry {
        var fields = [event.kind.displayTitle, event.kind.rawValue]
        if let transition = event.stepMetadata?.piBranchTransition { fields.append(transition.displayTitle) }
        if let family = event.toolFamily { fields.append(family.displayTitle) }
        if let outcome = event.outcome { fields.append(outcome.displayTitle) }
        if let metadata = event.stepMetadata {
            if let tool = metadata.builtInTool { fields.append(tool.rawValue) }
            fields += metadata.entities?.map(\.label) ?? []
            fields += metadata.findings.map(\.displayTitle)
        }
        return ReplayStepSearch.Entry(fields)
    }

    private func eventList(_ session: ReplaySessionSummary) -> some View {
        ScrollViewReader { reader in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(0..<session.eventCount, id: \.self) { index in
                        timelineRow(index)
                    }
                }
                .scrollTargetLayout()
                .padding(.trailing, Spacing.s)
            }
            .onScrollTargetVisibilityChange(idType: Int.self, threshold: 0.1) { indices in
                if let first = indices.min() { viewportPage = first / Self.pageSize }
            }
            .task(id: selectedIndex) { [index = selectedIndex] in
                await Task.yield()
                guard !Task.isCancelled else { return }
                reader.scrollTo(index, anchor: index == 0 ? .top : .center)
            }
        }
    }

    private func timelineRow(_ index: Int) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if let event = cachedEvent(at: index) {
                if let date = event.timestamp, startsDay(date, at: index) {
                    Text(date.formatted(date: .complete, time: .omitted))
                        .font(.caption.weight(.semibold)).foregroundStyle(FL.muted)
                        .padding(.horizontal, Spacing.m).padding(.top, Spacing.s)
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("replay.timeline-date.\(displayedWindowStart + index + 1)")
                }
                eventRow(event, index: index)
            } else if failedPages.contains(index / Self.pageSize) {
                Button(L("Retry loading events")) { retryID = UUID() }
                    .buttonStyle(.link).padding(.horizontal, Spacing.m)
            } else {
                Text(L("Step %lld", displayedWindowStart + index + 1)).font(.callout).foregroundStyle(.secondary)
                    .padding(.horizontal, Spacing.m).accessibilityHidden(true)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
    }

    private func startsDay(_ date: Date, at index: Int) -> Bool {
        if index == 0 { return true }
        let first = max(0, index - Self.pageSize)
        for previous in (first..<index).reversed() {
            guard let event = cachedEvent(at: previous) else { return false }
            if let prior = event.timestamp { return !Calendar.autoupdatingCurrent.isDate(prior, inSameDayAs: date) }
        }
        return index < Self.pageSize
    }

    private func eventRow(_ event: ReplayEvent, index: Int, isResult: Bool = false) -> some View {
        Button {
            if isResult { stepSearchFocused = false }
            selectStep(index)
        } label: {
            HStack(spacing: Spacing.s) {
                Image(systemName: event.kind.icon).frame(width: 18).foregroundStyle(FL.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text(event.replayTitle).font(.callout.weight(.medium))
                    if let transition = event.stepMetadata?.piBranchTransition, transition != .summary {
                        Text(transition.displayTitle).font(.caption).foregroundStyle(.secondary)
                    }
                    if isResult {
                        let step = displayedWindowStart + index + 1
                        let entity = event.stepMetadata?.entities?.first?.label ?? event.stepMetadata?.builtInTool?.rawValue
                        Text(entity.map { L("Step %lld · %@", step, $0) } ?? L("Step %lld", step))
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                if event.stepMetadata?.findings.isEmpty == false {
                    Image(systemName: "exclamationmark.shield.fill")
                        .foregroundStyle(FL.warning)
                        .accessibilityLabel(L("Potential security findings"))
                }
                Spacer(minLength: 0)
                Text(event.timelineTimestampLabel)
                    .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                    .multilineTextAlignment(.trailing)
                    .layoutPriority(1)
            }
            .padding(.horizontal, Spacing.m).padding(.vertical, Spacing.s)
            .background(selectedIndex == index ? FL.accent.opacity(0.14) : .clear,
                        in: RoundedRectangle(cornerRadius: Radius.chip))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selectedIndex == index ? .isSelected : [])
        .accessibilityIdentifier("replay.\(isResult ? "search.result" : "timeline.step").\(displayedWindowStart + index + 1)")
    }

    private func eventDetail(_ event: ReplayEvent, events: [ReplayEvent], start: Int, position: Int,
                             counterpart: (event: ReplayEvent, position: Int)?) -> some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            VStack(alignment: .leading, spacing: 4) {
                Text(L("Step %lld", displayedWindowStart + position + 1)).font(.caption).foregroundStyle(.secondary)
                Label(event.replayTitle, systemImage: event.kind.icon)
                    .font(.headline).accessibilityAddTraits(.isHeader)
                if let transition = event.stepMetadata?.piBranchTransition, transition != .summary {
                    Text(transition.displayTitle).font(.caption).foregroundStyle(.secondary)
                }
                Text(event.fullTimestampLabel).font(.caption).foregroundStyle(FL.muted)
                    .monospacedDigit().accessibilityIdentifier("replay.event-timestamp")
            }
            if let metadata = event.stepMetadata, !metadata.findings.isEmpty {
                securityFindings(metadata.findings)
            }
            if let session, event.kind == .userMessage || event.kind == .assistantMessage
                || event.kind == .toolCall || event.kind == .toolResult || event.kind == .transcriptBlock {
                ReplayRecordedContent(route: route, revision: session.sourceRevision, stepID: event.id,
                                      pairedStepID: counterpart?.event.id, pairedPosition: counterpart?.position,
                                      isMessage: event.kind == .userMessage || event.kind == .assistantMessage,
                                      isToolCall: event.kind == .toolCall)
                    .id(ReplayStepSelection(route: route, revision: session.sourceRevision, stepID: event.id))
            }
            if let session, let time = event.timestamp, time.timeIntervalSince1970 >= 30 {
                let identities = replay.layout == .pi
                    ? trafficIdentities.filter { $0 == AgentCatalog.pi.canonicalID }
                    : trafficIdentities
                if !identities.isEmpty {
                    capturedActivity(event, time: time, revision: session.sourceRevision, in: events,
                                     counterpart: counterpart?.event, identities: identities)
                        .id(ReplayStepSelection(route: route, revision: session.sourceRevision, stepID: event.id))
                }
            }
            if let counterpart {
                let title = event.kind == .toolCall ? L("Result · Step %lld", counterpart.position + 1)
                    : L("Call · Step %lld", counterpart.position + 1)
                Button { selectStep(counterpart.position) } label: {
                    Label(title, systemImage: "link")
                }
                .buttonStyle(.link)
                .accessibilityIdentifier("replay.paired-step")
            }
            Divider()
            if let metadata = event.stepMetadata {
                stepMetadata(metadata)
            }
            if let family = event.toolFamily {
                LabeledContent(L("Tool type"), value: family.displayTitle)
            }
            if let outcome = event.outcome {
                LabeledContent(L("Recorded outcome"), value: outcome.displayTitle)
            }
            LabeledContent(L("Record source"), value: event.source.displayTitle)
            if displayedWindowStart == 0, start == 0, let turn = recordedTurnNumber(for: event, in: events) {
                LabeledContent(L("Recorded turn"), value: turn.formatted())
            }
            if let precision = event.timestampPrecision {
                LabeledContent(L("Timing source"), value: precision.origin == .event ? L("Event") : L("Recorder"))
                LabeledContent(L("Time precision"), value: precision.fractionalDigits == 0
                               ? L("Seconds") : L("%lld decimal places", precision.fractionalDigits))
            }
        }
        .font(.callout)
    }

    private func capturedActivity(_ event: ReplayEvent, time: Date, revision: UUID, in events: [ReplayEvent],
                                  counterpart: ReplayEvent?, identities: [String]) -> some View {
        let direct = (event.stepMetadata?.entities ?? []).filter { $0.kind == .domain }.map(\.label)
        let paired = (counterpart?.stepMetadata?.entities ?? []).filter { $0.kind == .domain }.map(\.label)
        return VStack(alignment: .leading, spacing: Spacing.s) {
            Divider()
            Text(L("Captured activity")).font(.caption.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("replay.captured-activity")
            if replay.layout != .pi, event.kind == .userMessage || event.kind == .assistantMessage
                || event.kind == .toolCall || event.kind == .toolResult || event.kind == .transcriptBlock {
                ReplayNearbyModelExchange(route: route, revision: revision, stepID: event.id,
                                          kind: event.kind, time: time, identities: identities,
                                          allowsTimeContext: direct.isEmpty && paired.isEmpty,
                                          recordedTurn: recordedTrafficInterval(for: event, in: events))
            }
            ReplayNearbyEvidence(route: route, revision: revision, stepID: event.id, time: time,
                                 labels: Set(direct.isEmpty ? paired : direct), identities: identities)
        }
    }

    private func securityFindings(_ findings: [ReplayStepFinding]) -> some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            Label(L("Potential security findings"), systemImage: "exclamationmark.shield")
                .font(.caption.weight(.semibold))
            ForEach(findings) { finding in
                VStack(alignment: .leading, spacing: 3) {
                    Text(finding.displayTitle).font(.callout.weight(.semibold))
                    Text(finding.field.displayTitle).font(.caption).foregroundStyle(FL.muted)
                }
            }
            Text(L("Source: %@ session record. Transfer status is unknown.", replay.layout.displayName))
                .font(.caption).foregroundStyle(FL.muted)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Spacing.m)
        .background(FL.warning.opacity(0.12), in: RoundedRectangle(cornerRadius: Radius.chip))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L("Potential security findings"))
    }

    @ViewBuilder private func stepMetadata(_ metadata: ReplayStepMetadata) -> some View {
        ForEach(metadata.entities ?? []) { entity in
            LabeledContent {
                Text(entity.label).textSelection(.enabled)
                    .multilineTextAlignment(.trailing)
            } label: {
                Label(entity.kind.displayTitle, systemImage: entity.kind.icon)
            }
        }
        if let tool = metadata.builtInTool,
           !(metadata.entities ?? []).contains(where: { $0.kind == .tool && $0.label == tool.rawValue }) {
            LabeledContent(L("Tool"), value: tool.rawValue)
        }
        if let phase = metadata.responsePhase {
            LabeledContent(L("Response phase"), value: phase == .commentary ? L("Commentary") : L("Final answer"))
        }
        if let count = metadata.textUTF8Bytes {
            LabeledContent(L("Message text"), value: L("%lld bytes", count))
        }
        if let count = metadata.argumentsUTF8Bytes {
            LabeledContent(L("Tool arguments"), value: L("%lld bytes", count))
        }
        if let count = metadata.resultUTF8Bytes {
            LabeledContent(L("Tool result"), value: L("%lld bytes", count))
        }
        if let exitCode = metadata.exitCode {
            LabeledContent(L("Exit code"), value: exitCode.formatted())
        }
        if let milliseconds = metadata.elapsedMilliseconds {
            LabeledContent(L("Recorded duration"), value: L("%lld ms", milliseconds))
        }
    }

    private func recordedTrafficInterval(for event: ReplayEvent, in events: [ReplayEvent]) -> DateInterval? {
        guard let turn = event.turnID, let time = event.timestamp else { return nil }
        let turnEvents = events.filter { $0.turnID == turn }
        let starts = turnEvents.filter { $0.kind == .turnStarted }.compactMap(\.timestamp)
        let ends = turnEvents.filter { $0.kind == .turnCompleted }.compactMap(\.timestamp)
        guard starts.count == 1, ends.count == 1, let start = starts.first, let end = ends.first,
              start <= time, time <= end, end.timeIntervalSince(start) <= 300 else { return nil }
        return DateInterval(start: start.addingTimeInterval(-5), end: end.addingTimeInterval(5))
    }

    private func recordedTurnNumber(for event: ReplayEvent, in events: [ReplayEvent]) -> Int? {
        guard let turnID = event.turnID else { return nil }
        var seen: Set<String> = []
        for candidate in events {
            guard candidate.kind == .turnStarted, let id = candidate.turnID else { continue }
            seen.insert(id)
            if id == turnID { return seen.count }
        }
        return nil
    }

    private struct PageRequest: Equatable {
        let snapshot: SnapshotKey
        let pages: [Int]
    }

    private var pageRequest: PageRequest? {
        guard let session, !session.isPendingUpdate, session.eventCount > 0,
              session.sourceRevision == displayedRevision, session.eventWindowStart == displayedWindowStart,
              nav.replayReturnStepID == nil else { return nil }
        let pages = ReplayTimelinePaging.requestedPages(selectedIndex: selectedIndex, viewportPage: viewportPage,
                                                       eventCount: session.eventCount)
        return PageRequest(snapshot: .init(revision: session.sourceRevision, eventWindowStart: session.eventWindowStart,
                                          eventCount: session.eventCount, pending: false, retry: retryID), pages: pages)
    }

    private func cachedEvent(at index: Int) -> ReplayEvent? {
        guard index >= 0, let page = pages[index / Self.pageSize] else { return nil }
        let local = index % Self.pageSize
        return page.indices.contains(local) ? page[local] : nil
    }

    private func playbackWindow(at index: Int) -> (Int, [ReplayEvent]) {
        let number = index / Self.pageSize
        guard let selected = pages[number], index % Self.pageSize < selected.count else { return (index, []) }
        let prior = pages[number - 1].flatMap { $0.count == Self.pageSize ? $0 : nil } ?? []
        let next = selected.count == Self.pageSize ? pages[number + 1] ?? [] : []
        return (number * Self.pageSize - prior.count, prior + selected + next)
    }

    private func selectStep(_ index: Int) {
        guard let session, (0..<session.eventCount).contains(index) else { return }
        playing = false
        followingLive = false
        selectedIndex = index
    }

    private func playbackButton(_ title: String, icon: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Label(title, systemImage: icon).labelStyle(.iconOnly) }
            .help(title).accessibilityLabel(title).accessibilityIdentifier(id)
    }

    private func step(_ delta: Int) {
        guard let session else { return }
        selectStep(min(session.eventCount - 1, max(0, selectedIndex + delta)))
    }

    @MainActor private func loadPage(_ number: Int, snapshot: ReplaySessionSummary) async {
        let start = number * Self.pageSize
        let expected = min(Self.pageSize, snapshot.eventCount - start)
        let cached = pages[number] ?? []
        guard cached.count < expected else { return }
        let appended = await replay.events(for: route, offset: start + cached.count, limit: expected - cached.count,
                                           expectedSourceRevision: snapshot.sourceRevision,
                                           expectedWindowStart: snapshot.eventWindowStart)
        guard !Task.isCancelled, session?.sourceRevision == snapshot.sourceRevision,
              session?.eventWindowStart == snapshot.eventWindowStart else { return }
        if appended.isEmpty {
            failedPages.insert(number)
        } else {
            failedPages.remove(number)
            pages[number] = cached + appended
        }
        let priority = pageRequest?.pages ?? []
        let keep = Set(priority)
        failedPages.formIntersection(keep)
        while pages.count > Self.maximumCachedPages {
            guard let victim = pages.keys.filter({ !keep.contains($0) }).max(by: {
                abs($0 - viewportPage) < abs($1 - viewportPage)
            }) else { break }
            pages.removeValue(forKey: victim)
        }
    }
}

private struct ReplayStepSelection: Hashable {
    let route: ReplaySessionRoute
    let revision: UUID
    let stepID: String
}

private struct ReplayRecordedContent: View {
    @EnvironmentObject private var replay: ReplayService
    let route: ReplaySessionRoute
    let revision: UUID
    let stepID: String
    let pairedStepID: String?
    let pairedPosition: Int?
    let isMessage: Bool
    let isToolCall: Bool

    @State private var expanded = false
    @State private var commandLabel: String?
    @State private var content: [String: [ReplayExcerptSection]]?

    var body: some View {
        let eventIDs = [stepID] + (pairedStepID.map { [$0] } ?? [])
        DisclosureGroup(isExpanded: $expanded) {
            if expanded {
                VStack(alignment: .leading, spacing: Spacing.s) {
                    if isMessage {
                        Text(L("Transcript text from %@. HTTP request and response bodies are available in Inspect when captured.",
                               replay.layout.displayName))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if let content {
                        let selected = content[stepID] ?? []
                        let paired = pairedStepID.flatMap { content[$0] } ?? []
                        if selected.isEmpty && paired.isEmpty {
                            Text(L("No preview is available for this record."))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        excerptSections(selected)
                        if !paired.isEmpty, let pairedPosition {
                            Divider()
                            Text(L("Paired step %lld", pairedPosition + 1)).font(.caption.weight(.semibold))
                            excerptSections(paired)
                        }
                    } else {
                        ProgressView(L("Loading recorded content…")).controlSize(.small)
                    }
                }
                .padding(.top, Spacing.s)
                .task(id: eventIDs) {
                    content = nil
                    let result = await replay.excerpts(for: route, revision: revision, eventIDs: eventIDs)
                    guard !Task.isCancelled else { return }
                    content = result
                }
            }
        } label: {
            if let commandLabel {
                Label(commandLabel, systemImage: "terminal")
                    .font(.callout.weight(.medium))
                    .accessibilityIdentifier("replay.recorded-content")
            } else {
                Label(L("Recorded content"), systemImage: "doc.text")
                    .font(.callout.weight(.medium))
                    .accessibilityIdentifier("replay.recorded-content")
            }
        }
        .task {
            guard isToolCall else { return }
            let excerpts = await replay.excerpts(for: route, revision: revision, eventIDs: [stepID])
            guard !Task.isCancelled, let command = excerpts[stepID]?.first(where: { $0.kind == .command }) else { return }
            commandLabel = command.programLabel.map { L("Shell command · %@", $0) } ?? L("Shell command")
        }
        .onChange(of: expanded) { _, isExpanded in
            if !isExpanded { content = nil }
        }
    }

    private func excerptSections(_ sections: [ReplayExcerptSection]) -> some View {
        ForEach(Array(sections.enumerated()), id: \.offset) { _, section in
            VStack(alignment: .leading, spacing: Spacing.xs) {
                Text(title(section.kind)).font(.caption.weight(.semibold))
                Text(verbatim: section.text)
                    .font(.system(.caption, design: section.kind == .message ? .default : .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(Spacing.s)
                    .background(FL.surfaceDeep, in: RoundedRectangle(cornerRadius: Radius.chip))
                    .accessibilityIdentifier("replay.excerpt.\(section.kind.rawValue)")
                if section.truncated {
                    Text(L("Preview shortened")).font(.caption).foregroundStyle(.secondary)
                }
                if section.kind == .reportedFiles {
                    Text(L("File changes reported by %@. Workspace changes are unverified.", replay.layout.displayName))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func title(_ kind: ReplayExcerptSection.Kind) -> String {
        switch kind {
        case .message: L("Message")
        case .invocation: L("Invocation")
        case .command: L("Shell command")
        case .arguments: L("Arguments")
        case .result: L("Result")
        case .requestedFiles: L("Requested file changes")
        case .reportedFiles: L("Reported file changes")
        }
    }
}

/// Shows a verified model exchange when the transcript and retained payload share a
/// native tool reference. Otherwise the traffic window is context only.
struct ReplayNearbyModelExchange: View {
    @EnvironmentObject private var monitor: TrafficMonitor
    @EnvironmentObject private var nav: AppNavigation
    @EnvironmentObject private var focus: FocusStore
    @EnvironmentObject private var replay: ReplayService
    let route: ReplaySessionRoute
    let revision: UUID
    let stepID: String
    let kind: ReplayEventKind
    let time: Date
    let identities: [String]
    let allowsTimeContext: Bool
    let recordedTurn: DateInterval?

    struct Scope: Equatable, Sendable {
        let focus: FocusScope
        let apps: [String]
        let interval: DateInterval

        var evidenceScope: ReplayModelExchangeScope { .init(focus: focus, apps: apps, interval: interval) }

        func candidates(in db: TrafficDatabase) throws -> [HTTPExchange]? {
            guard !apps.isEmpty else { return [] }
            let exchanges = try db.exchanges(since: interval.start, limit: 128, focus: focus, apps: apps,
                                             inspectionOnly: true, until: interval.end)
            guard exchanges.count < 128 else { return nil }
            return exchanges.filter { exchange in
                guard exchange.id != nil, exchange.note == nil, exchange.scheme == "https", exchange.method == "POST",
                      exchange.agent == nil || exchange.agent == exchange.bundleID,
                      let provider = exchange.llm?.provider else { return false }
                if let endpoint = ReplayModelExchangeScope.protocolAtEndpoint(exchange) { return provider == endpoint }
                // Third-party model gateways can supply time context, but are outside the exact-match allowlist.
                return AgentCatalog.provider(domain: exchange.host) != nil
            }.map(\.replayDisplayMetadata)
        }

        func candidate(in db: TrafficDatabase) throws -> HTTPExchange? {
            guard let matches = try candidates(in: db), matches.count == 1 else { return nil }
            return matches.first
        }

        func canSelect(_ exchange: HTTPExchange, in db: TrafficDatabase) throws -> Bool {
            guard let id = exchange.id else { return false }
            return try db.replayInspectRows(in: interval, focus: focus, apps: apps, host: exchange.host,
                                            includeAttributedChildren: false, limit: TrafficDatabase.inspectExchangeListLimit)
                .contains { $0.id == id }
        }

        func detail(in db: TrafficDatabase, matching selected: HTTPExchange, verified: Bool = false) throws -> Detail? {
            let retained = verified ? selected : try candidate(in: db)
            guard let retained, retained == selected, let id = retained.id else { return nil }
            let request = try db.replayExchangeBody(id: id, side: .request, maxBytes: 32 * 1024)
            let response = try db.replayExchangeBody(id: id, side: .response, maxBytes: 32 * 1024)
            guard !verified || request != nil || response != nil else { return nil }
            func contentType(in headers: [HTTPHeader]) -> String? {
                headers.first { $0.name.caseInsensitiveCompare("Content-Type") == .orderedSame }?.value
            }
            // The shared content_type column is request-first. Use the retained response header and
            // withhold the response preview when its MIME is unknown (including a redacted header).
            return Detail(request: request.flatMap { CodexReplayExcerpt.httpBody($0, isTruncated: retained.requestTruncated,
                                                                contentType: contentType(in: retained.requestHeaders) ?? "application/json") },
                          response: response.flatMap { CodexReplayExcerpt.httpBody($0, isTruncated: retained.responseTruncated,
                                                                 contentType: contentType(in: retained.responseHeaders) ?? "") },
                          status: retained.status, mocked: retained.mockRule != nil)
        }
    }

    struct Detail: Sendable {
        let request: (text: String, truncated: Bool)?
        let response: (text: String, truncated: Bool)?
        let status: Int?
        let mocked: Bool
    }

    private struct MatchKey: Equatable {
        let scope: Scope
        let allowsTimeContext: Bool
        let removalRevision: UInt64
        let insertRevision: UInt64
    }

    @State private var removalRevision: UInt64 = 0
    @State private var insertRevision: UInt64 = 0
    @State private var match: ReplayModelExchangeMatch?
    @State private var hasNearbyTraffic = false
    @State private var matchKey: MatchKey?
    @State private var expanded = false
    @State private var detail: Detail?
    @State private var finished = false
    @State private var navigationRequest = 0

    private var isToolStep: Bool { kind == .toolCall || kind == .toolResult }

    var body: some View {
        let nearby = replayTrafficWindow(around: time)
        // The model request can begin well before the tool item is emitted by a stream.
        let interval = recordedTurn ?? (kind == .toolCall
            ? DateInterval(start: time.addingTimeInterval(-120), end: nearby.end)
            : nearby)
        let scope = Scope(focus: focus.scope, apps: identities, interval: interval)
        let key = MatchKey(scope: scope, allowsTimeContext: allowsTimeContext,
                           removalRevision: removalRevision, insertRevision: insertRevision)
        VStack(alignment: .leading, spacing: Spacing.s) {
            if matchKey == key {
                if let match {
                    DisclosureGroup(isExpanded: $expanded) {
                        if expanded { exchangeDetail(key, match: match) }
                    } label: {
                        Label(title(for: match.role), systemImage: "arrow.left.arrow.right")
                            .font(.callout.weight(.medium))
                            .accessibilityIdentifier("replay.model-exchange")
                    }
                    if match.role != nil {
                        inspectButton(L("Open verified exchange in Inspect"), key: key, match: match)
                    }
                } else if hasNearbyTraffic {
                    inspectButton(L("View model traffic window in Inspect"), key: key, match: nil)
                    Text(L("Step attribution is unverified.")).font(.caption).foregroundStyle(.secondary)
                } else if isToolStep {
                    Text(L("No retained model exchange could be linked to this step."))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .task(id: key) { await updateMatch(key) }
        .onReceive(monitor.db.exchangeRemovalRevisions.receive(on: DispatchQueue.main)) { revision in
            guard revision != removalRevision else { return }
            detail = nil
            removalRevision = revision
        }
        .onReceive(monitor.db.exchangeInsertions
            .filter { scope.apps.contains($0.app) && scope.interval.contains($0.time) }
            .throttle(for: .milliseconds(250), scheduler: DispatchQueue.main, latest: true)) { _ in
                insertRevision &+= 1
        }
        .onChange(of: expanded) { _, isExpanded in if !isExpanded { detail = nil } }
    }

    private func title(for role: ReplayModelReference.Role?) -> String {
        switch role {
        case .call: L("Model response containing this tool call")
        case .result: L("Model request containing this tool result")
        case nil: L("Nearby model exchange")
        }
    }

    private func exchangeDetail(_ key: MatchKey, match: ReplayModelExchangeMatch) -> some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            if match.role == nil {
                Text(L("Same agent in the displayed time window. Step attribution is unverified."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let detail {
                if let status = detail.status {
                    LabeledContent(L("HTTP status"), value: status.formatted())
                }
                if detail.mocked {
                    Text(L("Mocked response")).font(.caption).foregroundStyle(.secondary)
                }
                bodyPreview(detail.request, title: L("Request payload"), id: "replay.model-request")
                bodyPreview(detail.response, title: L("Response payload"), id: "replay.model-response")
                if match.role == nil {
                    inspectButton(L("Open time window in Inspect"), key: key, match: match)
                }
            } else if finished {
                Text(L("The retained exchange is no longer available."))
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                ProgressView(L("Loading captured exchange…")).controlSize(.small)
            }
        }
        .padding(.top, Spacing.s)
        .task(id: key) { await loadDetail(key, match: match) }
    }

    private func updateMatch(_ key: MatchKey) async {
        if matchKey?.scope != key.scope {
            do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
        }
        let exact = await verifiedMatch(key.scope)
        let scope = key.scope
        let nearby = exact == nil && key.allowsTimeContext ? await read { db in try scope.candidates(in: db) } : nil
        guard isCurrent(key) else { return }
        let fallback = nearby?.count == 1 ? nearby?.first.map { ReplayModelExchangeMatch(exchange: $0, role: nil) } : nil
        let selected = exact ?? fallback
        if matchKey?.scope != scope || match != selected { expanded = false }
        navigationRequest = 0
        detail = nil
        finished = false
        match = selected
        hasNearbyTraffic = scope.interval != replayTrafficWindow(around: time) && !(nearby?.isEmpty ?? true)
        matchKey = key
    }

    private func isCurrent(_ key: MatchKey) -> Bool {
        !Task.isCancelled && focus.scope == key.scope.focus && insertRevision == key.insertRevision
            && monitor.db.exchangeRemovalRevision == key.removalRevision
    }

    private func verifiedMatch(_ scope: Scope) async -> ReplayModelExchangeMatch? {
        guard isToolStep, let match = await replay.modelExchange(for: route, revision: revision, stepID: stepID,
                                                                 stepTime: time, scope: scope.evidenceScope,
                                                                 database: monitor.db),
              await read({ try scope.canSelect(match.exchange, in: $0) }) == true else { return nil }
        return match
    }

    private func inspectButton(_ title: String, key: MatchKey, match: ReplayModelExchangeMatch?) -> some View {
        Button { navigationRequest = 1 } label: {
            Label(title, systemImage: "arrow.up.right.square")
        }
        .buttonStyle(.link)
        .disabled(navigationRequest != 0)
        .accessibilityIdentifier("replay.model-inspect")
        .task(id: navigationRequest) {
            guard navigationRequest != 0 else { return }
            await navigate(key, match: match)
        }
    }

    private func navigate(_ key: MatchKey, match: ReplayModelExchangeMatch?) async {
        defer { navigationRequest = 0 }
        let scope = key.scope
        let retained: Bool
        if let match, match.role != nil {
            retained = await verifiedMatch(scope) == match
        } else if let match {
            retained = await read({ try scope.candidate(in: $0) }) == match.exchange
        } else {
            retained = await read({ try scope.candidates(in: $0)?.isEmpty == false }) == true
        }
        guard isCurrent(key), replay.isCurrentSession(route, revision: revision) else { return }
        guard retained else {
            await updateMatch(key)
            return
        }
        openInspect(scope, host: match?.exchange.host, exchangeID: match?.role == nil ? nil : match?.exchange.id)
    }

    private func openInspect(_ scope: Scope, host: String?, exchangeID: Int64? = nil) {
        nav.replayReturnStepID = stepID
        nav.showInspect(appIDs: scope.apps, appName: replay.layout.displayName, host: host,
                        hostIncludesSubdomains: false, interval: scope.interval, exchangeID: exchangeID)
    }

    private func bodyPreview(_ preview: (text: String, truncated: Bool)?, title: String, id: String) -> some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            Text(title).font(.caption.weight(.semibold))
            if let preview {
                Text(verbatim: preview.text)
                    .font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(Spacing.s)
                    .background(FL.surfaceDeep, in: RoundedRectangle(cornerRadius: Radius.chip))
                    .accessibilityIdentifier(id)
                if preview.truncated { Text(L("Preview shortened")).font(.caption).foregroundStyle(.secondary) }
            } else {
                Text(L("No text preview is available for this body.")).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func loadDetail(_ key: MatchKey, match: ReplayModelExchangeMatch) async {
        detail = nil
        finished = false
        let scope = key.scope
        if match.role != nil, await verifiedMatch(scope) != match {
            if isCurrent(key) { finished = true }
            return
        }
        let result = await read { db in try scope.detail(in: db, matching: match.exchange, verified: match.role != nil) }
        guard expanded, matchKey == key, isCurrent(key) else { return }
        detail = result
        finished = true
    }

    private func read<Value: Sendable>(
        _ operation: @escaping @Sendable (TrafficDatabase) throws -> Value?
    ) async -> Value? {
        let cancellation = TrafficReadCancellation()
        return try? await withTaskCancellationHandler {
            try await monitor.db.asyncResult { db in
                try db.readSnapshot(cancellation: cancellation) { try operation(db) }
            }
        } onCancel: {
            cancellation.cancel()
        }
    }
}

private func replayTrafficWindow(around time: Date) -> DateInterval {
    let midpoint = Date(timeIntervalSince1970: floor(time.timeIntervalSince1970))
    return DateInterval(start: midpoint.addingTimeInterval(-30), duration: 61)
}

struct ReplayCapturedTrafficScope: Equatable, Sendable {
    let interval: DateInterval
    let focus: FocusScope
    let identities: [String]
    let labels: Set<String>

    enum Capture: Equatable, Sendable {
        case window(Bool)
        case hosts([String])
        case unavailable

        var hosts: [String] {
            if case .hosts(let hosts) = self { return hosts }
            return []
        }
    }

    func historyFilter(host: String? = nil, focus: FocusScope = .none) -> TrafficFilter {
        TrafficFilter(bundleIDs: identities, includeAttributedChildren: true, domain: host, focus: focus)
    }

    func retained(in db: TrafficDatabase, now: Date) -> (history: Capture, inspect: Capture) {
        // History's fixed-range route clamps the upper bound to now. Inspect uses the original interval.
        let end = min(now, interval.end)
        let historyInterval = end > interval.start ? DateInterval(start: interval.start, end: end) : nil
        let filter = historyFilter(focus: focus)
        let limit = labels.isEmpty ? 1 : 129
        let history: Capture
        if let historyInterval {
            if labels.isEmpty {
                history = (try? db.hasReplayHistory(in: historyInterval, filter: filter)).map(Capture.window) ?? .unavailable
            } else {
                history = (try? db.replayHistoryHosts(in: historyInterval, filter: filter)).map(Capture.hosts) ?? .unavailable
            }
        } else {
            history = labels.isEmpty ? .window(false) : .hosts([])
        }
        let rows = try? db.replayInspectRows(in: interval, focus: focus, apps: identities,
                                            includeAttributedChildren: true, limit: limit)
        let inspect = rows.map { labels.isEmpty ? Capture.window(!$0.isEmpty) : .hosts($0.map(\.host)) }
        return (history, inspect ?? .unavailable)
    }
}

private struct ReplayNearbyEvidence: View {
    @EnvironmentObject private var replay: ReplayService
    @EnvironmentObject private var monitor: TrafficMonitor
    @EnvironmentObject private var nav: AppNavigation
    @EnvironmentObject private var focus: FocusStore
    let route: ReplaySessionRoute
    let revision: UUID
    let stepID: String
    let time: Date
    let labels: Set<String>
    let identities: [String]

    private enum Destination: Hashable {
        case history, inspect
    }

    private struct Link: Equatable {
        var label: String? = nil
        var host: String? = nil
        let destination: Destination
    }

    private struct Result {
        let scope: ReplayCapturedTrafficScope
        let links: [Link]
        let incomplete: Bool
    }

    private struct Lookup: Equatable {
        let scope: ReplayCapturedTrafficScope
        let refresh: UInt64
    }

    @State private var result: Result?
    @State private var refresh: UInt64 = 0
    @State private var pending: Link?

    var body: some View {
        let scope = ReplayCapturedTrafficScope(interval: replayTrafficWindow(around: time), focus: focus.scope,
                                               identities: identities, labels: labels)
        VStack(alignment: .leading, spacing: Spacing.xs) {
            if let result, result.scope == scope {
                ForEach(result.links.indices, id: \.self) { index in
                    linkButton(result.links[index])
                }
                if !result.links.isEmpty {
                    Text(labels.isEmpty
                         ? L("Same agent within 30 seconds of this step. Step attribution is unverified.")
                         : L("Same destination and agent within 30 seconds of this step. Step attribution is unverified."))
                        .font(.caption).foregroundStyle(.secondary)
                }
                if result.incomplete {
                    Text(L("Nearby traffic lookup is incomplete."))
                        .font(.caption).foregroundStyle(.secondary)
                } else if result.links.isEmpty {
                    Text(L("No retained traffic in the nearby window."))
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else {
                ProgressView(L("Finding nearby traffic…")).controlSize(.small).font(.caption)
            }
        }
        .task(id: Lookup(scope: scope, refresh: refresh)) {
            if result?.scope != scope {
                do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
            }
            let updated = await findLinks(scope)
            guard !Task.isCancelled, focus.scope == scope.focus else { return }
            result = updated
        }
        .task(id: pending) {
            guard let pending else { return }
            await navigate(pending, scope: scope)
        }
        .onChange(of: scope) { pending = nil }
        .onReceive(monitor.$dataVersion.dropFirst()
            .merge(with: monitor.db.exchangeRemovalRevisions.dropFirst().map { _ in 0 })
            .merge(with: monitor.db.exchangeInsertions.filter { scope.interval.contains($0.time) }.map { _ in 0 })
            .throttle(for: .seconds(1), scheduler: DispatchQueue.main, latest: true)) { _ in
                refresh &+= 1
            }
    }

    private func linkButton(_ link: Link) -> some View {
        let title = link.destination == .history ? L("View nearby in History") : L("View nearby in Inspect")
        return Button { pending = link } label: {
            Label(link.label.map { L("%@: %@", title, $0) } ?? title, systemImage: "arrow.up.right.square")
        }
        .buttonStyle(.link)
        .disabled(pending != nil)
        .accessibilityIdentifier(link.destination == .history ? "replay.nearby-history" : "replay.nearby-inspect")
    }

    private func findLinks(_ scope: ReplayCapturedTrafficScope) async -> Result {
        let cancellation = TrafficReadCancellation()
        let now = Date()
        let retained = try? await withTaskCancellationHandler {
            try await monitor.read { db in
                try db.readSnapshot(cancellation: cancellation) { scope.retained(in: db, now: now) }
            }
        } onCancel: {
            cancellation.cancel()
        }
        guard let (history, inspect) = retained, !Task.isCancelled,
              replay.isCurrentSession(route, revision: revision) else {
            return Result(scope: scope, links: [], incomplete: true)
        }
        // A capped scan cannot prove that a grant-scoped alias maps to a single host.
        let incomplete = [history, inspect].contains { $0 == .unavailable || $0.hosts.count > 128 }
        let hosts = history.hosts + inspect.hosts
        let matches = replay.matchingReplayHosts(hosts, labels: scope.labels, sessionID: route, revision: revision)
        var links: [Link] = []
        for (destination, capture) in [(Destination.history, history), (.inspect, inspect)] {
            if capture == .window(true) { links.append(Link(destination: destination)) }
            let capturedHosts = Set(capture.hosts)
            for (label, host) in matches.sorted(by: { $0.key < $1.key })
            where capturedHosts.contains(host) && (!incomplete || label == host) {
                links.append(Link(label: label, host: host, destination: destination))
            }
        }
        return Result(scope: scope, links: links, incomplete: incomplete)
    }

    private func navigate(_ link: Link, scope: ReplayCapturedTrafficScope) async {
        let updated = await findLinks(scope)
        guard !Task.isCancelled, focus.scope == scope.focus, pending == link else { return }
        pending = nil
        result = updated
        guard updated.links.contains(link) else { return }
        nav.replayReturnStepID = stepID
        switch link.destination {
        case .history:
            nav.showReport(filter: scope.historyFilter(host: link.host), granularity: .second,
                           start: scope.interval.start, end: scope.interval.end)
        case .inspect:
            nav.showInspect(appIDs: scope.identities, appName: replay.layout.displayName, host: link.host,
                            hostIncludesSubdomains: false, includeAttributedChildren: true, interval: scope.interval)
        }
    }
}

private struct ReplayStepGraph: View {
    let events: [ReplayEvent]
    let position: Int
    let totalCount: Int
    let start: Int
    let callPairs: [ReplayCallPair]
    let select: (Int) -> Void
    let compact: Bool

    private var gap: CGFloat { compact ? 26 : 32 }
    private var arcHeight: CGFloat { callPairs.isEmpty ? 0 : (compact ? 20 : 26) }
    private var cardHeight: CGFloat { compact ? 58 : 75 }
    private let maximumStepWidth: CGFloat = 164
    private let entityCardHeight: CGFloat = 43
    private let idealEntityCardWidth: CGFloat = 148
    private let branchRailHeight: CGFloat = 13
    private let entityLaneInset = Spacing.xs
    private let entityGap = Spacing.xs
    private let rangeHeaderHeight: CGFloat = 24

    private var entityLaneHeight: CGFloat { branchRailHeight + entityCardHeight + 2 * entityLaneInset }
    private var maximumEntityKinds: Int {
        events.lazy.map { Set($0.stepMetadata?.entities?.map(\.kind) ?? []).count }.max() ?? 0
    }
    private var hasBranchTransitions: Bool { events.contains { $0.stepMetadata?.piBranchTransition != nil } }

    private var entityGroups: [(kind: ReplayStepEntity.Kind, labels: String)] {
        let entities = events[position].stepMetadata?.entities ?? []
        let kinds: [ReplayStepEntity.Kind] = [.tool, .mcpServer, .application, .domain]
        return kinds.compactMap { kind in
            let labels = entities.filter { $0.kind == kind }.map(\.label)
            return labels.isEmpty ? nil : (kind, labels.joined(separator: ", "))
        }
    }

    private func idealEntityLaneWidth(count: Int) -> CGFloat {
        ReplayDiagramRow(count: count, itemWidth: idealEntityCardWidth, spacing: entityGap).width + 2 * entityLaneInset
    }

    var body: some View {
        let groups = entityGroups
        let entityKindCount = maximumEntityKinds
        let showsEntityLane = entityKindCount > 0
        let maximumStepSpan = ReplayDiagramRow(count: events.count, itemWidth: maximumStepWidth, spacing: gap).width
        let maximumWidth = max(maximumStepSpan, idealEntityLaneWidth(count: entityKindCount)) + 2 * Spacing.s
        let plotHeight = rangeHeaderHeight + cardHeight + arcHeight + (showsEntityLane ? entityLaneHeight : 0)
        let roles = Set(events.lazy.compactMap { $0.kind.replayDiagramRole })
            .union(events.lazy.flatMap { $0.stepMetadata?.entities ?? [] }.map { $0.kind.replayDiagramRole })
        VStack(alignment: .leading, spacing: Spacing.s) {
            ReplayDiagramHeading(title: L("Execution flow"), icon: "list.bullet.indent")
                .accessibilityIdentifier("replay.execution-flow")
            GeometryReader { geometry in
                let availableWidth = max(0, geometry.size.width - 2 * Spacing.s)
                let count = min(events.count, max(1, Int((availableWidth + gap) / (116 + gap))))
                let first = min(position / count * count, events.count - count)
                let range = first..<(first + count)
                let stepWidth = min(maximumStepWidth, max(0, (availableWidth - CGFloat(count - 1) * gap) / CGFloat(count)))
                let row = ReplayDiagramRow(count: count, itemWidth: stepWidth, spacing: gap)
                let plotWidth = min(availableWidth, max(240, row.width, idealEntityLaneWidth(count: groups.count)))
                let rangeLabel = L("Steps %lld through %lld of %lld", start + range.lowerBound + 1,
                                   start + range.upperBound, totalCount)
                VStack(alignment: .leading, spacing: 0) {
                    Text(rangeLabel)
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .foregroundStyle(FL.muted)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .frame(height: rangeHeaderHeight, alignment: .topLeading)
                        .accessibilityHidden(true)
                    HStack(spacing: 0) {
                        ForEach(range, id: \.self) { index in
                            if index != range.lowerBound {
                                // A Pi branch marker occupies the gap without connecting the entries.
                                let mark: ReplayDiagramMark = events[index].stepMetadata?.piBranchTransition == nil
                                    ? .direction : .branch
                                mark.symbol
                                    .padding(.horizontal, Spacing.xs)
                                    .frame(width: gap)
                                    .accessibilityHidden(true)
                            }
                            node(index, width: row.itemWidth)
                        }
                    }
                    .frame(width: row.width, alignment: .leading)
                    .padding(.top, arcHeight)
                    .background(alignment: .topLeading) { links(in: range, row: row) }
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel(rangeLabel)
                    if showsEntityLane {
                        if groups.isEmpty {
                            Text(L("No recorded entities for this step"))
                                .font(.caption).foregroundStyle(FL.muted)
                                .frame(height: entityLaneHeight)
                        } else {
                            let selectedCard = row.frame(at: position - first, height: cardHeight)
                            let entityWidth = min(plotWidth, idealEntityLaneWidth(count: groups.count))
                            entityBranch(groups: groups, width: entityWidth, origin: selectedCard.midX)
                        }
                    }
                }
                .frame(width: plotWidth, alignment: .leading)
                .padding(Spacing.s)
                .replayDiagramGroup()
            }
            .frame(maxWidth: max(360, maximumWidth), alignment: .leading)
            .frame(height: plotHeight + 2 * Spacing.s)
            ReplayDiagramRoleLegend(roles: roles)
            ReplayDiagramLegend {
                ReplayDiagramKey(title: L("Recorded order"), mark: .direction)
                if !callPairs.isEmpty {
                    ReplayDiagramKey(title: L("Linked call and result"), mark: .pair)
                }
                if hasBranchTransitions {
                    ReplayDiagramKey(title: L("Recorded branch marker"), mark: .branch)
                }
                if showsEntityLane {
                    ReplayDiagramKey(title: L("Recorded entities"), mark: .association)
                }
            }
        }
        .replayDiagramBoard()
    }

    private func node(_ index: Int, width: CGFloat) -> some View {
        let event = events[index]
        let active = index == position
        let role = event.kind.replayDiagramRole
        let hasFindings = event.stepMetadata?.findings.isEmpty == false
        let tool = event.stepMetadata?.entities?.first { $0.kind == .tool }?.label
        let transition = event.stepMetadata?.piBranchTransition
        let stepLabel = L("Step %lld", start + index + 1)
        let counterpart = callPairs.lazy.compactMap { $0.counterpart(of: index) }.first
        let pairLabel = counterpart.map { L("%@: %@", L("Linked call and result"), L("Step %lld", start + $0 + 1)) }
        return Button { select(index) } label: {
            VStack(alignment: .leading, spacing: Spacing.xs) {
                HStack(spacing: Spacing.xs) {
                    Text(stepLabel).monospacedDigit().lineLimit(1)
                    Spacer(minLength: 0)
                    if let transition { Image(systemName: transition.icon) }
                    if hasFindings { Image(systemName: "exclamationmark.shield.fill").foregroundStyle(FL.warning) }
                    if active { ReplayDiagramSelection() }
                }
                .font(.caption2.weight(.semibold)).foregroundStyle(FL.muted)
                HStack(alignment: .center, spacing: Spacing.xs) {
                    ReplayDiagramIcon(name: role?.icon ?? event.kind.icon, role: role)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(event.replayTitle)
                            .font(.caption.weight(.semibold)).foregroundStyle(FL.ink)
                            .lineLimit(2)
                        if let tool, !compact {
                            Text(tool).font(.caption2).foregroundStyle(FL.muted)
                                .lineLimit(1).truncationMode(.middle)
                        }
                    }
                }
            }
            .padding(.horizontal, Spacing.s)
            .frame(width: width, height: cardHeight, alignment: .leading)
            .diagramRoleCard(role?.color, selected: active)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(L("Step %lld, %@", start + index + 1, event.replayTitle))
        .accessibilityValue([role?.title, transition?.displayTitle,
                             hasFindings ? L("Potential security findings") : nil, tool, pairLabel]
            .compactMap { $0 }.joined(separator: ". "))
        .accessibilityAddTraits(active ? .isSelected : [])
        .accessibilityIdentifier("replay.graph.step.\(start + index + 1)")
        .help([transition?.displayTitle ?? event.replayTitle, tool, pairLabel].compactMap { $0 }.joined(separator: ". "))
    }

    private func entityBranch(groups: [(kind: ReplayStepEntity.Kind, labels: String)], width: CGFloat,
                              origin: CGFloat) -> some View {
        let gutters = ReplayDiagramRow(count: groups.count, itemWidth: 0, spacing: entityGap).width
        let cardWidth = max(0, (width - 2 * entityLaneInset - gutters) / CGFloat(groups.count))
        let row = ReplayDiagramRow(count: groups.count, itemWidth: cardWidth, spacing: entityGap)
        let centers = groups.indices.map { row.frame(at: $0, height: entityCardHeight).midX + entityLaneInset }
        let mark = ReplayDiagramMark.association
        return VStack(alignment: .leading, spacing: 0) {
            Canvas { context, size in
                guard let first = centers.first, let last = centers.last else { return }
                let rail = size.height / 2
                var path = Path()
                path.move(to: CGPoint(x: origin, y: 0))
                path.addLine(to: CGPoint(x: origin, y: rail))
                path.move(to: CGPoint(x: min(origin, first), y: rail))
                path.addLine(to: CGPoint(x: max(origin, last), y: rail))
                for center in centers {
                    path.move(to: CGPoint(x: center, y: rail))
                    path.addLine(to: CGPoint(x: center, y: size.height))
                }
                context.stroke(path, with: .color(mark.color), style: mark.strokeStyle())
            }
            .frame(width: max(width, origin + 1), height: branchRailHeight)
            .accessibilityHidden(true)
            .allowsHitTesting(false)
            HStack(spacing: entityGap) {
                ForEach(groups.indices, id: \.self) { index in
                    let group = groups[index]
                    let role = group.kind.replayDiagramRole
                    HStack(spacing: Spacing.xs) {
                        ReplayDiagramIcon(name: group.kind.icon, role: role)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(group.kind.displayTitle).font(.caption2).foregroundStyle(FL.muted)
                            Text(group.labels).font(.caption.weight(.medium)).foregroundStyle(FL.ink)
                                .truncationMode(.middle)
                        }
                        .lineLimit(1)
                    }
                    .padding(.horizontal, Spacing.xs)
                    .frame(width: row.itemWidth, height: entityCardHeight, alignment: .leading)
                    .diagramRoleCard(role.color)
                    .help(L("%@: %@", group.kind.displayTitle, group.labels))
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(L("%@: %@", group.kind.displayTitle, group.labels))
                    .accessibilityIdentifier("replay.graph.entity.\(index)")
                }
            }
            .padding(.horizontal, entityLaneInset)
            .padding(.bottom, 2 * entityLaneInset)
        }
    }

    private func links(in range: Range<Int>, row: ReplayDiagramRow) -> some View {
        let visible = callPairs.filter { range.contains($0.call) && range.contains($0.result) }
        let longestSpan = max(1, visible.map { $0.result - $0.call }.max() ?? 1)
        let mark = ReplayDiagramMark.pair
        return Canvas { context, _ in
            for active in [false, true] {
                for pair in visible where (pair.counterpart(of: position) != nil) == active {
                    let x1 = row.frame(at: pair.call - range.lowerBound, height: cardHeight).midX
                    let x2 = row.frame(at: pair.result - range.lowerBound, height: cardHeight).midX
                    let bottom = arcHeight
                    let span = CGFloat(pair.result - pair.call) / CGFloat(longestSpan)
                    let top = bottom - (7 + span * (bottom - 10))
                    let path = ReplayDiagramMark.arch(from: CGPoint(x: x1, y: bottom),
                                                      to: CGPoint(x: x2, y: bottom), top: top)
                    context.stroke(path, with: .color(mark.color), style: mark.strokeStyle(emphasized: active))
                }
            }
        }
        .frame(height: arcHeight)
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }
}

extension ReplayStepEntity.Kind {
    var replayDiagramRole: ReplayDiagramRole {
        switch self {
        case .tool: .tool
        case .mcpServer: .named
        case .application, .domain: .requested
        }
    }

    var displayTitle: String {
        switch self {
        case .tool: L("Tool")
        case .mcpServer: L("MCP server")
        case .application: L("Requested application")
        case .domain: L("Requested domain")
        }
    }

    var icon: String {
        switch self {
        case .tool: "wrench.and.screwdriver"
        case .mcpServer: "puzzlepiece.extension"
        case .application: "app.dashed"
        case .domain: "globe"
        }
    }
}

private extension ReplayStepFinding {
    var displayTitle: String {
        switch category {
        case .possibleCredential: L("Possible credential")
        case .fileUploadIntent: L("File upload intent")
        }
    }
}

private extension ReplayStepFinding.Field {
    var displayTitle: String {
        switch self {
        case .messageText: L("Message text")
        case .toolArguments: L("Tool arguments")
        case .toolResult: L("Tool result")
        case .command: L("Shell command")
        }
    }
}

private extension ReplayEventSource {
    var displayTitle: String {
        switch self {
        case .responseItem: L("Response item")
        case .eventMessage: L("Event message")
        case .turnItem: L("Turn item")
        case .transcript: L("Recorded transcript")
        }
    }
}

private extension ReplaySourceState {
    var displayTitle: String {
        switch self {
        case .disabled: L("Off")
        case .indexing: L("Indexing sessions…")
        case .ready: L("Up to date")
        case .partial: L("Partial coverage")
        case .unsupported: L("Unsupported session format")
        case .unavailable: L("Source unavailable")
        case .storageError: L("Replay storage unavailable")
        }
    }
}

private extension ReplayCoverage {
    var displaySummary: String {
        issues.map(\.displayTitle).sorted().joined(separator: " · ")
    }
}

private extension ReplayCoverageIssue {
    var displayTitle: String {
        switch self {
        case .missingStore: L("Session folders not found")
        case .noRollouts: L("No session files found")
        case .inaccessibleSource: L("Some source files could not be read")
        case .unsupportedFormat: L("Unsupported session format")
        case .unknownRecords: L("Some record types are unsupported")
        case .malformedRecords: L("Malformed records skipped")
        case .oversizedRecords: L("Oversized records skipped")
        case .incompleteRecord: L("Waiting for a complete record")
        case .discoveryLimit: L("Source scanning limit reached")
        case .indexLimit: L("Replay indexing limit reached")
        case .conflictingSource: L("Conflicting copies skipped")
        case .liveOnly: L("New activity only")
        case .paused: L("Paused after clearing replay data")
        case .permissionLost: L("Folder permission required")
        }
    }
}

private extension ReplaySessionSummary {
    func replayTitle(for layout: ReplaySourceKind) -> String { metadata?.title ?? replayDateTitle(for: layout) }

    func replayDateTitle(for layout: ReplaySourceKind) -> String {
        (firstObservedAt ?? lastObservedAt)?.formatted(date: .abbreviated, time: .shortened)
            ?? L("%@ session", layout.displayName)
    }
}

private struct ReplayLiveBadge: View {
    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(FL.good).frame(width: 7, height: 7).accessibilityHidden(true)
            Text(L("Live")).font(.caption2.weight(.semibold)).foregroundStyle(FL.ink)
        }
        .padding(.horizontal, 7).padding(.vertical, 3)
        .background(FL.good.opacity(0.14), in: Capsule())
        .fixedSize()
        .help(L("New events were recently appended to this recording"))
        .accessibilityIdentifier("replay.live")
    }
}

extension ReplayPiBranchTransition {
    var displayTitle: String {
        switch self {
        case .differentParent: L("A recorded parent differs from the preceding entry")
        case .newRoot: L("A new root was recorded")
        case .summary: L("Branch summary")
        }
    }

    var icon: String {
        self == .summary ? "doc.text" : "arrow.triangle.branch"
    }
}

private extension ReplayEvent {
    var replayTitle: String {
        stepMetadata?.piBranchTransition == .summary ? ReplayPiBranchTransition.summary.displayTitle : kind.displayTitle
    }

    var timelineTimestampLabel: String {
        timestamp?.formatted(date: .abbreviated, time: .standard) ?? L("Time unavailable")
    }

    var fullTimestampLabel: String {
        timestamp?.formatted(.dateTime.year().month(.abbreviated).day().hour().minute().second()
            .timeZone(.specificName(.short))) ?? L("Time unavailable")
    }
}

extension ReplayToolFamily {
    var displayTitle: String {
        switch self {
        case .function: L("Function")
        case .custom: L("Custom tool")
        case .shell: L("Shell")
        case .mcp: L("MCP")
        case .patch: L("Patch")
        case .dynamic: L("Dynamic tool")
        }
    }
}

private extension ReplayOutcome {
    var displayTitle: String {
        switch self {
        case .completed: L("Completed")
        case .succeeded: L("Succeeded")
        case .failed: L("Failed")
        case .denied: L("Denied")
        }
    }
}

private extension ReplayEventKind {
    var replayDiagramRole: ReplayDiagramRole? {
        switch self {
        case .transcriptBlock: nil
        case .userMessage: .user
        case .assistantMessage, .turnStarted, .turnCompleted, .turnAborted: .agent
        case .toolCall, .toolResult: .tool
        }
    }

    var displayTitle: String {
        switch self {
        case .transcriptBlock: L("Transcript block")
        case .userMessage: L("User message")
        case .assistantMessage: L("Assistant response")
        case .toolCall: L("Tool requested")
        case .toolResult: L("Tool result recorded")
        case .turnStarted: L("Turn started")
        case .turnCompleted: L("Turn completed")
        case .turnAborted: L("Turn ended early")
        }
    }

    var icon: String {
        switch self {
        case .transcriptBlock: "text.alignleft"
        case .userMessage: "person.crop.circle"
        case .assistantMessage: "bubble.left"
        case .toolCall: "wrench.and.screwdriver"
        case .toolResult: "doc.text"
        case .turnStarted: "play.circle"
        case .turnCompleted: "checkmark.circle"
        case .turnAborted: "stop.circle"
        }
    }
}
