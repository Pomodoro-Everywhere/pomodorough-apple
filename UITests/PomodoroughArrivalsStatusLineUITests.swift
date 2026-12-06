import XCTest

// R55-AU07: at the largest text size the Arrivals row kept its status word
// and its date on one line, so "Completed" broke as "Complet-/ed" and
// "Cancelled" as "Can-/celled". The row now stacks the pair when it does
// not fit. Whether a word breaks is checked on the drawn text layout in
// HistoryRowStatusLineTests; this test shows a cancelled focus row in the
// running app, keeps it inside the window in both orientations, and keeps
// the screenshots that prove the layout.
@MainActor
final class PomodoroughArrivalsStatusLineUITests: XCTestCase {
    func testHistoryRowStaysInsideTheWindowAtAccessibilityXXXL() {
        assertHistoryRowStaysInsideTheWindow(contentSize: "UICTContentSizeCategoryAccessibilityXXXL")
    }

    func testHistoryRowStaysInsideTheWindowAtDefaultSize() {
        assertHistoryRowStaysInsideTheWindow(contentSize: "UICTContentSizeCategoryL")
    }

    private func assertHistoryRowStaysInsideTheWindow(contentSize: String) {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        let app = launchResetTestApplication(contentSize: contentSize)
        defer {
            app.terminate()
            XCUIDevice.shared.orientation = .portrait
        }
        cancelOneFocus(in: app)
        app.buttons["Arrivals"].tap()
        for orientation in [UIDeviceOrientation.portrait, .landscapeLeft] {
            XCUIDevice.shared.orientation = orientation
            let rotated = XCTNSPredicateExpectation(
                predicate: NSPredicate { _, _ in (app.frame.width > app.frame.height) == orientation.isLandscape },
                object: app
            )
            XCTAssertEqual(XCTWaiter().wait(for: [rotated], timeout: 10), .completed)
            let row = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Focus,")).firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 10), app.debugDescription)
            revealAboveTabBar(row, in: app)
            let window = app.windows.firstMatch.frame
            attachScreenshot("r55-au07-history-row-\(contentSize)-\(orientation.isLandscape ? "landscape" : "portrait")")
            XCTAssertTrue(row.isHittable, "\(contentSize): the row \(row.frame) is on screen")
            XCTAssertGreaterThanOrEqual(row.frame.minX, window.minX, "\(contentSize): the row \(row.frame) starts in \(window)")
            XCTAssertLessThanOrEqual(row.frame.maxX, window.maxX, "\(contentSize): the row \(row.frame) ends in \(window)")
        }
    }

    /// Scrolls the row's bottom above the floating tab bar where the list
    /// can; a row taller than the visible area keeps its top in view.
    private func revealAboveTabBar(_ row: XCUIElement, in app: XCUIApplication) {
        _ = revealWholly(row, in: app)
        let tabBar = app.tabBars.firstMatch
        for _ in 0..<3 where tabBar.exists && row.frame.maxY > tabBar.frame.minY {
            let top = row.frame.minY
            app.swipeUp(velocity: .slow)
            if row.frame.minY >= top || !row.isHittable { break }
        }
    }

    /// A cancelled focus is the shortest way to a row with a one-word status.
    private func cancelOneFocus(in app: XCUIApplication) {
        for name in ["Start focus", "Cancel timer"] {
            let button = app.buttons[name]
            XCTAssertTrue(button.waitForExistence(timeout: 10))
            if !button.isHittable { app.swipeUp() }
            XCTAssertTrue(waitUntilHittable(button))
            button.tap()
        }
        XCTAssertTrue(app.buttons["Start focus"].waitForExistence(timeout: 10))
    }

    private func attachScreenshot(_ name: String) {
        let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        screenshot.name = name
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }
}
