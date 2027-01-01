import XCTest

// B8: the typed start composer refuses a draft that is empty or only whitespace,
// the duration stepper stops at the bounds Core accepts (1 to 180 minutes),
// Today does not list a cancelled focus, and a focus finished early shows the
// minutes Core recorded, not its plan. Only rows stored before Core 0.55.0 (no
// elapsedMs) word their minutes as planned; unit tests pin that branch
// (InputRulesTests, HistoryElapsedTests).
@MainActor
final class PomodoroughInputRulesUITests: XCTestCase {
    func testInputRulesAcrossComposerPatternAndTodayHistory() {
        continueAfterFailure = false
        let app = launchResetTestApplication()
        assertCancelledFocusIsNotListed(in: app)
        assertFinishedFocusRowSpeaksRecordedMinutes(in: app)
        assertReduceStopsAtMinimumDuration(in: app)
        assertWhitespaceDraftKeepsAddTaskDisabled(in: app)
    }

    private func assertWhitespaceDraftKeepsAddTaskDisabled(in app: XCUIApplication) {
        let field = app.openTypedStart()
        field.typeText("   ")
        let submit = app.buttons["Run typed command"]
        XCTAssertTrue(submit.waitQuickly(timeout: 10))
        XCTAssertFalse(submit.isEnabled, "a draft of spaces is blank and cannot be run")
        field.typeText(" a ")
        XCTAssertTrue(submit.isEnabled, "a draft with one letter can be run")
    }

    private func assertReduceStopsAtMinimumDuration(in app: XCUIApplication) {
        app.openTodaySettings()
        let reduce = app.buttons["Reduce Short break duration"]
        let minutes = app.staticTexts["Short break duration"]
        XCTAssertTrue(reduce.waitQuickly(timeout: 10))
        for _ in 0..<4 where !reduce.isHittable { app.swipeUp() }
        for _ in 0..<10 where reduce.isEnabled {
            reduce.tap()
        }
        XCTAssertEqual(minutes.value as? String, "1 minute")
        XCTAssertFalse(reduce.isEnabled, "minus is disabled at the 1 minute minimum")
        XCTAssertTrue(app.buttons["Increase Short break duration"].isEnabled)
        app.buttons["Done"].tap()
        XCTAssertTrue(app.buttons["Start focus"].waitQuickly(timeout: 10))
    }

    private func assertCancelledFocusIsNotListed(in app: XCUIApplication) {
        app.buttons["Start focus"].tap()
        let cancel = app.buttons["Cancel timer"]
        XCTAssertTrue(waitUntilHittable(cancel))
        cancel.tap()
        XCTAssertTrue(app.buttons["Start focus"].waitQuickly(timeout: 10))
        XCTAssertFalse(unassignedFocusRows(in: app).firstMatch.exists, "Today lists only completed sessions")
    }

    private func assertFinishedFocusRowSpeaksRecordedMinutes(in app: XCUIApplication) {
        app.buttons["Start focus"].tap()
        let finish = app.buttons["Finish timer"]
        XCTAssertTrue(waitUntilHittable(finish))
        finish.tap()
        let skip = app.buttons["Skip to Focus"]
        XCTAssertTrue(waitUntilHittable(skip))
        let rows = unassignedFocusRows(in: app)
        let row = rows.firstMatch
        XCTAssertTrue(row.waitQuickly(timeout: 10), "the finished focus is listed on Today")
        XCTAssertEqual(rows.count, 1, "the focus cancelled before it is still not listed")
        XCTAssertTrue(row.label.contains("1m"), "the row speaks its recorded minutes, got \(row.label)")
        XCTAssertFalse(row.label.contains("planned"), "a recorded row is not worded as planned, got \(row.label)")
        XCTAssertFalse(row.label.contains("25m"), "the row does not speak its 25m plan, got \(row.label)")
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "B8-finished-row-recorded"
        shot.lifetime = .keepAlways
        add(shot)
        skip.tap()
        XCTAssertTrue(app.buttons["Start focus"].waitQuickly(timeout: 10))
    }

    /// A finished row speaks its time, task and minutes as one element.
    private func unassignedFocusRows(in app: XCUIApplication) -> XCUIElementQuery {
        app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@ AND label MATCHES %@", "Unassigned", ".*[0-9]+m.*"))
    }
}
