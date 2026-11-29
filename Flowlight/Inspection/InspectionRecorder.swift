import Darwin
import Foundation

/// One request and its response, decrypted by the inspection proxy.
struct HTTPExchange: Identifiable, Equatable, Sendable {
    var id: Int64?
    var started: Date
    var duration: Double
    var scheme: String
    var host: String
    var port: Int
    var method: String
    var path: String
    var status: Int?
    var requestHeaders: [HTTPHeader]
    var requestBody: Data
    var requestSize: Int
    var requestTruncated: Bool
    var responseHeaders: [HTTPHeader]
    var responseBody: Data
    var responseSize: Int
    var responseTruncated: Bool
    var contentType: String
    var pid: Int32
    var bundleID: String
    var appName: String
    /// The agent this process works for (itself, or the agent that started it).
    var agent: String?
    var agentName: String?
    var mcpServer: String?
    var toolCalls: [ToolCall]
    /// Tool results first seen in this exchange: sent back to the model, or returned by an MCP server.
    var toolResults: [ToolResult] = []
    /// JSON-RPC calls to an MCP server over HTTP.
    var mcp: [MCPActivity] = []
    /// What an LLM API call declared: tools, provider-side MCP servers, model, tokens.
    var llm: LLMFacts?
    /// Set when there's no exchange to show, e.g. the app rejected Flowlight's certificate.
    var note: String?
    /// The mock rule that answered this request, when Flowlight replied instead of the server. Its own field
    /// rather than a `note`: a note means "nothing was inspected", and a mocked exchange is fully inspected — it
    /// just didn't come from the host it names, which anyone reading a recorded session has to be able to tell.
    var mockRule: String?
    /// What a guardrail took out of this request before it left. Its own field for the same reason: the exchange
    /// is real and was really sent, but it is not quite what the agent wrote, and that has to be readable.
    var guardrail: String?
    /// What a configured request rewrite changed before the request left. Earlier builds put this text in
    /// `guardrail`; new recordings keep the two effects distinct without altering either enforcement path.
    var requestRewrite: String? = nil
    /// The rule that changed a real upstream response before the client received it. A mock is intentionally not
    /// reused here: a transformed exchange really reached its origin.
    var responseTransform: String? = nil

    var url: String {
        let defaultPort = (scheme == "https" && port == 443) || (scheme == "http" && port == 80)
        return "\(scheme)://\(host)\(defaultPort ? "" : ":\(port)")\(path)"
    }
}

extension HTTPExchange {
    /// The tool or MCP server associated with the request ("curl", "github MCP").
    var via: String? {
        #if APP_STORE
        // A direct connection by the agent also has a destination label when the approved evidence matches.
        if let mcpServer { return "\(mcpServer) MCP" }
        #endif
        guard let agent, agent != bundleID, !appName.isEmpty else { return nil }
        return mcpServer.map { "\($0) MCP" } ?? appName
    }
}

extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

/// Which process owns a TCP connection to the proxy, found from the client's source port.
enum SocketOwner {
    /// The pid with a TCP socket whose local port is `clientPort` and remote port is `proxyPort`. Scans the current
    /// user's processes with libproc; typically a few milliseconds.
    /// True when the connection comes from this process, i.e. the proxy is being asked to proxy itself.
    static func isOwnConnection(clientPort: UInt16, proxyPort: UInt16) -> Bool {
        owns(pid: getpid(), clientPort: clientPort, proxyPort: proxyPort)
    }

