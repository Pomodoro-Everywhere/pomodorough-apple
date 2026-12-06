import XCTest

@MainActor
final class PomodoroughTimerAlertsRecoveryUITests: XCTestCase {
    func testSkippingOnboardingStillExposesTimerAlertsRecoveryInAccount() {
        continueAfterFailure = false
        let app = silentTestApplication()
        // No permission-introduction-completed flag: the intro must appear.
        app.launchArguments = [
            "-AppleLanguages", "(en)",
            "-AppleLocale", "en_US",
        ]
        app.launchEnvironment["POMODOROUGH_UI_TEST_RESET"] = "1"
        defer { app.terminate() }
        app.launch()

        // Regression scenario: user chose "Not now" on first launch. Before
        // the fix there was no in-app route back to the authorization prompt.
        XCTAssertTrue(app.buttons["Not now"].waitForExistence(timeout: 10))
        app.buttons["Not now"].tap()

        XCTAssertTrue(app.buttons["Start focus"].waitForExistence(timeout: 10))
        app.buttons["Account"].tap()
        XCTAssertTrue(app.navigationBars["Account"].waitForExistence(timeout: 5))

        // Fresh sim install: notification authorization is undetermined, so
        // the status row and the Enable action must be present.
        let status = app.descendants(matching: .any)["account.timer-alerts-status"].firstMatch
        XCTAssertTrue(status.waitForExistence(timeout: 5))
        let enable = app.descendants(matching: .any)["account.timer-alerts-enable"].firstMatch
        XCTAssertTrue(enable.waitForExistence(timeout: 5))

        // Do not tap Enable: it raises a system permission prompt that
        // XCUITest cannot reliably dismiss. Presence is the regression guard.
        app.buttons["Done"].tap()
        XCTAssertTrue(app.buttons["Start focus"].waitForExistence(timeout: 5))
    }

    // R55-AU03: the whole yellow bar of "Allow timer alerts" answers a tap,
    // not only its text in the middle.
    func testAllowTimerAlertsAnswersATapNearTheLeadingEdgeOfItsBar() {
        assertAllowTimerAlertsAnswersTap(at: .leadingMiddle)
    }

    func testAllowTimerAlertsAnswersATapNearTheTrailingEdgeOfItsBar() {
        assertAllowTimerAlertsAnswersTap(at: .trailingMiddle)
    }

    func testAllowTimerAlertsAnswersATapNearTheTopEdgeOfItsBar() {
        assertAllowTimerAlertsAnswersTap(at: .topTrailing)
    }

    func testAllowTimerAlertsAnswersATapNearTheBottomEdgeOfItsBar() {
        assertAllowTimerAlertsAnswersTap(at: .bottomLeading)
    }

    private func assertAllowTimerAlertsAnswersTap(at point: BarTapPoint) {
        // Both the tap and the frame are reported, so the red run shows each.
        continueAfterFailure = true
        let app = silentTestApplication()
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launchEnvironment["POMODOROUGH_UI_TEST_RESET"] = "1"
        defer { app.terminate() }
        app.launch()

        let allow = app.buttons["Allow timer alerts"]
        // A short screen puts the button below the fold; read and tap it
        // only once all of it is on screen.
        guard allow.waitForExistence(timeout: 10), revealWholly(allow, in: app) else {
            return XCTFail("Allow timer alerts is not on screen: \(allow.frame)")
        }
        // The yellow bar is measured where it is drawn, independently of
        // the button's own frame.
        guard let bar = try? RenderedPixels.bar(
            throughY: allow.frame.midY, of: app.screenshot(), app: app, matching: isTicketGold
        ) else {
            return XCTFail("no yellow bar drawn through \(allow.frame)")
        }
        let target = point.point(in: bar)
        let button = allow.frame
        tap(allow, atAppPoint: target)

        // The action either waits on the system prompt (the button turns
        // disabled while it requests) or, when the choice was already made,
        // finishes the introduction. The prompt is never answered here.
        XCTAssertTrue(introductionAnswered(app, allow: allow), "tap at \(target) on bar \(bar) did nothing")
        XCTAssertGreaterThanOrEqual(button.height, 44, "touch target \(button)")
        XCTAssertTrue(
            button.insetBy(dx: -1, dy: -1).contains(bar.insetBy(dx: 1, dy: 1)),
            "button \(button) covers bar \(bar)"
        )
    }

    // R55-AU09: "Not now" answers across its whole 44 pt slot, not only on
    // its text in the middle.
    func testNotNowAnswersATapBelowItsText() {
        assertNotNowAnswersTap(below: true, contentSize: "UICTContentSizeCategoryL")
    }

    func testNotNowAnswersATapAboveItsText() {
        assertNotNowAnswersTap(below: false, contentSize: "UICTContentSizeCategoryL")
    }

    func testNotNowAnswersATapBelowItsTextAtAccessibilityXXXL() {
        assertNotNowAnswersTap(below: true, contentSize: "UICTContentSizeCategoryAccessibilityXXXL")
    }

    private func assertNotNowAnswersTap(below: Bool, contentSize: String) {
        continueAfterFailure = true
        let app = silentTestApplication()
        app.launchArguments = [
            "-AppleLanguages", "(en)", "-AppleLocale", "en_US",
            "-UIPreferredContentSizeCategoryName", contentSize,
        ]
        app.launchEnvironment["POMODOROUGH_UI_TEST_RESET"] = "1"
        defer { app.terminate() }
        app.launch()

        let skip = app.buttons["Not now"]
        guard skip.waitForExistence(timeout: 10), revealWholly(skip, in: app) else {
            return XCTFail("Not now is not on screen: \(skip.frame)")
        }
        let button = skip.frame
        XCTAssertGreaterThanOrEqual(button.height, 44, "touch target \(button)")
        XCTAssertGreaterThanOrEqual(button.width, 44, "touch target \(button)")
        // The text sits centred in the slot the 44 pt minimum reserves, on
        // the baseline too, so the slot is measured from the element's
        // centre. The tap lands 2 pt inside the slot's edge: clear of text
        // shorter than the slot, and of the neighbours 12 pt beyond it.
        let offset = max(button.height, 44) / 2 - 2
        let target = CGPoint(x: button.midX, y: button.midY + (below ? offset : -offset))
        tap(skip, atAppPoint: target)

        XCTAssertTrue(
            app.buttons["Start focus"].waitForExistence(timeout: 5),
            "tap at \(target) on Not now \(button) did nothing"
        )
    }

    private func introductionAnswered(_ app: XCUIApplication, allow: XCUIElement) -> Bool {
        for _ in 0..<10 {
            if app.buttons["Start focus"].waitForExistence(timeout: 0.5) { return true }
            if allow.exists && !allow.isEnabled { return true }
        }
        return false
    }
}
