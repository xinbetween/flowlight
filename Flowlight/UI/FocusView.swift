import SwiftUI

/// The Focus control in the sidebar footer: what's being watched, and a switch.
struct FocusBar: View {
    @EnvironmentObject var focus: FocusStore
    @State private var editing = false

    var body: some View {
        Button { editing = true } label: {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: focus.isActive ? "scope" : "circle.dashed")
                    .foregroundStyle(focus.isActive ? FL.accent : .secondary)
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 2) {
                    Text(focus.isActive ? L("Focus on") : L("Focus off")).font(.caption.bold())
                    Text(focus.isActive ? focus.summary : L("Pick what to watch"))
                        .font(.caption2).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                }
                Spacer(minLength: 4)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 10)
        .padding(.top, 8)
        .help(focus.isActive ? L("Showing only %@ — click to change", focus.summary)
                             : L("Show only the apps and destinations you choose"))
        .accessibilityLabel(focus.isActive ? L("Focus on: %@", focus.summary) : L("Focus off"))
        .popover(isPresented: $editing, arrowEdge: .trailing) { FocusEditor() }
    }
}

/// A persistent in-content scope notice. The sidebar footer is easy to miss once attention is in a dense table;
/// this keeps every filtered screen honest about what is currently hidden.
struct FocusScopeNotice: View {
    @EnvironmentObject var focus: FocusStore
    var isFiltering: Bool
    @State private var editing = false

    var body: some View {
        Button { editing = true } label: {
            HStack(spacing: 8) {
                Image(systemName: "scope")
                    .foregroundStyle(FL.accent)
                Text(L("Focus on: %@", focus.summary))
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                Spacer(minLength: 8)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16).padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .background(FL.accent.opacity(0.08))
            .overlay(alignment: .bottom) { Divider() }
        }
        .buttonStyle(.plain)
        .help(isFiltering ? L("Showing only %@ — click to change", focus.summary)
                          : L("Focus on: %@", focus.summary))
        .accessibilityLabel(L("Focus on: %@", focus.summary))
        .popover(isPresented: $editing) { FocusEditor() }
    }
}

/// Picks what Focus watches. Apps come from what's actually been talking; destinations are typed.
struct FocusEditor: View {
    @EnvironmentObject var monitor: TrafficMonitor
    @EnvironmentObject var focus: FocusStore
    @State private var typed = ""
    @State private var candidates: [FocusTarget] = []
    @State private var installed: [InstalledApps.App] = []
    @State private var installedPi: InstalledApps.App?
    @State private var adding: Adding = .app

