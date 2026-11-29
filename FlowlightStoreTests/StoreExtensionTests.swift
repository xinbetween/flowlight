import XCTest
@testable import Flowlight

@MainActor
final class StoreExtensionTests: XCTestCase {
    func testStoreHostEmbedsDiscoverableSystemFilter() throws {
        let contents = Bundle.main.bundleURL.appendingPathComponent("Contents")
        let filterURL = contents.appendingPathComponent(
            "Library/SystemExtensions/\(FlowlightConstants.extensionBundleIdentifier).systemextension"
        )
        let filter = try XCTUnwrap(Bundle(url: filterURL))
        XCTAssertEqual(filter.infoDictionary?["CFBundlePackageType"] as? String, "SYSX")
        XCTAssertNil(filter.infoDictionary?["NSExtension"])
        let network = try XCTUnwrap(filter.infoDictionary?["NetworkExtension"] as? [String: Any])
        let providers = try XCTUnwrap(network["NEProviderClasses"] as? [String: String])
        XCTAssertTrue(providers["com.apple.networkextension.filter-data"]?.hasSuffix(".FilterDataProvider") == true)
        XCTAssertEqual(network["NEMachServiceName"] as? String, FlowlightConstants.machServiceName)
        XCTAssertFalse(FileManager.default.fileExists(atPath:
            contents.appendingPathComponent("PlugIns/\(FlowlightConstants.extensionBundleIdentifier).appex").path))
        XCTAssertFalse(ExtensionManager.expectedExtensionVersion.isEmpty)
        XCTAssertEqual(ExtensionManager.expectedExtensionVersion,
                       ExtensionManager.extensionIdentity(filter.infoDictionary))
    }

    func testStoreReconnectRequestsOneVersionProbeBeforeGivingUp() {
        var recovery = ExtensionRecovery()
        var probes = 0
        for _ in 0..<ExtensionRecovery.maxAttempts {
            if case .repairVersion = recovery.next() { probes += 1 }
        }
        XCTAssertEqual(probes, 1)
        XCTAssertTrue(recovery.gaveUp)
        XCTAssertEqual(recovery.next(), .fallBack)
    }
}
