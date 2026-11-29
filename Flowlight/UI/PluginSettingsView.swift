import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct PluginSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var plugins: PluginStore
    @ObservedObject var providerProfiles: ProviderProfileStore
    @State private var showClearConfirmation = false
    @State private var message: String?
    @State private var configuring: PluginManifest?
    @State private var removing: PluginManifest?
    @State private var pendingReview: PluginPackageReview?
    @State private var editingProfile: ProviderProfile?
    @State private var removingProfile: ProviderProfile?

    private let capabilities = ProductCapabilities.current
    private var supportsPackages: Bool { capabilities.scriptPlugins }
    private var profileManifests: [PluginManifest] { Self.manageableManifests(plugins.manifests, capabilities: capabilities) }

    /// The Store runtime evaluates only the rules shipped inside the app, even if a database contains imported manifests.
    static func manageableManifests(_ manifests: [PluginManifest], capabilities: ProductCapabilities = .current) -> [PluginManifest] {
        guard !capabilities.scriptPlugins else { return manifests }
        return manifests.filter { $0.source == .builtIn && $0.script.isEmpty }
    }

    var body: some View {
        Form {
            Section {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(capabilities.providerProfiles ? L("Plugins & Providers") : L("Inspection Plugins"))
                            .font(.title2.bold())
                        if supportsPackages {
                            Text(L("Inspection extensions, local routing metadata, and retained findings."))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Button(L("Done")) { dismiss() }.keyboardShortcut(.defaultAction)
                }
            }

            if capabilities.providerProfiles { providerSection }

            Section {
                Text(L("Plugins add advisory findings to inspected exchanges. They do not block, rewrite, mock, transform, save settings, or send traffic anywhere by themselves."))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    if supportsPackages { Button(L("Import Package…"), action: importPackage) }
                    Button(L("Backfill Findings")) { backfill(nil) }
                    Button(L("Clear plugin findings…"), role: .destructive) { showClearConfirmation = true }
                }
                if let message {
                    Text(message).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            } footer: {
                Text(supportsPackages
                     ? L("Import reviews provenance, permissions, privacy summary, and script digests before installation. Installed JavaScript plugins run in a short-lived sandbox with sanitized metadata only; failures are ignored so capture stays complete.")
                     : L("The App Store build runs built-in plugins. Imported packages are available in the Developer build."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if supportsPackages {
                pluginSection(L("Official"), plugins: plugins.officialPlugins,
                              empty: L("No official plugins are installed."))
                pluginSection(L("Third-party"), plugins: plugins.thirdPartyPlugins,
                              empty: L("No third-party plugin packages are installed."))
            } else {
                pluginSection(L("Built-in"), plugins: Self.manageableManifests(plugins.manifests),
                              empty: L("No built-in plugins are available."))
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 620, idealWidth: 720, minHeight: 620, idealHeight: 680)
        .confirmationDialog(L("Clear plugin findings?"), isPresented: $showClearConfirmation, titleVisibility: .visible) {
            Button(L("Clear findings"), role: .destructive) { plugins.clearFindings() }
        } message: {
            Text(L("Recorded requests, response bodies, rules, guardrails, and plugin enable settings stay in place."))
        }
        .confirmationDialog(L("Remove installed plugin?"), isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), titleVisibility: .visible) {
            if let plugin = removing {
                Button(L("Remove %@", plugin.name), role: .destructive) {
                    plugins.removeInstalled(plugin)
                    removing = nil
                }
            }
        } message: {
            if let plugin = removing {
                Text(L("%@ and its retained findings will be removed. Built-in plugins cannot be removed.", plugin.name))
            }
        }
        .sheet(item: $configuring) { plugin in
            PluginConfigurationSheet(plugin: plugin) { configuration in
                plugins.updateConfiguration(plugin, configuration: configuration)
                message = L("Saved configuration for %@.", plugin.name)
            }
        }
        .sheet(item: $pendingReview) { review in
            PluginPackageReviewSheet(review: review) { accepted in
                if accepted {
                    plugins.installReviewedPackage(review) { result in
                        switch result {
                        case .success(let imported): message = L("Installed %@.", imported.manifest.name)
                        case .failure(let error): message = L("Import failed: %@", error.localizedDescription)
                        }
                    }
                }
                pendingReview = nil
            }
        }
        .sheet(item: $editingProfile) { profile in
            ProviderProfileEditor(profile: profile, manifests: profileManifests, inspectionOnly: !supportsPackages) { updated in
                try providerProfiles.save(updated)
                message = L("Saved provider profile %@.", updated.name)
            }
        }
        .confirmationDialog(L("Remove provider profile?"), isPresented: Binding(
            get: { removingProfile != nil },
            set: { if !$0 { removingProfile = nil } }
        ), titleVisibility: .visible) {
            if let profile = removingProfile {
                Button(L("Remove %@", profile.name), role: .destructive) {
                    do {
                        try providerProfiles.remove(id: profile.id)
                        message = L("Removed provider profile %@.", profile.name)
                    } catch {
                        message = L("Could not remove provider profile.")
                    }
                    removingProfile = nil
                }
            }
        } message: {
            Text(L("Plugins and their retained findings stay installed."))
        }
    }

    private var providerSection: some View {
        Section {
            if providerProfiles.profiles.isEmpty {
                ContentUnavailableView {
                    Label(L("No provider profiles"), systemImage: "point.3.connected.trianglepath.dotted")
                } description: {
                    Text(supportsPackages
                         ? L("Profiles group local provider settings with the inspection plugins that use them.")
                         : L("Profiles limit selected built-in plugin findings to inspected requests at a provider endpoint."))
                } actions: {
                    Button(L("Add Provider…")) { editingProfile = ProviderProfile(name: "", provider: .flowlight) }
                }
            } else {
                ForEach(providerProfiles.profiles) { profile in
                    ProviderProfileRow(profile: profile, manifests: profileManifests, setEnabled: { enabled in
                        var updated = profile
                        updated.enabled = enabled
                        saveProfile(updated)
                    }, edit: {
                        editingProfile = profile
                    }, remove: {
                        removingProfile = profile
                    })
                }
                Button(L("Add Provider…")) { editingProfile = ProviderProfile(name: "", provider: .flowlight) }
            }
            if let issue = providerProfiles.loadIssue {
                Label(issue, systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(FL.warning)
            }
        } header: {
            Text(L("Provider profiles"))
        } footer: {
            Text(supportsPackages
                 ? L("Profiles stay on this Mac. Assigned built-in plugins use the configured endpoint to scope findings. Installed script plugins can use non-secret options. Backfill Findings applies the current settings to up to 500 exchanges from the past 14 days.")
                 : L("An assigned plugin reports findings at any of its enabled profile endpoints. With no enabled profile, it runs as usual. Backfill Findings applies the current scope to up to 500 exchanges from the past 14 days. Profiles do not change routing or capture."))
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func saveProfile(_ profile: ProviderProfile) {
        do {
            try providerProfiles.save(profile)
        } catch {
            message = error.localizedDescription
        }
    }

    private func pluginSection(_ title: String, plugins manifests: [PluginManifest], empty: String) -> some View {
        Section(title) {
            if manifests.isEmpty {
                Text(empty).font(.caption).foregroundStyle(.secondary)
            } else {
                ForEach(manifests) { plugin in
                    PluginSettingsRow(plugin: plugin, setEnabled: { enabled in
                        plugins.setEnabled(plugin, enabled)
                    }, configure: supportsPackages ? {
                        configuring = plugin
                    } : nil, exportPackage: supportsPackages ? {
                        exportPackage(plugin)
                    } : nil, backfill: {
                        backfill(plugin)
                    }, remove: supportsPackages && plugin.source == .installed ? {
                        removing = plugin
                    } : nil)
                }
            }
        }
    }

    private func importPackage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.prompt = L("Review")
        panel.message = L("Choose a Flowlight inspection plugin manifest or package JSON file.")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let data = try Data(contentsOf: url)
            pendingReview = try plugins.reviewPackage(data: data)
        } catch {
            message = L("Import failed: %@", error.localizedDescription)
        }
    }

    private func exportPackage(_ plugin: PluginManifest) {
        do {
            let data = try plugins.exportPackage(plugin)
            let panel = NSSavePanel()
            panel.allowedContentTypes = [.json]
            panel.nameFieldStringValue = "\(plugin.id)-plugin.json"
            if panel.runModal() == .OK, let url = panel.url {
                try data.write(to: url, options: .atomic)
                message = L("Exported %@.", plugin.name)
            }
        } catch {
            message = L("Export failed: %@", error.localizedDescription)
        }
    }

    private func backfill(_ plugin: PluginManifest?) {
        plugins.backfill(plugin) { result in
            switch result {
            case .success(let result):
                message = plugin.map { L("Backfilled %@: %lld findings.", $0.name, result.findingCount) }
                    ?? L("Backfilled plugin findings: %lld findings.", result.findingCount)
            case .failure(let error): message = L("Backfill failed: %@", error.localizedDescription)
            }
        }
    }
}

private struct ProviderProfileRow: View {
    var profile: ProviderProfile
    var manifests: [PluginManifest]
    var setEnabled: (Bool) -> Void
    var edit: () -> Void
    var remove: () -> Void

    private var health: ProviderProfile.Health { profile.health(manifests: manifests) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(isOn: Binding(get: { profile.enabled }, set: setEnabled)) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(profile.name).font(.callout.bold())
                        PluginPill(profile.provider.title)
                        PluginPill(health.title)
                    }
                    Label(health.reason, systemImage: healthIcon)
                        .font(.caption)
                        .foregroundStyle(healthColor)
                    if let endpoint = profile.endpoint {
                        Text(endpoint).font(.caption2.monospaced()).foregroundStyle(.tertiary).lineLimit(1)
                    }
                    if profile.credentialReference != nil {
                        Label(L("Saved Keychain reference (unused)"), systemImage: "key.fill")
                            .font(.caption2).foregroundStyle(.tertiary)
                    }
                }
            }
            .toggleStyle(.switch)
            HStack(spacing: 8) {
                Button(L("Edit…"), action: edit)
                Button(L("Remove"), role: .destructive, action: remove)
            }
            .font(.caption)
        }
        .padding(.vertical, 2)
    }

    private var healthIcon: String {
        switch health {
        case .disabled: return "pause.circle"
        case .attention: return "exclamationmark.triangle.fill"
        case .ready: return "checkmark.circle.fill"
        }
    }

    private var healthColor: Color {
        switch health {
        case .disabled: return .secondary
        case .attention: return FL.warning
        case .ready: return FL.good
        }
    }
}

