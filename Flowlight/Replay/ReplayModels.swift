import Foundation

enum ReplaySourceState: String, Sendable {
    case disabled, indexing, ready, partial, unsupported, unavailable, storageError
}

enum ReplayCoverageIssue: String, Codable, CaseIterable, Sendable {
    case missingStore, noRollouts, inaccessibleSource, unsupportedFormat
    case unknownRecords, malformedRecords, oversizedRecords, incompleteRecord
    case discoveryLimit, indexLimit, conflictingSource, liveOnly, paused, permissionLost
}

struct ReplayCoverage: Equatable, Sendable {
    var issues: Set<ReplayCoverageIssue> = []
    /// This adapter never correlates rollout records with capture or inspection.
    var hasLinkedTrafficEvidence: Bool { false }
}

enum ReplayEventKind: String, Codable, CaseIterable, Sendable {
    case userMessage, assistantMessage, toolCall, toolResult, turnStarted, turnCompleted, turnAborted, transcriptBlock
}

enum ReplayEventSource: String, Codable, Sendable { case responseItem, eventMessage, turnItem, transcript }
enum ReplayToolFamily: String, Codable, Sendable { case function, custom, shell, mcp, patch, dynamic }
enum ReplayOutcome: String, Codable, Sendable { case completed, succeeded, failed, denied }

/// Fixed Codex identifiers. Unknown or namespaced tool names have no representation here.
enum ReplayBuiltInTool: String, Codable, Sendable {
    case execCommand = "exec_command"
    case writeStdin = "write_stdin"
    case applyPatch = "apply_patch"
    case updatePlan = "update_plan"
    case requestUserInput = "request_user_input"
    case viewImage = "view_image"
}

enum ReplayResponsePhase: String, Codable, Sendable {
    case commentary
    case finalAnswer = "final_answer"
}

struct ReplayStepFinding: Codable, Hashable, Identifiable, Sendable {
    enum Category: String, Codable, Hashable, Sendable { case possibleCredential, fileUploadIntent }
    enum Field: String, Codable, Hashable, Sendable { case messageText, toolArguments, toolResult, command }

    let category: Category
    let field: Field
    var id: Self { self }
}

struct ReplayStepEntity: Codable, Hashable, Identifiable, Sendable {
    enum Kind: String, Codable, Hashable, Sendable { case tool, mcpServer, application, domain }

    let kind: Kind
    let label: String
    var id: Self { self }
}

enum ReplayPiBranchTransition: String, Codable, Sendable {
    case differentParent, newRoot, summary
}

/// Optional display metadata projected from a single recognized record.
struct ReplayStepMetadata: Codable, Equatable, Sendable {
    var builtInTool: ReplayBuiltInTool?
    var responsePhase: ReplayResponsePhase?
    var textUTF8Bytes: Int?
    var argumentsUTF8Bytes: Int?
    var resultUTF8Bytes: Int?
    var exitCode: Int32?
    /// Explicit source duration, truncated to whole milliseconds if needed.
    var elapsedMilliseconds: Int?
    var findings: [ReplayStepFinding] = []
    var entities: [ReplayStepEntity]?
    var piBranchTransition: ReplayPiBranchTransition?

    var ifPresent: Self? { self == Self() ? nil : self }
}

struct ReplayTimestampPrecision: Codable, Equatable, Sendable {
    enum Origin: String, Codable, Sendable { case event, recorder }
    let origin: Origin
    let fractionalDigits: Int
}

struct ReplaySessionMetadata: Codable, Equatable, Sendable {
    var title: String?
    var clientVersion: String?
    var modelProvider: String?
    var origin: String?

    var ifPresent: Self? { self == Self() ? nil : self }
}

struct ReplaySessionRoute: Hashable, Sendable {
    let sourceID: UUID
    let sessionID: UUID
}

struct ReplayProjectRoute: Hashable, Sendable {
    let sourceID: UUID
    let folderID: String
}

struct ReplaySessionProject: Equatable, Sendable {
    let route: ReplayProjectRoute
    let folderName: String
}

struct ReplayProjectSessions: Identifiable {
    let project: ReplaySessionProject
    let sessions: [ReplaySessionSummary]

    var id: ReplayProjectRoute { project.route }

    /// The input order determines both project order and the order of sessions within a project.
    static func grouped(_ sessions: [ReplaySessionSummary]) -> [Self] {
        let byProject = Dictionary(grouping: sessions) { $0.project?.route }
        var seen = Set<ReplayProjectRoute>()
        return sessions.compactMap { session in
            guard let project = session.project, seen.insert(project.route).inserted,
                  let members = byProject[project.route] else { return nil }
            return Self(project: project, sessions: members)
        }
    }
}

