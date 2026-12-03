import Foundation

struct LocalActivityTraffic: Identifiable, Equatable, Sendable {
    struct ID: Hashable, Sendable {
        let start: Date
        let granularity: Granularity
        let bundleID: String
        let parent: String
        let host: String
        let address: String
        let transportChannel: String
        let appProtocol: String
    }

    let id: ID
    let process: String
    let bytesOut: Int64
    let end: Date

    var interval: DateInterval { DateInterval(start: id.start, end: end) }
    var destination: String { id.host.isEmpty ? id.address : id.host }
    var historyFilter: TrafficFilter? {
        guard !id.bundleID.isEmpty, let channel = NetworkChannel(rawValue: id.transportChannel) else { return nil }
        return TrafficFilter(bundleID: id.bundleID, focusIncludesAttributedParents: true,
                             agentParent: id.parent.nilIfEmpty, domain: id.host, remoteIP: id.address,
                             appProtocol: id.appProtocol, channel: channel)
    }
    var inspectionHost: String? {
        guard let host = HostCanonicalizer.host(id.host), HostCanonicalizer.address(host) == nil else { return nil }
        return host
    }

    func nearbyInterval(within window: DateInterval) -> DateInterval {
        DateInterval(start: max(window.start, id.start.addingTimeInterval(-30)),
                     end: min(window.end, end.addingTimeInterval(30)))
    }
}

struct LocalActivityInvestigation: Equatable, Sendable {
    let alert: AlertRecord
    let interval: DateInterval
    let traffic: [LocalActivityTraffic]
    let resolution: Granularity?
    let partial: Bool
    let includesAlertDetail: Bool
}

struct LocalActivityScope: Equatable, Sendable {
    let identities: [String]
    let alertID: AlertRecord.ID?
    let focus: FocusScope

    init(identities: [String], alertID: AlertRecord.ID?, focus: FocusScope) {
        self.identities = Set(identities.filter { !$0.isEmpty }).sorted()
        self.alertID = alertID
        self.focus = focus
    }

    static func identities(for agentID: String, observed: [String] = []) -> [String] {
        guard !agentID.isEmpty else { return [] }
        guard let agent = AgentCatalog.knownAgent(identity: agentID) else { return [agentID] }
        return [agentID, agent.name] + agent.bundleIDs + agent.processNames + agent.packageIDs
            + observed.filter { AgentCatalog.sameAgentIdentity($0, agentID) }
    }

    var includesWholeAgent: Bool {
        focus.isEmpty || (!identities.isEmpty && Set(identities).isSubset(of: Set(focus.bundleIDs)))
    }
}

struct LocalActivityInspectLink: Equatable, Sendable {
    let exchangeID: Int64
    let host: String
    let interval: DateInterval
}

enum LocalActivityRowID: Hashable, Sendable {
    case alert(AlertRecord.ID)
    case traffic(LocalActivityTraffic.ID)
    case demoReplay, demoLaunch, demoFile
}