private struct ProviderProfileEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var profile: ProviderProfile
    @State private var optionRows: [OptionRow]
    @State private var error: String?
    var manifests: [PluginManifest]
    var inspectionOnly: Bool
    var save: (ProviderProfile) throws -> Void

    init(profile: ProviderProfile, manifests: [PluginManifest], inspectionOnly: Bool,
         save: @escaping (ProviderProfile) throws -> Void) {
        _profile = State(initialValue: profile)
        _optionRows = State(initialValue: profile.configuration.sorted { $0.key < $1.key }.map { OptionRow(key: $0.key, value: $0.value) })
        self.manifests = manifests
        self.inspectionOnly = inspectionOnly
        self.save = save
    }

    private var compatiblePlugins: [PluginManifest] {
        manifests.filter { $0.guardrailProvider == profile.provider }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(profile.name.isEmpty ? L("Add Provider Profile") : L("Edit Provider Profile"))
                .font(.headline)
            Form {
                Section(L("Identity")) {
                    TextField(L("Name"), text: $profile.name)
                    if !inspectionOnly {
                        Picker(L("Provider"), selection: $profile.provider) {
                            ForEach(PluginManifest.GuardrailProvider.allCases, id: \.self) { provider in
                                Text(provider.title).tag(provider)
                            }
                        }
                    }
                    Toggle(L("Enabled"), isOn: $profile.enabled)
                }

                Section {
                    TextField(inspectionOnly ? L("Endpoint URL") : L("Endpoint (optional)"), text: Binding(
                        get: { profile.endpoint ?? "" },
                        set: { profile.endpoint = $0.isEmpty ? nil : $0 }
                    ))
                    Text(L("Enter the origin to match all its paths, or add a path to match it exactly. Query strings on inspected requests are ignored."))
                        .font(.caption).foregroundStyle(.secondary)
                    if !inspectionOnly {
                        TextField(L("Keychain reference (optional)"), text: Binding(
                            get: { profile.credentialReference ?? "" },
                            set: { profile.credentialReference = $0.isEmpty ? nil : $0 }
                        ))
                        Text(L("Use keychain:service/account. Flowlight saves this reference as a note and does not look up the Keychain item."))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                } header: {
                    Text(inspectionOnly ? L("Inspected endpoint") : L("Connection"))
                }

                Section {
                    if compatiblePlugins.isEmpty {
                        Text(L("No installed plugins use this provider."))
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        ForEach(compatiblePlugins) { plugin in
                            Toggle(isOn: assignment(for: plugin.id)) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(plugin.name)
                                    Text(plugin.enabled ? L("Plugin enabled") : L("Plugin disabled"))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                } header: {
                    Text(L("Inspection plugins"))
                }

                if !inspectionOnly {
                    Section {
                        ForEach($optionRows) { $row in
                            HStack(spacing: 8) {
                                TextField(L("Option"), text: $row.key)
                                TextField(L("Value"), text: $row.value)
                                Button {
                                    optionRows.removeAll { $0.id == row.id }
                                } label: {
                                    Image(systemName: "minus.circle")
                                }
                                .buttonStyle(.borderless)
                                .accessibilityLabel(L("Remove provider option"))
                            }
                        }
                        Button(L("Add Option")) { optionRows.append(OptionRow()) }
                        Text(L("Options are local non-secret metadata. API keys, tokens, passwords, and other credentials are rejected."))
                            .font(.caption).foregroundStyle(.secondary)
                    } header: {
                        Text(L("Provider options"))
                    }
                }
            }
            .formStyle(.grouped)
            .onChange(of: profile.provider) {
                profile.pluginIDs.removeAll()
            }

            if let error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(FL.warning)
            }
            HStack {
                Spacer()
                Button(L("Cancel")) { dismiss() }
                Button(L("Save"), action: saveProfile)
                    .keyboardShortcut(.defaultAction)
                    .disabled(profile.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 600, height: 650)
    }

    private func assignment(for pluginID: String) -> Binding<Bool> {
        Binding(get: {
            profile.pluginIDs.contains(pluginID)
        }, set: { assigned in
            if assigned {
                if !profile.pluginIDs.contains(pluginID) { profile.pluginIDs.append(pluginID) }
            } else {
                profile.pluginIDs.removeAll { $0 == pluginID }
            }
        })
    }

    private func saveProfile() {
        var configuration: [String: String] = [:]
        for row in optionRows {
            let key = row.key.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty else { continue }
            configuration[key] = row.value
        }
        profile.configuration = configuration
        do {
            try save(profile)
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }

    private struct OptionRow: Identifiable {
        let id = UUID()
        var key = ""
        var value = ""

        init(key: String = "", value: String = "") {
            self.key = key
            self.value = value
        }
    }
}

private struct PluginSettingsRow: View {
    var plugin: PluginManifest
    var setEnabled: (Bool) -> Void
    var configure: (() -> Void)?
    var exportPackage: (() -> Void)?
    var backfill: () -> Void
    var remove: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(isOn: Binding(get: { plugin.enabled }, set: setEnabled)) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(plugin.name).font(.callout.bold())
                        PluginPill(plugin.kind.title)
                        PluginPill(plugin.guardrailProvider.title)
                        PluginPill(plugin.source.title)
                        PluginPill(plugin.provenance.reviewStatus.title)
                        if !plugin.script.isEmpty { PluginPill(L("JavaScript")) }
                        if plugin.capabilities.contains(.suggestAction) || plugin.capabilities.contains(.suggestGuardrail) {
                            PluginPill(L("Suggests reviewed actions"))
                        }
                    }
                    Text(plugin.description).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Text(plugin.privacySummary).font(.caption2).foregroundStyle(.tertiary).fixedSize(horizontal: false, vertical: true)
                    Text(L("%@ · v%@ · rule v%lld", plugin.publisher.title, plugin.version, plugin.ruleVersion))
                        .font(.caption2).foregroundStyle(.tertiary)
                    if !plugin.provenance.packageDigest.isEmpty {
                        Text(L("Package %@ · Script %@", plugin.provenance.packageDigest.shortDigest, plugin.provenance.scriptDigest.shortDigest))
                            .font(.caption2).foregroundStyle(.tertiary)
                    }
                    if !plugin.configuration.isEmpty {
                        Text(L("Configured: %@", plugin.configuration.keys.sorted().joined(separator: ", ")))
                            .font(.caption2).foregroundStyle(.tertiary)
                    }
                }
            }
            .toggleStyle(.switch)
            HStack(spacing: 8) {
                if let configure { Button(L("Configure…"), action: configure) }
                if let exportPackage { Button(L("Export…"), action: exportPackage) }
                Button(L("Backfill"), action: backfill)
                if let remove { Button(L("Remove"), role: .destructive, action: remove) }
            }
            .font(.caption)
        }
        .padding(.vertical, 2)
    }
}