struct ReplaySessionSummary: Identifiable, Equatable, Sendable {
    let id: UUID
    let sourceRevision: UUID
    let firstObservedAt: Date?
    let lastObservedAt: Date?
    let eventCount: Int
    let coverage: ReplayCoverage
    var metadata: ReplaySessionMetadata? = nil
    var isLive: Bool = false
    var sourceID: UUID
    var sourceName = ""
    /// Number of earlier projected events evicted from this recording's bounded index.
    var eventWindowStart = 0
    /// An already opened session may be waiting for a complete, authenticated snapshot.
    var isPendingUpdate = false
    /// Pairing requires all retained rows and no unread source tail.
    var canPairCalls = true
    var project: ReplaySessionProject? = nil
    var route: ReplaySessionRoute { .init(sourceID: sourceID, sessionID: id) }
}

enum ReplayTimelinePaging {
    static let pageSize = 64

    static func requestedPages(selectedIndex: Int, viewportPage: Int, eventCount: Int) -> [Int] {
        guard eventCount > 0 else { return [] }
        let selected = min(selectedIndex, eventCount - 1) / pageSize
        let last = (eventCount - 1) / pageSize
        let priority = [selected, viewportPage, viewportPage + 1, viewportPage - 1, selected + 1, selected - 1]
        var visited = Set<Int>()
        return priority.filter { (0...last).contains($0) && visited.insert($0).inserted }
    }

    static func selectionAfterUpdate(_ selectedIndex: Int, eventCount: Int, dropped: Int,
                                     sameRevision: Bool, followingLive: Bool) -> Int {
        guard sameRevision, eventCount > 0 else { return 0 }
        if followingLive { return eventCount - 1 }
        return min(max(0, selectedIndex - dropped), eventCount - 1)
    }
}

struct ReplayEvent: Identifiable, Codable, Equatable, Sendable {
    let id: String
    let kind: ReplayEventKind
    let source: ReplayEventSource
    let sequence: Int64
    let timestamp: Date?
    let timestampPrecision: ReplayTimestampPrecision?
    let toolFamily: ReplayToolFamily?
    let outcome: ReplayOutcome?
    /// Tokens are scoped to this rollout grant and session. They are never wire IDs.
    let turnID: String?
    let callID: String?
    /// Rows indexed before step metadata was available continue to decode without this field.
    let stepMetadata: ReplayStepMetadata?
    /// The byte count includes the line ending. The keyed proof authenticates the source line
    /// without storing any of its content. The sequence is its byte offset.
    var excerptLocator: ReplayExcerptLocator? = nil
}

struct ReplayIndexedCallPair: Equatable, Sendable {
    let call: ReplayEvent
    let result: ReplayEvent
    let callPosition: Int
    let resultPosition: Int
}

struct ReplayExcerptLocator: Codable, Equatable, Sendable {
    let byteCount: Int
    let proof: Data
}

/// Source-window offsets stay unfiltered so a result can drive playback or an existing step link.
struct ReplayStepFilter: Hashable {
    enum Kind: Hashable {
        case event(ReplayEventKind)
        case toolUsage

        func includes(_ eventKind: ReplayEventKind) -> Bool {
            switch self {
            case .event(let kind): eventKind == kind
            case .toolUsage: eventKind == .toolCall || eventKind == .toolResult
            }
        }
    }

    let query: String
    let kind: Kind?
    private let exactStep: Int?

    init(query: String, kind: Kind?, stepLabel: String) {
        self.query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        self.kind = kind
        exactStep = ReplayStepSearch.stepNumber(self.query, stepLabel: stepLabel)
    }

    var isActive: Bool { !query.isEmpty || kind != nil }
    var requiresRanking: Bool { !query.isEmpty && exactStep == nil }

    func readRange(windowStart: Int, eventCount: Int) -> Range<Int> {
        guard let exactStep else { return 0..<eventCount }
        guard exactStep > windowStart, exactStep - windowStart <= eventCount else { return 0..<0 }
        let offset = exactStep - windowStart - 1
        return offset..<(offset + 1)
    }

    func includes(_ kind: ReplayEventKind) -> Bool { self.kind?.includes(kind) ?? true }

