import XCTest

// B8: the typed start composer refuses a draft that is empty or only whitespace,
// the duration stepper stops at the bounds Core accepts (1 to 180 minutes), and
// a new cancelled session row on Today shows the minutes Core recorded, not its
// plan. Only rows stored before Core 0.55.0 (no elapsedMs) word their minutes as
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
        let field = app.textFields["typed-start-field"]
        XCTAssertTrue(field.waitQuickly(timeout: 10))
        XCTAssertTrue(revealWholly(field, in: app))
        field.tap()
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

    private func assertCancelledFocusRowSpeaksRecordedMinutes(in app: XCUIApplication) {
        app.buttons["Start focus"].tap()
        let cancel = app.buttons["Cancel timer"]
        XCTAssertTrue(waitUntilHittable(cancel))
        cancel.tap()
        XCTAssertTrue(app.buttons["Start focus"].waitQuickly(timeout: 10))
        let row = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", "Unassigned", "1m"))
            .firstMatch
        XCTAssertTrue(row.waitQuickly(timeout: 10), "the cancelled focus run is listed on Today with recorded minutes")
        XCTAssertFalse(row.label.contains("planned"), "a recorded cancelled row is not worded as planned, got \(row.label)")
        XCTAssertFalse(row.label.contains("25m"), "a cancelled row does not speak its 25m plan, got \(row.label)")
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "B8-cancelled-row-recorded"
        shot.lifetime = .keepAlways
        add(shot)
    }
}
