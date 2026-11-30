import XCTest
@testable import Flowlight

final class InstalledAppsTests: XCTestCase {
    private let apps = [
        InstalledApps.App(name: "Cursor", bundleID: "com.todesktop.230313mzl4w4u92", path: "/Applications/Cursor.app"),
        InstalledApps.App(name: "Safari", bundleID: "com.apple.Safari", path: "/Applications/Safari.app"),
    ]

    func testSearchMatchesNameOrIdentifier() {
        XCTAssertEqual(InstalledApps.search("curs", in: apps).map(\.name), ["Cursor"])
        XCTAssertEqual(InstalledApps.search("com.apple", in: apps).map(\.name), ["Safari"])
        XCTAssertTrue(InstalledApps.search("  ", in: apps).isEmpty, "a blank query isn't a match for everything")
    }

    func testTypingANameResolvesToItsIdentifier() {
        // Focus matches on bundle identifier, so a typed name has to become one or it would silently never match.
        XCTAssertEqual(InstalledApps.target(forTyped: "cursor", apps: apps)?.value, "com.todesktop.230313mzl4w4u92")
        XCTAssertEqual(InstalledApps.target(forTyped: "Cursor", apps: apps)?.label, "Cursor")
    }

    func testAnIdentifierIsTakenAtItsWord() {
        XCTAssertEqual(InstalledApps.target(forTyped: "com.apple.Safari", apps: apps)?.value, "com.apple.Safari")
    }

    /// A command-line agent has no application bundle, and refusing to focus on one you can name would be daft.
    func testSomethingNotInstalledIsStillFocusable() {
        let target = InstalledApps.target(forTyped: "claude", apps: apps)
        XCTAssertEqual(target?.value, "claude")
        XCTAssertEqual(target?.kind, .app)
    }

    func testTypedPiTargetsShareTheCanonicalIdentityWithoutClaimingBarePi() throws {
        let pi = AgentCatalog.pi
        var policy = RulePackEditorDraft(saved: RulePackConfiguration(packID: "official.advertising"), intent: .review)
        for name in [" Pi Coding Agent ", "pi coding agent", "@earendil-works/pi-coding-agent", "@mariozechner/pi-coding-agent"] {
            let target = try XCTUnwrap(InstalledApps.target(forTyped: name, apps: []))
            XCTAssertEqual(target.value, pi.canonicalID)
            XCTAssertEqual(target.label, pi.name)
            let scope = FocusScope([target])
            XCTAssertTrue(scope.matches(bundleID: pi.canonicalID, domain: "example.test", remoteIP: "192.0.2.1"))
            XCTAssertFalse(scope.matches(bundleID: "pi", domain: "example.test", remoteIP: "192.0.2.1"))
            XCTAssertEqual(policy.addApp(name, installed: [], appsLoaded: false), .added(pi.canonicalID))
        }
        XCTAssertEqual(policy.configuration.apps, [pi.canonicalID])
        XCTAssertEqual(InstalledApps.target(forTyped: "pi", apps: [])?.value, "pi")
        XCTAssertEqual(policy.addApp("pi", installed: [], appsLoaded: false), .loading)
    }

