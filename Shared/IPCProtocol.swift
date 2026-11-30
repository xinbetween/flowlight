import Foundation

/// App and extension ship as one exact build and negotiate this shared durable-delivery ABI before sending events.
enum FlowlightIPCVersion {
    static let durableEvents = 2
}


/// Exported by the system extension on its Mach service.
@objc protocol FlowlightProviderXPC {
    /// Called by the host app after connecting; the extension starts pushing batches.
    func register(withReply reply: @escaping (Bool, String) -> Void)

    /// Whether macOS has actually started this filter — that is, whether `startFilter` ran and its settings
    /// applied. Connecting to the extension only proves the process is alive: macOS runs one content filter at a
    /// time, and when another product holds that slot ours is launched and then never asked to filter anything.
    /// `generation` changes at every filter start/stop boundary so the app can reject a delayed stale reply.
    func filterState(withReply reply: @escaping (Bool, String, UInt64) -> Void)

    /// Enables the stable-ID refusal delivery selectors after the app has verified the extension's exact build.
    /// Registration itself deliberately does not send this backlog: an older app exports only the legacy selectors.
    func enableDurableEvents(appProtocol: Int, withReply reply: @escaping (Bool) -> Void)

    /// Replaces the allowlists the filter enforces. `payload` is `BlockCoding.encode([AgentPolicy])`, holding only
    /// the policies the user has switched to blocking; an empty list turns enforcement off entirely. The app sends
    /// this on every connection and on every change, so the extension never has to read the database itself.
    func setEnforcement(payload: Data, withReply reply: @escaping (Int) -> Void)

    /// Replaces the rule list the filter carries out. `payload` is `BlockCoding.encode(RuleSet)`; an empty payload
    /// means no rules at all. Like `setEnforcement` this is sent whole on every connection and every change, and
    /// like it the extension keeps none of it across a launch: a rule nobody is left to record is not enforced.
    func setRules(payload: Data, withReply reply: @escaping (Int) -> Void)

    /// Atomically spends one bounded flow rule on behalf of the inspection proxy. The extension is the single claim
    /// authority while it is active, so a direct flow and a proxied flow cannot both consume "allow once". `payload`
    /// is `BlockCoding.encode(RuleClaim)` and binds the claim to the exact app session and whole-list generation the
    /// proxy previewed. The reply is 1 when claimed, 0 when already spent, and -1 when that publication no longer matches.
    func claimRule(payload: Data, withReply reply: @escaping (Int) -> Void)

    /// Negotiates the independently-versioned pack protocol before any bytes move.
    func rulePackHello(appProtocol: Int, withReply reply: @escaping (Data) -> Void)
    /// Starts one generation. Chunks are accepted only for this header and never affect the active matcher yet.
    func beginRulePack(payload: Data, withReply reply: @escaping (Data) -> Void)
    func appendRulePack(generation: String, index: Int, payload: Data, withReply reply: @escaping (Bool) -> Void)
    /// Validates, compiles, then atomically swaps one complete generation. A failure leaves the previous one active.
    func commitRulePack(generation: String, withReply reply: @escaping (Data) -> Void)
    func clearRulePacks(payload: Data, withReply reply: @escaping (Data) -> Void)

}

/// Exported by the host app on the same connection.
@objc protocol FlowlightAppXPC {
    /// `payload` is `TrafficCoding.encode([TrafficBatch])`. The app calls `reply` once the batches
    /// are accepted; the extension keeps them queued until then.
    func deliver(payload: Data, reply: @escaping () -> Void)

    /// Exact-once traffic delivery negotiated only after the app verifies the extension's exact build. The envelope
    /// carries a stable extension-session sequence range; true is returned after its additive rows commit durably.
    func deliverTrafficDurably(payload: Data, reply: @escaping @Sendable (Bool) -> Void)

    /// Legacy delivery selectors retained unchanged for mixed-version upgrades. Current extensions wait for
    /// `enableDurableEvents` and then use the durable selectors below.
    func blocked(payload: Data, reply: @escaping () -> Void)
    func ruleDecisions(payload: Data, reply: @escaping () -> Void)

    /// Stable-ID refusal delivery. True is returned only after the rows commit durably; retries reuse the same event
    /// IDs. New selectors avoid changing an existing Objective-C reply-block ABI in place.
    func blockedDurably(payload: Data, reply: @escaping @Sendable (Bool) -> Void)
    /// Rule decisions additionally return true when every rejected row is generation-stale and therefore terminally
    /// obsolete. Retrying such a row cannot make it current; current rows are acknowledged only after durable commit.
    func ruleDecisionsDurably(payload: Data, reply: @escaping @Sendable (Bool) -> Void)

    /// Bounded minute rollups from managed packs. True is returned only after the batch is durably committed.
    func rulePackEvents(payload: Data, reply: @escaping @Sendable (Bool) -> Void)
}
