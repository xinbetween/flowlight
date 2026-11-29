import XCTest
@testable import Flowlight

@MainActor
final class StoreReplayFolderTests: XCTestCase {
    func testDefaultApprovalRequiresTheSelectedOfficialFolder() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let replay = ReplayService(storageURL: fixture.database, home: fixture.home)
        XCTAssertEqual(replay.defaultFolder?.path, fixture.official.path)
        XCTAssertTrue(replay.canOfferDefaultFolder)

        replay.approveDefaultFolder()
        XCTAssertEqual(replay.defaultAccess, .unapproved)
        XCTAssertTrue(replay.sources.isEmpty)
        replay.approveDefaultFolder(fixture.home)
        XCTAssertNotNil(replay.folderError)
        XCTAssertTrue(replay.sources.isEmpty)

        replay.approveDefaultFolder(fixture.official)
        try await waitForApproval(replay)
        XCTAssertNil(replay.folderError)
        XCTAssertEqual(replay.defaultAccess, .approved)
        XCTAssertEqual(replay.sources.map(\.isDefault), [true])
    }

    func testMissingAccountHomeStillAllowsCustomFolderApproval() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let replay = ReplayService(storageURL: fixture.database, home: nil)
        XCTAssertNil(replay.defaultFolder)
        XCTAssertFalse(replay.canOfferDefaultFolder)

        replay.addFolder(fixture.official)
        try await waitForApproval(replay)
        XCTAssertNil(replay.folderError)
        XCTAssertEqual(replay.sources.map(\.isDefault), [false])
    }

    func testAnApprovedCustomFolderBecomesTheDefaultOnRestore() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let suite = "Flowlight.StoreReplayFolderTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let previous = ReplayService(storageURL: fixture.database, persistGrant: true,
                                     home: fixture.home.appendingPathComponent("old-container"), defaults: defaults)
        previous.addFolder(fixture.official)
        try await waitForApproval(previous)
        XCTAssertNil(previous.folderError)
        let initial = try XCTUnwrap(previous.sources.first)
        XCTAssertFalse(initial.isDefault)

        let replay = ReplayService(storageURL: fixture.database, persistGrant: true, home: fixture.home, defaults: defaults)
        replay.openSessions()
        try await waitForApproval(replay)
        XCTAssertEqual(replay.defaultAccess, .approved)
        XCTAssertEqual(replay.sources.map(\.id), [initial.id])
        XCTAssertEqual(replay.sources.map(\.isDefault), [true])
        XCTAssertEqual(replay.sources.first?.includesHistory, initial.includesHistory)
    }

    private func makeFixture() throws -> (home: URL, official: URL, database: URL) {
        let manager = FileManager.default
        let home = manager.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("store-replay-\(UUID())", isDirectory: true)
        let official = home.appendingPathComponent(".codex", isDirectory: true)
        try manager.createDirectory(at: official.appendingPathComponent("sessions", isDirectory: true),
                                    withIntermediateDirectories: true)
        return (home, official, home.appendingPathComponent("replay.sqlite"))
    }

    private func waitForApproval(_ replay: ReplayService) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while replay.isAddingFolder, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(replay.isAddingFolder, "Replay folder approval timed out")
    }
}
