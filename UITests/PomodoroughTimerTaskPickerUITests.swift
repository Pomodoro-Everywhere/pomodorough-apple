import XCTest

// IOS27-05: the focus-task picker opens from anywhere on its row. It used to
// answer only on the title line, a band 15 to 17 points high.
@MainActor
final class PomodoroughTimerTaskPickerUITests: XCTestCase {
    /// System minimum touch target, in points.
    private static let minimumTouchTarget: CGFloat = 44

    func testPickerOpensFromTheCaptionCorner() {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        let app = launchResetTestApplication(contentSize: "UICTContentSizeCategoryL")
        defer { app.terminate() }
        let picker = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Focus task")).firstMatch
        XCTAssertTrue(waitUntilHittable(picker))
        XCTAssertGreaterThanOrEqual(picker.frame.height, Self.minimumTouchTarget, "picker frame \(picker.frame)")
        // Near the leading top corner: the FOCUS TASK caption, not the title.
        picker.coordinate(withNormalizedOffset: CGVector(dx: 0.08, dy: 0.2)).tap()
        let noTask = app.buttons["No task"]
        XCTAssertTrue(noTask.waitForExistence(timeout: 5), "a tap on the caption opens the task menu")
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "IOS27-05-menu-from-caption"
        shot.lifetime = .keepAlways
        add(shot)
        noTask.tap()
    }

    // R55-AU10: in phone landscape the picker row was 40 pt tall at the
    // default text size, under the system minimum touch target.
    func testLandscapePickerMeetsTheTouchTargetAtTheDefaultTextSize() {
        assertLandscapePickerMeetsTheTouchTarget(contentSize: "UICTContentSizeCategoryL")
    }

    func testLandscapePickerMeetsTheTouchTargetAtTheLargestTextSize() {
        assertLandscapePickerMeetsTheTouchTarget(contentSize: "UICTContentSizeCategoryAccessibilityXXXL")
    }

    // R55-AU10: only the landscape row drops to the touch-target minimum.
    // The portrait row keeps its taller 48 pt floor.
    func testPortraitPickerKeepsItsTallerRow() {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        let app = launchResetTestApplication(contentSize: "UICTContentSizeCategoryL")
        defer { app.terminate() }
        let window = app.windows.firstMatch
        let picker = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Focus task")).firstMatch
        XCTAssertTrue(waitUntilHittable(picker), "picker \(picker.frame) takes taps")
        XCTAssertLessThan(window.frame.width, window.frame.height, "the window is in portrait")
        XCTAssertGreaterThanOrEqual(
            picker.frame.height, Self.portraitRowMinimumHeight - Self.frameRoundingError,
            "picker frame \(picker.frame)"
        )
    }

    private func assertLandscapePickerMeetsTheTouchTarget(contentSize: String) {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        let app = launchResetTestApplication(contentSize: contentSize)
        defer {
            app.terminate()
            XCUIDevice.shared.orientation = .portrait
        }
        XCUIDevice.shared.orientation = .landscapeLeft
        let window = app.windows.firstMatch
        let deadline = Date().addingTimeInterval(10)
        while window.frame.width <= window.frame.height, Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        XCTAssertGreaterThan(window.frame.width, window.frame.height, "the window turns to landscape")
        let picker = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Focus task")).firstMatch
        XCTAssertTrue(picker.waitForExistence(timeout: 10))
        // At accessibility sizes the landscape card scrolls; the picker can
        // start below the fold.
        var swipes = 0
        while !picker.isHittable, swipes < 6 {
            app.scrollViews.firstMatch.swipeUp()
            swipes += 1
        }
        XCTAssertTrue(waitUntilHittable(picker), "picker \(picker.frame) takes taps")
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "R55-AU10-landscape-picker-\(contentSize)"
        shot.lifetime = .keepAlways
        add(shot)
        if swipes == 0 {
            XCTAssertTrue(window.frame.contains(picker.frame), "picker \(picker.frame) inside \(window.frame)")
        }
        // Frames on 3x screens carry floating-point error (43.99999999999997
        // on the iPhone 12 mini); a 43 pt row still fails.
        XCTAssertGreaterThanOrEqual(
            picker.frame.height, Self.minimumTouchTarget - Self.frameRoundingError,
            "picker frame \(picker.frame)"
        )
    }

    private static let frameRoundingError: CGFloat = 0.001

    /// `TimerTaskPicker`'s portrait minimum row height, in points.
    private static let portraitRowMinimumHeight: CGFloat = 48
}
