import AppKit
import Darwin
import Foundation

/// The applications on this Mac, by name and bundle identifier.
///
/// Focus matches an app by its bundle identifier, so anything that lets someone name an app has to end up with
/// one. Typing "Cursor" has to become `com.todesktop.230313mzl4w4u92` somewhere; bundle metadata provides
/// that mapping for apps, while an unambiguous command-line agent can use its catalog identity.
enum InstalledApps {
    /// Filesystem evidence behind an installed identity.
    enum ScanEvidence: String, Equatable, Hashable, Sendable {
        case applicationBundle
        case packageEntryPoint
    }

    /// Evidence that version values came from the bundle's Info.plist, rather than a guessed filename or path.
    enum VersionEvidence: String, Equatable, Hashable, Sendable {
        case bundleInfoDictionary
    }

    struct App: Equatable, Identifiable, Sendable {
        var name: String
        var bundleID: String
        var path: String
        var id: String { bundleID }
        /// What the app told macOS it wants Bluetooth for, when it declares a use. This is the app saying it is
        /// built to use the radio — not macOS saying it was granted access, which no ordinary app can read.
        var bluetoothPurpose: String?
        /// The user-facing version from CFBundleShortVersionString, when the bundle provides one.
        var marketingVersion: String?
        /// The build identifier from CFBundleVersion, when the bundle provides one.
        var buildVersion: String?
        /// Identity evidence is explicit so downstream analysis never has to infer it from a path or filename.
        var scanEvidence: ScanEvidence = .applicationBundle
        /// Version evidence is nil when neither Info.plist version key contained a usable string.
        var versionEvidence: VersionEvidence? = nil
    }

    struct ScanResult: Sendable {
        var apps: [App]
        var complete: Bool
    }

    private static let condition = NSCondition()
    private static var cached: ScanResult?
    private static var scanning = false

    /// Where applications live. The system folder is included because Safari and Mail are perfectly reasonable
    /// things to focus on, and they aren't in /Applications.
    private static var searchPaths: [String] {
        ["/Applications", "/System/Applications", NSHomeDirectory() + "/Applications"]
    }

    /// A complete catalog is retained for synchronous lookups. Callers that can be first to ask load off the main
    /// actor; a partial scan is returned to that caller but never poisons every later lookup.
    static func all() -> [App] { scan().apps }

    static func scan(refresh: Bool = false) -> ScanResult {
        cachedScan(refresh: refresh) {
            let result = scan(in: searchPaths)
            return result
        }
    }

    private static func infoString(_ bundle: Bundle, key: String) -> String? {
        guard let value = bundle.object(forInfoDictionaryKey: key) as? String else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func cachedScan(refresh: Bool = false, _ load: () -> ScanResult) -> ScanResult {
        condition.lock()
        if !refresh, let cached { condition.unlock(); return cached }
        if scanning {
            repeat { condition.wait() } while scanning
            if let cached { condition.unlock(); return cached }
        }
        scanning = true
        condition.unlock()

        let result = load()
        condition.lock()
        if result.complete { cached = result }
        scanning = false
        condition.broadcast()
        condition.unlock()
        return result
    }

    static func resetCacheForTesting() {
        condition.lock()
        cached = nil
        condition.unlock()
    }

    static func scan(in searchPaths: [String], manager: FileManager = .default) -> ScanResult {
        let result = scanAll(in: searchPaths, manager: manager)
        var unique: [String: App] = [:]
        for app in result.apps {
            if let existing = unique[app.bundleID], existing.path <= app.path { continue }
            unique[app.bundleID] = app
        }
        return ScanResult(apps: unique.values.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }, complete: result.complete)
    }