    static func pid(clientPort: UInt16, proxyPort: UInt16) -> Int32? {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return nil }
        var pids = [Int32](repeating: 0, count: Int(count) + 64)
        let filled = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<Int32>.size))
        let me = getpid()
        return pids.prefix(Int(max(0, filled))).first { pid in
            pid > 0 && pid != me && owns(pid: pid, clientPort: clientPort, proxyPort: proxyPort)
        }
    }

    private static func owns(pid: Int32, clientPort: UInt16, proxyPort: UInt16) -> Bool {
        let bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard bytes > 0 else { return false }
        let n = Int(bytes) / MemoryLayout<proc_fdinfo>.stride
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: n)
        let got = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, bytes)
        guard got > 0 else { return false }
        for fd in fds.prefix(Int(got) / MemoryLayout<proc_fdinfo>.stride) where fd.proc_fdtype == PROX_FDTYPE_SOCKET {
            var info = socket_fdinfo()
            let size = Int32(MemoryLayout<socket_fdinfo>.size)
            guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDSOCKETINFO, &info, size) == size,
                  info.psi.soi_kind == SOCKINFO_TCP else { continue }
            let ini = info.psi.soi_proto.pri_tcp.tcpsi_ini
            let local = UInt16(bigEndian: UInt16(truncatingIfNeeded: ini.insi_lport))
            let remote = UInt16(bigEndian: UInt16(truncatingIfNeeded: ini.insi_fport))
            if local == clientPort && remote == proxyPort { return true }
        }
        return false
    }
}

/// Turns proxied byte streams into `HTTPExchange`s: parses both directions, pairs requests with responses, attributes
/// them to the process (and agent) behind the connection, reads tool calls, redacts credentials, and hands each
/// finished exchange to `onExchange`.
final class InspectionRecorder: ProxyObserver, @unchecked Sendable {
    private struct Pending {
        var head: HTTPHead
        var body: HTTPBody
        var started: Date
        var mock: String?
        var guardrail: String?
        var requestRewrite: String?
        var responseTransform: String?
    }

    private final class FlowState {
        let request: HTTPStreamParser
        let response: HTTPStreamParser
        var queue: [Pending] = []
        /// Set by the proxy just before the bytes that complete a request it answers itself.
        var nextMock: String?
        var nextGuardrail: String?
        var nextRequestRewrite: String?
        /// Marked by the proxy immediately before the transformed response is fed here. The oldest pending request
        /// is the response being delivered, including on a pipelined keep-alive connection.
        var nextResponseTransform: String?
        var owner: Owner?
        let ownerReady = DispatchSemaphore(value: 0)
        init(limit: Int) {
            request = HTTPStreamParser(direction: .request, limit: limit)
            response = HTTPStreamParser(direction: .response, limit: limit)
        }
    }

    struct Owner: Sendable {
        var pid: Int32 = 0
        var bundleID = ""
        var appName = "Unknown app"
        var appPath = ""
        var agent: String?
        var agentName: String?
        var mcpServer: String?
        #if APP_STORE
        var approvedMCPDisplayOwner: ApprovedMCPOwner?
        #endif
    }

    /// Bodies are parsed up to this size (agents resend whole conversations, so LLM requests get large)…
    var parseLimit = 16 << 20
    /// …and stored up to this size.
    var storeLimit = 2 << 20
    var proxyPort: () -> UInt16? = { nil }
    var onExchange: (HTTPExchange) -> Void = { _ in }
    /// The limits in force, read fresh per exchange so tightening them applies to the next request rather than
    /// the next launch. Loosening them never reaches what is already on disk, which is the safe direction.
    nonisolated(unsafe) var budget: @Sendable () -> InspectionBudget = { InspectionBudget() }

    private var flows: [UUID: FlowState] = [:]
    private let lookupQueue = DispatchQueue(label: "flowlight.inspect.owner", qos: .utility)
    private let emitQueue = DispatchQueue(label: "flowlight.inspect.emit", qos: .utility)
    private let processes = ProcessLookup()
    #if APP_STORE
    private let mcpDisplayAttributor: AgentAttributor

    init(mcpDisplayAttributor: AgentAttributor = .shared) {
        self.mcpDisplayAttributor = mcpDisplayAttributor
    }
    #endif

