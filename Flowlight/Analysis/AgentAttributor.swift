import Darwin
import Foundation

/// Agents known by name plus those discovered by their LLM API traffic, shared across threads.
final class AgentRegistry: @unchecked Sendable {
    static let shared = AgentRegistry()
    private var discovered: Set<String> = []
    private let lock = NSLock()

    func insert(_ bundleID: String) { lock.lock(); discovered.insert(bundleID); lock.unlock() }
    func insert(contentsOf ids: Set<String>) { lock.lock(); discovered.formUnion(ids); lock.unlock() }

    func isDiscovered(_ bundleID: String) -> Bool { lock.lock(); defer { lock.unlock() }; return discovered.contains(bundleID) }

    /// Display name when the app is an agent.
    func name(bundleID: String, appName: String) -> String? {
        if let known = AgentCatalog.knownAgent(bundleID: bundleID, appName: appName) { return known.name }
        return isDiscovered(bundleID) ? appName : nil
    }
}

/// Reads parent PID and command line for live processes (cached briefly; PIDs are reused over time).
final class SystemProcessTable: @unchecked Sendable {
    static let shared = SystemProcessTable()
    private let lookup = ProcessLookup()
    private var cache: [Int32: (snapshot: ProcessSnapshot, at: Date)] = [:]
    private let lock = NSLock()

    func snapshot(_ pid: Int32) -> ProcessSnapshot? {
        lock.lock()
        if let hit = cache[pid], Date().timeIntervalSince(hit.at) < 30 { lock.unlock(); return hit.snapshot }
        lock.unlock()
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let meta = lookup.info(pid: pid)
        let snapshot = ProcessSnapshot(pid: pid, ppid: info.kp_eproc.e_ppid, bundleID: meta.bundleID, name: meta.name,
                                       argv: Self.arguments(pid: pid))
        lock.lock()
        if cache.count > 4000 { cache.removeAll() }
        cache[pid] = (snapshot, Date())
        lock.unlock()
        return snapshot
    }

    static func arguments(pid: Int32) -> [String] {
        ProcessNaming.launchArguments(pid: pid)?.argv ?? []
    }
}

/// Fills in `parentAgent` / `mcpServer` on flow keys before they're stored.
final class AgentAttributor: @unchecked Sendable {
    static let shared = AgentAttributor()
    private let processLookup: (Int32) -> ProcessSnapshot?
    private let loadMCPServers: () -> [MCPServerConfig]
    private var servers: [MCPServerConfig] = []
    private var loadedAt = Date.distantPast
    private var cache: [Int32: (context: AgentContext?, at: Date)] = [:]
    private let lock = NSLock()
    var enabled = true

    #if APP_STORE
    private var approvedMCPRevision: UInt64 = 0
    private var approvedMCPByAgent: [String: [ApprovedMCPServer]] = [:]
    private var approvedMCPValidUntil: TimeInterval = 0
    #endif

    private static func loadDefaultMCPServers() -> [MCPServerConfig] {
        #if APP_STORE
        [] // Store live configuration comes exclusively from security-scoped workspace roots.
        #else
        MCPConfigReader.load()
        #endif
    }

    init(processLookup: @escaping (Int32) -> ProcessSnapshot? = SystemProcessTable.shared.snapshot,
         loadMCPServers: @escaping () -> [MCPServerConfig] = AgentAttributor.loadDefaultMCPServers) {
        self.processLookup = processLookup
        self.loadMCPServers = loadMCPServers
    }

    var mcpServers: [MCPServerConfig] {
        lock.lock(); defer { lock.unlock() }
        if Date().timeIntervalSince(loadedAt) > 300 {   // configs change rarely; re-read every 5 minutes
            servers = loadMCPServers()
            loadedAt = Date()
        }
        return servers
    }

    #if APP_STORE
    /// Start a new scan. Root changes and Forget discard the old publication synchronously.
    func beginApprovedMCPRefresh(invalidate: Bool) -> UInt64 {
        lock.lock(); defer { lock.unlock() }
        approvedMCPRevision += 1
        if invalidate {
            approvedMCPByAgent = [:]
            approvedMCPValidUntil = 0
        }
        return approvedMCPRevision
    }

    func publishApprovedMCP(_ servers: [ApprovedMCPServer], revision: UInt64,
                            now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        let byAgent = Dictionary(grouping: Set(servers), by: \.agentID)
        lock.lock(); defer { lock.unlock() }
        guard approvedMCPRevision == revision else { return }
        approvedMCPByAgent = byAgent
        // Even if a refresh stalls, the host cannot keep using evidence it can no longer read.
        approvedMCPValidUntil = now + 30
    }

