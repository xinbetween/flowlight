import SwiftUI

/// "Inspect this" for a row in Live, Reports or AI Agents.
///
/// Seeing that an app talked to a host and wanting to know what it said is the commonest move there is, and
/// until now it meant switching screen, remembering the name and typing it into a search field. The same shape
/// as `FocusMenuItems` and `RuleMenuItems`: one small view every table can drop into its context menu, so the
/// three screens can't drift into offering three different things.
struct InspectMenuItems: View {
    @EnvironmentObject var nav: AppNavigation
    @EnvironmentObject var monitor: TrafficMonitor
    /// An exact combined Reports/Visualize scope. When present, it takes precedence over the legacy app/host pair.
    var filter: TrafficFilter? = nil
    /// The app the row is about, if it is about one.
    var app: (bundleID: String, name: String)? = nil
    /// The destination the row is about: a hostname or an address.
    var host: String? = nil
    /// A bounded interval that gives the destination context without accepting arbitrary durations.
    var window: AgentWindow = .day

    var body: some View {
        // These scope the list rather than search it. The first version put the name in the search field, which
        // also searches response bodies — so "Inspect Claude Code's Traffic" returned every GitHub page whose
        // HTML contains those two words, and the app whose traffic you asked for was nowhere in it.
        if let filter {
            if InspectNavigationScope.canInspect(filter, requireDestination: false) {
                if let destination = filter.domain.flatMap(HostCanonicalizer.host) {
                    Button(L("Inspect Traffic to %@", destination)) {
                        InspectNavigationScope.showInspect(nav, filter: filter, sourceTitle: app?.name,
                                                           requireDestination: false, window: window)
                    }
                    .help(helpText)
                } else if let name = app?.name ?? filter.bundleID ?? filter.agentParent {
                    Button(L("Inspect %@'s Traffic", name)) {
                        InspectNavigationScope.showInspect(nav, filter: filter, sourceTitle: app?.name,
                                                           requireDestination: false, window: window)
                    }
                    .help(helpText)
                }
            }
        } else {
            // The destination form. Named separately from the app form below because in English the two differ
            // only by word order, which tells a translator nothing about which is which.
            if let host, !host.isEmpty {
                Button(L("Inspect Traffic to %@", host)) {
                    nav.showInspect(host: host, hostIncludesSubdomains: false, window: window)
                }
                .help(helpText)
            }
            if let app, !app.name.isEmpty {
                Button(L("Inspect %@'s Traffic", app.name)) { nav.showInspect(app: app, window: window) }
                    .help(helpText)
            }
        }
    }

    /// Says what will happen rather than promising what will be there. Inspect can only show what was
    /// decrypted, and arriving at an empty screen without knowing that is how a feature reads as broken.
    private var helpText: String {
        guard monitor.inspection.enabled else {
            return L("Opens Inspect with an exact structured scope over %@. Turn on HTTPS inspection in Setup to record new requests.", window.title)
        }
        if !ProductCapabilities.current.automaticExternalAppConfiguration {
            return L("Opens Inspect with an exact structured scope over %@. Use Setup to route an app or Terminal session through the proxy to record new requests.", window.title)
        }
        return L("Opens Inspect with an exact structured scope over %@. Only traffic that went through the proxy can be shown.", window.title)
    }
}