    func flowStarted(_ flow: ProxyFlow) {
        let state = FlowState(limit: parseLimit)
        let response = state.response
        state.request.onHead = { response.requestMethods.append($0.method) }
        state.request.onMessage = { [weak state] head, body in
            state?.queue.append(Pending(head: head, body: body, started: Date(), mock: state?.nextMock,
                                        guardrail: state?.nextGuardrail, requestRewrite: state?.nextRequestRewrite,
                                        responseTransform: nil))
            state?.nextMock = nil
            state?.nextGuardrail = nil
            state?.nextRequestRewrite = nil
        }
        state.response.onMessage = { [weak self, weak state] head, body in
            guard let self, let state, !state.queue.isEmpty else { return }
            var request = state.queue.removeFirst()
            request.responseTransform = state.nextResponseTransform
            state.nextResponseTransform = nil
            self.emit(flow: flow, state: state, request: request, responseHead: head, responseBody: body, note: nil)
        }
        state.owner = flow.owner
        state.ownerReady.signal()
        flows[flow.id] = state
    }

    func flow(_ flow: ProxyFlow, connectedTo remoteIP: String) {
        guard flow.owner.pid > 0 else { return }
        lookupQueue.async {
            ProxyAttribution.shared.record(host: flow.host, ip: remoteIP, owner: flow.owner)
        }
    }

    func flow(_ flow: ProxyFlow, clientSent data: Data) { flows[flow.id]?.request.feed(data) }
    func flow(_ flow: ProxyFlow, serverSent data: Data) { flows[flow.id]?.response.feed(data) }
    func flow(_ flow: ProxyFlow, mockedBy rule: String) { flows[flow.id]?.nextMock = rule }
    func flow(_ flow: ProxyFlow, guardedBy note: String) { flows[flow.id]?.nextGuardrail = note }
    func flow(_ flow: ProxyFlow, rewrittenBy note: String) { flows[flow.id]?.nextRequestRewrite = note }
    func flow(_ flow: ProxyFlow, responseTransformedBy note: String) { flows[flow.id]?.nextResponseTransform = note }

    func flowEnded(_ flow: ProxyFlow, note: String?) {
        defer { forgetOwner(clientAddress: flow.clientAddress, clientPort: flow.clientPort) }
        guard let state = flows.removeValue(forKey: flow.id) else { return }
        state.response.finish()
        if let note {
            // Nothing was decrypted; record why, so the user sees which app and host were passed through.
            let head = HTTPHead(startLine: "CONNECT \(flow.host):\(flow.port) HTTP/1.1", headers: [])
            emit(flow: flow, state: state,
                 request: Pending(head: head, body: HTTPBody(), started: flow.started, mock: nil, guardrail: nil,
                                  requestRewrite: nil, responseTransform: nil),
                 responseHead: nil, responseBody: HTTPBody(), note: note)
        }
    }

