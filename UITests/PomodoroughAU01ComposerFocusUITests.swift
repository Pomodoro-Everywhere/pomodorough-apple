import XCTest

// R53-AU01 / R54-AU03: Today's typed-start composer focus and submit legs in a
// host with a working focus store (real app UI). T5 opening it focuses and keeps
// the full string; T4 submit commits the planned task once and closes the composer;
// T4b navigating away preserves the draft without auto-submitting so returning
// and submitting still creates the full title once.
@MainActor
final class PomodoroughAU01ComposerFocusUITests: XCTestCase {
    func testAU01FocusSubmitAndUnfocusPreserveFullTitle() {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        let app = launchResetTestApplication(contentSize: "UICTContentSizeCategoryL")
        assertFocusAndSubmit(in: app)
        assertUnfocusPreservesDraftForAdd(in: app)
    }

    private func assertFocusAndSubmit(in app: XCUIApplication) {
        let field = app.openTypedStart()
        field.typeText("+ AU01 resign T4")
        let submit = app.buttons["Run typed command"]
        XCTAssertTrue(submit.waitQuickly(timeout: 5))
        XCTAssertTrue(submit.isEnabled)
        au01Wait(field, "value == %@", "+ AU01 resign T4", message: "typed text must reach the field before submit")
        submit.tap()
        let matches = app.buttons.matching(NSPredicate(format: "label == %@", "AU01 resign T4"))
        XCTAssertTrue(matches.firstMatch.waitQuickly(timeout: 10))
        XCTAssertEqual(matches.count, 1, "Submit creates exactly one task")
        assertComposerClosed(in: app)
        XCTAssertFalse(submit.exists)
    }

    private func assertUnfocusPreservesDraftForAdd(in app: XCUIApplication) {
        let field = app.openTypedStart()
        assertEmpty(field)
        field.typeText("+ AU01 unfocus T4b")
        au01Wait(field, "value == %@", "+ AU01 unfocus T4b", message: "typed text must reach the field before leaving Today")
        XCUIDevice.shared.system.open(URL(string: "pomodorough://mountains")!)
        XCTAssertTrue(app.navigationBars["Mountains"].waitQuickly(timeout: 15))
        XCTAssertEqual(app.state, .runningForeground, "system URL must reach the running app")
        au01Wait(app.keyboards.firstMatch, "exists == false", message: "leaving Today must end composer editing")
        XCUIDevice.shared.system.open(URL(string: "pomodorough://today")!)
        XCTAssertTrue(app.buttons["Start focus"].waitQuickly(timeout: 10))
        let kept = au01Field(in: app).value as? String ?? ""
        XCTAssertTrue(kept.contains("+ AU01 unfocus T4b"), "leaving Today dropped draft text, value=\(kept)")
        let matches = app.buttons.matching(NSPredicate(format: "label == %@", "AU01 unfocus T4b"))
        XCTAssertEqual(matches.count, 0, "leaving Today must not submit the task")
        let submit = app.buttons["Run typed command"]
        XCTAssertTrue(waitUntilHittable(submit, in: app, timeout: 5))
        submit.tap()
        XCTAssertTrue(matches.firstMatch.waitQuickly(timeout: 10))
        XCTAssertEqual(matches.count, 1, "Submit creates exactly one task")
    }

    func testAU03AddCollectsHeldInputBeforeStoringTitle() {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        let app = launchResetTestApplication(contentSize: "UICTContentSizeCategoryL")
        let field = app.openTypedStart()
        field.typeText("+ AU03 held probe")
        au01Wait(field, "value == %@", "+ AU03 held probe", message: "typed text must reach the field before submit")
        let submit = app.buttons["Run typed command"]
        XCTAssertTrue(submit.waitQuickly(timeout: 5))
        submit.tap()
        let full = app.buttons.matching(NSPredicate(format: "label == %@", "AU03 held probe"))
        XCTAssertTrue(full.firstMatch.waitQuickly(timeout: 10), "Submit must store the full title")
        XCTAssertEqual(full.count, 1, "Submit creates exactly one task")
        assertComposerClosed(in: app)
        XCTAssertFalse(submit.exists)
    }

    private func au01Wait(_ element: XCUIElement, _ format: String, _ args: Any..., message: String) {
        let predicate = NSPredicate(format: format, argumentArray: args)
        XCTAssertTrue(waitUntil(predicate: predicate, object: element, timeout: 15), message)
    }

    private func assertComposerClosed(in app: XCUIApplication) {
        XCTAssertTrue(app.buttons["today.typed-start-button"].waitQuickly(timeout: 10))
        XCTAssertFalse(app.textFields["typed-start-field"].exists, "a submitted composer must close")
    }

    private func assertEmpty(_ field: XCUIElement) {
        let value = field.value as? String ?? ""
        XCTAssertTrue(value.isEmpty || value.hasPrefix("Type to start"), "a reopened composer must be empty, value=\(value)")
    }

    private func au01Field(in app: XCUIApplication) -> XCUIElement {
        let field = app.textFields["typed-start-field"]
        XCTAssertTrue(field.waitQuickly(timeout: 10))
        XCTAssertTrue(revealWholly(field, in: app))
        return field
    }
}
