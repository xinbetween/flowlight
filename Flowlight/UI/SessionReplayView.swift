import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct AgentSessionsPage: View {
    @EnvironmentObject private var replay: ReplayService
    @AppStorage private var defaultAccessOffered: Bool
    #if !APP_STORE
    @State private var requestsDefaultAccess = false
    #endif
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
        #if !APP_STORE
        .alert(L("Allow access to %@ sessions?", replay.layout.displayName), isPresented: $requestsDefaultAccess) {
            Button(L("Allow Read Access")) { replay.approveDefaultFolder() }
            Button(L("Not now"), role: .cancel) {}
        } message: {
            Text(ReplayFolderPicker.defaultAccessMessage(using: replay))
        }
        #endif
    }

    private func offerDefaultAccess() {
        guard replay.layout.hasDefaultFolder, !defaultAccessOffered,
              !replay.isAddingFolder, replay.defaultAccess == .unapproved else { return }
        requestDefaultAccess()
    }

    private func requestDefaultAccess() {
        guard !replay.isAddingFolder else { return }
        defaultAccessOffered = true
        #if APP_STORE
        ReplayFolderPicker.chooseDefault(using: replay)
        #else
        if replay.defaultAccess == .needsFolder {
            ReplayFolderPicker.chooseDefault(using: replay)
        } else {
            requestsDefaultAccess = true
        }
        #endif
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
        #if APP_STORE
        chooseDefault(using: replay)
        #else
        if replay.defaultAccess == .needsFolder {
            chooseDefault(using: replay)
        } else {
            replay.approveDefaultFolder()
        }
        #endif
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
    var onShowAll: (() -> Void)? = nil
    var onRequestAccess: (() -> Void)? = nil
    var onShowSettings: (() -> Void)? = nil
    var select: (ReplaySessionRoute) -> Void
    @State private var visibleCount = 8

    private var isPreview: Bool { onShowAll != nil }

    var body: some View {
        let ordered = replay.sessions.filter(\.isLive) + replay.sessions.filter { !$0.isLive }
        let sessions = ordered.prefix(isPreview ? 3 : visibleCount)
        VStack(alignment: .leading, spacing: Spacing.s) {
            HStack {
                Text(isPreview ? L("Recent sessions") : L("Sessions"))
                    .font(.headline).accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("agents.sessions")
                Spacer()
                if let onShowAll {
                    Button(L("All sessions"), action: onShowAll).buttonStyle(.link)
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
            if sessions.isEmpty {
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
            } else {
                LazyVStack(spacing: 0) {
                    ForEach(sessions, id: \.route) { session in
                        sessionRow(session)
                        if session.route != sessions.last?.route { Divider().padding(.leading, 34) }
                    }
                }
                if !isPreview && visibleCount < ordered.count {
                    Button(L("Show more sessions")) { visibleCount += 8 }.buttonStyle(.link)
                }
            }
        }
    }

    private func sessionRow(_ session: ReplaySessionSummary) -> some View {
        Button { select(session.route) } label: {
            HStack(spacing: Spacing.m) {
                Image(systemName: "play.rectangle").foregroundStyle(FL.accent)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: Spacing.s) {
                        Text(session.replayTitle(for: replay.layout)).font(.callout.weight(.semibold)).lineLimit(2)
                        if session.isLive { ReplayLiveBadge() }
                    }
                    if session.metadata?.title != nil {
                        Text(session.replayDateTitle(for: replay.layout)).font(.caption).foregroundStyle(.secondary)
                    }
                    Label(session.sourceName, systemImage: "folder")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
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

    @State private var events: [ReplayEvent] = []
    @State private var relationships = ReplayRelationshipGraph()
    @State private var callPairs: [ReplayCallPair] = []
    @State private var dayStarts: Set<Int> = []
    @State private var selectedIndex = 0
    @State private var playing = false
    @State private var followingLive = false
    @State private var isLoading = true
    @State private var loadID = UUID()
    @State private var retryID = UUID()
    @State private var displayedRevision: UUID?
    @State private var displayedWindowStart = 0
    @State private var showsGraph = true
    @State private var graphMode = GraphMode.execution
    @State private var relationshipPresentation = ReplayRelationshipsView.Presentation.graph
    @State private var stepQuery = ""
    @State private var searchEntries: [ReplayStepSearch.Entry] = []
    @State private var matchingSteps: [Int] = []
    @FocusState private var stepSearchFocused: Bool

    private var isSearchingSteps: Bool { !stepQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private enum GraphMode: Hashable { case execution, relationships }

    private struct SnapshotKey: Equatable {
        let revision: UUID
        let eventWindowStart: Int
        let eventCount: Int
        let pending: Bool
        let retry: UUID
    }

    private var session: ReplaySessionSummary? {
        // The injected service belongs to the open agent detail. Match the source and session together
        // in this index, even when another agent has a session with the same ID.
        replay.sessions.first { $0.route == route }
    }

    var body: some View {
        Group {
            if let session {
                if session.isPendingUpdate || displayedRevision != session.sourceRevision || isLoading && events.isEmpty {
                    ProgressView(L("Loading recorded events…"))
                } else if events.isEmpty {
                    if session.eventCount == 0 {
                        ContentUnavailableView(L("No recorded events"), systemImage: "clock.arrow.circlepath")
                    } else {
                        ContentUnavailableView {
                            Label(L("Could not load recorded events"), systemImage: "clock.badge.exclamationmark")
                        } actions: {
                            Button(L("Retry")) { retryID = UUID() }
                        }
                    }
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
            if displayedRevision != session.sourceRevision {
                events = []
                searchEntries = []
                updateStepSearch()
                callPairs = []
                relationships = ReplayRelationshipGraph()
                dayStarts = []
                selectedIndex = 0
                playing = false
                followingLive = false
                displayedRevision = session.sourceRevision
                displayedWindowStart = session.eventWindowStart
            } else if displayedWindowStart != session.eventWindowStart {
                let dropped = max(0, session.eventWindowStart - displayedWindowStart)
                let retained = min(dropped, events.count)
                events.removeFirst(retained)
                searchEntries.removeFirst(retained)
                dayStarts = Set(dayStarts.compactMap { $0 >= retained ? $0 - retained : nil })
                if !events.isEmpty { dayStarts.insert(0) }
                selectedIndex = max(0, selectedIndex - retained)
                displayedWindowStart = session.eventWindowStart
                rebuildRelationships(totalCount: session.eventCount)
                updateStepSearch()
            }
            await loadNewEvents(session)
        }
        .task(id: playing) {
            guard playing else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard session != nil, selectedIndex < events.count - 1 else { playing = false; return }
                selectedIndex += 1
            }
        }
        .onChange(of: session?.isLive) { _, live in
            if live != true { followingLive = false }
        }
        .onDisappear { loadID = UUID(); playing = false; followingLive = false }
    }

    private func timeline(_ session: ReplaySessionSummary) -> some View {
        let position = min(max(0, selectedIndex), events.count - 1)
        let event = events[position]
        return VStack(alignment: .leading, spacing: Spacing.m) {
            sessionHeader(session)
            if session.eventWindowStart > 0 {
                Label(L("Showing the latest %lld events. Earlier events remain in the source file.", session.eventCount),
                      systemImage: "clock.arrow.circlepath")
                    .font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("replay.retained-window")
            }
            playbackControls(session, position: position)

            GeometryReader { geometry in
                let compact = geometry.size.height < 500 || geometry.size.width < 780
                VStack(alignment: .leading, spacing: compact ? Spacing.s : Spacing.m) {
                    if showsGraph {
                        graphPanel(session, position: position, compact: compact)
                            .frame(height: graphPanelHeight(available: geometry.size.height, compact: compact))
                    }
                    timelineSplit(session, event: event, position: position)
                }
            }
        }
    }

    private func graphPanelHeight(available: CGFloat, compact: Bool) -> CGFloat {
        let preferred: CGFloat
        switch graphMode {
        case .execution: preferred = compact ? 168 : 225
        case .relationships: preferred = compact ? 177 : 285
        }
        return min(preferred, available * (compact ? 0.42 : 0.55))
    }

    private func graphPanel(_ session: ReplaySessionSummary, position: Int, compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            Picker(L("Graph view"), selection: $graphMode) {
                Text(L("Execution flow")).tag(GraphMode.execution)
                Text(L("Relationships")).tag(GraphMode.relationships)
            }
            .labelsHidden().compactSegmentedPicker()
            .accessibilityIdentifier("replay.graph-mode")

            switch graphMode {
            case .execution:
                ScrollView {
                    ReplayStepGraph(events: events, position: position, totalCount: session.eventCount,
                                    callPairs: callPairs, select: selectStep, compact: compact)
                }
            case .relationships:
                ReplayRelationshipsView(graph: relationships, position: position, loadedCount: events.count,
                                        totalCount: session.eventCount, select: selectStep, compact: compact,
                                        presentation: $relationshipPresentation)
            }
        }
    }

    private func timelineSplit(_ session: ReplaySessionSummary, event: ReplayEvent, position: Int) -> some View {
        HSplitView {
            VStack(alignment: .leading, spacing: 0) {
                stepSearchField
                HStack {
                    if isSearchingSteps {
                        Text(matchingSteps.count == 1 ? L("1 match") : L("%lld matches", matchingSteps.count))
                    } else {
                        Text(L("Event"))
                    }
                    Spacer()
                    Text(L("Recorded at"))
                }
                .font(.caption.weight(.medium)).foregroundStyle(FL.muted)
                .padding(.horizontal, Spacing.m).padding(.vertical, Spacing.s)
                Divider()
                if isSearchingSteps {
                    stepSearchResults
                } else {
                    eventList(session)
                }
            }
            .frame(minWidth: 290, maxWidth: .infinity, maxHeight: .infinity)
            ScrollView {
                eventDetail(event, position: position, pairs: callPairs)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(Spacing.m)
            }
            .id(event.id)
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
                    if !playing && position == events.count - 1 { selectedIndex = 0 }
                    playing.toggle()
                }.disabled(events.count < 2)
                playbackButton(L("Next event"), icon: "forward.end.fill", id: "replay.next") { step(1) }
                    .disabled(position == events.count - 1)
                if events.count > 1 {
                    // A step parameter gives the macOS slider a tick for each event.
                    // Round the continuous position here to keep selection on whole events.
                    Slider(value: Binding(get: { Double(position) }, set: { value in
                        selectStep(Int(value.rounded()))
                    }), in: 0...Double(events.count - 1)) { Text(L("Event position")) }
                        .labelsHidden()
                        .accessibilityIdentifier("replay.scrubber")
                } else {
                    Spacer()
                }
                Text(L("Event %lld of %lld", position + 1, events.count)).monospacedDigit().font(.caption)
                    .accessibilityIdentifier("replay.position")
                if session.isLive {
                    Toggle(isOn: Binding(get: { followingLive }, set: { follow in
                        followingLive = follow
                        if follow {
                            playing = false
                            selectedIndex = events.count - 1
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
            HStack(alignment: .firstTextBaseline, spacing: Spacing.m) {
                Text(L("Transcript playback. Nearby traffic links open retained Flowlight records."))
                    .font(.caption).foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Button {
                    showsGraph.toggle()
                } label: {
                    Label(showsGraph ? L("Hide graph") : L("Show graph"), systemImage: "point.3.connected.trianglepath.dotted")
                }
                .controlSize(.small)
                .fixedSize()
                .accessibilityIdentifier("replay.graph-toggle")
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
                .onChange(of: stepQuery) { _, _ in updateStepSearch() }
                .onSubmit {
                    if let first = matchingSteps.first { openSearchResult(first) }
                }
                .onExitCommand {
                    if isSearchingSteps { stepQuery = "" }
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
        .padding(.horizontal, Spacing.m).padding(.top, Spacing.s)
    }

    private var stepSearchResults: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 2) {
                if matchingSteps.isEmpty {
                    Text(L("No matching steps"))
                        .font(.callout).foregroundStyle(.secondary).padding(Spacing.m)
                }
                ForEach(matchingSteps, id: \.self) { index in
                    if events.indices.contains(index) {
                        eventRow(index, isResult: true)
                    }
                }
            }
            .padding(.trailing, Spacing.s)
        }
        .id(stepQuery)
    }

    private func updateStepSearch() {
        matchingSteps = isSearchingSteps
            ? ReplayStepSearch.matches(stepQuery, in: searchEntries, stepLabel: L("Step %lld", 0)) : []
    }

    private func openSearchResult(_ index: Int) {
        stepQuery = ""
        matchingSteps = []
        stepSearchFocused = false
        selectStep(index)
    }

    private func makeSearchEntry(_ event: ReplayEvent) -> ReplayStepSearch.Entry {
        var fields = [event.kind.displayTitle, event.kind.rawValue]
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
                    ForEach(events.indices, id: \.self) { index in
                        let event = events[index]
                        if dayStarts.contains(index), let date = event.timestamp {
                            Text(date.formatted(date: .complete, time: .omitted))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(FL.muted)
                                .padding(.horizontal, Spacing.m)
                                .padding(.top, Spacing.s)
                                .accessibilityAddTraits(.isHeader)
                                .accessibilityIdentifier("replay.timeline-date.\(index + 1)")
                        }
                        eventRow(index).id(index)
                    }
                    if events.count < session.eventCount {
                        if isLoading {
                            ProgressView(L("Loading recorded events…")).controlSize(.small).padding(Spacing.s)
                        } else {
                            Button(L("Retry loading events")) { retryID = UUID() }
                                .buttonStyle(.link).padding(Spacing.s)
                        }
                    }
                }
                .padding(.trailing, Spacing.s)
            }
            .task(id: selectedIndex) { [index = selectedIndex] in
                await Task.yield()
                guard !Task.isCancelled else { return }
                reader.scrollTo(index, anchor: .center)
            }
            .onScrollGeometryChange(for: CGFloat.self, of: { $0.containerSize.height }) { _, _ in
                reader.scrollTo(selectedIndex, anchor: .center)
            }
        }
    }

    private func eventRow(_ index: Int, isResult: Bool = false) -> some View {
        let event = events[index]
        return Button {
            if isResult { openSearchResult(index) } else { selectStep(index) }
        } label: {
            HStack(spacing: Spacing.s) {
                Image(systemName: event.kind.icon).frame(width: 18).foregroundStyle(FL.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text(event.kind.displayTitle).font(.callout.weight(.medium))
                    if isResult {
                        let entity = event.stepMetadata?.entities?.first?.label ?? event.stepMetadata?.builtInTool?.rawValue
                        Text(entity.map { L("Step %lld · %@", index + 1, $0) } ?? L("Step %lld", index + 1))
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
        .accessibilityIdentifier("replay.\(isResult ? "search.result" : "timeline.step").\(index + 1)")
    }

    private func eventDetail(_ event: ReplayEvent, position: Int, pairs: [ReplayCallPair]) -> some View {
        let counterpart = pairs.lazy.compactMap { $0.counterpart(of: position) }.first
        return VStack(alignment: .leading, spacing: Spacing.m) {
            VStack(alignment: .leading, spacing: 4) {
                Text(L("Step %lld", position + 1)).font(.caption).foregroundStyle(.secondary)
                Label(event.kind.displayTitle, systemImage: event.kind.icon)
                    .font(.headline).accessibilityAddTraits(.isHeader)
                Text(event.fullTimestampLabel).font(.caption).foregroundStyle(FL.muted)
                    .monospacedDigit().accessibilityIdentifier("replay.event-timestamp")
            }
            if let metadata = event.stepMetadata, !metadata.findings.isEmpty {
                securityFindings(metadata.findings)
            }
            if let session, event.kind == .userMessage || event.kind == .assistantMessage
                || event.kind == .toolCall || event.kind == .toolResult || event.kind == .transcriptBlock {
                ReplayRecordedContent(route: route, revision: session.sourceRevision, stepID: event.id,
                                      pairedStepID: counterpart.map { events[$0].id }, pairedPosition: counterpart,
                                      isMessage: event.kind == .userMessage || event.kind == .assistantMessage)
            }
            if !trafficIdentities.isEmpty, let session, let timestamp = event.timestamp,
               event.kind == .toolCall || event.kind == .toolResult {
                let own = event.stepMetadata?.entities ?? []
                let paired = counterpart.map { events[$0].stepMetadata?.entities ?? [] } ?? []
                let directLabels = Set(own.filter { $0.kind == .domain }.map(\.label))
                let labels = directLabels.isEmpty ? Set(paired.filter { $0.kind == .domain }.map(\.label)) : directLabels
                if !labels.isEmpty {
                    ReplayNearbyEvidence(route: route, revision: session.sourceRevision, stepID: event.id,
                                         time: timestamp, labels: labels, identities: trafficIdentities)
                }
            }
            if replay.layout == .codex, !trafficIdentities.isEmpty,
               let session, session.metadata?.modelProvider == "openai", let time = event.timestamp,
               event.kind == .userMessage || event.kind == .assistantMessage,
               SidebarItem.availableCases.contains(.inspect) {
                ReplayNearbyModelExchange(stepID: event.id, time: time, identities: trafficIdentities)
            }
            if let counterpart {
                let title = event.kind == .toolCall ? L("Result · Step %lld", counterpart + 1)
                    : L("Call · Step %lld", counterpart + 1)
                Button { selectStep(counterpart) } label: {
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
            if let turn = recordedTurnNumber(for: event) {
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

    private func recordedTurnNumber(for event: ReplayEvent) -> Int? {
        guard let turnID = event.turnID else { return nil }
        var seen: Set<String> = []
        for candidate in events {
            guard candidate.kind == .turnStarted, let id = candidate.turnID else { continue }
            seen.insert(id)
            if id == turnID { return seen.count }
        }
        return nil
    }

    private func rebuildRelationships(totalCount: Int) {
        let pairs = ReplayCallPair.recorded(in: events, totalCount: totalCount, windowStart: displayedWindowStart)
        callPairs = pairs
        relationships = ReplayRelationshipGraph(events: events, pairs: pairs)
    }

    private func selectStep(_ index: Int) {
        guard events.indices.contains(index) else { return }
        playing = false
        followingLive = false
        selectedIndex = index
    }

    private func playbackButton(_ title: String, icon: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Label(title, systemImage: icon).labelStyle(.iconOnly) }
            .help(title).accessibilityLabel(title).accessibilityIdentifier(id)
    }

    private func step(_ delta: Int) {
        selectStep(min(events.count - 1, max(0, selectedIndex + delta)))
    }

    @MainActor private func loadNewEvents(_ snapshot: ReplaySessionSummary) async {
        let offset = events.count
        let limit = snapshot.eventCount - offset
        guard limit > 0 else { isLoading = false; return }
        let request = UUID()
        loadID = request
        isLoading = true
        let page = await replay.events(for: route, offset: offset, limit: limit,
                                       expectedSourceRevision: snapshot.sourceRevision,
                                       expectedWindowStart: snapshot.eventWindowStart)
        guard !Task.isCancelled, loadID == request, session?.sourceRevision == snapshot.sourceRevision,
              session?.eventWindowStart == snapshot.eventWindowStart else { return }
        isLoading = false
        guard !page.isEmpty else { return }
        events.append(contentsOf: page)
        searchEntries.append(contentsOf: page.map(makeSearchEntry))
        updateStepSearch()
        rebuildRelationships(totalCount: session?.eventCount ?? 0)
        let calendar = Calendar.autoupdatingCurrent
        var priorDay = events[..<offset].reversed().lazy.compactMap(\.timestamp).first.map { calendar.startOfDay(for: $0) }
        for index in offset..<events.count {
            guard let timestamp = events[index].timestamp else { continue }
            let day = calendar.startOfDay(for: timestamp)
            if day != priorDay { dayStarts.insert(index) }
            priorDay = day
        }
        if let returnID = nav.replayReturnStepID, let index = events.firstIndex(where: { $0.id == returnID }) {
            selectedIndex = index
            nav.replayReturnStepID = nil
        } else if followingLive {
            selectedIndex = events.count - 1
        }
    }
}

private struct ReplayRecordedContent: View {
    @EnvironmentObject private var replay: ReplayService
    let route: ReplaySessionRoute
    let revision: UUID
    let stepID: String
    let pairedStepID: String?
    let pairedPosition: Int?
    let isMessage: Bool

    @State private var expanded = false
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
            Label(L("Recorded content"), systemImage: "doc.text")
                .font(.callout.weight(.medium))
                .accessibilityIdentifier("replay.recorded-content")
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
        case .arguments: L("Arguments")
        case .result: L("Result")
        case .requestedFiles: L("Requested file changes")
        case .reportedFiles: L("Reported file changes")
        }
    }
}

/// Codex conversation items do not carry Flowlight exchange IDs. A preview is offered only
/// for a single retained, directly attributed OpenAI model exchange in the displayed window.
struct ReplayNearbyModelExchange: View {
    @EnvironmentObject private var monitor: TrafficMonitor
    @EnvironmentObject private var nav: AppNavigation
    @EnvironmentObject private var focus: FocusStore
    let stepID: String
    let time: Date
    let identities: [String]

    struct Scope: Equatable, Sendable {
        let focus: FocusScope
        let apps: [String]
        let interval: DateInterval

        func candidate(in db: TrafficDatabase) throws -> HTTPExchange? {
            guard !apps.isEmpty else { return nil }
            let exchanges = try db.exchanges(since: interval.start, limit: 128, focus: focus, apps: apps,
                                             inspectionOnly: true, until: interval.end)
            guard exchanges.count < 128 else { return nil }
            let matches = exchanges.filter { exchange in
                guard exchange.id != nil, exchange.note == nil, exchange.method == "POST",
                      let provider = exchange.llm?.provider,
                      provider == .openAIChat || provider == .openAIResponses else { return false }
                let path = exchange.path.prefix { $0 != "?" }
                switch exchange.host {
                case "api.openai.com": return path == "/v1/responses" || path == "/v1/chat/completions"
                case "chatgpt.com": return path == "/backend-api/codex/responses"
                default: return false
                }
            }
            return matches.count == 1 ? matches.first : nil
        }

        func detail(in db: TrafficDatabase, matching selected: HTTPExchange) throws -> Detail? {
            guard let retained = try candidate(in: db), retained == selected, let id = retained.id,
                  let bodies = try db.exchangeBodies(id: id) else { return nil }
            func contentType(in headers: [HTTPHeader]) -> String? {
                headers.first { $0.name.caseInsensitiveCompare("Content-Type") == .orderedSame }?.value
            }
            // The shared content_type column is request-first. Use the retained response header and
            // withhold the response preview when its MIME is unknown (including a redacted header).
            return Detail(request: CodexReplayExcerpt.httpBody(bodies.request, isTruncated: retained.requestTruncated,
                                                                contentType: contentType(in: retained.requestHeaders) ?? "application/json"),
                          response: CodexReplayExcerpt.httpBody(bodies.response, isTruncated: retained.responseTruncated,
                                                                 contentType: contentType(in: retained.responseHeaders) ?? ""),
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
        let removalRevision: UInt64
    }

    @State private var removalRevision: UInt64 = 0
    @State private var match: HTTPExchange?
    @State private var matchKey: MatchKey?
    @State private var expanded = false
    @State private var detail: Detail?
    @State private var finished = false

    var body: some View {
        let scope = Scope(focus: focus.scope, apps: identities, interval: replayTrafficWindow(around: time))
        let key = MatchKey(scope: scope, removalRevision: removalRevision)
        VStack(alignment: .leading, spacing: Spacing.s) {
            if let match, matchKey == key {
                DisclosureGroup(isExpanded: $expanded) {
                    if expanded {
                        VStack(alignment: .leading, spacing: Spacing.s) {
                            Text(L("Same agent and model provider within 30 seconds. Step attribution is unverified."))
                                .font(.caption).foregroundStyle(.secondary)
                            if let detail {
                                if let status = detail.status {
                                    LabeledContent(L("HTTP status"), value: status.formatted())
                                }
                                if detail.mocked {
                                    Text(L("Mocked response")).font(.caption).foregroundStyle(.secondary)
                                }
                                bodyPreview(detail.request, title: L("Request payload"), id: "replay.model-request")
                                bodyPreview(detail.response, title: L("Response payload"), id: "replay.model-response")
                            } else if finished {
                                Text(L("The retained exchange is no longer available."))
                                    .font(.caption).foregroundStyle(.secondary)
                            } else {
                                ProgressView(L("Loading captured exchange…")).controlSize(.small)
                            }
                            Button {
                                nav.replayReturnStepID = stepID
                                nav.showInspect(appIDs: scope.apps, appName: L("Codex"), host: match.host,
                                                hostIncludesSubdomains: false, interval: scope.interval)
                            } label: {
                                Label(L("Nearby in Inspect"), systemImage: "arrow.up.right.square")
                            }
                            .buttonStyle(.link)
                            .accessibilityIdentifier("replay.model-inspect")
                        }
                        .padding(.top, Spacing.s)
                        .task(id: key) { await loadDetail(key, match: match) }
                    }
                } label: {
                    Label(L("Nearby model exchange"), systemImage: "arrow.left.arrow.right")
                        .font(.callout.weight(.medium))
                        .accessibilityIdentifier("replay.model-exchange")
                }
            }
        }
        .task(id: key) {
            // Debounce step and focus changes, but revalidate immediately after committed removals.
            if matchKey?.scope != scope {
                do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
            }
            let result = await read { db in try scope.candidate(in: db) }
            guard !Task.isCancelled, monitor.db.exchangeRemovalRevision == key.removalRevision else { return }
            if matchKey?.scope != scope || match != result { expanded = false }
            detail = nil
            finished = false
            match = result
            matchKey = key
        }
        .onReceive(monitor.db.exchangeRemovalRevisions.receive(on: DispatchQueue.main)) { revision in
            guard revision != removalRevision else { return }
            detail = nil
            removalRevision = revision
        }
        .onChange(of: expanded) { _, isExpanded in if !isExpanded { detail = nil } }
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

    private func loadDetail(_ key: MatchKey, match: HTTPExchange) async {
        detail = nil
        finished = false
        let scope = key.scope
        let result = await read { db in try scope.detail(in: db, matching: match) }
        guard !Task.isCancelled, expanded, matchKey == key,
              monitor.db.exchangeRemovalRevision == key.removalRevision else { return }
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

    private struct Scope: Equatable {
        let focus: FocusScope
        let identities: [String]
        let labels: Set<String>
    }

    private struct Link: Identifiable {
        let label: String
        let host: String
        let history: Bool
        let inspect: Bool
        var id: String { label }
    }

    @State private var links: [Link] = []
    @State private var resultScope: Scope?

    var body: some View {
        let scope = Scope(focus: focus.scope, identities: identities, labels: labels)
        VStack(alignment: .leading, spacing: Spacing.s) {
            if resultScope == scope, !links.isEmpty {
                Divider()
                Text(L("Nearby traffic")).font(.caption.weight(.semibold))
                ForEach(links) { link in
                    if links.count > 1 { Text(link.label).font(.caption).foregroundStyle(.secondary) }
                    if link.inspect {
                        Button {
                            nav.replayReturnStepID = stepID
                            nav.showInspect(appIDs: scope.identities, appName: replay.layout.displayName, host: link.host,
                                            hostIncludesSubdomains: false, includeAttributedChildren: true,
                                            interval: interval)
                        } label: {
                            Label(L("Nearby in Inspect"), systemImage: "arrow.up.right.square")
                        }
                        .buttonStyle(.link)
                        .accessibilityIdentifier("replay.nearby-inspect")
                    }
                    if link.history {
                        Button {
                            nav.replayReturnStepID = stepID
                            let filter = TrafficFilter(bundleIDs: scope.identities, includeAttributedChildren: true,
                                                       domain: link.host)
                            nav.showReport(filter: filter, granularity: .second, start: interval.start, end: interval.end)
                        } label: {
                            Label(L("Nearby in History"), systemImage: "arrow.up.right.square")
                        }
                        .buttonStyle(.link)
                        .accessibilityIdentifier("replay.nearby-history")
                    }
                }
                Text(L("Same destination and agent within 30 seconds of this step. Step attribution is unverified."))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .task(id: scope) { await findLinks(scope) }
    }

    private var interval: DateInterval {
        replayTrafficWindow(around: time)
    }

    @MainActor private func findLinks(_ scope: Scope) async {
        links = []
        resultScope = nil
        guard time.timeIntervalSince1970 >= 30, !scope.identities.isEmpty else { return }
        // Debounce rapid scrubbing and use a short local read snapshot for the two destinations.
        do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
        let cancellation = TrafficReadCancellation()
        let interval = interval
        let hasInspect = SidebarItem.availableCases.contains(.inspect)
        let retained = try? await withTaskCancellationHandler {
            try await monitor.db.asyncResult { db in
                try db.readSnapshot(cancellation: cancellation) {
                    let filter = TrafficFilter(bundleIDs: scope.identities, includeAttributedChildren: true, focus: scope.focus)
                    let history = try db.replayHistoryHosts(in: interval, filter: filter)
                    let inspect = hasInspect ? try db.exchanges(since: interval.start, limit: 128,
                        focus: scope.focus, apps: scope.identities, includeAttributedChildren: true,
                        until: interval.end).map(\.host) : []
                    return (history, inspect)
                }
            }
        } onCancel: {
            cancellation.cancel()
        }
        guard let (history, inspect) = retained, !Task.isCancelled else { return }
        let matches = replay.matchingReplayHosts(history + inspect, labels: labels, sessionID: route, revision: revision)
        let historyHosts = Set(history)
        let inspectHosts = Set(inspect)
        links = matches.sorted { $0.key < $1.key }.map { label, host in
            Link(label: label, host: host, history: historyHosts.contains(host), inspect: inspectHosts.contains(host))
        }
        resultScope = scope
    }
}

private struct ReplayStepGraph: View {
    let events: [ReplayEvent]
    let position: Int
    let totalCount: Int
    let callPairs: [ReplayCallPair]
    let select: (Int) -> Void
    let compact: Bool

    private let gap: CGFloat = 21
    private var arcHeight: CGFloat { compact ? 15 : 27 }
    private var cardHeight: CGFloat { compact ? 49 : 66 }
    private var branchHeight: CGFloat { compact ? 37 : 46 }
    private var branchRailHeight: CGFloat { compact ? 7 : 12 }

    private var entities: [ReplayStepEntity] { events[position].stepMetadata?.entities ?? [] }
    private var showsEntityLane: Bool { events.contains { $0.stepMetadata?.entities?.isEmpty == false } }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            HStack {
                if !compact {
                    Text(L("Execution flow")).font(.headline)
                        .accessibilityIdentifier("replay.execution-flow")
                }
                Spacer(minLength: 0)
                HStack(spacing: Spacing.m) {
                    Label(L("Recorded order"), systemImage: "arrow.right")
                    if !callPairs.isEmpty {
                        Label(L("Linked call and result"), systemImage: "link")
                    }
                }
                .font(.caption).foregroundStyle(FL.muted)
            }
            GeometryReader { geometry in
                let availableWidth = geometry.size.width
                let count = min(events.count, max(1, Int((availableWidth + gap) / (112 + gap))))
                let first = min(position / count * count, events.count - count)
                let range = first..<(first + count)
                let width = min(155, max(0, (availableWidth - CGFloat(count - 1) * gap) / CGFloat(count)))
                let spanWidth = CGFloat(count) * width + CGFloat(count - 1) * gap
                VStack(spacing: 0) {
                    HStack(spacing: 0) {
                        ForEach(range, id: \.self) { index in
                            if index != range.lowerBound {
                                Image(systemName: "arrow.right")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(FL.muted)
                                    .frame(width: gap)
                                    .accessibilityHidden(true)
                            }
                            node(index, width: width)
                        }
                    }
                    .padding(.top, arcHeight)
                    .background(alignment: .topLeading) { links(in: range, cardWidth: width) }
                    .frame(maxWidth: .infinity, alignment: .center)
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel(L("Steps %lld through %lld of %lld", range.lowerBound + 1, range.upperBound, totalCount))
                    if showsEntityLane {
                        if entities.isEmpty {
                            Text(L("No recorded entities for this step"))
                                .font(.caption).foregroundStyle(FL.muted)
                                .frame(height: branchHeight)
                        } else {
                            let origin = (availableWidth - spanWidth) / 2
                                + CGFloat(position - first) * (width + gap) + width / 2
                            entityBranch(width: availableWidth, origin: origin)
                        }
                    }
                }
            }
            .frame(height: cardHeight + arcHeight + (showsEntityLane ? branchHeight : 0) + 1)
        }
        .padding(compact ? Spacing.xs : Spacing.m)
        .background(FL.surfaceDeep, in: RoundedRectangle(cornerRadius: Radius.panel))
    }

    private func node(_ index: Int, width: CGFloat) -> some View {
        let event = events[index]
        let active = index == position
        let hasFindings = event.stepMetadata?.findings.isEmpty == false
        let tool = event.stepMetadata?.entities?.first { $0.kind == .tool }?.label
        let shape = RoundedRectangle(cornerRadius: Radius.chip)
        return Button { select(index) } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 4) {
                    Image(systemName: event.kind.icon)
                    Text(L("Step %lld", index + 1)).monospacedDigit()
                    Spacer(minLength: 0)
                    if hasFindings { Image(systemName: "exclamationmark.shield.fill").foregroundStyle(FL.warning) }
                    if active { Image(systemName: "record.circle.fill").foregroundStyle(FL.accent) }
                }
                .font(.caption2.weight(.semibold)).foregroundStyle(FL.muted)
                Text(event.kind.displayTitle)
                    .font(.caption.weight(.semibold)).foregroundStyle(FL.ink)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let tool, !compact {
                    Text(tool).font(.caption2).foregroundStyle(FL.muted).lineLimit(1)
                }
            }
            .padding(.horizontal, Spacing.s)
            .frame(width: width, height: cardHeight, alignment: .leading)
            .background(active ? FL.surface2 : FL.surface, in: shape)
            .overlay { shape.strokeBorder(active ? FL.accent : FL.muted.opacity(0.26), lineWidth: active ? 2 : 1) }
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(L("Step %lld, %@", index + 1, event.kind.displayTitle))
        .accessibilityValue(hasFindings ? L("Potential security findings") : "")
        .accessibilityAddTraits(active ? .isSelected : [])
        .accessibilityIdentifier("replay.graph.step.\(index + 1)")
        .help(event.kind.displayTitle)
    }

    private func entityBranch(width: CGFloat, origin: CGFloat) -> some View {
        let kinds = [ReplayStepEntity.Kind.tool, .mcpServer, .application, .domain]
        let groups = kinds.compactMap { kind -> (kind: ReplayStepEntity.Kind, labels: String)? in
            let labels = entities.filter { $0.kind == kind }.map(\.label)
            return labels.isEmpty ? nil : (kind, labels.joined(separator: ", "))
        }
        let spacing: CGFloat = 8
        let cardWidth = min(218, max(0, (width - CGFloat(groups.count - 1) * spacing) / CGFloat(groups.count)))
        let leading = (width - CGFloat(groups.count) * cardWidth - CGFloat(groups.count - 1) * spacing) / 2
        let centers = groups.indices.map { leading + CGFloat($0) * (cardWidth + spacing) + cardWidth / 2 }
        return VStack(spacing: 0) {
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
                context.stroke(path, with: .color(FL.muted), style: StrokeStyle(lineWidth: 1, dash: [3, 2]))
            }
            .frame(height: branchRailHeight)
            .accessibilityHidden(true)
            HStack(spacing: spacing) {
                ForEach(groups.indices, id: \.self) { index in
                    let group = groups[index]
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(group.kind.displayTitle).font(.caption2).foregroundStyle(FL.muted)
                            Text(group.labels).font(.caption.weight(.medium)).foregroundStyle(FL.ink)
                                .lineLimit(1).truncationMode(.middle)
                        }
                    } icon: {
                        Image(systemName: group.kind.icon).font(.caption).foregroundStyle(FL.accent)
                    }
                    .padding(.horizontal, Spacing.s)
                    .frame(width: cardWidth, height: branchHeight - branchRailHeight, alignment: .leading)
                    .background(FL.surface, in: RoundedRectangle(cornerRadius: Radius.chip))
                    .help(group.labels)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("\(group.kind.displayTitle): \(group.labels)")
                    .accessibilityIdentifier("replay.graph.entity.\(index)")
                }
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func links(in range: Range<Int>, cardWidth: CGFloat) -> some View {
        let visible = callPairs.filter { range.contains($0.call) && range.contains($0.result) }
        return Canvas { context, _ in
            for (lane, pair) in visible.enumerated() {
                let x1 = CGFloat(pair.call - range.lowerBound) * (cardWidth + gap) + cardWidth / 2
                let x2 = CGFloat(pair.result - range.lowerBound) * (cardWidth + gap) + cardWidth / 2
                let height = arcHeight - 1
                let top = CGFloat(2 + lane * 5)
                let active = pair.counterpart(of: position) != nil
                let color = active ? FL.accent : FL.muted
                var path = Path()
                path.move(to: CGPoint(x: x1, y: height))
                path.addQuadCurve(to: CGPoint(x: x2, y: height),
                                  control: CGPoint(x: (x1 + x2) / 2, y: 2 * top - height))
                context.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: active ? 2 : 1.25, dash: [4, 3]))
            }
        }
        .frame(height: arcHeight)
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }
}

extension ReplayStepEntity.Kind {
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

private extension ReplayEvent {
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