    /// Which half of a focus is being added. Both are first-class: either alone is a complete focus.
    private enum Adding { case app, destination }
    @State private var invalid = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Toggle(L("Focus"), isOn: $focus.isOn)
                    .toggleStyle(.switch)
                    .disabled(focus.targets.isEmpty)
                Spacer()
                if !focus.targets.isEmpty {
                    Button(L("Clear")) { focus.clear() }.buttonStyle(.link)
                }
            }
            Text(L("While Focus is on, every screen shows only what's listed here. Nothing stops being recorded — turn Focus off and the rest is still there."))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)

            if focus.targets.isEmpty {
                // Saying what counts as enough, before anyone wonders whether they need one of each.
                Text(L("Nothing chosen yet. One app is a focus. So is one destination. Both together is a focus on either."))
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                FlowChips(targets: focus.targets) { focus.remove($0) }
                if focus.apps.isEmpty {
                    // Alerts record the app that raised them and nothing about where the traffic went, so a
                    // destination can't narrow them. Better said here than left as a screen that ignores Focus.
                    Label(L("Alerts name an app, not a destination, so this focus leaves the alert list alone."),
                          systemImage: "info.circle")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }

            Divider()

            Picker(L("Add"), selection: $adding) {
                Text(L("App")).tag(Adding.app)
                Text(L("Destination")).tag(Adding.destination)
            }
            .compactSegmentedPicker().labelsHidden()

            HStack {
                TextField(adding == .app ? L("Name or bundle identifier") : "api.example.com", text: $typed)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(addTyped)
                Button(L("Add"), action: addTyped).disabled(typed.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            if invalid {
                Text(L("Enter a hostname, a domain or an IP address. Ranges like 10.0.0.0/8 aren't supported here."))
                    .font(.caption).foregroundStyle(FL.warning).fixedSize(horizontal: false, vertical: true)
            }

            if adding == .app {
                let matches = InstalledApps.search(typed, in: installed)
                let pi = piSuggestion
                let recent = candidates.filter { candidate in pi?.id != candidate.id }
                if let pi {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L("Installed")).font(.caption.bold())
                        suggestion(pi)
                    }
                }
                if !matches.isEmpty {
                    suggestions(matches.prefix(6).compactMap { FocusTarget.app($0.bundleID, name: $0.name) },
                                title: L("Applications"))
                } else if !recent.isEmpty {
                    suggestions(recent, title: L("Recently active"))
                }
            }
        }
        .padding(16)
        .frame(width: 330)
        .task {
            let discovery = Task.detached(priority: .userInitiated) {
                (InstalledApps.all(), InstalledApps.piInstallation())
            }
            await loadCandidates()
            (installed, installedPi) = await discovery.value
        }
    }

    private var piSuggestion: FocusTarget? {
        guard let installedPi else { return nil }
        let term = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard term.isEmpty || !InstalledApps.search(term, in: [installedPi]).isEmpty
            || AgentCatalog.knownAgent(identity: term) == AgentCatalog.pi else { return nil }
        return FocusTarget.app(installedPi.bundleID, name: installedPi.name)
    }

    private func suggestion(_ target: FocusTarget) -> some View {
        Toggle(isOn: Binding(get: { focus.contains(target) }, set: { _ in focus.toggle(target) })) {
            Text(target.label).lineLimit(1)
        }
        .toggleStyle(.checkbox)
    }

    private func suggestions(_ targets: [FocusTarget], title: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption.bold())
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(targets) { target in
                        suggestion(target)
                    }
                }
            }
            // A fixed height, not a maximum: inside a popover that is already tall, a flexible ScrollView gets
            // squeezed to nothing and the suggestions vanish at the bottom edge.
            .frame(height: 132)
        }
    }

    private func addTyped() {
        let target = adding == .app ? InstalledApps.target(forTyped: typed, apps: installed) : FocusTarget.host(typed)
        guard let target else { invalid = true; return }
        focus.add(target)
        typed = ""
        invalid = false
    }

    /// The apps worth offering are the ones that have sent or received something lately.
    private func loadCandidates() async {
        let from = Date().addingTimeInterval(-24 * 3600), to = Date()
        let rows = (try? await monitor.read { try $0.breakdown(.hour, from: from, to: to) }) ?? []
        var seen: [String: (name: String, bytes: Int64)] = [:]
        for row in rows where !row.bundleID.isEmpty {
            let name = row.appName.isEmpty ? row.bundleID : row.appName
            seen[row.bundleID, default: (name, 0)].bytes += row.counters.total
        }
        candidates = seen.sorted { $0.value.bytes > $1.value.bytes }
            .prefix(40)
            .compactMap { FocusTarget.app($0.key, name: $0.value.name) }
    }
}

/// Removable chips that wrap onto as many rows as they need.
private struct FlowChips: View {
    var targets: [FocusTarget]
    var remove: (FocusTarget) -> Void

    var body: some View {
        FlowLayout(spacing: 6) {
            ForEach(targets) { target in
                HStack(spacing: 4) {
                    Image(systemName: target.kind == .app ? "app.badge" : "globe").font(.caption2)
                    Text(target.label).font(.caption).lineLimit(1)
                    Button { remove(target) } label: { Image(systemName: "xmark.circle.fill").font(.caption2) }
                        .buttonStyle(.plain)
                        .accessibilityLabel(L("Remove %@ from Focus", target.label))
                }
                .padding(.horizontal, 7).padding(.vertical, 4)
                .background(Color.secondary.opacity(0.12), in: Capsule())
            }
        }
    }
}

/// "Focus on this app" / "Focus on this destination", for the row menus in Live, Reports and AI Agents.
struct FocusMenuItems: View {
    @EnvironmentObject var focus: FocusStore
    var app: (bundleID: String, name: String)?
    var host: String?

    var body: some View {
        if let app, let target = FocusTarget.app(app.bundleID, name: app.name) {
            Button(focus.contains(target) ? L("Remove %@ from Focus", target.label) : L("Focus on %@", target.label)) {
                focus.toggle(target)
            }
        }
        if let host, let target = FocusTarget.host(host) {
            Button(focus.contains(target) ? L("Remove %@ from Focus", target.label) : L("Focus on %@", target.label)) {
                focus.toggle(target)
            }
        }
    }
}
