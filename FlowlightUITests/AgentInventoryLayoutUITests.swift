import XCTest

final class AgentInventoryLayoutUITests: XCTestCase {
    func testInventoryAndSidebarStayInsideWindowAcrossTabSwitches() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = [
            "-FLDemo", "YES", "-FLDemoUITests", "YES", "-FLScreen", "live",
            "-FLWindow", "1000x660", "-FLDisableMotion", "YES",
            "-app.backgroundOnly", "NO", "-focus.on", "NO", "-AppleLanguages", "(en)",
        ]
        app.launchEnvironment["FLDemoAgentInventoryLayout"] = "YES"
        app.launch()
        defer { app.terminate() }

        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 15))
        let inventory = window.descendants(matching: .any).matching(identifier: "agents.inventory").firstMatch
        let sidebarLive = window.outlines.containing(.staticText, identifier: "Live").firstMatch.staticTexts["Live"]
        for visit in 0..<3 {
            app.typeKey("2", modifierFlags: .command)
            XCTAssertTrue(inventory.waitForExistence(timeout: 15))
            XCTAssertTrue(inventory.buttons["agents.open.net.example.layout-client-0"].waitForExistence(timeout: 15))
            XCTAssertTrue(sidebarLive.exists)
            XCTAssertGreaterThan(sidebarLive.frame.minY, window.frame.minY + 30)
            XCTAssertLessThan(sidebarLive.frame.maxX, inventory.frame.minX)
            XCTAssertGreaterThanOrEqual(inventory.frame.minY, window.frame.minY + 30)
            XCTAssertLessThanOrEqual(inventory.frame.maxY, window.frame.maxY + 2)
            if visit < 2 {
                app.typeKey("3", modifierFlags: .command)
                XCTAssertTrue(inventory.waitForNonExistence(timeout: 5))
            }
        }
    }
}
