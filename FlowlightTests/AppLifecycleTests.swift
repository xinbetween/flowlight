import AppKit
import UserNotifications
import XCTest
@testable import Flowlight

@MainActor
final class AppLifecycleTests: XCTestCase {
    override func tearDown() {
        AppDelegate.resetStartupForTests()
        super.tearDown()
    }

    func testStartupRunsOnlyOnceAcrossRepeatedInstallations() {
        AppDelegate.resetStartupForTests(didFinishLaunching: true)
        var starts = 0

        AppDelegate.installStartup { starts += 1 }
        AppDelegate.installStartup { starts += 100 }

        XCTAssertEqual(starts, 1)
    }

    func testLatestPrelaunchOwnerStartsOnceWhenApplicationFinishesLaunching() {
        AppDelegate.resetStartupForTests()
        let delegate = AppDelegate()
        var starts = 0

        AppDelegate.installStartup { starts += 100 }
        AppDelegate.installStartup { starts += 1 }
        XCTAssertEqual(starts, 0)

        delegate.applicationDidFinishLaunching(
            Notification(name: NSApplication.didFinishLaunchingNotification)
        )
        delegate.applicationDidFinishLaunching(
            Notification(name: NSApplication.didFinishLaunchingNotification)
        )

        XCTAssertEqual(starts, 1)
    }

    func testInstallSetupWaitsForTheInstalledCopyAndResumesUntilCompleted() {
        let suite = "InstallSetupOfferTests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertFalse(InstallSetupOffer.prepare(defaults: defaults, inApplications: false, hasExistingData: false))
        XCTAssertEqual(defaults.string(forKey: InstallSetupOffer.key), InstallSetupOffer.pending.rawValue)
        XCTAssertFalse(InstallSetupOffer.prepare(defaults: defaults, inApplications: false, hasExistingData: true))
        XCTAssertTrue(InstallSetupOffer.prepare(defaults: defaults, inApplications: true, hasExistingData: true))
        XCTAssertTrue(InstallSetupOffer.prepare(defaults: defaults, inApplications: true, hasExistingData: true),
                      "Closing the setup window without continuing should keep the offer")
        InstallSetupOffer.complete(defaults: defaults)
        XCTAssertFalse(InstallSetupOffer.prepare(defaults: defaults, inApplications: true, hasExistingData: true))
    }

    func testInstallSetupDoesNotInterruptAnExistingInstallation() {
        let suite = "InstallSetupOfferTests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertFalse(InstallSetupOffer.prepare(defaults: defaults, inApplications: true, hasExistingData: true))
        XCTAssertNil(defaults.string(forKey: InstallSetupOffer.key))
        InstallSetupOffer.applyNewInstallationDefaults(defaults, domain: suite)
        XCTAssertNil(defaults.persistentDomain(forName: suite))
    }

    func testNewInstallationPrefersFilterAndBroadInspectionWithoutEnablingInspection() {
        let suite = "InstallSetupOfferTests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertTrue(InstallSetupOffer.prepare(defaults: defaults, inApplications: true, hasExistingData: false))
        InstallSetupOffer.applyNewInstallationDefaults(defaults, domain: suite)
        XCTAssertEqual(defaults.string(forKey: AnomalySettings.Keys.captureMode), CaptureMode.networkExtension.rawValue)
        XCTAssertEqual(defaults.string(forKey: InspectionController.Keys.scope), InspectionController.Scope.all.rawValue)
        XCTAssertFalse(defaults.bool(forKey: InspectionController.Keys.enabled))
        XCTAssertFalse(defaults.bool(forKey: InspectionController.Keys.systemProxy))

        defaults.set(CaptureMode.nettop.rawValue, forKey: AnomalySettings.Keys.captureMode)
        defaults.set(InspectionController.Scope.agents.rawValue, forKey: InspectionController.Keys.scope)
        InstallSetupOffer.applyNewInstallationDefaults(defaults, domain: suite)
        XCTAssertEqual(defaults.string(forKey: AnomalySettings.Keys.captureMode), CaptureMode.nettop.rawValue)
        XCTAssertEqual(defaults.string(forKey: InspectionController.Keys.scope), InspectionController.Scope.agents.rawValue)
    }

