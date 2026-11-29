import AppKit

/// Presents the bounded, user-consent folder picker used by both Advisories and Settings.
/// The selected folder is the only root from which package manifests may be inspected.
enum AdvisoryProjectFolderPicker {
    @MainActor
    static func choose() -> AdvisoryInventoryRoot? {
        choose(message: L("Choose an additional project folder. Flowlight also scans bounded package metadata throughout your home folder, while skipping system, generated, and cache folders."))
    }

    @MainActor
    static func chooseAgentRoot() -> AdvisoryInventoryRoot? {
        #if APP_STORE
        choose(message: L("Choose an additional folder for local agent settings scans."), readOnly: true)
        #else
        choose(message: L("Choose an additional folder for local agent settings scans."))
        #endif
    }

    #if APP_STORE
    @MainActor
    static func chooseAgentHome(_ home: URL) -> AdvisoryInventoryRoot? {
        choose(message: L("Choose your home folder to allow read-only Agent Advisories scans."),
               directory: home, readOnly: true)
    }
    #endif

    static func readOnlyBookmark(for url: URL) -> Data? {
        try? url.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
                              includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    @MainActor
    private static func choose(message: String, directory: URL? = nil, readOnly: Bool = false) -> AdvisoryInventoryRoot? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = L("Choose")
        panel.message = message
        if let directory { panel.directoryURL = directory }
        if readOnly { panel.canCreateDirectories = false }
        guard panel.runModal() == .OK, let url = panel.url else { return nil }

        let standardizedURL = url.standardizedFileURL
        // Create the bookmark from the panel URL, which carries the user's selection authorization.
        let bookmark = readOnly ? readOnlyBookmark(for: url) : try? standardizedURL.bookmarkData(
            options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil
        )
        return AdvisoryInventoryRoot(
            path: standardizedURL.path,
            userSelected: true,
            bookmarkData: bookmark
        )
    }
}