    func testRecognizesOnlyTheOfficialNixPiLauncherWithItsInstalledEntryPoint() throws {
        let fm = FileManager.default
        let sandbox = fm.temporaryDirectory.appendingPathComponent("pi-nix-\(UUID())")
        defer { try? fm.removeItem(at: sandbox) }
        let store = sandbox.appendingPathComponent("store")
        try fm.createDirectory(at: store, withIntermediateDirectories: true)
        let root = store.resolvingSymlinksInPath().path
        let hash = String(repeating: "a", count: 32)
        let pi = "\(root)/\(hash)-pi-1.7.0"
        let launcher = "\(pi)/bin/pi"
        let nodeBin = "\(root)/\(hash)-nodejs-22.17.0/bin"
        let shell = "\(root)/\(hash)-bash-5.3p3/bin/bash"
        let grep = "\(root)/\(hash)-ripgrep-15.1.0/bin"
        let fd = "\(root)/\(hash)-fd-10.4.0/bin"
        let package = "\(pi)/lib/pi/node_modules/@earendil-works/pi-coding-agent"
        let cli = "\(package)/dist/bundle/cli.js"
        let manifest = "\(package)/package.json"
        let wrapper = """
        #!\(shell) -e
        PATH=${PATH:+':'$PATH':'}
        if [[ $PATH != *':''\(nodeBin)'':'* ]]; then
            PATH=$PATH'\(nodeBin)'
        fi
        PATH=${PATH#':'}
        PATH=${PATH%':'}
        export PATH
        PATH=${PATH:+':'$PATH':'}
        PATH=${PATH/':''\(grep)'':'/':'}
        PATH='\(grep)'$PATH
        PATH=${PATH#':'}
        PATH=${PATH%':'}
        export PATH
        PATH=${PATH:+':'$PATH':'}
        PATH=${PATH/':''\(fd)'':'/':'}
        PATH='\(fd)'$PATH
        PATH=${PATH#':'}
        PATH=${PATH%':'}
        export PATH
        exec "\(nodeBin)/node"  \(cli) "$@"
        """ + " \n"
        func write(_ text: String, to path: String, executable: Bool = false) throws {
            let url = URL(fileURLWithPath: path)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
            if executable { try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path) }
        }
        try write("not executed", to: shell, executable: true)
        try write("not executed", to: nodeBin + "/node", executable: true)
        try write(wrapper, to: launcher, executable: true)
        let profile = sandbox.appendingPathComponent("profile/bin/pi")
        try fm.createDirectory(at: profile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: profile, withDestinationURL: URL(fileURLWithPath: launcher))
        func recognized() -> Bool { InstalledApps.isOfficialNixPiLauncher(profile.path, store: store) }

