import XCTest

/// Drives the app through its main flow and saves a screenshot of each step.
/// Run with Tools/walkthrough.sh and watch it in the Simulator window.
final class WalkthroughTests: XCTestCase {
    private var app: XCUIApplication!
    private var step = 0

    override func setUp() {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = ["-uiTestReset", "-startKg", "92.4"]
        app.launch()
    }

    func testWalkthrough() {
        XCTAssertTrue(app.buttons["Log Weight"].waitForExistence(timeout: 20))
        shot("empty")

        // Settings: height and goal.
        app.buttons["Settings"].tap()
        let fields = app.textFields
        XCTAssertTrue(fields.firstMatch.waitForExistence(timeout: 5))
        type("183", into: fields.element(boundBy: 0))
        type("82", into: fields.element(boundBy: 1))
        shot("settings")
        app.buttons["Done"].tap()

        // First weight; this is where iOS asks for Apple Health access.
        app.buttons["Log Weight"].tap()
        allowHealthIfAsked()
        pause(1)
        shot("first-entry")

        // Drag the ruler down a few kg and log again.
        let ruler = app.otherElements["ruler"]
        for _ in 0..<2 {
            let from = ruler.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.3))
            let to = ruler.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.3))
            from.press(forDuration: 0.1, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.4)
        }
        shot("ruler-moved")
        app.buttons["Log Weight"].tap()
        pause(1)
        shot("second-entry")

        app.buttons["imperial"].tap()
        pause(1)
        shot("imperial")
        app.buttons["metric"].tap()

        app.buttons["History"].tap()
        XCTAssertTrue(app.navigationBars["History"].waitForExistence(timeout: 5))
        shot("history")
        app.buttons["Done"].tap()
        pause(1)
    }

    /// Connecting from the Settings sheet must bring up the iOS Health prompt too.
    func testConnectFromSettings() {
        XCTAssertTrue(app.buttons["Log Weight"].waitForExistence(timeout: 20))
        app.buttons["Settings"].tap()
        let connect = app.buttons["Connect Apple Health"]
        XCTAssertTrue(connect.waitForExistence(timeout: 5))
        connect.tap()
        let prompt = app.descendants(matching: .any).matching(NSPredicate(
            format: "label BEGINSWITH[c] 'Select All' OR label BEGINSWITH[c] 'Turn On All'")).firstMatch
        let appeared = prompt.waitForExistence(timeout: 12)
        shot("connect-from-settings")
        XCTAssertTrue(appeared, "Health prompt did not appear from Settings (on a cold simulator, wait a few minutes and retry)")
    }

    private func type(_ text: String, into field: XCUIElement) {
        field.tap()
        field.typeText(text)
    }

    private func allowHealthIfAsked() {
        let selectAll = app.descendants(matching: .any).matching(NSPredicate(
            format: "label BEGINSWITH[c] 'Select All' OR label BEGINSWITH[c] 'Turn On All'")).firstMatch
        guard selectAll.waitForExistence(timeout: 8) else { return }
        shot("health-permission")
        selectAll.tap()
        // Up to iOS 18 the sheet has one page with "Allow". Newer versions use
        // "Continue", then ask how much history to share, then "Allow".
        app.swipeUp() // the buttons sit below the fold
        let next = app.buttons["Continue"].firstMatch
        if next.waitForExistence(timeout: 3) {
            shot("health-allowed")
            next.tap()
            let allData = app.descendants(matching: .any)
                .matching(NSPredicate(format: "label CONTAINS 'All Recorded Data'")).firstMatch
            if allData.waitForExistence(timeout: 4) {
                allData.tap()
                shot("health-history")
            } else if let dir = ProcessInfo.processInfo.environment["SHOTS_DIR"] {
                try? app.debugDescription.write(toFile: dir + "/health-sheet-tree.txt", atomically: true, encoding: .utf8)
            }
        }
        let allow = app.buttons["Allow"].firstMatch
        if !allow.waitForExistence(timeout: 2) { app.swipeUp() }
        if allow.waitForExistence(timeout: 3) { allow.tap() }
        XCTAssertTrue(app.buttons["Log Weight"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["Log Weight"].isHittable, "Health sheet did not close")
    }

    private func pause(_ seconds: TimeInterval) {
        Thread.sleep(forTimeInterval: seconds)
    }

    private func shot(_ name: String) {
        step += 1
        let png = XCUIScreen.main.screenshot().pngRepresentation
        // The simulator shares the Mac's disk, so the runner can write straight to it.
        guard let dir = ProcessInfo.processInfo.environment["SHOTS_DIR"] else { return }
        let url = URL(fileURLWithPath: dir).appendingPathComponent(String(format: "%02d-%@.png", step, name))
        try? png.write(to: url)
    }
}
