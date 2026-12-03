import XCTest

final class LocalActivityUITests: XCTestCase {
    func testWideInvestigationOpensEvidenceAndReturnsToTheSelectedRow() {
        continueAfterFailure = false
        let app = XCUIApplication()
        defer { app.terminate() }
        let window = openActivity(app, width: 1440)
        let timeline = element("local-activity.timeline", in: window)
        let inspector = element("local-activity.inspector", in: window)
        XCTAssertTrue(inspector.waitForExistence(timeout: 10))
        XCTAssertGreaterThan(inspector.frame.minX, timeline.frame.maxX)
        XCTAssertEqual(inspector.frame.minY, timeline.frame.minY, accuracy: 4)

        app.buttons["local-activity.row.file"].click()
        XCTAssertTrue(inspector.staticTexts["Synthetic device observation"].waitForExistence(timeout: 5))
        app.buttons["local-activity.row.traffic"].click()
        XCTAssertTrue(inspector.staticTexts["Not captured"].waitForExistence(timeout: 5))
        XCTAssertFalse(element("local-activity.open-inspect", in: inspector).exists)

        let replay = element("local-activity.open-replay", in: inspector)
        XCTAssertTrue(replay.waitForExistence(timeout: 15))
        replay.click()
        XCTAssertTrue(element("replay.session-title", in: window).waitForExistence(timeout: 10))
        XCTAssertTrue(window.staticTexts["Step 27"].firstMatch.waitForExistence(timeout: 10))
        clickBack("agents.back", in: window)

        let history = element("local-activity.open-history", in: inspector)
        XCTAssertTrue(history.waitForExistence(timeout: 10))
        history.click()
        XCTAssertTrue(window.staticTexts["Domain: uploads.example"].firstMatch.waitForExistence(timeout: 10))
        clickBack("toolbar.back", in: window)
        XCTAssertTrue(element("local-activity.open-history", in: window).waitForExistence(timeout: 10))
    }

    func testNarrowInvestigationPlacesInspectorAfterTimeline() {
        continueAfterFailure = false
        let app = XCUIApplication()
        defer { app.terminate() }
        let window = openActivity(app, width: 980, inspect: true)
        let timeline = element("local-activity.timeline", in: window)
        let inspector = element("local-activity.inspector", in: window)
        XCTAssertTrue(inspector.waitForExistence(timeout: 10))
        XCTAssertGreaterThan(inspector.frame.minY, timeline.frame.maxY)
        XCTAssertEqual(inspector.frame.minX, timeline.frame.minX, accuracy: 4)
        XCTAssertTrue(element("local-activity.open-inspect", in: inspector).waitForExistence(timeout: 10))
    }

    private func openActivity(_ app: XCUIApplication, width: Int, inspect: Bool = false) -> XCUIElement {
        app.launchArguments = [
            "-FLDemo", "YES", "-FLDemoUITests", "YES", "-FLScreen", "agents", "-FLWindow", "\(width)x900",
            "-FLDisableMotion", "YES", "-app.backgroundOnly", "NO", "-focus.on", "NO", "-AppleLanguages", "(en)",
        ]
        app.launchEnvironment["FLDemo"] = "YES"
        app.launchEnvironment["FLDemoLocalActivity"] = "YES"
        app.launchEnvironment["FLDemoLocalActivityInspect"] = inspect ? "YES" : "NO"
        app.launch()
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 15))
        let codex = element("agents.open.codex", in: window)
        XCTAssertTrue(codex.waitForExistence(timeout: 15))
        codex.click()
        let activity = window.descendants(matching: .any)["Local activity"].firstMatch
        XCTAssertTrue(activity.waitForExistence(timeout: 10))
        activity.click()
        XCTAssertTrue(element("local-activity.timeline", in: window).waitForExistence(timeout: 10))
        return window
    }

    private func clickBack(_ id: String, in window: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        // AppKit can expose a toolbar wrapper and a nested button with the same identifier.
        // Target the innermost match so the click lands on the actual control.
        let buttons = window.toolbars.buttons.matching(identifier: id)
        XCTAssertTrue(buttons.firstMatch.waitForExistence(timeout: 10), file: file, line: line)
        buttons.element(boundBy: buttons.count - 1).click()
    }

    private func element(_ id: String, in parent: XCUIElement) -> XCUIElement {
        parent.descendants(matching: .any).matching(identifier: id).firstMatch
    }
}
