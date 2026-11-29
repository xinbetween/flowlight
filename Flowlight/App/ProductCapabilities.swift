import Foundation

/// Product-graph capabilities, kept explicit so the Store build never inherits a Developer-only setup action merely
/// because both products share the same SwiftUI view. These describe shipped mechanics, not current runtime state.
struct ProductCapabilities: Equatable, Sendable {
    var proxyInspection: Bool
    var manualCertificateTrust: Bool
    var automaticSystemProxy: Bool
    var automaticExternalAppConfiguration: Bool
    var trustedProxyAttribution: Bool
    var guardrails: Bool
    var mocks: Bool
    var requestRewrites: Bool
    var responseTransformMode: ResponseTransformMode?
    var responseTransforms: Bool { responseTransformMode != nil }

    enum ResponseTransformMode: Equatable, Sendable { case bodyReplacement, script }
    var scriptPlugins: Bool
    var providerProfiles: Bool

    static var current: ProductCapabilities {
        #if APP_STORE
        ProductCapabilities(
            proxyInspection: true,
            manualCertificateTrust: true,
            automaticSystemProxy: false,
            automaticExternalAppConfiguration: false,
            trustedProxyAttribution: true,
            guardrails: true,
            mocks: true,
            requestRewrites: true,
            responseTransformMode: .bodyReplacement,
            scriptPlugins: false,
            providerProfiles: true
        )
        #else
        ProductCapabilities(
            proxyInspection: true,
            manualCertificateTrust: true,
            automaticSystemProxy: true,
            automaticExternalAppConfiguration: true,
            trustedProxyAttribution: true,
            guardrails: true,
            mocks: true,
            requestRewrites: true,
            responseTransformMode: .script,
            scriptPlugins: true,
            providerProfiles: true
        )
        #endif
    }
}