    /// Returns every distinct canonical bundle path for advisory inventory. The compatibility `scan` method above
    /// retains one deterministic record per bundle ID for focus and Bluetooth callers.
    static func scanAll(in searchPaths: [String], manager: FileManager = .default,
                        maximumDepth: Int = 8, maximumVisits: Int = 50_000) -> ScanResult {
        var found: [String: App] = [:]
        var complete = true
        for directory in searchPaths {
            guard manager.fileExists(atPath: directory) else { continue }
            let rootURL = URL(fileURLWithPath: directory).standardizedFileURL
            guard let enumerator = manager.enumerator(
                at: rootURL,
                includingPropertiesForKeys: [.isDirectoryKey, .isPackageKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles],
                errorHandler: { _, _ in complete = false; return true }
            ) else {
                complete = false
                continue
            }
            var visits = 0
            for case let url as URL in enumerator {
                visits += 1
                if visits > maximumVisits {
                    complete = false
                    break
                }
                guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                      values.isSymbolicLink != true else {
                    enumerator.skipDescendants()
                    continue
                }
                if values.isDirectory == true,
                   url.pathComponents.count - rootURL.pathComponents.count >= maximumDepth {
                    complete = false
                    enumerator.skipDescendants()
                    continue
                }
                guard url.pathExtension.caseInsensitiveCompare("app") == .orderedSame else { continue }
                enumerator.skipDescendants()
                guard let bundle = Bundle(url: url), let id = bundle.bundleIdentifier, !id.isEmpty else {
                    continue
                }
                let name = (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
                    ?? (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)
                    ?? url.deletingPathExtension().lastPathComponent
                let purpose = (bundle.object(forInfoDictionaryKey: "NSBluetoothAlwaysUsageDescription") as? String)
                    ?? (bundle.object(forInfoDictionaryKey: "NSBluetoothPeripheralUsageDescription") as? String)
                let marketingVersion = infoString(bundle, key: "CFBundleShortVersionString")
                let buildVersion = infoString(bundle, key: "CFBundleVersion")
                let versionEvidence: VersionEvidence? = marketingVersion != nil || buildVersion != nil
                    ? .bundleInfoDictionary : nil
                let canonicalPath = url.resolvingSymlinksInPath().standardizedFileURL.path
                let key = "\(id.lowercased()):\(canonicalPath)"
                found[key] = App(name: name, bundleID: id, path: canonicalPath, bluetoothPurpose: purpose,
                                 marketingVersion: marketingVersion, buildVersion: buildVersion,
                                 scanEvidence: .applicationBundle, versionEvidence: versionEvidence)
            }
        }
        return ScanResult(
            apps: found.values.sorted {
                let name = $0.name.localizedCaseInsensitiveCompare($1.name)
                return name == .orderedAscending || (name == .orderedSame && $0.path < $1.path)
            },
            complete: complete && !found.isEmpty
        )
    }

    /// Checks a bounded set of Pi entry points for the agent inventory. The app/Bluetooth inventory stays scoped
    /// to application bundles. Never run a launcher, including to obtain a version.
    static func piInstallation(home: URL = FileManager.default.homeDirectoryForCurrentUser,
                               path: String = ProcessInfo.processInfo.environment["PATH"] ?? "",
                               manager: FileManager = .default) -> App? {
        let search = path.split(separator: ":").prefix(128).map(String.init).filter { $0.hasPrefix("/") }
        var launchers = search.map { $0 + "/pi" }
        launchers += [home.appendingPathComponent(".local/bin/pi").path,
                      home.appendingPathComponent(".nix-profile/bin/pi").path,
                      home.appendingPathComponent(".local/state/nix/profiles/profile/bin/pi").path,
                      "/opt/homebrew/opt/pi-coding-agent/libexec/bin/pi", "/usr/local/opt/pi-coding-agent/libexec/bin/pi"]
        let install = home.appendingPathComponent(".pi/agent/install")
        let descriptor = open(install.appendingPathComponent("current-version").path,
                              O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        if descriptor >= 0 {
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            defer { try? handle.close() }
            var info = stat()
            if fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
               let data = try? handle.read(upToCount: 128), data.count < 128,
               let version = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .newlines),
               version.first?.isASCII == true, version.first?.isNumber == true,
               version.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                   || [43, 45, 46, 95].contains($0) }) {
                launchers.append(install.appendingPathComponent("releases/\(version)/node_modules/.bin/pi").path)
            }
        }
        guard let executable = launchers.first(where: {
            manager.isExecutableFile(atPath: $0) && (ProcessNaming.piEntryPoint($0) || isOfficialNixPiLauncher($0, manager: manager))
        }) else { return nil }
        return App(name: AgentCatalog.pi.name, bundleID: AgentCatalog.pi.canonicalID, path: executable,
                   scanEvidence: .packageEntryPoint)
    }

    /// The official Darwin flake uses Nix's shell makeWrapper, not an npm symlink. Accept only its generated
    /// PATH prologue and final exec of the current package's bin.pi, all under the canonical Nix store.
    /// This is installation evidence, not a general shell parser or runtime process attribution.
    static func isOfficialNixPiLauncher(_ launcherPath: String, store: URL = URL(fileURLWithPath: "/nix/store"),
                                        manager: FileManager = .default) -> Bool {
        let launcher = URL(fileURLWithPath: launcherPath).resolvingSymlinksInPath()
        let storePath = store.resolvingSymlinksInPath().path
        let prefix = NSRegularExpression.escapedPattern(for: storePath) + #"/[0-9abcdfghijklmnpqrsvwxyz]{32}-"#
        let version = #"[0-9][a-zA-Z0-9.+_-]*"#
        func matches(_ path: String, _ suffix: String) -> Bool {
            path.range(of: #"\A"# + prefix + suffix + #"\z"#, options: .regularExpression) != nil
        }
        guard matches(launcher.path, "pi-" + version + "/bin/pi"),
              manager.isExecutableFile(atPath: launcher.path),
              let bytes = boundedRegularFile(launcher.path, maximumBytes: 16 * 1024),
              let script = String(data: bytes, encoding: .utf8), script.hasSuffix("\n") else { return false }
        let lines = script.dropLast().split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let shebang = "#!", shellFlags = " -e", exec = "exec \"", pathStart = "PATH='", pathEnd = "'$PATH"
        guard lines.count == 21, let head = lines.first, head.hasPrefix(shebang), head.hasSuffix(shellFlags),
              let tail = lines.last, tail.hasPrefix(exec),
              let nodeEnd = tail.dropFirst(exec.count).firstIndex(of: "\"") else { return false }
        let shell = String(head.dropFirst(shebang.count).dropLast(shellFlags.count))
        let node = String(tail[tail.index(tail.startIndex, offsetBy: exec.count)..<nodeEnd])
        let output = launcher.deletingLastPathComponent().deletingLastPathComponent()
        let package = output.appendingPathComponent("lib/pi/node_modules/@earendil-works/pi-coding-agent")
        let cli = package.appendingPathComponent("dist/bundle/cli.js").path
        let terminal = "exec \"\(node)\"  \(cli) \"$@\""
        func isExecutableInStore(_ path: String, suffix: String) -> Bool {
            matches(path, suffix)
                && matches(URL(fileURLWithPath: path).resolvingSymlinksInPath().path, suffix)
                && manager.isExecutableFile(atPath: path)
        }
        guard tail == terminal || tail == terminal + " ",
              isExecutableInStore(shell, suffix: "bash(?:-interactive)?-" + version + "/bin/bash"),
              isExecutableInStore(node, suffix: "nodejs(?:-slim)?-" + version + "/bin/node") else { return false }
        let nodeBin = (node as NSString).deletingLastPathComponent
        let beginPath = "PATH=${PATH:+':'$PATH':'}"
        let endPath = ["PATH=${PATH#':'}", "PATH=${PATH%':'}", "export PATH"]
        let nodePath = [beginPath, "if [[ $PATH != *':''\(nodeBin)'':'* ]]; then", "    PATH=$PATH'\(nodeBin)'", "fi"] + endPath
        guard Array(lines[1...7]) == nodePath else { return false }
        for (offset, dependency) in [(8, "ripgrep"), (14, "fd")] {
            let assignment = lines[offset + 2]
            guard assignment.hasPrefix(pathStart), assignment.hasSuffix(pathEnd) else { return false }
            let bin = String(assignment.dropFirst(pathStart.count).dropLast(pathEnd.count))
            guard matches(bin, dependency + "-" + version + "/bin"),
                  Array(lines[offset..<(offset + 6)]) == [beginPath, "PATH=${PATH/':''\(bin)'':'/':'}", assignment] + endPath
            else { return false }
        }
        // Bind the wrapper to an actual, in-package Node entry point. No wrapper or module is executed.
        let manifest = package.appendingPathComponent("package.json")
        guard package.resolvingSymlinksInPath().path == package.path,
              URL(fileURLWithPath: cli).resolvingSymlinksInPath().path == cli,
              boundedRegularFile(cli, maximumBytes: nil) != nil,
              let data = boundedRegularFile(manifest.path, maximumBytes: 32 * 1024),
              let metadata = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              metadata["name"] as? String == AgentCatalog.pi.canonicalID,
              let packageVersion = metadata["version"] as? String,
              output.lastPathComponent.dropFirst(33) == "pi-\(packageVersion)",
              let bin = metadata["bin"] as? [String: String] else { return false }
        return bin["pi"] == "dist/bundle/cli.js"
    }

    /// With no read limit, check that the named regular file exists without reading its payload.
    private static func boundedRegularFile(_ path: String, maximumBytes: Int?) -> Data? {
        let fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size > 0 else { return nil }
        guard let maximumBytes else { return Data() }
        guard info.st_size <= maximumBytes, let bytes = try? handle.read(upToCount: maximumBytes + 1),
              bytes.count == info.st_size else { return nil }
        return bytes
    }

    /// The applications built to use Bluetooth, as they say so themselves in their Info.plist.
    ///
    /// macOS records which of them you actually granted access to in a database an app cannot read, so this is the
    /// nearest honest answer: who asked, not who was allowed. The UI says which of the two it is showing.
    static func bluetoothUsers(_ apps: [App] = all()) -> [App] {
        apps.filter { $0.bluetoothPurpose != nil }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// Matches on name or identifier, so "cursor" and "com.todesktop" both find the same app.
    static func search(_ query: String, in apps: [App]) -> [App] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !term.isEmpty else { return [] }
        return apps.filter { $0.name.lowercased().contains(term) || $0.bundleID.lowercased().contains(term) }
    }

    /// What someone typed, as an app worth focusing on. A bundle identifier is taken at its word — a command-line
    /// agent has no application bundle to find, and refusing to focus on one you can name would be daft.
    static func target(forTyped text: String, apps: [App] = all()) -> FocusTarget? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        // Policy and Focus share this resolver. The display name and npm coordinates are
        // unambiguous even without a bundle; the bare executable name `pi` is not.
        if AgentCatalog.knownAgent(identity: trimmed) == AgentCatalog.pi {
            return FocusTarget.app(AgentCatalog.pi.canonicalID, name: AgentCatalog.pi.name)
        }
        if let exact = apps.first(where: { $0.bundleID.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            return FocusTarget.app(exact.bundleID, name: exact.name)
        }
        if let named = apps.first(where: { $0.name.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            return FocusTarget.app(named.bundleID, name: named.name)
        }
        // Not an app on this Mac. A dotted, space-free string is an identifier someone knows; anything else is a
        // process name, which is how Flowlight records command-line agents like `claude` and `codex`.
        return FocusTarget.app(trimmed, name: trimmed)
    }
}
