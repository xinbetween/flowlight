import XCTest

final class ReplayRelationshipsLayoutUITests: XCTestCase {
    func testRecordedRelationshipsAdaptAndJumpInSourceOrder() {
        continueAfterFailure = false
        let app = XCUIApplication()
        defer { app.terminate() }
        let wide = openRecording(in: app, width: 1440)
        let wideBoard = element("replay.relationships.board", in: wide)
        let wideRecords = element("replay.relationships.records", in: wide)
        let currentStep = element("replay.relationships.current-step", in: wide)
        XCTAssertTrue(currentStep.waitForExistence(timeout: 5), "Wide Replay should show records without a disclosure click")
        let wideMap = element("replay.relationships.map", in: wide)
        XCTAssertTrue(wideMap.exists)
        XCTAssertGreaterThan(wideRecords.frame.minX, wideMap.frame.maxX)
        XCTAssertEqual(wideRecords.frame.minY, wideMap.frame.minY, accuracy: 3)
        XCTAssertTrue(wideBoard.exists)
        XCTAssertLessThan(wide.frame.maxX - wideBoard.frame.maxX, 50)
        XCTAssertLessThanOrEqual(wideRecords.frame.maxX, wideBoard.frame.maxX)
        assertRelationshipJump(in: wide, records: wideRecords)

        app.terminate()
        let narrow = openRecording(in: app, width: 980)
        let narrowRecords = element("replay.relationships.records", in: narrow)
        let disclosure = narrow.descendants(matching: .disclosureTriangle)["Recorded relationships"].firstMatch
        let narrowMap = element("replay.relationships.map", in: narrow)
        XCTAssertTrue(disclosure.waitForExistence(timeout: 5))
        XCTAssertTrue(narrowMap.exists)
        XCTAssertGreaterThanOrEqual(disclosure.frame.minY, narrowMap.frame.maxY)
        XCTAssertFalse(element("replay.relationships.current-step", in: narrow).exists)
        disclosure.click()
        XCTAssertTrue(element("replay.relationships.current-step", in: narrow).waitForExistence(timeout: 5))
        assertRelationshipJump(in: narrow, records: narrowRecords)
    }

    private func assertRelationshipJump(in window: XCUIElement, records: XCUIElement) {
        let userMessage = records.buttons.matching(NSPredicate(format: "label CONTAINS %@", "User message")).firstMatch
        let toolRequest = records.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Tool requested")).firstMatch
        XCTAssertTrue(userMessage.waitForExistence(timeout: 5))
        XCTAssertTrue(toolRequest.exists)
        assertStep("Step 1", in: window)
        XCTAssertLessThan(userMessage.frame.minY, toolRequest.frame.minY)
        userMessage.click()
        assertStep("Step 3", in: window)
        XCTAssertLessThan(userMessage.frame.minY, toolRequest.frame.minY)
        userMessage.click()
        assertStep("Step 1", in: window)
    }

    private func assertStep(_ title: String, in window: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        let text = window.staticTexts.matching(NSPredicate(format: "identifier == %@ AND (label == %@ OR value == %@)",
                                                          "replay.relationships.position", title, title)).firstMatch
        XCTAssertTrue(text.waitForExistence(timeout: 5), "Expected selected position \(title)", file: file, line: line)
    }

    private func openRecording(in app: XCUIApplication, width: Int) -> XCUIElement {
        app.launchArguments = [
            "-FLDemo", "YES", "-FLDemoUITests", "YES", "-FLScreen", "live", "-FLWindow", "\(width)x900",
            "-FLDisableMotion", "YES", "-app.backgroundOnly", "NO", "-focus.on", "NO", "-AppleLanguages", "(en)",
        ]
        app.launchEnvironment["FLDemoReplayLayout"] = "YES"
        app.launch()
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 15))
        app.typeKey("2", modifierFlags: .command)
        let codex = element("agents.open.codex", in: window)
        XCTAssertTrue(codex.waitForExistence(timeout: 15))
        codex.click()
        let sessions = app.descendants(matching: .any)["Sessions"].firstMatch
        XCTAssertTrue(sessions.waitForExistence(timeout: 10))
        sessions.click()
        let recordings = window.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "replay.open."))
        let recording = recordings.firstMatch
        XCTAssertTrue(recording.waitForExistence(timeout: 15), "Codex Sessions should index the app-generated recording")
        XCTAssertEqual(recordings.count, 1)
        recording.click()
        XCTAssertTrue(element("replay.session-title", in: window).waitForExistence(timeout: 10))
        return window
    }

    private func element(_ identifier: String, in parent: XCUIElement) -> XCUIElement {
        parent.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }
}