    private func emit(flow: ProxyFlow, state: FlowState, request: Pending, responseHead: HTTPHead?, responseBody: HTTPBody, note: String?) {
        let finished = Date()
        emitQueue.async { [self] in
            let owner = state.owner ?? flow.owner
            var calls = LLMToolCallReader.responseCalls(responseBody.data)
            var results = newResults(ToolResultReader.results(inRequest: request.body.data) + ToolResultReader.results(inResponse: responseBody.data))
            let endpoint = flow.host + (request.head.target.split(separator: "?").first.map(String.init) ?? "")
            let mcp = ToolResultReader.mcpActivity(request: request.body.data, response: responseBody.data, host: flow.host,
                                                   path: request.head.target, knownName: mcpNames[endpoint])
            for activity in mcp {
                if activity.method == "initialize", activity.server != flow.host { mcpNames[endpoint] = activity.server }
                guard activity.method == "tools/call", let tool = activity.tool else { continue }
                // A direct MCP tool call carries its own result; pair them with a shared id.
                let id = "mcp-\(UUID().uuidString)"
                calls.append(ToolCall(source: .mcp, callID: id, name: tool, mcpServer: activity.server, input: activity.summary ?? "",
                                      summary: activity.summary))
                results.append(ToolResult(callID: id, isError: activity.isError, output: activity.output ?? "",
                                          outputSize: activity.output?.count ?? 0))
            }
            let llm = LLMFactsReader.facts(request: request.body.data, response: responseBody.data, host: flow.host)
            let limits = budget()
            var (requestBody, requestCut) = clip(request.body)
            var (responseData, responseCut) = clip(responseBody)
            // The ceiling drops bodies, never the exchange. What happened stays on the screen; only the part
            // that made it expensive to keep goes, and `note` says so rather than leaving an unexplained blank.
            var budgetNote: String?
            if overDailyCeiling(bytes: Int64(requestBody.count + responseData.count), app: owner.bundleID.isEmpty ? owner.appName : owner.bundleID,
                                on: finished, limits: limits) {
                requestBody = Data(); responseData = Data()
                requestCut = request.body.wireSize > 0
                responseCut = responseBody.wireSize > 0
                budgetNote = L("Bodies not kept: this app reached its daily inspection budget.")
            }
            let notes = [note, budgetNote].compactMap { $0 }
            #if APP_STORE
            let displayMCPServer = owner.mcpServer ?? owner.approvedMCPDisplayOwner.flatMap {
                guard let port = UInt16(exactly: flow.port) else { return nil }
                return mcpDisplayAttributor.approvedMCPLabel(owner: $0, host: flow.host, port: port)
            }
            #else
            let displayMCPServer = owner.mcpServer
            #endif
            let exchange = HTTPExchange(
                id: nil, started: request.started, duration: finished.timeIntervalSince(request.started), scheme: flow.scheme,
                host: flow.host, port: flow.port, method: request.head.method, path: request.head.target, status: responseHead?.status,
                requestHeaders: HeaderRedaction.redact(request.head.headers, budget: limits), requestBody: requestBody,
                requestSize: request.body.wireSize, requestTruncated: requestCut,
                responseHeaders: HeaderRedaction.redact(responseHead?.headers ?? [], budget: limits), responseBody: responseData,
                responseSize: responseBody.wireSize, responseTruncated: responseCut,
                // The request's media type is the relevant one for post-capture risk triage. A response type can
                // be an unrelated JSON/error envelope and would make an opaque upload look safely textual.
                contentType: request.head.value("Content-Type") ?? responseHead?.value("Content-Type") ?? "", pid: owner.pid, bundleID: owner.bundleID, appName: owner.appName,
                agent: owner.agent, agentName: owner.agentName, mcpServer: displayMCPServer, toolCalls: calls,
                toolResults: results, mcp: mcp, llm: llm, note: notes.isEmpty ? nil : notes.joined(separator: " "),
                mockRule: request.mock, guardrail: request.guardrail, requestRewrite: request.requestRewrite,
                responseTransform: request.responseTransform)
            onExchange(exchange)
        }
    }

    /// MCP endpoint (host + path) → the server's name from its `initialize` response. Used on the emit queue only.
    private var mcpNames: [String: String] = [:]
    /// Tool result ids already recorded. Agents resend the whole conversation each turn; keep each result once.
    private var seenResults: Set<String> = []

    private func newResults(_ results: [ToolResult]) -> [ToolResult] {
        if seenResults.count > 100_000 { seenResults.removeAll() }
        return results.filter { seenResults.insert($0.callID).inserted }
    }

    private func clip(_ body: HTTPBody) -> (Data, Bool) {
        body.data.count > storeLimit ? (body.data.prefix(storeLimit), true) : (body.data, body.truncated)
    }

    /// Body bytes kept per app since the day turned over. Emit-queue only, like `mcpNames`.
    private var bodyBytesToday: [String: Int64] = [:]
    private var tallyDay = Calendar.current.startOfDay(for: Date())