struct PluginPackageReviewSheet: View {
    var review: PluginPackageReview
    var close: (Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(L("Review Plugin Package")).font(.headline)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            Text(review.manifest.name).font(.callout.bold())
                            PluginPill(review.signatureStatus.title)
                            PluginPill(review.manifest.kind.title)
                            if !review.manifest.script.isEmpty { PluginPill(L("JavaScript")) }
                        }
                        Text(review.manifest.description).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        Text(review.manifest.privacySummary).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    Divider()
                    Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                        reviewRow(L("Plugin ID"), review.manifest.id)
                        reviewRow(L("Version"), review.manifest.version)
                        reviewRow(L("Publisher"), review.manifest.publisher.title)
                        reviewRow(L("Provider"), review.manifest.guardrailProvider.title)
                        reviewRow(L("Channel"), review.manifest.provenance.distributionChannel.title)
                    }
                    digestRow(L("Package digest"), review.packageDigest)
                    digestRow(L("Script digest"), review.scriptDigest)
                    GroupBox(L("Permissions")) {
                        FlowPillLine(items: review.manifest.permissions.map(\.title))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    GroupBox(L("Privacy")) {
                        FlowPillLine(items: review.manifest.privacy.categories.map(\.title))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if !review.manifest.script.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(L("JavaScript source")).font(.caption.bold()).foregroundStyle(.secondary)
                            ScrollView([.horizontal, .vertical]) {
                                Text(review.manifest.script)
                                    .font(.caption.monospaced())
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: true, vertical: true)
                                    .frame(maxWidth: .infinity, alignment: .topLeading)
                            }
                            .frame(height: 180)
                            .padding(8)
                            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 6))
                        }
                    }
                    if !review.warnings.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(review.warnings, id: \.self) { warning in
                                Text(warning).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    Text(L("Plugins are advisory. Installing this package does not let it block, rewrite, mock, transform, save settings, upload, or export traffic."))
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                Spacer()
                Button(L("Cancel")) { close(false) }
                Button(L("Install")) { close(true) }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 680, height: 650)
    }

    private func reviewRow(_ key: String, _ value: String) -> some View {
        GridRow {
            Text(key).font(.caption).foregroundStyle(.secondary)
            Text(value.isEmpty ? L("Not declared") : value)
                .font(.caption)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func digestRow(_ key: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(key).font(.caption).foregroundStyle(.secondary)
            Text(value.isEmpty ? L("Not declared") : value.digestGroups)
                .font(.caption.monospaced())
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct FlowPillLine: View {
    var items: [String]

    var body: some View {
        WrappingHStack(items: items) { item in PluginPill(item) }
    }
}

private struct WrappingHStack<Item: Hashable, Content: View>: View {
    var items: [Item]
    var content: (Item) -> Content

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 110), spacing: 6)], alignment: .leading, spacing: 6) {
            ForEach(items, id: \.self) { item in content(item) }
        }
    }
}

