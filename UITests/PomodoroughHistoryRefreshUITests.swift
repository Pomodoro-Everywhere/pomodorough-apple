import XCTest

@MainActor
final class PomodoroughHistoryRefreshUITests: XCTestCase {
    func testEmptyHistoryExposesRefreshableScrollAndSurvivesPull() {
        continueAfterFailure = false
        let app = launchResetTestApplication()

        // Pull-to-refresh on Today's scroll view must not crash and leaves the
        // empty workspace intact (on-device sync finds nothing new).
        let todayScroll = app.scrollViews.firstMatch
        XCTAssertTrue(todayScroll.waitQuickly(timeout: 5))
        todayScroll.swipeDown()
        XCTAssertTrue(app.buttons["Start focus"].waitQuickly(timeout: 5))
        XCTAssertFalse(app.otherElements["today.finished-section"].exists)

        // Mountains shows the empty span state and returns cleanly to Today.
        let strip = app.buttons["today.mountains-strip"]
        XCTAssertTrue(waitUntilHittable(strip, in: app, timeout: 5))
        strip.tap()
        XCTAssertTrue(app.navigationBars["Mountains"].waitQuickly(timeout: 5))
        let emptyLabel = app.staticTexts["Flat land — no completed focus in this span."]
        XCTAssertTrue(emptyLabel.waitQuickly(timeout: 5))

        app.navigationBars["Mountains"].buttons.firstMatch.tap()
        XCTAssertTrue(app.buttons["Start focus"].waitQuickly(timeout: 5))
    }
}
