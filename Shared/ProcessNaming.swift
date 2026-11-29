import Darwin
import Foundation

/// What to call a process that isn't inside an `.app` bundle.
///
/// The obvious answer — the executable's filename — is wrong for the installers that keep one file per release.
/// Claude Code's native install is `~/.local/share/claude/versions/2.1.283`, so the filename *is* the version:
/// naming the process after it splits one agent into a new identity on every update, and takes its allowlist,
/// its guardrails and its inspected history with it. The tool's own directory is the stable name.
///
/// Both capture engines need the same answer. The sampler and the Network Extension resolve processes through
/// different APIs, and when they disagree the same agent appears twice — once per engine.
enum ProcessNaming {
    /// The `bin.pi` entries published by Pi's current and legacy npm packages. The managed installer and
    /// Homebrew run the same modules via npm symlinks, and the Nix wrapper passes the current module to Node.
    static func piEntryPoint(_ path: String, resolveSymlink: (String) -> String = {
        URL(fileURLWithPath: $0).resolvingSymlinksInPath().path
    }) -> Bool {
        guard path.hasPrefix("/") else { return false }
        func matches(_ candidate: String) -> Bool {
            let components = candidate.split(separator: "/")
            return components.suffix(6).elementsEqual(["node_modules", "@earendil-works", "pi-coding-agent",
                                                       "dist", "bundle", "cli.js"])
                || components.suffix(5).elementsEqual(["node_modules", "@mariozechner", "pi-coding-agent",
                                                       "dist", "cli.js"])
        }
        if matches(path) { return true }
        guard path.split(separator: "/").last == "pi" else { return false }
        return matches(resolveSymlink(path))
    }

    /// Only the executable or Node's actual script operand proves Pi. A package mentioned in a flag, prompt,
    /// shell command, npm installer, or a different Node script doesn't identify that process as the agent.
    static func identifiesPi(path: String, arguments: () -> [String]) -> Bool {
        if piEntryPoint(path) { return true }
        let executable = path.split(separator: "/").last
        guard executable == "node" || executable == "nodejs" else { return false }
        let operands = arguments().dropFirst()
        let script = operands.first == "--" ? operands.dropFirst().first : operands.first
        return script.map { piEntryPoint(String($0)) } ?? false
    }

    /// KERN_PROCARGS2 contains the executable path, then NUL padding and argc argument strings. Stop before
    /// the environment. Both capture engines need the script operand when the executable itself is Node.
    static func launchArguments(pid: Int32) -> (path: String, argv: [String])? {
        guard pid > 1 else { return nil }
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        let start = MemoryLayout<Int32>.size
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > start else { return nil }
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &bytes, &size, nil, 0) == 0, size > start,
              let end = bytes[start..<size].firstIndex(of: 0), end > start else { return nil }
        let argc = Int(bytes.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })
        guard argc >= 0 else { return nil }
        var index = end
        while index < size, bytes[index] == 0 { index += 1 }
        var argv: [String] = []
        while index < size, argv.count < argc {
            let argumentStart = index
            while index < size, bytes[index] != 0 { index += 1 }
            argv.append(String(decoding: bytes[argumentStart..<index], as: UTF8.self))
            index += 1
        }
        return (String(decoding: bytes[start..<end], as: UTF8.self), argv)
    }

    /// Directories that name a layout rather than a tool, so they are never the answer.
    static let genericDirectories: Set<String> = ["bin", "sbin", "libexec", "versions", "current", "latest",
                                                  "lib", "share", "local", "macos"]

    /// The last path component that reads like a name: it contains a letter, isn't a version, isn't one of the
    /// layout directories above, and isn't a dotted support folder (`.local`, `.claude`). Empty when nothing
    /// qualifies, which leaves the caller with its own fallbacks (`proc_name`, then the pid).
    static func displayName(fromPathComponents components: [String]) -> String {
        for component in components.reversed() {
            let lower = component.lowercased()
            if component.contains(where: \.isLetter), !isVersion(component), !genericDirectories.contains(lower),
               !lower.hasPrefix(".") {
                return component
            }
        }
        return ""
    }

    /// `2.1.283`, `v2.1.283`, `20.11.0-1` — digits and dots, an optional leading `v`, an optional `-build` tail.
    /// The `v` form is why "contains a letter" isn't enough on its own to call something a name.
    static func isVersion(_ component: String) -> Bool {
        var s = Substring(component)
        if s.first == "v" || s.first == "V" { s = s.dropFirst() }
        guard let first = s.first, first.isNumber, s.contains(".") else { return false }
        return s.allSatisfy { $0.isNumber || $0 == "." || $0 == "-" }
    }

    /// Names learned for executables whose filename is a version.
    ///
    /// `proc_pidpath` fails whenever the path cannot be read — the commonest case being a process that has since
    /// exited, which for a short-lived agent invocation is most of them. The caller then falls back to
    /// `proc_name`, which returns the filename, and for an installer that keeps one file per release the
    /// filename *is* the version. So the whole point of this file was defeated by a failure mode it never saw:
    /// the path-based rule was correct and simply never ran, and `2.1.283` went into the database as an identity
    /// of its own.
    ///
    /// Remembering the answer from the times the path *was* readable fixes that, because the same executable is
    /// resolved successfully many times before it is resolved badly once.
    private static let memo = NSLock()
    nonisolated(unsafe) private static var namesByVersion: [String: String] = [:]

    /// Records that this version-shaped filename belongs to a tool of this name.
    static func remember(version: String, as name: String) {
        guard isVersion(version), !name.isEmpty, !isVersion(name) else { return }
        memo.lock(); defer { memo.unlock() }
        namesByVersion[version] = name
    }

    /// The tool a version-shaped filename belongs to, if it has ever been seen with a readable path.
    static func rememberedName(forVersion version: String) -> String? {
        memo.lock(); defer { memo.unlock() }
        return namesByVersion[version]
    }

    /// What to record when all that is known about a process is its filename.
    ///
    /// A version is never an identity: taking one would give the agent a new name, a new allowlist and a new
    /// history on every update, which is the failure this whole file exists to prevent. Better a remembered
    /// name, and failing that an honest `pid N` — a row labelled by pid is obviously incomplete, where a row
    /// labelled `2.1.283` looks like an answer.
    static func identity(fromFilename filename: String, pid: Int32) -> String {
        guard isVersion(filename) else { return filename }
        return rememberedName(forVersion: filename) ?? "pid \(pid)"
    }

    static func displayName(path: String) -> String {
        displayName(fromPathComponents: path.split(separator: "/").map(String.init))
    }

    /// What to show a person. `claude` is the identity — it keys the allowlist, the guardrails and the history —
    /// but "Claude Code" is its name, and a table that says `claude` next to `Google Chrome` is telling the
    /// reader to know which command-line tool is which. Only the label changes; the identifier does not.
    static func friendlyName(executable name: String) -> String {
        guard !name.isEmpty else { return name }
        return AgentCatalog.knownAgent(bundleID: name, appName: name)?.name ?? name
    }
}
