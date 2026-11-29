import Darwin
import Foundation
import Security

struct ProcessInfoRecord: Sendable {
    var pid: Int32
    var bundleID: String
    var name: String
    var path: String
    var teamID: String?
    #if APP_STORE
    /// The Store host cannot read another process's arguments, so retain Pi lineage at capture time.
    var hasPiParent = false
    #endif
}

/// Maps a flow's audit token to pid, bundle id, path and signing identity.
final class ProcessResolver: @unchecked Sendable {
    private var cache: [Data: ProcessInfoRecord] = [:]
    private let lock = NSLock()

    func resolve(auditToken: Data?, signingIdentifier: String?) -> ProcessInfoRecord {
        guard let token = auditToken, token.count == MemoryLayout<audit_token_t>.size else {
            return ProcessInfoRecord(pid: -1, bundleID: signingIdentifier ?? "unknown", name: signingIdentifier ?? "unknown", path: "")
        }
        lock.lock()
        if let cached = cache[token] { lock.unlock(); return cached }
        lock.unlock()

        let record = Self.lookup(token: token, signingIdentifier: signingIdentifier)
        lock.lock()
        if cache.count > 4096 { cache.removeAll() }
        cache[token] = record
        lock.unlock()
        return record
    }

    private static func lookup(token: Data, signingIdentifier: String?) -> ProcessInfoRecord {
        // audit_token_t.val[5] is the pid (what audit_token_to_pid returns).
        let auditToken = token.withUnsafeBytes { $0.load(as: audit_token_t.self) }
        let pid = Int32(bitPattern: auditToken.val.5)

        var path = ""
        var identifier = signingIdentifier
        var teamID: String?

        var code: SecCode?
        let attributes = [kSecGuestAttributeAudit: token] as CFDictionary
        if SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess, let code {
            var staticCode: SecStaticCode?
            if SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode {
                var url: CFURL?
                if SecCodeCopyPath(staticCode, [], &url) == errSecSuccess, let url {
                    path = (url as URL).path
                }
                var info: CFDictionary?
                if SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
                   let dict = info as? [String: Any] {
                    identifier = (dict[kSecCodeInfoIdentifier as String] as? String) ?? identifier
                    teamID = dict[kSecCodeInfoTeamIdentifier as String] as? String
                }
            }
        }

        // Code signing can't identify every process (plain command-line tools especially). The extension runs as
        // root, so the executable path is still readable, which gives a name instead of a bare pid.
        if path.isEmpty {
            var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
            if proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 { path = String(cString: buffer) }
        }
        let launch = path.isEmpty ? ProcessNaming.launchArguments(pid: pid) : nil
        if path.isEmpty { path = launch?.path ?? "" }
        let (bundleID, name) = bundleInfo(path: path, fallbackIdentifier: identifier, pid: pid,
                                         arguments: { (launch ?? ProcessNaming.launchArguments(pid: pid))?.argv ?? [] })
        var record = ProcessInfoRecord(pid: pid, bundleID: bundleID, name: name, path: path, teamID: teamID)
        #if APP_STORE
        if AgentCatalog.knownAgent(bundleID: bundleID, appName: name) == nil {
            var current = pid
            for _ in 0..<16 {
                guard current > 1, let parent = BlockEnforcer.parent(of: current), parent > 1, parent != current,
                      let identity = BlockEnforcer.identity(of: parent) else { break }
                if let agent = AgentCatalog.knownAgent(bundleID: identity.bundleID, appName: identity.name) {
                    record.hasPiParent = agent == AgentCatalog.pi
                    break
                }
                current = parent
            }
        }
        #endif
        return record
    }

    /// Prefer the enclosing .app bundle so helpers roll up under their app. A proved Pi script is its own CLI.
    static func bundleInfo(path: String, fallbackIdentifier: String?, pid: Int32,
                           arguments: () -> [String] = { [] }) -> (String, String) {
        if ProcessNaming.identifiesPi(path: path, arguments: arguments) {
            return (AgentCatalog.pi.canonicalID, AgentCatalog.pi.name)
        }
        let components = path.split(separator: "/")
        if let appIndex = components.firstIndex(where: { $0.hasSuffix(".app") }) {
            let appPath = "/" + components[...appIndex].joined(separator: "/")
            let name = String(components[appIndex].dropLast(4))
            if let bundle = Bundle(path: appPath), let id = bundle.bundleIdentifier { return (id, name) }
            return (fallbackIdentifier ?? name, name)
        }
        // Not the filename: an installer that keeps one executable per release (Claude Code's
        // `~/.local/share/claude/versions/2.1.283`) would name the agent after its version, and a new identity
        // every update loses the allowlist, the guardrails and the history attached to the old one.
        let derived = ProcessNaming.displayName(fromPathComponents: components.map(String.init))
        if let filename = components.last.map(String.init), !derived.isEmpty {
            ProcessNaming.remember(version: filename, as: derived)
        }
        // Without a readable path the only candidates are the filename and the signing identifier, and a
        // version-shaped filename is not an identity — see ProcessNaming.identity.
        let fallback = components.last.map { ProcessNaming.identity(fromFilename: String($0), pid: pid) }
        let name = derived.isEmpty ? (fallback ?? fallbackIdentifier ?? "pid \(pid)") : derived
        // Same split as the sampler: the identifier is the executable, the label is the tool's own name.
        return (fallbackIdentifier ?? name, ProcessNaming.friendlyName(executable: name))
    }
}