        XCTAssertFalse(recognized(), "a wrapper without the official installed target is not evidence")
        try write("// synthetic Pi entry point", to: cli)
        try write(#"{"name":"@earendil-works/pi-coding-agent","version":"1.7.0","bin":{"pi":"dist/bundle/cli.js"}}"#, to: manifest)
        XCTAssertTrue(recognized())
        XCTAssertTrue(InstalledApps.bluetoothUsers(InstalledApps.scan(in: [sandbox.path]).apps).isEmpty)
        try write(wrapper.replacingOccurrences(of: "exec ", with: "echo "), to: launcher, executable: true)
        XCTAssertFalse(recognized(), "mentioning the module in a script is not enough")
        try write(wrapper.replacingOccurrences(of: "export PATH\n", with: "export PATH\nprintf surprise\\n\n"),
                  to: launcher, executable: true)
        XCTAssertFalse(recognized(), "arbitrary shell statements aren't part of the official wrapper")
        try write(wrapper, to: launcher, executable: true)
        try write(#"{"name":"@unrelated/pi-coding-agent","version":"1.7.0","bin":{"pi":"dist/bundle/cli.js"}}"#, to: manifest)
        XCTAssertFalse(recognized())
    }

    func testBlankInputIsRefused() {
        XCTAssertNil(InstalledApps.target(forTyped: "   ", apps: apps))
    }

    func testPartialScanDoesNotPoisonTheCompleteCache() {
        InstalledApps.resetCacheForTesting()
        defer { InstalledApps.resetCacheForTesting() }
        let partial = InstalledApps.ScanResult(apps: [apps[0]], complete: false)
        let complete = InstalledApps.ScanResult(apps: apps, complete: true)
        var loads = 0

        XCTAssertEqual(InstalledApps.cachedScan { loads += 1; return partial }.apps, [apps[0]])
        XCTAssertEqual(InstalledApps.cachedScan { loads += 1; return complete }.apps, apps)
        XCTAssertEqual(InstalledApps.cachedScan { loads += 1; return partial }.apps, apps)
        XCTAssertEqual(loads, 2)
    }

    func testMalformedNestedAppDoesNotMakeTheCatalogIncomplete() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("installed-apps-broken-\(UUID().uuidString)")
        let valid = root.appendingPathComponent("Setapp/Sample.app/Contents")
        let broken = root.appendingPathComponent("Setapp/Broken.app")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: valid, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: broken, withIntermediateDirectories: true)
        let plist: [String: Any] = ["CFBundleIdentifier": "com.example.Sample", "CFBundleName": "Sample"]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: valid.appendingPathComponent("Info.plist"))

        let result = InstalledApps.scan(in: [root.path])

        XCTAssertTrue(result.complete)
        XCTAssertEqual(result.apps.map(\.bundleID), ["com.example.Sample"])
    }

    func testScanFindsAppsBelowCollectionDirectories() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("installed-apps-\(UUID().uuidString)")
        let nested = root.appendingPathComponent("Setapp/Sample.app")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let plist: [String: Any] = [
            "CFBundleIdentifier": "com.example.Sample",
            "CFBundleName": "Sample",
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        let contents = nested.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        try data.write(to: contents.appendingPathComponent("Info.plist"))

        let result = InstalledApps.scan(in: [root.path])

        XCTAssertTrue(result.complete)
        XCTAssertEqual(result.apps.map(\.bundleID), ["com.example.Sample"])
    }

    func testScanExtractsVersionEvidenceWithoutChangingBundleIdentity() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("installed-apps-version-\(UUID().uuidString)")
        let app = root.appendingPathComponent("Sample.app")
        defer { try? FileManager.default.removeItem(at: root) }
        let contents = app.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let plist: [String: Any] = [
            "CFBundleIdentifier": "com.example.Sample",
            "CFBundleName": "Sample",
            "CFBundleShortVersionString": " 1.2.3 ",
            "CFBundleVersion": "42",
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: contents.appendingPathComponent("Info.plist"))

        let result = InstalledApps.scan(in: [root.path])
        let sample = try XCTUnwrap(result.apps.first)

        XCTAssertEqual(sample.bundleID, "com.example.Sample")
        XCTAssertEqual(sample.id, "com.example.Sample")
        XCTAssertEqual(sample.marketingVersion, "1.2.3")
        XCTAssertEqual(sample.buildVersion, "42")
        XCTAssertEqual(sample.scanEvidence, .applicationBundle)
        XCTAssertEqual(sample.versionEvidence, .bundleInfoDictionary)
    }

    func testScanDoesNotInventVersionEvidence() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("installed-apps-no-version-\(UUID().uuidString)")
        let app = root.appendingPathComponent("Sample.app")
        defer { try? FileManager.default.removeItem(at: root) }
        let contents = app.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let plist: [String: Any] = [
            "CFBundleIdentifier": "com.example.Sample",
            "CFBundleName": "Sample",
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: contents.appendingPathComponent("Info.plist"))

        let sample = try XCTUnwrap(InstalledApps.scan(in: [root.path]).apps.first)

        XCTAssertNil(sample.marketingVersion)
        XCTAssertNil(sample.buildVersion)
        XCTAssertNil(sample.versionEvidence)
        XCTAssertEqual(sample.scanEvidence, .applicationBundle)
    }
}

/// Focus is symmetric: either half alone is a complete focus.
final class FocusSymmetryTests: XCTestCase {
    func testOneAppAloneIsAFocus() {
        let scope = FocusScope(bundleIDs: ["com.a"])
        XCTAssertFalse(scope.isEmpty)
        XCTAssertTrue(scope.matches(bundleID: "com.a", domain: "anywhere.test", remoteIP: "9.9.9.9"))
        XCTAssertFalse(scope.matches(bundleID: "com.b", domain: "anywhere.test", remoteIP: "9.9.9.9"))
    }

    func testOneDestinationAloneIsAFocus() {
        let scope = FocusScope(hosts: ["example.com"])
        XCTAssertFalse(scope.isEmpty)
        XCTAssertTrue(scope.matches(bundleID: "com.anything", domain: "api.example.com", remoteIP: "9.9.9.9"))
    }
}