    func testStarterPackOfferResumesOnceAndNeverAppliesToOlderInstallations() {
        let suite = "StarterPackOfferTests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertNil(StarterPackOffer.prepare(defaults: defaults, hasExistingData: true))
        for marker in ["pending", "waitingForApplications", "shown"] {
            defaults.set(marker, forKey: InstallSetupOffer.key)
            XCTAssertNil(StarterPackOffer.prepare(defaults: defaults, hasExistingData: false))
        }
        defaults.removeObject(forKey: InstallSetupOffer.key)

        XCTAssertNotNil(StarterPackOffer.prepare(defaults: defaults, hasExistingData: false))
        XCTAssertFalse(InstallSetupOffer.prepare(defaults: defaults, inApplications: false, hasExistingData: false))
        let resumed = StarterPackOffer.prepare(defaults: defaults, hasExistingData: true)
        XCTAssertNotNil(resumed)
        resumed?.complete()
        XCTAssertNil(StarterPackOffer.prepare(defaults: defaults, hasExistingData: true))
        defaults.removeObject(forKey: InstallSetupOffer.key)
        XCTAssertNil(StarterPackOffer.prepare(defaults: defaults, hasExistingData: false))
    }

    func testLegacyDatabaseEvidenceSurvivesAnUnsuccessfulAdoption() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let group = root.appendingPathComponent("group", isDirectory: true)
        try FileManager.default.createDirectory(at: group, withIntermediateDirectories: true)
        try Data().write(to: group.appendingPathComponent("traffic.sqlite"))
        let appSupport = root.appendingPathComponent("not-a-directory")
        try Data().write(to: appSupport)

        let location = TrafficDatabase.installationDatabase(appSupport: appSupport, group: group)
        XCTAssertTrue(location.hasExistingData)
        XCTAssertFalse(FileManager.default.fileExists(atPath: location.url.path))
    }

    func testSetupRequiresApplicationsAndAChoiceForEveryStep() {
        var progress = InstallSetupProgress()
        XCTAssertFalse(progress.canFinish(installed: false, filter: true, inspection: true))
        XCTAssertFalse(progress.canFinish(installed: true, filter: false, inspection: true))
        XCTAssertFalse(progress.canFinish(installed: true, filter: true, inspection: false))
        XCTAssertTrue(progress.canFinish(installed: true, filter: true, inspection: true))

        progress.skipped = [.filter]
        XCTAssertTrue(progress.canFinish(installed: true, filter: false, inspection: true))
        XCTAssertFalse(progress.canFinish(installed: true, filter: false, inspection: false))
        progress.skipped.insert(.inspection)
        XCTAssertTrue(progress.canFinish(installed: true, filter: false, inspection: false))
        XCTAssertFalse(progress.canFinish(installed: false, filter: false, inspection: false))
    }

    func testNewInstallationUsesSamplerUntilTheFilterCanRun() throws {
        let suite = "InstallSetupOfferTests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        XCTAssertTrue(InstallSetupOffer.prepare(defaults: defaults, inApplications: true, hasExistingData: false))
        InstallSetupOffer.applyNewInstallationDefaults(defaults, domain: suite)
        let monitor = TrafficMonitor(
            databaseURL: directory.appendingPathComponent("traffic.sqlite"),
            trafficSourceFactory: { UnavailableTrafficSource(message: "Test capture source") },
            captureDefaults: defaults, waitForFilterSetup: true, isExtensionEntitled: true
        )
        monitor.filterSetupChanged(.awaitingApproval)
        XCTAssertEqual(monitor.mode, .networkExtension)
        XCTAssertTrue(monitor.usingSamplerFallback)
        XCTAssertFalse(monitor.canBlock)

        monitor.filterSetupChanged(.enabled)
        XCTAssertFalse(monitor.usingSamplerFallback)
        monitor.filterSetupChanged(.disabled)
        XCTAssertTrue(monitor.usingSamplerFallback)
        XCTAssertEqual(defaults.string(forKey: AnomalySettings.Keys.captureMode), CaptureMode.networkExtension.rawValue)

        let wasWaitingForSetup = monitor.waitingForFilterSetup
        monitor.setMode(.nettop)
        monitor.filterSetupChanged(.enabled)
        monitor.filterActivationCompleted(wasWaitingForSetup: wasWaitingForSetup)
        XCTAssertEqual(monitor.mode, .nettop)
        XCTAssertEqual(defaults.string(forKey: AnomalySettings.Keys.captureMode), CaptureMode.nettop.rawValue)
    }

    func testNotificationAuthorizationStatesKeepDenialDistinctFromNoRequest() {
        XCTAssertEqual(NotificationAuthorizationState(.notDetermined), .notRequested)
        XCTAssertEqual(NotificationAuthorizationState(.denied), .denied)
        XCTAssertEqual(NotificationAuthorizationState(.authorized), .active)
        XCTAssertEqual(NotificationAuthorizationState(.provisional), .active)
    }
}
