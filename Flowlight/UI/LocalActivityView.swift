import SwiftUI

struct LocalActivityView: View {
    @EnvironmentObject private var monitor: TrafficMonitor
    @EnvironmentObject private var nav: AppNavigation
    @EnvironmentObject private var focus: FocusStore

    let agentID: String
    let agentName: String
    let observedIdentities: [String]
    let replay: ReplayService?

    @State private var loadedScope: LocalActivityScope?
    @State private var investigation: LocalActivityInvestigation?
    @State private var loadFailed = false
    @State private var inspectLookup: InspectLookup?
    @State private var inspectLink: LocalActivityInspectLink?
    @State private var inspectFailed = false
    @State private var staleLink = false
    @State private var opening: Task<Void, Never>?
    @FocusState private var focusedEvent: LocalActivityRowID?

    private struct LoadKey: Equatable {
        let scope: LocalActivityScope
        let revision: Int
    }

    private struct InspectLookup: Equatable, Sendable {
        let scope: LocalActivityScope
        let host: String
        let interval: DateInterval

        func link(in db: TrafficDatabase, exchangeID: Int64? = nil) throws -> LocalActivityInspectLink? {
            let rows = try db.replayInspectRows(in: interval, focus: scope.focus, apps: scope.identities,
                                               host: host, includeAttributedChildren: true, limit: 1, exchangeID: exchangeID)
            return rows.first.map { LocalActivityInspectLink(exchangeID: $0.id, host: host, interval: interval) }
        }
    }

    private struct InspectLoadKey: Equatable {
        let lookup: InspectLookup?
        let revision: Int
    }

    private enum Event: Identifiable {
        case alert(AlertRecord)
        case traffic(LocalActivityTraffic)
        case replay, launch, file

        var id: LocalActivityRowID {
            switch self {
            case .alert(let alert): .alert(alert.id)
            case .traffic(let traffic): .traffic(traffic.id)
            case .replay: .demoReplay
            case .launch: .demoLaunch
            case .file: .demoFile
            }
        }

        var time: Date {
            switch self {
            case .alert(let alert): alert.timestamp
            case .traffic(let traffic): traffic.id.start
            case .replay: DemoData.localActivityTime.addingTimeInterval(-8)
            case .launch: DemoData.localActivityTime.addingTimeInterval(-6)
            case .file: DemoData.localActivityTime.addingTimeInterval(-5)
            }
        }

        var symbol: String {
            switch self {
            case .alert: "exclamationmark.triangle"
            case .traffic: "arrow.up.right"
            case .replay: "clock.arrow.circlepath"
            case .launch: "terminal"
            case .file: "doc"
            }
        }

        var tint: Color {
            switch self {
            case .alert: FL.critical
            case .traffic: FL.sent
            case .replay: FL.tool
            case .launch, .file: FL.replayAgent
            }
        }

        var title: String {
            switch self {
            case .alert: L("Flowlight raised the upload alert")
            case .traffic(let traffic):
                L("%@ sent %@", traffic.process.isEmpty ? traffic.id.bundleID : traffic.process,
                  ByteCountFormatter.string(fromByteCount: traffic.bytesOut, countStyle: .file))
            case .replay: L("Replay step %lld requested a shell tool", 27)
            case .launch: L("Codex launched curl")
            case .file: L("curl opened build-output.zip")
            }
        }

        func provenance(synthetic: Bool) -> String {
            switch self {
            case .alert: L("Saved alert")
            case .traffic(let traffic):
                if synthetic { L("Attributed flow") }
                else if traffic.id.parent.isEmpty { L("Direct traffic") }
                else { L("Attributed child traffic") }
            case .replay: L("Nearby in time")
            case .launch: L("Process ancestry")
            case .file: L("Same process")
            }
        }

        func description(synthetic: Bool) -> String {
            switch self {
            case .alert:
                if synthetic { L("First observed contact with this destination in the example.") }
                else { L("The saved alert describes a pattern of outbound traffic.") }
            case .traffic(let traffic):
                if synthetic { L("HTTPS connection to %@.", "\(traffic.destination):443") }
                else { L("%@ · %@ traffic bucket", traffic.destination, traffic.id.granularity.title) }
            case .replay: L("The recording reports a tool request. The process that ran it is unknown.")
            case .launch: L("The example process record identifies curl as a child of Codex.")
            case .file: L("The example records a file open. File contents and upload contents are unavailable.")
            }
        }