    func approvedMCPLabel(owner: ApprovedMCPOwner, host: String, port: UInt16,
                          now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> String? {
        guard let agentID = owner.agentID else { return nil }
        let endpoint = ApprovedMCPServer.Endpoint(host: host, port: port)
        let commands = owner.commandEvidence
        lock.lock(); defer { lock.unlock() }
        guard now < approvedMCPValidUntil, let candidates = approvedMCPByAgent[agentID] else { return nil }
        var match: String?
        for server in candidates {
            guard (endpoint != nil && server.endpoint == endpoint) || server.command.map(commands.contains) == true else {
                continue
            }
            // Multiple roots may agree on a display name. Disagreeing names are ambiguous without project proof.
            if let match, match != server.name { return nil }
            match = server.name
        }
        return match
    }
    #endif

    func enrich(_ batches: [TrafficBatch], verifiedCaptureOwners: Bool = false) -> [TrafficBatch] {
        guard enabled else { return batches }
        let servers = mcpServers
        return batches.map { batch in
            var batch = batch
            batch.records = batch.records.map { record in
                var record = record
                guard record.key.pid > 1 else { return record }
                #if APP_STORE
                let verifiedKey = record.key
                #endif
                if let context = context(for: record.key, servers: servers) {
                    if record.key.parentAgent == nil {
                        record.key.parentAgent = context.agentBundleID
                        record.key.parentAgentName = context.agentName
                        record.key.mcpServer = context.mcpServer
                    }
                    if record.key.parentAgent == context.agentBundleID {
                        applyLauncher(forAgentPID: context.agentPID, to: &record.key)
                    }
                } else if record.key.parentAgent == nil {
                    let isPi = record.key.bundleID == AgentCatalog.pi.canonicalID
                    let candidates = servers.filter { ($0.client == AgentCatalog.pi.name) == isPi }
                    if let remote = AgentLineage.remoteServer(forHost: record.key.domain, servers: candidates) {
                        record.key.mcpServer = remote.name   // the agent talking to a remote MCP server itself
                    }
                    if AgentRegistry.shared.name(bundleID: record.key.bundleID,
                                                 appName: record.key.appName) != nil {
                        applyLauncher(forAgentPID: record.key.pid, to: &record.key)
                    }
                }
                #if APP_STORE
                // Rewritten proxy legs have been associated by destination. Inspect has the exact filter owner.
                if verifiedCaptureOwners && verifiedKey.routeProxyBundleID == nil && verifiedKey.mcpServer == nil {
                    let owner = ApprovedMCPOwner(bundleID: verifiedKey.bundleID, parentAgent: verifiedKey.parentAgent,
                                                 executablePath: verifiedKey.appPath)
                    if let label = approvedMCPLabel(owner: owner, host: verifiedKey.domain, port: verifiedKey.port) {
                        record.key.mcpServer = label
                    }
                }
                #endif
                return record
            }
            return batch
        }
    }

    /// The agent a process works for, when it's a descendant of one (for connections seen by the inspection proxy).
    func agentContext(for key: FlowKey) -> AgentContext? {
        context(for: key, servers: mcpServers)
    }

    private func applyLauncher(forAgentPID pid: Int32, to key: inout FlowKey) {
        guard pid > 1 else { return }
        let launchers = AgentLineage.launchers(forAgentPID: pid, lookup: processLookup)
        guard let launcher = launchers.first else { return }
        key.launcherBundleID = launcher.bundleID
        key.launcherName = launcher.name
        key.launcherPath = launcher.argv.first
        if launchers.count > 1 {
            let upstream = launchers[1]
            key.upstreamLauncherBundleID = upstream.bundleID
            key.upstreamLauncherName = upstream.name
            key.upstreamLauncherPath = upstream.argv.first
        }
    }

    private func context(for key: FlowKey, servers: [MCPServerConfig]) -> AgentContext? {
        lock.lock()
        if let hit = cache[key.pid], Date().timeIntervalSince(hit.at) < 30 { lock.unlock(); return hit.context }
        lock.unlock()
        let context = AgentLineage.context(for: key.pid, lookup: processLookup,
                                           agentName: AgentRegistry.shared.name, servers: servers)
        lock.lock()
        if cache.count > 4000 { cache.removeAll() }
        cache[key.pid] = (context, Date())
        lock.unlock()
        return context
    }
}
