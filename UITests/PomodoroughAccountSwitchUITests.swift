import XCTest

// Signing in as another account asks before it removes the previous
// account's data. Timer and task changes stay blocked until the person
// answers, so the question must show wherever the sign-in started.
@MainActor
final class PomodoroughAccountSwitchUITests: XCTestCase {
    private static let previousEmail = "previous@example.com"
    private static let nextEmail = "next@example.com"

    override func setUp() async throws { continueAfterFailure = false }

    func testSignInFromSettingsAsksBeforeSwitchingAccount() {
        let app = launchSignedOut()
        app.openTodaySettings()
        assertAccountSwitchCanBeCancelled(in: app)
    }

    func testSignInFromAccountAsksBeforeSwitchingAccount() {
        let app = launchSignedOut()
        app.openTodayAccount()
        assertAccountSwitchCanBeCancelled(in: app)
    }

    // MARK: - Steps

    private func launchSignedOut() -> XCUIApplication {
        launchResetTestApplication(environment: [
            "POMODOROUGH_UI_TEST_SEED": uiTestSeedJSON(accountEmail: Self.previousEmail, tasks: ["Previous task"]),
            "POMODOROUGH_UI_TEST_SIGN_IN_AS": Self.nextEmail,
        ])
    }

    private func assertAccountSwitchCanBeCancelled(in app: XCUIApplication) {
        let signIn = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Sign in")).firstMatch
        for _ in 0..<6 where !isElementHittable(signIn) { app.swipeUp() }
        XCTAssertTrue(waitUntilHittable(signIn), "Missing Google button")
        signIn.tap()

        let cancel = app.buttons["Cancel account switch"]
        let asked = waitUntilHittable(cancel)
        attachScreenshot(named: "account-switch-prompt")
        XCTAssertTrue(asked, "the account switch must ask before anything else is possible")
        XCTAssertTrue(app.buttons["Switch and remove local data"].exists)
        let title = NSPredicate(format: "label CONTAINS %@", Self.nextEmail)
        XCTAssertTrue(app.staticTexts.matching(title).firstMatch.exists, "the question must name the new account")

        cancel.tap()
        XCTAssertTrue(waitUntilAbsent(cancel, timeout: 5))
        attachScreenshot(named: "account-switch-cancelled")
        let done = app.buttons["Done"]
        if done.exists { done.tap() }
        let start = app.buttons["Start focus"]
        XCTAssertTrue(waitUntilHittable(start))
        XCTAssertTrue(start.isEnabled, "the previous workspace must work again")
        let previousTask = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Previous task")).firstMatch
        XCTAssertTrue(previousTask.exists, "the previous tasks must stay")
    }

    private func attachScreenshot(named name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