        var accessibilitySuffix: String {
            switch self {
            case .alert: "alert"
            case .traffic: "traffic"
            case .replay: "replay"
            case .launch: "launch"
            case .file: "file"
            }
        }
    }

    private var scope: LocalActivityScope {
        .init(identities: LocalActivityScope.identities(for: agentID, observed: observedIdentities),
              alertID: nav.localActivityAlertID ?? exampleAlertID, focus: focus.scope)
    }

    private var exampleAlertID: AlertRecord.ID? {
        AgentCatalog.sameAgentIdentity(agentID, "codex") ? monitor.localActivityDemoAlertID : nil
    }

    private var lookupRevision: LoadKey { .init(scope: scope, revision: monitor.dataVersion) }

    var body: some View {
        GeometryReader { viewport in
            ScrollView {
                Group {
                    if loadedScope != scope {
                        ProgressView(L("Loading local activity…"))
                    } else if loadFailed {
                        ContentUnavailableView(L("Could not load local activity"), systemImage: "exclamationmark.triangle")
                    } else if let investigation {
                        activity(investigation, width: max(0, viewport.size.width - 2 * Spacing.l))
                    } else {
                        ContentUnavailableView(L("No upload alert in this scope"), systemImage: "list.bullet.rectangle",
                                               description: Text(L("Open an upload alert from Alerts to investigate its retained activity.")))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .padding(Spacing.l)
            }
        }
        .accessibilityIdentifier("local-activity.page")
        .task(id: lookupRevision) { await load(lookupRevision) }
        .task {
            if exampleAlertID != nil { monitor.prepareLocalActivityDemoReplay() }
        }
        .onDisappear { opening?.cancel() }
        .onChange(of: scope) {
            opening?.cancel()
            staleLink = false
        }
        .onChange(of: nav.localActivityRowID) {
            opening?.cancel()
            staleLink = false
        }
    }

    private func activity(_ investigation: LocalActivityInvestigation, width: CGFloat) -> some View {
        let example = investigation.alert.id == exampleAlertID && scope.focus.isEmpty
        let events = events(for: investigation, example: example)
        let selected = selectedEvent(in: events)
        let layout = width >= 800 ? AnyLayout(HStackLayout(alignment: .top, spacing: Spacing.l))
                                  : AnyLayout(VStackLayout(alignment: .leading, spacing: Spacing.l))
        let inspectorWidth = width >= 800 ? min(380, width * 0.4) : nil
        return VStack(alignment: .leading, spacing: Spacing.l) {
            alertBanner(investigation, example: example)
            layout {
                timeline(investigation, events: events, selected: selected.id, example: example)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                inspector(selected, investigation: investigation, example: example)
                    .frame(width: inspectorWidth)
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("local-activity.evidence")
            if !example {
                Label(L("Process launches and file access are unavailable in local activity."), systemImage: "lock")
                    .font(.caption).foregroundStyle(FL.muted)
            }
        }
    }

    private func alertBanner(_ investigation: LocalActivityInvestigation, example: Bool) -> some View {
        let alert = investigation.alert
        return Button { nav.localActivityRowID = .alert(alert.id) } label: {
            HStack(alignment: .top, spacing: Spacing.m) {
                marker("exclamationmark.triangle", tint: FL.critical, size: 34)
                VStack(alignment: .leading, spacing: Spacing.xs) {
                    Text(example ? L("Unusual upload to %@", DemoData.localActivityHost) : AnomalyEngine.Kind.agentExfiltration.title)
                        .font(.title3.weight(.semibold))
                    if investigation.includesAlertDetail, !alert.detail.isEmpty {
                        Text(alert.detail).font(.callout).foregroundStyle(FL.muted)
                    }
                    if alert.id == exampleAlertID {
                        Label(L("Synthetic example"), systemImage: "flask").font(.caption.weight(.medium))
                    }
                }
                Spacer(minLength: 0)
                Text(alert.timestamp, format: .dateTime.month(.abbreviated).day().hour().minute().second())
                    .font(.caption.monospacedDigit()).foregroundStyle(FL.muted)
            }
            .padding(Spacing.m)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(FL.critical.opacity(0.08), in: RoundedRectangle(cornerRadius: Radius.card))
            .overlay(RoundedRectangle(cornerRadius: Radius.card).strokeBorder(FL.critical.opacity(0.22)))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("local-activity.alert")
    }

    private func timeline(_ investigation: LocalActivityInvestigation, events: [Event], selected: LocalActivityRowID,
                          example: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            sectionHeader(L("Evidence timeline"), subtitle: example
                          ? L("Recording, device activity, and outbound traffic in the example")
                          : L("Retained outbound traffic in the hour before the alert"))
            Divider()
            if events.count > 8 {
                ScrollView { eventRows(events, selected: selected, example: example) }
                    .frame(height: 420)
            } else {
                eventRows(events, selected: selected, example: example)
            }
            if !example, let coverage = coverageMessage(investigation) {
                Divider()
                Text(coverage).font(.caption).foregroundStyle(FL.muted).padding(Spacing.m)
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(FL.surface, in: RoundedRectangle(cornerRadius: Radius.card))
        .overlay(RoundedRectangle(cornerRadius: Radius.card).strokeBorder(FL.line))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("local-activity.timeline")
    }

    private func coverageMessage(_ investigation: LocalActivityInvestigation) -> String? {
        if investigation.resolution == nil { return L("Traffic retention has expired for this alert’s context window.") }
        if investigation.traffic.isEmpty { return L("No matching traffic buckets are available for this window.") }
        if investigation.partial { return L("Showing the available complete buckets with the most outbound traffic.") }
        return nil
    }

    private func eventRows(_ events: [Event], selected: LocalActivityRowID, example: Bool) -> some View {
        VStack(spacing: 0) {
            ForEach(events) { event in
                let isSelected = selected == event.id
                Button { nav.localActivityRowID = event.id } label: {
                    let timestampWidth: CGFloat = 88
                    let markerSize: CGFloat = 26
                    HStack(alignment: .top, spacing: Spacing.s) {
                        Text(event.time, format: .dateTime.hour().minute().second())
                            .font(.caption.monospacedDigit()).foregroundStyle(FL.muted)
                            .frame(width: timestampWidth, alignment: .leading).padding(.top, 5)
                        marker(event.symbol, tint: event.tint, size: markerSize)
                        VStack(alignment: .leading, spacing: Spacing.xs) {
                            Text(event.title).font(.callout.weight(.semibold))
                            Text(event.description(synthetic: example)).font(.caption).foregroundStyle(FL.muted)
                                .fixedSize(horizontal: false, vertical: true)
                            Text(event.provenance(synthetic: example)).font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .foregroundStyle(FL.ink).background(event.tint.opacity(0.13), in: .capsule)
                        }
                        Spacer(minLength: 0)
                        if isSelected {
                            Image(systemName: "checkmark.circle.fill").foregroundStyle(FL.accent)
                                .accessibilityHidden(true)
                        }
                    }
                    .background(alignment: .topLeading) {
                        if event.id != events.last?.id {
                            Rectangle().fill(FL.line).frame(width: 1)
                                .padding(.top, markerSize)
                                .padding(.bottom, -2 * Spacing.s)
                                .offset(x: timestampWidth + Spacing.s + markerSize / 2)
                        }
                    }
                    .padding(Spacing.s)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(isSelected ? FL.accent.opacity(0.08) : Color.clear,
                                in: RoundedRectangle(cornerRadius: Radius.chip))
                    .overlay(RoundedRectangle(cornerRadius: Radius.chip)
                        .strokeBorder(isSelected ? FL.accent.opacity(0.32) : .clear))
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .focusable()
                .focused($focusedEvent, equals: event.id)
                .onKeyPress(.space) {
                    nav.localActivityRowID = event.id
                    return .handled
                }
                .onMoveCommand { direction in
                    guard let index = events.firstIndex(where: { $0.id == event.id }) else { return }
                    let next: Int
                    switch direction {
                    case .up: next = index - 1
                    case .down: next = index + 1
                    default: return
                    }
                    guard events.indices.contains(next) else { return }
                    nav.localActivityRowID = events[next].id
                    focusedEvent = events[next].id
                }
                .accessibilityAddTraits(isSelected ? [.isSelected] : [])
                .accessibilityIdentifier("local-activity.row.\(event.accessibilitySuffix)")
            }
        }
        .padding(Spacing.s)
    }

    private func inspector(_ event: Event, investigation: LocalActivityInvestigation, example: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            sectionHeader(L("Selected evidence"), subtitle: event.title)
            Divider()
            VStack(alignment: .leading, spacing: Spacing.m) {
                switch event {
                case .traffic(let traffic):
                    trafficEvidence(traffic, investigation: investigation, example: example)
                case .replay:
                    Text(event.description(synthetic: true)).font(.callout)
                    replayEvidence(interval: investigation.interval, investigation: investigation, example: true)
                case .launch, .file:
                    fact(L("Evidence source"), value: L("Synthetic device observation"))
                    Text(event.description(synthetic: true)).font(.callout)
                case .alert:
                    fact(L("Context window"), value: intervalLabel(investigation.interval))
                    if let resolution = investigation.resolution {
                        fact(L("Traffic resolution"), value: resolution.title)
                    }
                    Text(event.description(synthetic: example)).font(.callout)
                    if !example {
                        Text(L("The saved alert has no individual triggering connection or destination."))
                            .font(.caption).foregroundStyle(FL.muted)
                    }
                }
                if staleLink {
                    Label(L("This evidence is no longer available."), systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(FL.muted)
                        .accessibilityIdentifier("local-activity.stale-link")
                }
            }
            .padding(Spacing.m)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(FL.surfaceDeep, in: RoundedRectangle(cornerRadius: Radius.card))
        .overlay(RoundedRectangle(cornerRadius: Radius.card).strokeBorder(FL.line))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("local-activity.inspector")
    }

    @ViewBuilder private func trafficEvidence(_ traffic: LocalActivityTraffic, investigation: LocalActivityInvestigation,
                                              example: Bool) -> some View {
        let lookup = inspectionLookup(for: traffic, investigation: investigation)
        Group {
            fact(L("Destination"), value: example ? "\(traffic.destination):443" : traffic.destination)
            fact(L("Bytes sent"), value: ByteCountFormatter.string(fromByteCount: traffic.bytesOut, countStyle: .file))
            fact(L("Process"), value: example ? "curl (PID 41872)" : traffic.process.isEmpty ? traffic.id.bundleID : traffic.process)
            if !traffic.id.parent.isEmpty { fact(L("Parent agent"), value: agentName) }
            if !example { fact(L("Traffic bucket"), value: intervalLabel(traffic.interval)) }
            Divider()
            evidenceHeading(L("Traffic History"), status: Event.traffic(traffic).provenance(synthetic: example))
            if traffic.historyFilter != nil {
                Button(L("Open History")) { openHistory(traffic, alertID: investigation.alert.id) }
                    .buttonStyle(.link).accessibilityIdentifier("local-activity.open-history")
            }
            Divider()
            replayEvidence(interval: traffic.nearbyInterval(within: investigation.interval),
                           investigation: investigation, example: example)
            Divider()
            evidenceHeading(L("Inspect"), status: inspectStatus(for: lookup, example: example))
            if let lookup, lookup == inspectLookup, let inspectLink {
                Button(L("Open Nearby Inspect")) {
                    openInspect(inspectLink, lookup: lookup, rowID: traffic.id, alertID: investigation.alert.id)
                }
                    .buttonStyle(.link).accessibilityIdentifier("local-activity.open-inspect")
            } else {
                Text(L("Traffic shows the number of bytes sent. Request contents are unavailable from this record."))
                    .font(.caption).foregroundStyle(FL.muted)
            }
        }
        .task(id: InspectLoadKey(lookup: lookup, revision: monitor.dataVersion)) { await loadInspect(lookup) }
    }

    @ViewBuilder private func replayEvidence(interval: DateInterval, investigation: LocalActivityInvestigation,
                                             example: Bool) -> some View {
        let expectedScope = scope
        let expectedSelection = nav.localActivityRowID
        evidenceHeading(L("Session Replay"), status: expectedScope.includesWholeAgent ? L("Nearby in time") : L("Outside Focus"))
        if let replay, let layout = nav.agentReplayLayout, expectedScope.includesWholeAgent {
            LocalActivityReplayLinks(replay: replay, interval: interval, example: example) { summary, eventID in
                guard nav.selection == .agents, nav.agentDetailPath.last == agentID, nav.agentDetailTab == .localActivity,
                      scope == expectedScope, nav.localActivityRowID == expectedSelection,
                      self.investigation?.alert.id == investigation.alert.id else { return }
                guard (!example || eventID != nil), replay.isCurrentSession(summary.route, revision: summary.sourceRevision) else {
                    staleLink = true
                    return
                }
                nav.pinLocalActivityAlert(investigation.alert.id)
                nav.openAgentSession(summary.route, from: layout)
                nav.replayReturnStepID = eventID
            }
        } else if scope.includesWholeAgent {
            Text(L("No nearby approved session is loaded.")).font(.caption).foregroundStyle(FL.muted)
        }
    }

    private func sectionHeader(_ title: String, subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            Text(title).font(.headline).accessibilityAddTraits(.isHeader)
            Text(subtitle).font(.caption).foregroundStyle(FL.muted)
        }
        .padding(Spacing.m)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func evidenceHeading(_ title: String, status: String) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack { Text(title).font(.callout.bold()); Spacer(minLength: Spacing.s); Text(status).font(.caption) }
            VStack(alignment: .leading, spacing: Spacing.xs) { Text(title).font(.callout.bold()); Text(status).font(.caption) }
        }
    }

    private func fact(_ label: String, value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.s) {
            Text(label).font(.caption).foregroundStyle(FL.muted).frame(width: 96, alignment: .leading)
            Text(value).font(.callout.weight(.medium)).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func marker(_ symbol: String, tint: Color, size: CGFloat) -> some View {
        Image(systemName: symbol).font(.system(size: size * 0.48, weight: .semibold))
            .foregroundStyle(tint).frame(width: size, height: size)
            .background(tint.opacity(0.12))
            .background(FL.surface)
            .clipShape(.rect(cornerRadius: Radius.chip))
            .accessibilityHidden(true)
    }

    private func intervalLabel(_ interval: DateInterval) -> String {
        let format = Date.FormatStyle().hour().minute().second()
        return L("%@ to %@", interval.start.formatted(format), interval.end.formatted(format))
    }

    private func events(for investigation: LocalActivityInvestigation, example: Bool) -> [Event] {
        var events = investigation.traffic.map(Event.traffic)
        if example { events += [.replay, .launch, .file] }
        events.append(.alert(investigation.alert))
        return events.sorted { $0.time < $1.time }
    }

    private func selectedEvent(in events: [Event]) -> Event {
        if let id = nav.localActivityRowID, let match = events.first(where: { $0.id == id }) { return match }
        return events.last { if case .traffic = $0 { return true }; return false } ?? events[events.count - 1]
    }

    private func load(_ key: LoadKey) async {
        let retentionHours = UserDefaults.standard.double(forKey: AnomalySettings.Keys.retentionHours)
        do {
            let value = try await monitor.read { db in
                var retention = TrafficDatabase.Retention()
                retention.seconds = max(1, retentionHours) * 3600
                return try db.localActivity(key.scope, retention: retention)
            }
            guard !Task.isCancelled, key == lookupRevision else { return }
            investigation = value
            loadFailed = false
            loadedScope = key.scope
        } catch {
            guard !Task.isCancelled, key == lookupRevision else { return }
            investigation = nil
            loadFailed = true
            loadedScope = key.scope
        }
    }

    private func inspectionLookup(for traffic: LocalActivityTraffic, investigation: LocalActivityInvestigation) -> InspectLookup? {
        guard SidebarItem.availableCases.contains(.inspect), let host = traffic.inspectionHost,
              traffic.interval.duration <= 60 else { return nil }
        return .init(scope: scope, host: host, interval: traffic.nearbyInterval(within: investigation.interval))
    }

    private func inspectStatus(for lookup: InspectLookup?, example: Bool) -> String {
        guard let lookup else { return L("Unavailable") }
        guard lookup == inspectLookup else { return L("Checking retained records…") }
        if inspectFailed { return L("Unavailable") }
        if inspectLink != nil { return L("Nearby in time") }
        return example ? L("Not captured") : L("Unavailable")
    }

    private func loadInspect(_ lookup: InspectLookup?) async {
        if inspectLookup != lookup {
            inspectLookup = nil
            inspectLink = nil
            inspectFailed = false
        }
        guard let lookup else { return }
        do {
            let link = try await monitor.read { try lookup.link(in: $0) }
            guard !Task.isCancelled, lookup.scope == scope else { return }
            inspectLink = link
            inspectFailed = false
        } catch {
            guard !Task.isCancelled, lookup.scope == scope else { return }
            inspectLink = nil
            inspectFailed = true
        }
        inspectLookup = lookup
    }

    private func openHistory(_ row: LocalActivityTraffic, alertID: AlertRecord.ID) {
        guard let filter = row.historyFilter else { return }
        opening?.cancel()
        let current = scope
        let exact = LocalActivityScope(identities: current.identities, alertID: alertID, focus: current.focus)
        let hours = UserDefaults.standard.double(forKey: AnomalySettings.Keys.retentionHours)
        opening = Task {
            let retained = try? await monitor.read { db in
                var retention = TrafficDatabase.Retention()
                retention.seconds = max(1, hours) * 3600
                return try db.localActivity(exact, retention: retention)?.traffic.contains { $0.id == row.id } == true
            }
            guard !Task.isCancelled, current == scope, nav.selection == .agents, nav.agentDetailTab == .localActivity else { return }
            guard retained == true else { staleLink = true; return }
            nav.localActivityRowID = .traffic(row.id)
            nav.pinLocalActivityAlert(alertID)
            nav.showReport(filter: filter, granularity: row.id.granularity, start: row.interval.start, end: row.interval.end)
        }
    }

    private func openInspect(_ link: LocalActivityInspectLink, lookup: InspectLookup,
                             rowID: LocalActivityTraffic.ID, alertID: AlertRecord.ID) {
        opening?.cancel()
        opening = Task {
            let retained = try? await monitor.read { db in
                try lookup.link(in: db, exchangeID: link.exchangeID)
            }
            guard !Task.isCancelled, lookup == inspectLookup, lookup.scope == scope,
                  nav.selection == .agents, nav.agentDetailTab == .localActivity else { return }
            guard retained == link else { inspectLink = nil; staleLink = true; return }
            nav.localActivityRowID = .traffic(rowID)
            nav.pinLocalActivityAlert(alertID)
            nav.showInspect(appIDs: lookup.scope.identities, appName: agentName, host: link.host,
                            hostIncludesSubdomains: false, includeAttributedChildren: true,
                            interval: link.interval, exchangeID: link.exchangeID)
        }
    }
}

private struct LocalActivityReplayLinks: View {
    @ObservedObject var replay: ReplayService
    let interval: DateInterval
    let example: Bool
    let open: (ReplaySessionSummary, String?) -> Void

    private var candidates: [ReplaySessionSummary] {
        if example { return replay.sessions.filter { $0.id == DemoData.localActivitySessionID } }
        return replay.sessions.filter { session in
            guard let first = session.firstObservedAt, let last = session.lastObservedAt,
                  first <= last, first < interval.end, last >= interval.start else { return false }
            return replay.isCurrentSession(session.route, revision: session.sourceRevision)
        }
    }

    var body: some View {
        if example, let session = candidates.first {
            Button(L("Open Replay step %lld", 27)) {
                Task {
                    let events = await replay.events(for: session.route, offset: 26, limit: 1,
                                                     expectedSourceRevision: session.sourceRevision, expectedWindowStart: 0)
                    open(session, events.first?.id)
                }
            }
            .buttonStyle(.link)
            .accessibilityIdentifier("local-activity.open-replay")
            Text(L("Step %lld was recorded five seconds before the connection.", 27))
                .font(.caption).foregroundStyle(FL.muted)
        } else if candidates.isEmpty {
            Text(example ? L("Loading the example recording…") : L("No nearby approved session is loaded."))
                .font(.caption).foregroundStyle(FL.muted)
        } else {
            ForEach(candidates, id: \.route) { session in
                if let start = session.firstObservedAt {
                    Button { open(session, nil) } label: {
                        let date = start.formatted(date: .abbreviated, time: .standard)
                        Text(L("Open session from %@", session.sourceName.isEmpty ? date : L("%@ · %@", date, session.sourceName)))
                    }
                    .buttonStyle(.link)
                }
            }
        }
    }
}
