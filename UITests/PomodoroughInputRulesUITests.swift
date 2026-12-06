import XCTest

// B8: the composer refuses a draft that is empty or only whitespace, the
// duration stepper stops at the bounds Core accepts (1 to 180 minutes), and
// a new cancelled history row shows the minutes Core recorded, not its plan.
// Only rows stored before Core 0.55.0 (no elapsedMs) word their minutes as
// planned; unit tests pin that branch (InputRulesTests, HistoryElapsedTests).
@MainActor
final class PomodoroughInputRulesUITests: XCTestCase {
    func testInputRulesAcrossComposerPatternAndCancelledHistory() {
        continueAfterFailure = false
        let app = launchResetTestApplication()
        assertCancelledFocusRowSpeaksRecordedMinutes(in: app)
        assertReduceStopsAtMinimumDuration(in: app)
        assertWhitespaceDraftKeepsAddTaskDisabled(in: app)
    }

    private func assertWhitespaceDraftKeepsAddTaskDisabled(in app: XCUIApplication) {
        app.tabBars.buttons["Tasks"].tap()
        let field = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "New task")).firstMatch
        XCTAssertTrue(field.waitQuickly(timeout: 10))
        for _ in 0..<4 where !field.isHittable { app.swipeUp() }
        field.tap()
        field.typeText("   ")
        let add = app.buttons["Add task"]
        XCTAssertTrue(add.waitQuickly(timeout: 10))
        XCTAssertFalse(add.isEnabled, "a draft of spaces is blank and cannot be added")
        field.typeText(" a ")
        XCTAssertTrue(add.isEnabled, "a draft with one letter can be added; nothing else is trimmed")
    }

    private func assertReduceStopsAtMinimumDuration(in app: XCUIApplication) {
        app.tabBars.buttons["Pattern"].tap()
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
    }

    private func assertCancelledFocusRowSpeaksRecordedMinutes(in app: XCUIApplication) {
        app.buttons["Start focus"].tap()
        let cancel = app.buttons["Cancel timer"]
        XCTAssertTrue(waitUntilHittable(cancel))
        cancel.tap()
        XCTAssertTrue(app.buttons["Start focus"].waitQuickly(timeout: 10))
        app.tabBars.buttons["Arrivals"].tap()
        let row = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label BEGINSWITH %@ AND label CONTAINS %@", "Focus, ", ", Cancelled, "))
            .firstMatch
        XCTAssertTrue(row.waitQuickly(timeout: 10), "the cancelled focus run is listed")
        XCTAssertTrue(row.label.contains(" minute"), "a cancelled row speaks its duration, got \(row.label)")
        XCTAssertFalse(row.label.contains("planned"), "a recorded cancelled row is not worded as planned, got \(row.label)")
        XCTAssertFalse(row.label.contains("25 minutes"), "a cancelled row does not speak its plan, got \(row.label)")
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "B8-cancelled-row-recorded"
        shot.lifetime = .keepAlways
        add(shot)
    }
}