private struct PluginConfigurationSheet: View {
    @Environment(\.dismiss) private var dismiss
    var plugin: PluginManifest
    var save: ([String: String]) -> Void
    @State private var rows: [ConfigurationRow]

    init(plugin: PluginManifest, save: @escaping ([String: String]) -> Void) {
        self.plugin = plugin
        self.save = save
        _rows = State(initialValue: plugin.configuration.sorted { $0.key < $1.key }.map { ConfigurationRow(key: $0.key, value: $0.value) })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L("Configure %@", plugin.name)).font(.headline)
            Text(L("Configuration is stored locally as string key/value metadata. It does not grant a plugin network, file, or traffic mutation access."))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            ScrollView {
                VStack(spacing: 8) {
                    ForEach($rows) { $row in
                        HStack(spacing: 8) {
                            TextField(L("Key"), text: $row.key).textFieldStyle(.roundedBorder)
                            TextField(L("Value"), text: $row.value).textFieldStyle(.roundedBorder)
                            Button { rows.removeAll { $0.id == row.id } } label: { Image(systemName: "minus.circle") }
                                .buttonStyle(.borderless).help(L("Remove this setting"))
                        }
                    }
                }
            }
            HStack {
                Button(L("Add Setting")) { rows.append(ConfigurationRow()) }
                Spacer()
                Button(L("Cancel")) { dismiss() }
                Button(L("Save")) {
                    save(Dictionary(uniqueKeysWithValues: rows.compactMap { row in
                        let key = row.key.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !key.isEmpty else { return nil }
                        return (key, row.value)
                    }))
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 520, height: 360)
    }

    private struct ConfigurationRow: Identifiable {
        let id = UUID()
        var key = ""
        var value = ""
    }
}

private struct PluginPill: View {
    var text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(.caption2.bold())
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(.quaternary.opacity(0.7), in: Capsule())
    }
}

private extension PluginManifest.Publisher {
    var title: String {
        switch self {
        case .official: return L("Official")
        case .thirdParty: return L("Third-party")
        }
    }
}

private extension PluginManifest.Source {
    var title: String {
        switch self {
        case .builtIn: return L("Built-in")
        case .installed: return L("Installed")
        }
    }
}

private extension String {
    var shortDigest: String {
        guard count > 12 else { return self }
        return String(prefix(12))
    }

    var digestGroups: String {
        stride(from: 0, to: count, by: 16).map { offset in
            let start = index(startIndex, offsetBy: offset)
            let end = index(start, offsetBy: Swift.min(16, count - offset))
            return String(self[start..<end])
        }.joined(separator: " ")
    }
}
