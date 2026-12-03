import SwiftUI

enum AlertRuleSelection {
    static func retained(_ rule: String, in alerts: [AlertRecord]) -> String {
        rule.isEmpty || alerts.contains(where: { $0.kind == rule }) ? rule : ""
    }
}

enum AlertReviewBehavior {
    static func filter(for target: AlertReviewTarget) -> AlertTriageFilter {
        switch target {
        case .new: return .new
        case .alert: return .open
        }
    }

    static func selection(for target: AlertReviewTarget, in alerts: [AlertRecord]) -> AlertRecord.ID? {
        if case .alert(let id) = target,
           alerts.contains(where: { $0.id == id }) {
            return id
        }
        return alerts.max {
            if $0.timestamp == $1.timestamp { return $0.id < $1.id }
            return $0.timestamp < $1.timestamp
        }?.id
    }
}

struct AlertsView: View {
    @EnvironmentObject var monitor: TrafficMonitor
    @EnvironmentObject var nav: AppNavigation
    @EnvironmentObject var focus: FocusStore
    @State private var alerts: [AlertRecord] = []
    @State private var selection = Set<AlertRecord.ID>()
    /// The review target remains an accessibility fallback until AppKit reports that same Table selection. A
    /// transient native selection for a different row must not hide the requested row from assistive technology.
    @State private var reviewSelectionID: AlertRecord.ID?
    @State private var sortOrder = [KeyPathComparator(\AlertRecord.timestamp, order: .reverse)]
    @State private var triageFilter: AlertTriageFilter = .open
    @State private var rule: String = ""
    @State private var noteAlert: AlertRecord?
    @State private var noteDraft = ""
    @State private var showingDetectionSettings = false

    private var detectionSettingsTitle: String { L("Detection Settings") }

    private var rules: [String] { Array(Set(alerts.map(\.kind))).sorted() }

    private struct LoadKey: Equatable {
        var version: Int
        var newAlerts: Int
        var focus: FocusScope
        var filter: AlertTriageFilter
        var reviewRequestID: UUID?
    }

    private var visible: [AlertRecord] {
        alerts.filter { rule.isEmpty || $0.kind == rule }.sorted(using: sortOrder)
    }

    private var reviewSelectionStatus: AlertRecord? {
        let id = nav.alertReviewSelectionID ?? reviewSelectionID ?? selection.first
        guard let id else { return nil }
        return alerts.first { $0.id == id }
    }

