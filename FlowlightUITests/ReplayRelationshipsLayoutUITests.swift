import XCTest

final class ReplayRelationshipsLayoutUITests: XCTestCase {
    func testRecordedRelationshipsAdaptAndJumpInSourceOrder() throws {
        continueAfterFailure = false
        let fixture = try makeRecording()
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        let app = XCUIApplication()
        defer { app.terminate() }
        let wide = openRecording(fixture, in: app, width: 1440)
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
        let narrow = openRecording(fixture, in: app, width: 980)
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
        let position = element("replay.relationships.position", in: window)
        let userMessage = records.buttons.matching(NSPredicate(format: "label CONTAINS %@", "User message")).firstMatch
        let toolRequest = records.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Tool requested")).firstMatch
        XCTAssertTrue(userMessage.waitForExistence(timeout: 5))
        XCTAssertTrue(toolRequest.exists)
        XCTAssertEqual(position.label, "Step 1")
        XCTAssertLessThan(userMessage.frame.minY, toolRequest.frame.minY)
        userMessage.click()
        let jumped = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", "Step 3"), object: position)
        XCTAssertEqual(XCTWaiter.wait(for: [jumped], timeout: 5), .completed)
        XCTAssertLessThan(userMessage.frame.minY, toolRequest.frame.minY)
        userMessage.click()
        let wrapped = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", "Step 1"), object: position)
        XCTAssertEqual(XCTWaiter.wait(for: [wrapped], timeout: 5), .completed)
    }

    private func openRecording(_ fixture: (root: URL, id: UUID), in app: XCUIApplication, width: Int) -> XCUIElement {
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
        // SwiftUI can expose the cancel action in both the alert and the Touch Bar. Escape
        // dismisses the optional default-folder offer without selecting either AX element.
        if app.buttons["Not now"].firstMatch.waitForExistence(timeout: 2) {
            app.typeKey(.escape, modifierFlags: [])
        }
        let settings = app.buttons["replay.open-settings"].firstMatch
        XCTAssertTrue(settings.waitForExistence(timeout: 10))
        settings.click()
        let addFolder = app.buttons["replay.add-folder"].firstMatch
        XCTAssertTrue(addFolder.waitForExistence(timeout: 5))
        addFolder.click()

        let picker = app.windows["Choose Codex Folder"].firstMatch
        XCTAssertTrue(picker.waitForExistence(timeout: 5))
        app.typeKey("g", modifierFlags: [.command, .shift])
        app.typeText(fixture.root.path)
        app.typeKey(.return, modifierFlags: [])
        let location = picker.descendants(matching: .any).matching(
            NSPredicate(format: "label CONTAINS %@", fixture.root.lastPathComponent)
        ).firstMatch
        XCTAssertTrue(location.waitForExistence(timeout: 5), "Choose only the synthetic recording folder")
        let allow = picker.buttons["Allow Read Access"].firstMatch
        XCTAssertTrue(allow.waitForExistence(timeout: 5))
        allow.click()
        let done = app.buttons["Done"].firstMatch
        XCTAssertTrue(done.waitForExistence(timeout: 5))
        done.click()
        let recording = window.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND identifier ENDSWITH %@",
                                                            "replay.open.", fixture.id.uuidString)).firstMatch
        XCTAssertTrue(recording.waitForExistence(timeout: 15))
        recording.click()
        XCTAssertTrue(element("replay.session-title", in: window).waitForExistence(timeout: 10))
        return window
    }

    private func element(_ identifier: String, in parent: XCUIElement) -> XCUIElement {
        parent.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    private func makeRecording() throws -> (root: URL, id: UUID) {
        let id = UUID()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Flowlight-Replay-\(id)")
        let sessions = root.appendingPathComponent("sessions")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        let formatter = ISO8601DateFormatter()
        let start = Date().addingTimeInterval(-300)
        let payloads: [(String, [String: String])] = [
            ("session_meta", ["id": id.uuidString.lowercased(), "cwd": root.path]),
            ("event_msg", ["type": "user_message", "message": "Summarize the synthetic guide."]),
            ("response_item", ["type": "function_call", "name": "exec_command", "call_id": "fixture-guide",
                               "arguments": #"{"cmd":"curl https://documentation-preview-with-a-long-label.example/guide"}"#]),
            ("event_msg", ["type": "user_message", "message": "Include setup."]),
            ("response_item", ["type": "function_call_output", "call_id": "fixture-guide", "output": "Synthetic guide."]),
        ]
        let lines = try payloads.enumerated().map { index, row in
            try JSONSerialization.data(withJSONObject: [
                "timestamp": formatter.string(from: start.addingTimeInterval(Double(index))),
                "type": row.0, "payload": row.1,
            ])
        }
        let filename = "rollout-\(formatter.string(from: start).replacingOccurrences(of: ":", with: "-"))-\(id.uuidString.lowercased()).jsonl"
        let contents = lines.map { String(decoding: $0, as: UTF8.self) }.joined(separator: "\n") + "\n"
        try contents.write(to: sessions.appendingPathComponent(filename), atomically: true, encoding: .utf8)
        return (root, id)
    }
}
