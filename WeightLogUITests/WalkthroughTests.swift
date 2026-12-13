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

    /// Pairs with a local test server, pulls its seeded history, and pushes a new weight.
    /// Tools/sync-e2e.sh starts the server and passes its address in SYNC_SERVER.
    func testServerSync() throws {
        guard let server = ProcessInfo.processInfo.environment["SYNC_SERVER"] else {
            throw XCTSkip("SYNC_SERVER not set; run Tools/sync-e2e.sh")
        }
        // Mint a code the way the server page does (the test server trusts localhost).
        var req = URLRequest(url: URL(string: server + "/pair")!)
        req.httpMethod = "POST"
        let done = expectation(description: "code")
        var code = ""
        URLSession.shared.dataTask(with: req) { data, _, _ in
            let page = String(decoding: data ?? Data(), as: UTF8.self)
            if let r = page.range(of: #"class="code">[A-Z0-9-]+"#, options: .regularExpression) {
                code = String(page[r].dropFirst(#"class="code">"#.count))
            }
            done.fulfill()
        }.resume()
        wait(for: [done], timeout: 10)
        XCTAssertEqual(code.count, 9, "could not mint a pairing code")

        XCTAssertTrue(app.buttons["Log Weight"].waitForExistence(timeout: 20))
        app.buttons["Settings"].tap()
        let url = app.textFields["serverURL"]
        XCTAssertTrue(url.waitForExistence(timeout: 5))
        url.tap()
        url.press(forDuration: 1.2)
        if app.menuItems["Select All"].waitForExistence(timeout: 2) { app.menuItems["Select All"].tap() }
        url.typeText(XCUIKeyboardKey.delete.rawValue + server)
        type(code, into: app.textFields["pairCode"])
        shot("sync-pair")
        app.buttons["Pair"].tap()
        XCTAssertTrue(app.buttons["Sync now"].waitForExistence(timeout: 15), "pairing failed")
        let summary = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Sent '")).firstMatch
        XCTAssertTrue(summary.waitForExistence(timeout: 15), "first sync did not finish")
        XCTAssertTrue(summary.label.contains("received 3"), summary.label)
        shot("sync-paired")
        app.buttons["Done"].tap()

        app.buttons["History"].tap()
        XCTAssertTrue(app.staticTexts["99.3 kg"].waitForExistence(timeout: 5), "seeded history did not arrive")
        shot("sync-history")
        app.buttons["Done"].tap()

        app.buttons["Log Weight"].tap()
        allowHealthIfAsked()
        pause(3)   // the log triggers a sync that pushes the new weight
        shot("sync-logged")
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