    func matches(in events: [ReplayEvent], at offset: Int,
                 entry: (ReplayEvent) -> ReplayStepSearch.Entry) -> [(offset: Int, rank: Int)] {
        let eligible = events.indices.filter { includes(events[$0].kind) }
        guard requiresRanking else { return eligible.map { (offset + $0, 1) } }
        return ReplayStepSearch.rankedMatches(query, in: eligible.map { entry(events[$0]) })
            .map { (offset + eligible[$0.position], $0.rank) }
    }
}

/// Rank projected metadata and the same sanitized excerpts shown in the selected-step inspector.
struct ReplayStepSearch {
    static let batchSize = 128

    struct Entry: Sendable {
        private(set) var tokens: Set<String>

        init(_ fields: [String]) {
            tokens = Set(fields.flatMap { field -> [String] in
                let parts = ReplayStepSearch.words(field)
                return parts.count > 1 ? parts + [parts.joined()] : parts
            })
        }

        mutating func include(_ sections: [ReplayExcerptSection]) {
            for section in sections {
                tokens.formUnion(ReplayStepSearch.words(section.text))
            }
        }
    }

    static func stepNumber(_ query: String, stepLabel: String) -> Int? {
        let terms = Array(words(String(query.prefix(96))).prefix(8))
        let labels = Set(words("step \(stepLabel)").filter { !$0.allSatisfy(\.isNumber) })
        guard let number = terms.last.flatMap(Int.init), terms.dropLast().allSatisfy(labels.contains) else { return nil }
        return number
    }

    static func matches(_ query: String, in entries: [Entry], stepLabel: String) -> [Int] {
        if let number = stepNumber(query, stepLabel: stepLabel) {
            return number > 0 && number <= entries.count ? [number - 1] : []
        }
        return rankedMatches(query, in: entries).map(\.position)
    }

    static func rankedMatches(_ query: String, in entries: [Entry]) -> [(position: Int, rank: Int)] {
        rankedMatches(query, in: entries, checkCancellation: {})
    }

    static func rankedMatches(_ query: String, in entries: [Entry], checkCancellation: () throws -> Void)
        rethrows -> [(position: Int, rank: Int)] {
        let terms = Array(words(String(query.prefix(96))).prefix(8))
        guard !terms.isEmpty else { return [] }

        // Typical rollouts repeat the same labels across hundreds of steps.
        // Score each distinct token at most once per term, including misses.
        var scores = terms.map { _ in [String: Int]() }
        var matches: [(position: Int, rank: Int)] = []
        for (position, entry) in entries.enumerated() {
            try checkCancellation()
            var rank = 0
            for (termIndex, term) in terms.enumerated() {
                var best = 0
                for token in entry.tokens {
                    let score: Int
                    if let cached = scores[termIndex][token] {
                        score = cached
                    } else {
                        score = match(term, token: token)
                        scores[termIndex][token] = score
                    }
                    best = max(best, score)
                    if best == 4 { break }
                }
                if best == 0 {
                    rank = 0
                    break
                }
                rank += best
            }
            if rank > 0 { matches.append((position, rank)) }
        }
        return matches.sorted { $0.rank != $1.rank ? $0.rank > $1.rank : $0.position < $1.position }
    }

    private static func words(_ text: String) -> [String] {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
            .split { !$0.isLetter && !$0.isNumber }
            .map(String.init)
    }

    private static func match(_ term: String, token: String) -> Int {
        if token == term { return 4 }
        if token.hasPrefix(term) { return 3 }
        if token.contains(term) { return 2 }
        return term.count >= 4 && abs(term.count - token.count) <= 1 && oneEditApart(Array(term), Array(token)) ? 1 : 0
    }

    private static func oneEditApart(_ lhs: [Character], _ rhs: [Character]) -> Bool {
        guard abs(lhs.count - rhs.count) <= 1 else { return false }
        let shorter = lhs.count <= rhs.count ? lhs : rhs
        let longer = lhs.count <= rhs.count ? rhs : lhs
        guard let first = shorter.indices.first(where: { shorter[$0] != longer[$0] }) else { return true }
        if shorter.count < longer.count {
            return shorter[first...].elementsEqual(longer[(first + 1)...])
        }
        if shorter[(first + 1)...].elementsEqual(longer[(first + 1)...]) { return true }
        // Also accept one adjacent transposition, such as “uploda”.
        let next = first + 1
        return next < shorter.count && shorter[first] == longer[next] && shorter[next] == longer[first]
            && shorter[(next + 1)...].elementsEqual(longer[(next + 1)...])
    }
}
