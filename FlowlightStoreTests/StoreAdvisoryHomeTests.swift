import Foundation
import XCTest
@testable import Flowlight

final class StoreAdvisoryHomeTests: XCTestCase {
    func testBuild103BookmarkRestoresWithoutPromptAndHomeIsScannedOnce() throws {
        try withFixture { fixture in
            let oldKey = "agentAdvisoryScan.homeBookmark"
            fixture.defaults.set(fixture.homeBookmark, forKey: oldKey)
            let access = fixture.access().beginScan(additionalRoots: [fixture.homeRoot]) { _ in
                XCTFail("A valid persisted grant must not ask again")
                return nil
            }
            defer { access.release() }

            XCTAssertEqual(fixture.defaults.data(forKey: oldKey), fixture.homeBookmark)
            XCTAssertTrue(access.additionalRoots.isEmpty)
            let result = AgentAdvisoryScanner(configuration: access.configuration).scan()
            let home = try XCTUnwrap(result.sources.first)
            XCTAssertEqual(result.sources.count, 1)
            XCTAssertEqual(home.root, "~")
            XCTAssertEqual(home.status, .incomplete, "The home privacy exclusions still apply")
            XCTAssertGreaterThan(home.filesRead, 0)
            XCTAssertFalse(result.homeUnavailable)
        }
    }

    func testManualHomeGrantIsAdoptedAsReadOnlyAndCanBeRemoved() throws {
        try withFixture { fixture in
            AgentAdvisoryRootPreferences.save([fixture.homeRoot, fixture.projectRoot], defaults: fixture.defaults)
            let access = fixture.access().beginScan(
                additionalRoots: AgentAdvisoryRootPreferences.selectedRoots(defaults: fixture.defaults)
            ) { _ in
                XCTFail("A valid prior manual grant must not ask again")
                return nil
            }
            let result = AgentAdvisoryScanner(configuration: access.configuration).scan()
            access.release()

            XCTAssertEqual(result.sources.map(\.root).filter { $0 == "~" }.count, 1)
            XCTAssertEqual(result.sources.count, 2)
            XCTAssertEqual(fixture.defaults.data(forKey: StoreAdvisoryRootAccess.homeBookmarkKey), fixture.readOnlyHomeBookmark)
            XCTAssertEqual(AgentAdvisoryRootPreferences.selectedRoots(defaults: fixture.defaults), [fixture.projectRoot])

            let retained = fixture.access().removeHomeGrant(from: access.additionalRoots)
            XCTAssertEqual(retained, [fixture.projectRoot])
            XCTAssertNil(fixture.defaults.data(forKey: StoreAdvisoryRootAccess.homeBookmarkKey))
            let reopened = fixture.access().beginScan(additionalRoots: retained)
            defer { reopened.release() }
            XCTAssertEqual(reopened.configuration.homeAccess, .unavailable)
            XCTAssertEqual(reopened.configuration.roots, [fixture.project])
        }
    }

    func testConsentAloneAndCancelledPickerKeepHomeUnavailableButScanAdditionalRoot() throws {
        try withFixture { fixture in
            fixture.defaults.set(true, forKey: "FLAgentAdvisoryHomeScanConsent")
            let access = fixture.access().beginScan(additionalRoots: [fixture.projectRoot]) { home in
                XCTAssertEqual(home, fixture.home)
                return nil
            }
            defer { access.release() }

            XCTAssertNil(fixture.defaults.data(forKey: StoreAdvisoryRootAccess.homeBookmarkKey))
            XCTAssertFalse(access.rejectedSelection, "Cancelling is not a rejected selection")
            let result = AgentAdvisoryScanner(configuration: access.configuration).scan()
            XCTAssertTrue(result.homeUnavailable)
            XCTAssertFalse(result.complete)
            XCTAssertEqual(result.sources.first?.root, "~")
            XCTAssertEqual(result.sources.first?.filesRead, 0)
            XCTAssertEqual(result.sources.last?.status, .complete)
            XCTAssertGreaterThan(result.sources.last?.filesRead ?? 0, 0)
        }
    }

    func testHomeSelectionRequiresMatchingResolvedFolderAndSuccessfulScope() throws {
        try withFixture { fixture in
            let wrongFolder = AdvisoryInventoryRoot(path: fixture.home.path, userSelected: true,
                                                     bookmarkData: fixture.projectBookmark)
            let mismatched = fixture.access().beginScan(additionalRoots: []) { _ in wrongFolder }
            defer { mismatched.release() }
            XCTAssertEqual(mismatched.configuration.homeAccess, .unavailable)
            XCTAssertTrue(mismatched.rejectedSelection)
            XCTAssertNil(fixture.defaults.data(forKey: StoreAdvisoryRootAccess.homeBookmarkKey))

            fixture.defaults.set(fixture.homeBookmark, forKey: StoreAdvisoryRootAccess.homeBookmarkKey)
            let denied = fixture.access(start: { $0 == fixture.project }).beginScan(additionalRoots: [fixture.projectRoot])
            defer { denied.release() }
            XCTAssertEqual(denied.configuration.homeAccess, .unavailable)
            XCTAssertEqual(denied.configuration.roots, [fixture.project])
        }
    }

    private struct Fixture {
        let defaults: UserDefaults
        let home: URL
        let project: URL
        let homeBookmark = Data([0])
        let readOnlyHomeBookmark = Data([1])
        let projectBookmark = Data([2])

        var homeRoot: AdvisoryInventoryRoot {
            .init(path: home.path, userSelected: true, bookmarkData: homeBookmark)
        }

        var projectRoot: AdvisoryInventoryRoot {
            .init(path: project.path, userSelected: true, bookmarkData: projectBookmark)
        }

        func access(start: @escaping (URL) -> Bool = { _ in true }) -> StoreAdvisoryRootAccess {
            StoreAdvisoryRootAccess(accountHome: home, defaults: defaults, bookmarks: .init(resolve: { data in
                switch data {
                case homeBookmark, readOnlyHomeBookmark: return (home, false)
                case projectBookmark: return (project, false)
                default: return nil
                }
            }, start: start, stop: { _ in }, makeReadOnly: { $0 == home ? readOnlyHomeBookmark : nil }))
        }
    }

    private func withFixture(_ test: (Fixture) throws -> Void) throws {
        let suite = "StoreAdvisoryHomeTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appendingPathComponent("home", isDirectory: true).standardizedFileURL
        let project = root.appendingPathComponent("project", isDirectory: true).standardizedFileURL
        let agent = home.appendingPathComponent(".claude", isDirectory: true)
        try FileManager.default.createDirectory(at: agent, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: agent.appendingPathComponent("settings.json"))
        try Data("# Fixture".utf8).write(to: project.appendingPathComponent("AGENTS.md"))
        try test(Fixture(defaults: defaults, home: home, project: project))
    }
}