    /// Whether this exchange's bodies would put the app past its budget for the day.
    ///
    /// The exchange that crosses the line is the first one refused rather than the last one kept: a ceiling that
    /// admits one more request of any size is not a ceiling. The count is not persisted, so a relaunch starts the
    /// day's tally again — a limit that survives restarts would need the database, and a budget nobody can reset
    /// by quitting the app is a worse failure than one that is occasionally generous.
    private func overDailyCeiling(bytes: Int64, app: String, on date: Date, limits: InspectionBudget) -> Bool {
        guard limits.dailyBodyBytesPerApp > 0, !app.isEmpty else { return false }
        let day = Calendar.current.startOfDay(for: date)
        if day != tallyDay { tallyDay = day; bodyBytesToday.removeAll() }
        let used = bodyBytesToday[app] ?? 0
        guard used + bytes <= limits.dailyBodyBytesPerApp else { return true }
        bodyBytesToday[app] = used + bytes
        return false
    }

    private struct ClientEndpoint: Hashable {
        var address: String
        var port: UInt16
    }

    private var owners: [ClientEndpoint: (owner: Owner, at: Date)] = [:]
    private let ownersLock = NSLock()

    /// Stores an identity supplied by the content filter for the exact source port. Store builds use this before
    /// authorization so every later request/guardrail/recording hook sees the same trusted owner without libproc.
    /// An attribution miss invalidates any prior owner for a reused source port; stale identity must never reach
    /// request policy, inspection scope, or recording after the authoritative lookup has failed open.
    func remember(owner: Owner, clientAddress: String, clientPort: UInt16) {
        let endpoint = ClientEndpoint(address: clientAddress, port: clientPort)
        ownersLock.lock()
        defer { ownersLock.unlock() }
        guard !owner.bundleID.isEmpty else {
            owners.removeValue(forKey: endpoint)
            return
        }
        if owners.count > 2000 { owners.removeAll() }
        owners[endpoint] = (owner, Date())
    }

    private func forgetOwner(clientAddress: String, clientPort: UInt16) {
        let endpoint = ClientEndpoint(address: clientAddress, port: clientPort)
        ownersLock.lock()
        owners.removeValue(forKey: endpoint)
        ownersLock.unlock()
    }

    /// The process (and agent) behind a client connection. Cached briefly per source port, because the proxy asks
    /// once to decide whether to decrypt and the recorder asks again to label the exchange.
    func owner(clientAddress: String, clientPort: UInt16, proxyPort: UInt16?) -> Owner {
        let endpoint = ClientEndpoint(address: clientAddress, port: clientPort)
        ownersLock.lock()
        if let hit = owners[endpoint], Date().timeIntervalSince(hit.at) < 30 { ownersLock.unlock(); return hit.owner }
        ownersLock.unlock()
        let owner = lookupOwner(clientPort: clientPort, proxyPort: proxyPort)
        // The socket can reach the listener just before libproc publishes it. Do not turn that timing miss into a
        // 30-second cached identity-less owner; authorization gets a bounded chance to ask again.
        guard !owner.bundleID.isEmpty else { return owner }
        ownersLock.lock()
        if owners.count > 2000 { owners.removeAll() }
        owners[endpoint] = (owner, Date())
        ownersLock.unlock()
        return owner
    }

    #if APP_STORE
    func owner(for identity: ProxyClientIdentity) -> Owner {
        var owner = Owner(
            pid: identity.pid,
            bundleID: identity.bundleID,
            appName: identity.name,
            appPath: identity.path
        )
        if identity.pid > 1 {
            owner.approvedMCPDisplayOwner = ApprovedMCPOwner(bundleID: identity.bundleID,
                                                            parentAgent: identity.agentBundleID?.nilIfEmpty,
                                                            executablePath: identity.path)
        }
        if let agent = identity.agentBundleID, !agent.isEmpty {
            owner.agent = agent
            owner.agentName = identity.agentName
            owner.mcpServer = identity.mcpServer
            return owner
        }
        // Direct known/discovered agents can still be classified locally; only parent lineage is authoritative from XPC.
        return contextualize(owner)
    }

    #endif

    private func lookupOwner(clientPort: UInt16, proxyPort: UInt16?) -> Owner {
        guard let proxyPort, let pid = SocketOwner.pid(clientPort: clientPort, proxyPort: proxyPort) else { return Owner() }
        let info = processes.info(pid: pid)
        return contextualize(Owner(pid: pid, bundleID: info.bundleID, appName: info.name, appPath: info.path))
    }