    var body: some View {
        VStack(spacing: 0) {
            if let reviewSelectionStatus {
                // Keep an explicit assistive-technology announcement outside the native Table. macOS can cache a
                // Table cell's StaticText, while this status remains synchronized with the resolved review identity.
                Text("\(L("Selected")): \(reviewSelectionStatus.detail)")
                    .accessibilityIdentifier("alerts.review-selection")
                    .accessibilityValue(reviewSelectionStatus.detail)
                    .frame(width: 1, height: 1)
                    .opacity(0.01)
            }

            Group {
                if visible.isEmpty {
                    ContentUnavailableView(alerts.isEmpty ? L("No matching alerts") : L("Nothing matches this rule"),
                                           systemImage: "checkmark.shield",
                                           description: Text(emptyDescription))
                } else {
                    table
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .navigationTitle(L("Alerts"))
        .navigationSubtitle(alertSubtitle)
        .mainPageActions(for: .alerts) {
            if selection.count == 1, let a = alert(selection.first), let agentID = activityAgentID(a) {
                Button { openLocalActivity(a, agentID: agentID) } label: {
                    Label(L("Open Local activity"), systemImage: "list.bullet.rectangle")
                }
                .help(L("Open Local activity"))
                .accessibilityIdentifier("alerts.open-local-activity")
            }
            toolbarActions
            PageSettingsButton(title: detectionSettingsTitle, identifier: "alerts.settings") {
                showingDetectionSettings = true
            }
        }
        .sheet(isPresented: $showingDetectionSettings) {
            PageSettingsSheet(title: detectionSettingsTitle, identifier: "alerts.detection.settings") {
                DetectionSettingsView()
            }
        }
        .onChange(of: nav.alertReviewRequest?.id, initial: true) { _, _ in
            prepareAlertReview()
        }
        .onChange(of: nav.alertActivityReturn, initial: true) { _, origin in
            guard let origin else { return }
            triageFilter = origin.filter
            rule = origin.rule
        }
        .onAppear {
            // The menu can present the retained main window in the same update that swaps the sidebar destination.
            // Re-apply the request once the Alerts view is mounted so a newly created state tree cannot fall back to
            // the default Open filter before the first asynchronous load.
            prepareAlertReview()
        }
        .task(id: LoadKey(version: monitor.dataVersion, newAlerts: monitor.unacknowledgedAlerts,
                          focus: focus.scope, filter: triageFilter,
                          reviewRequestID: nav.alertReviewRequest?.id)) {
            await load()
        }
        .sheet(item: $noteAlert) { alert in noteEditor(alert) }
    }

    private var table: some View {
        Table(visible, selection: $selection, sortOrder: $sortOrder) {
            TableColumn("", value: \.severity) { a in
                Image(systemName: a.severity >= 3 ? "exclamationmark.octagon.fill" : a.severity == 2 ? "exclamationmark.triangle.fill" : "info.circle")
                    .foregroundStyle(a.severity >= 3 ? FL.critical : a.severity == 2 ? FL.warning : .secondary)
                    .opacity(a.state == .new ? 1 : 0.55)
                    .accessibilityLabel(a.severity >= 3 ? L("Critical") : a.severity == 2 ? L("Warning") : L("Info"))
            }
            .width(24)
            TableColumn(L("Time"), value: \.timestamp) { a in
                Text(a.timestamp.formatted(date: .abbreviated, time: .shortened)).monospacedDigit()
                    .help(a.timestamp.formatted(date: .complete, time: .standard))
            }
            .width(min: 130, ideal: 150)
            TableColumn(L("App"), value: \.appName) { a in
                Text(a.appName).help(a.bundleID).foregroundStyle(rowStyle(a))
            }
            .width(min: 100, ideal: 150)
            TableColumn(L("State")) { a in
                Text(a.state.title).foregroundStyle(rowStyle(a))
            }
            .width(min: 95, ideal: 115)
            TableColumn(L("Disposition")) { a in
                Text(a.disposition.title).foregroundStyle(a.disposition == .unset ? .secondary : rowStyle(a))
            }
            .width(min: 110, ideal: 145)
            // The stored kind is English — it is a database value as much as a label — so the column shows the
            // same sentence in the chosen language rather than the row as it was written.
            TableColumn(L("Rule"), value: \.kind) { a in
                Text(AnomalyEngine.Kind.localizedName(a.kind)).foregroundStyle(rowStyle(a))
            }
            .width(min: 140, ideal: 190)
            TableColumn(L("Detail"), value: \.detail) { a in
                let isReviewSelected = selection.contains(a.id) || reviewSelectionID == a.id
                    || nav.alertReviewSelectionID == a.id
                HStack(spacing: 6) {
                    // Table's accessibility bridge exposes the detail Text as the identified StaticText, not the
                    // containing HStack. Publish the review selection on that same element so XCTest observes the
                    // fallback while AppKit finishes propagating the native Table binding.
                    Text(a.detail)
                        .lineLimit(2)
                        .help(a.detail)
                        .foregroundStyle(rowStyle(a))
                        // SwiftUI's Table caches native cells by row identity. Include the review state in the
                        // detail identity so the accessibility bridge rebuilds the cell when the request selects a row.
                        .id("alerts.row.\(a.id).\(isReviewSelected)")
                        .accessibilityIdentifier("alerts.row.\(a.id)")
                        .accessibilityLabel(
                            isReviewSelected ? "\(a.detail), \(L("Selected"))" : a.detail
                        )
                        .accessibilityValue(isReviewSelected ? L("Selected") : "")
                    if !a.note.isEmpty {
                        Image(systemName: "note.text").foregroundStyle(.secondary).help(a.note)
                    }
                }
            }
        }
        .accessibilityIdentifier("alerts.table")
        .contextMenu(forSelectionType: AlertRecord.ID.self) { ids in
            triageActions(ids)
            Divider()
            // Allow actions remain policy changes, separate from triage metadata and its lifecycle.
            if let a = alert(ids.first), !a.allowPattern.isEmpty {
                Button(L("Allow %@ for %@ from Now On", a.allowPattern, a.appName)) {
                    monitor.allowFromNowOn(pattern: a.allowPattern, agentID: a.bundleID)
                }
                Menu(L("Allow %@ for %@…", a.allowPattern, a.appName)) {
                    Button(L("Just once")) {
                        monitor.rules.save(RuleStore.allow(app: a.bundleID, destination: a.allowPattern,
                                                           once: true, origin: .allowOnce))
                    }
                    Button(L("For an hour")) {
                        monitor.rules.save(RuleStore.allow(app: a.bundleID, destination: a.allowPattern,
                                                           forSeconds: 3600))
                    }
                    Button(L("Until Flowlight quits")) {
                        var rule = RuleStore.allow(app: a.bundleID, destination: a.allowPattern)
                        rule.schedule = .thisSession(RuleStore.session)
                        monitor.rules.save(rule)
                    }
                    Divider()
                    Button(L("Edit a rule instead…")) {
                        nav.writeRule(RuleStore.allow(app: a.bundleID, destination: a.allowPattern, origin: .alert))
                    }
                }
                Divider()
            }
            if ids.count == 1, let a = alert(ids.first), let agentID = activityAgentID(a) {
                Button(L("Open Local activity")) { openLocalActivity(a, agentID: agentID) }
            }
            Button(L("Show Traffic in History")) { if let a = alert(ids.first) { openReport(a) } }
                .disabled(ids.count != 1)
            Button(L("Copy Detail")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(ids.compactMap { alert($0)?.detail }.joined(separator: "\n"), forType: .string)
            }
        } primaryAction: { ids in
            if let a = alert(ids.first) { openReport(a) }
        }
        // SwiftUI's Table may retain its column closures while only external state changes. Rebuild the native table
        // when the identity-bound review target changes so AppKit receives the selected accessibility label.
        .id("alerts.table.\(reviewSelectionID ?? nav.alertReviewSelectionID ?? -1)")
    }

    @ViewBuilder
    private var toolbarActions: some View {
        Menu {
            Picker(L("Status"), selection: $triageFilter) {
                ForEach(AlertTriageFilter.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.inline)
            Divider()
            Picker(L("Rule"), selection: $rule) {
                Text(L("All rules")).tag("")
                ForEach(rules, id: \.self) { Text(AnomalyEngine.Kind.localizedName($0)).tag($0) }
            }
            .pickerStyle(.inline)
        } label: {
            Label(filterLabel, systemImage: isFiltered ? "line.3.horizontal.decrease.circle.fill"
                                                       : "line.3.horizontal.decrease.circle")
        }
        .labelStyle(.titleAndIcon)
        .accessibilityIdentifier("alerts.filter")
        // Publish the selected filter so assistive technology can observe a menu-bar review request.
        .accessibilityValue(filterLabel)
        .help(L("Filter which alerts are listed"))

        Menu {
            triageActions(selection)
            Divider()
            Button(L("Acknowledge all new (%lld)", monitor.unacknowledgedAlerts)) {
                let scope = focus.scope
                Task { await monitor.acknowledgeAlerts(ids: nil, focus: scope) }
            }
            .disabled(monitor.unacknowledgedAlerts == 0)
        } label: {
            Label(L("Triage"), systemImage: "checkmark.circle")
        }
        .labelStyle(.titleAndIcon)
        .help(L("Update the selected alerts"))
    }

    @ViewBuilder
    private func triageActions(_ ids: Set<AlertRecord.ID>) -> some View {
        let selected = ids.compactMap { alert($0) }
        Menu(L("Set State")) {
            ForEach(AlertTriageState.allCases, id: \.self) { state in
                Button(state.title) {
                    let selectedIDs = Array(ids)
                    Task { await monitor.setAlertTriageState(state, ids: selectedIDs) }
                }
                    .disabled(selected.isEmpty || selected.contains { !$0.state.canTransition(to: state) })
            }
        }
        .disabled(selected.isEmpty)
        Menu(L("Set Disposition")) {
            ForEach(AlertDisposition.allCases, id: \.self) { disposition in
                Button(disposition.title) {
                    let selectedIDs = Array(ids)
                    Task { await monitor.setAlertDisposition(disposition, ids: selectedIDs) }
                }
            }
        }
        .disabled(selected.isEmpty)
        Button(L("Edit Note…")) {
            guard let alert = selected.first else { return }
            noteDraft = alert.note
            noteAlert = alert
        }
        .disabled(selected.count != 1)
    }

    private func noteEditor(_ alert: AlertRecord) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L("Triage Note")).font(.headline)
            Text(alert.appName).foregroundStyle(.secondary)
            TextEditor(text: $noteDraft)
                .font(.body)
                .frame(minHeight: 150)
                .onChange(of: noteDraft) { _, value in
                    if value.count > AlertRecord.maximumNoteLength {
                        noteDraft = String(value.prefix(AlertRecord.maximumNoteLength))
                    }
                }
            Text("\(noteDraft.count) / \(AlertRecord.maximumNoteLength)")
                .font(.caption).foregroundStyle(.secondary).monospacedDigit()
            HStack {
                Spacer()
                Button(L("Cancel")) { noteAlert = nil }
                Button(L("Save")) {
                    let note = noteDraft
                    Task {
                        if await monitor.setAlertNote(note, id: alert.id) {
                            noteAlert = nil
                        }
                    }
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 440, height: 300)
    }

    private var isFiltered: Bool { !rule.isEmpty || triageFilter != .open }

    private var filterLabel: String {
        rule.isEmpty ? triageFilter.title : L("%@ · %@", triageFilter.title, AnomalyEngine.Kind.localizedName(rule))
    }

    private var alertSubtitle: String {
        guard !visible.isEmpty else { return "" }
        switch triageFilter {
        case .new: return L("%lld new", visible.count)
        case .open:
            let newCount = visible.filter { $0.state == .new }.count
            return newCount == 0 ? L("%lld open, no new", visible.count)
                : L("%lld new of %lld open", newCount, visible.count)
        case .investigating: return L("%lld investigating", visible.count)
        case .resolved: return L("%lld resolved", visible.count)
        case .dismissed: return L("%lld dismissed", visible.count)
        }
    }

    private var emptyDescription: String {
        switch triageFilter {
        case .new: return L("No new alerts match the current Focus scope.")
        case .open: return L("No open alerts match the current Focus scope.")
        case .investigating: return L("No alerts are being investigated in the current Focus scope.")
        case .resolved: return L("No resolved alerts match the current Focus scope.")
        case .dismissed: return L("No dismissed alerts match the current Focus scope.")
        }
    }

    private func rowStyle(_ alert: AlertRecord) -> Color {
        alert.state.isClosed ? .secondary : .primary
    }

    private func alert(_ id: AlertRecord.ID?) -> AlertRecord? {
        alerts.first { $0.id == id }
    }

    private func activityAgentID(_ alert: AlertRecord) -> String? {
        guard alert.kind == AnomalyEngine.Kind.agentExfiltration.rawValue, !alert.bundleID.isEmpty else { return nil }
        return alert.bundleID
    }

    private func openLocalActivity(_ alert: AlertRecord, agentID: String) {
        nav.openLocalActivity(agentID: agentID, origin: .init(alertID: alert.id, filter: triageFilter, rule: rule))
    }

    /// Opens the app's traffic in the window leading up to the alert.
    private func openReport(_ alert: AlertRecord) {
        nav.showReport(filter: TrafficFilter(bundleID: alert.bundleID), granularity: .minute,
                       end: alert.timestamp.addingTimeInterval(10 * 60))
    }

    private func prepareAlertReview() {
        guard let request = nav.alertReviewRequest else { return }
        showingDetectionSettings = false
        triageFilter = AlertReviewBehavior.filter(for: request.target)
        rule = ""
        selection.removeAll()
    }

    private func load() async {
        guard nav.selection == .alerts else { return }
        let scope = focus.scope
        let filter = triageFilter
        let reviewRequest = nav.alertReviewRequest
        let activityReturn = nav.alertActivityReturn
        if let activityReturn, activityReturn.filter != filter { return }
        let loaded: [AlertRecord]
        do {
            loaded = try await monitor.read { try $0.alerts(focus: scope, triageFilter: filter) }
        } catch {
            // Keep the request alive when SQLite is temporarily locked or unavailable. Consuming it here would make
            // the badge action appear to succeed while leaving the person with an empty, non-reviewable screen.
            return
        }
        guard !Task.isCancelled, nav.selection == .alerts,
              focus.scope == scope, triageFilter == filter else { return }
        if let reviewRequest {
            guard nav.alertReviewRequest?.id == reviewRequest.id else { return }
        } else {
            guard nav.alertReviewRequest == nil else { return }
        }
        rule = AlertRuleSelection.retained(rule, in: loaded)
        alerts = loaded
        if let activityReturn, nav.alertActivityReturn == activityReturn {
            let selectedID = loaded.contains { $0.id == activityReturn.alertID } ? activityReturn.alertID : nil
            reviewSelectionID = nil
            selection = Set([selectedID].compactMap { $0 })
            nav.consumeAlertActivityReturn()
            if let selectedID {
                DispatchQueue.main.async {
                    guard nav.selection == .alerts else { return }
                    selection = [selectedID]
                }
            }
        } else if let reviewTarget = reviewRequest?.target ?? nav.alertReviewTarget {
            // Publish the fallback before yielding to AppKit. The native Table needs one main-queue turn after its
            // rows receive new data before its binding becomes keyboard selection, but a view or scene replacement
            // must not lose the identity-bound target while that bridge catches up. The retained target also lets a
            // replacement AlertsView finish the same review after another scene consumed the request UUID.
            let selectedID = AlertReviewBehavior.selection(for: reviewTarget, in: loaded)
            reviewSelectionID = selectedID
            if let selectedID {
                selection = [selectedID]
                nav.publishAlertReviewSelection(selectedID, for: reviewRequest?.id)
            } else {
                selection.removeAll()
            }
            if let reviewRequest {
                DispatchQueue.main.async {
                    guard nav.alertReviewRequest?.id == reviewRequest.id,
                          nav.selection == .alerts else { return }
                    if let selectedID {
                        selection = [selectedID]
                    } else {
                        selection.removeAll()
                    }
                    nav.consumeAlertReviewRequest(id: reviewRequest.id)
                }
            }
        } else {
            selection.formIntersection(alerts.map(\.id))
        }
    }
}

private extension AlertTriageState {
    var title: String {
        switch self {
        case .new: return L("New")
        case .acknowledged: return L("Acknowledged")
        case .investigating: return L("Investigating")
        case .resolved: return L("Resolved")
        case .dismissed: return L("Dismissed")
        }
    }
}

private extension AlertDisposition {
    var title: String {
        switch self {
        case .unset: return L("Unset")
        case .truePositive: return L("True positive")
        case .expectedBenign: return L("Expected / benign")
        case .falsePositive: return L("False positive")
        }
    }
}

private extension AlertTriageFilter {
    var title: String {
        switch self {
        case .new: return L("New")
        case .open: return L("Open")
        case .investigating: return L("Investigating")
        case .resolved: return L("Resolved")
        case .dismissed: return L("Dismissed")
        }
    }
}