    private func contextualize(_ original: Owner) -> Owner {
        var owner = original
        let key = FlowKey(pid: owner.pid, bundleID: owner.bundleID, appName: owner.appName, appPath: owner.appPath,
                          remoteIP: "", domain: "",
                          port: 0, transport: .tcp, appProtocol: "")
        if let context = AgentAttributor.shared.agentContext(for: key) {
            owner.agent = context.agentBundleID
            owner.agentName = context.agentName
            owner.mcpServer = context.mcpServer
        } else if let known = AgentCatalog.knownAgent(bundleID: owner.bundleID, appName: owner.appName) {
            owner.agent = owner.bundleID
            owner.agentName = known.name
        } else if AgentRegistry.shared.isDiscovered(owner.bundleID) {
            owner.agent = owner.bundleID
            owner.agentName = AgentRegistry.shared.name(bundleID: owner.bundleID, appName: owner.appName) ?? owner.appName
        }
        return owner
    }
}

/// Gives traffic that went through the inspection proxy back to the app that made it.
///
/// The capture engine sees the proxy's upstream connections as Flowlight's own, and the hop from the app to the proxy
/// as loopback traffic. `rewrite` relabels the first with the app (and agent) behind each proxied host, and drops the
/// second so nothing is counted twice.
final class ProxyAttribution: @unchecked Sendable {
    static let shared = ProxyAttribution()
    private let lock = NSLock()
    private var byHost: [String: (owner: InspectionRecorder.Owner, at: Date)] = [:]
    private var byIP: [String: (owner: InspectionRecorder.Owner, at: Date)] = [:]
    private let selfPID = getpid()
    var proxyPort: UInt16?
    /// Keep Ask's traffic to a local model server visible, even though it runs over loopback.
    var askPort: UInt16?

    func record(host: String, ip: String, owner: InspectionRecorder.Owner) {
        lock.lock(); defer { lock.unlock() }
        if byHost.count > 5000 { byHost.removeAll(); byIP.removeAll() }
        byHost[host.lowercased()] = (owner, Date())
        byIP[ip] = (owner, Date())
    }

    func rewrite(_ batches: [TrafficBatch]) -> [TrafficBatch] {
        guard let proxyPort else { return batches }
        return batches.map { batch in
            var batch = batch
            batch.records = batch.records.compactMap { record in
                var record = record
                let k = record.key
                let loopback = k.remoteIP.hasPrefix("127.") || k.remoteIP == "::1"
                if loopback, k.pid == selfPID, let askPort, k.port == askPort { return record }
                // App → proxy, and the proxy's internal loopback legs: already counted on the upstream side.
                if loopback && (k.port == proxyPort || k.pid == selfPID) { return nil }
                guard k.pid == selfPID, let owner = owner(domain: k.domain, ip: k.remoteIP) else { return record }
                record.key.pid = owner.pid
                record.key.bundleID = owner.bundleID
                record.key.appName = owner.appName
                record.key.appPath = owner.appPath
                record.key.routeProxyBundleID = "com.flowlight.app"
                record.key.routeProxyName = "Flowlight"
                record.key.routeProxyPath = Bundle.main.bundleURL.path
                if let agent = owner.agent, agent != owner.bundleID {
                    record.key.parentAgent = agent
                    record.key.parentAgentName = owner.agentName
                    record.key.mcpServer = owner.mcpServer
                }
                return record
            }
            return batch
        }
    }

    private func owner(domain: String, ip: String) -> InspectionRecorder.Owner? {
        lock.lock(); defer { lock.unlock() }
        let fresh = { (entry: (owner: InspectionRecorder.Owner, at: Date)?) in
            entry.flatMap { Date().timeIntervalSince($0.at) < 3600 ? $0.owner : nil }
        }
        return fresh(byIP[ip]) ?? (domain.isEmpty ? nil : fresh(byHost[domain.lowercased()]))
    }
}
