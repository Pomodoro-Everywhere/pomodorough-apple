import XCTest
import UIKit

// IOS27-19: the phone landscape Timer hides the tab bar and the toolbar.
// A labelled control brings them back without rotating the phone.
@MainActor
final class PomodoroughLandscapeChromeUITests: XCTestCase {
    /// System minimum touch target, in points.
    private static let minimumTouchTarget: CGFloat = 44

    func testShowTabsRestoresTabBarAndToolbarInPhoneLandscape() throws {
        try XCTSkipIf(UIDevice.current.userInterfaceIdiom == .pad, "regular landscape keeps its chrome")
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        let app = launchResetTestApplication(contentSize: "UICTContentSizeCategoryL")
        defer {
            XCUIDevice.shared.orientation = .portrait
            app.terminate()
        }
        XCUIDevice.shared.orientation = .landscapeLeft
        let show = app.buttons["timer.show-tabs"]
        XCTAssertTrue(waitUntilHittable(show), "the landscape Timer offers a way back to the tabs")
        XCTAssertFalse(app.tabBars.buttons["Tasks"].isHittable, "the landscape card still hides the tab bar")
        XCTAssertEqual(show.label, "Show tabs")
        XCTAssertGreaterThanOrEqual(show.frame.width, Self.minimumTouchTarget)
        XCTAssertGreaterThanOrEqual(show.frame.height, Self.minimumTouchTarget)

        show.tap()
        XCTAssertTrue(waitUntilHittable(app.tabBars.buttons["Tasks"]), "Show tabs restores the tab bar")
        XCTAssertTrue(waitUntilHittable(app.buttons["Account"]), "Show tabs restores the toolbar")
        XCTAssertFalse(show.exists, "the control goes away once the tabs are shown")
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "IOS27-19-landscape-tabs-shown"
        shot.lifetime = .keepAlways
        add(shot)

        app.tabBars.buttons["Tasks"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["New task"].waitForExistence(timeout: 10))
    }

    // R55-AU01: on the smallest phones the landscape control column was
    // taller than the card. Finish and Cancel overlapped, the tap in the
    // overlap band cancelled the timer, and the tab bar covered the rows.
    func testLandscapeTimerControlsStayApartAndInsideWindow() throws {
        try assertLandscapeTimerControlsFit(contentSize: "UICTContentSizeCategoryL")
    }

    func testLandscapeTimerControlsStayApartAndInsideWindowAtXXXL() throws {
        try assertLandscapeTimerControlsFit(contentSize: "UICTContentSizeCategoryXXXL")
    }

    private func assertLandscapeTimerControlsFit(contentSize: String) throws {
        try XCTSkipIf(UIDevice.current.userInterfaceIdiom == .pad, "regular landscape stacks the card")
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        let app = launchResetTestApplication(
            contentSize: contentSize,
            environment: ["POMODOROUGH_UI_TEST_LAYOUT": "1"]
        )
        defer {
            XCUIDevice.shared.orientation = .portrait
            app.terminate()
        }
        app.buttons["Start focus"].tap()
        XCTAssertTrue(app.buttons["Pause"].waitForExistence(timeout: 10))
        XCUIDevice.shared.orientation = .landscapeLeft
        let show = app.buttons["timer.show-tabs"]
        XCTAssertTrue(waitUntilHittable(show), "phone landscape shows the side-column card")
        assertControlsApart(["Pause", "Finish timer", "Cancel timer"], state: "running", in: app)
        app.buttons["Pause"].tap()
        XCTAssertTrue(app.buttons["Resume"].waitForExistence(timeout: 10))
        assertControlsApart(["Resume", "Finish timer", "Cancel timer"], state: "paused", in: app)
        show.tap()
        XCTAssertTrue(waitUntilHittable(app.tabBars.buttons["Tasks"]), "Show tabs restores the tab bar")
        assertControlsApart(["Resume", "Finish timer", "Cancel timer"], state: "paused-tabs", in: app)
        app.buttons["Resume"].tap()
        XCTAssertTrue(app.buttons["Pause"].waitForExistence(timeout: 10))
        assertControlsApart(["Pause", "Finish timer", "Cancel timer"], state: "running-tabs", in: app)
        // The lowest band of Finish is where Cancel used to take the tap.
        app.buttons["Finish timer"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.9)).tap()
        XCTAssertTrue(app.buttons["Start short break"].waitForExistence(timeout: 10),
                      "a tap on the lower part of Finish must finish the focus, not cancel it")
        assertControlsApart(["Start short break", "Skip to Focus"], state: "idle-tabs", in: app)
    }

    /// Each control exists once, meets the touch target, lies inside the
    /// window and above a shown tab bar, and overlaps neither another
    /// control nor the task picker. The picker obeys the same bounds.
    private func assertControlsApart(_ labels: [String], state: String, in app: XCUIApplication) {
        let window = app.frame
        let tabsShown = app.tabBars.buttons["Tasks"].isHittable
        let floor = tabsShown ? app.tabBars.firstMatch.frame.minY : window.maxY
        let pickers = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Focus task"))
        let controls = labels.map { label in
            (label, app.buttons.matching(NSPredicate(format: "label == %@", label)).firstMatch.frame)
        }
        let placed = [("Focus task picker", pickers.firstMatch.frame)] + controls
        let geometry = app.staticTexts["AP01-layout"].value as? String ?? ""
        print("AU01_OBSERVED \(state) geometry=\(geometry) window=\(window) floor=\(floor) frames=\(placed)")
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "R55-AU01-\(state)"
        shot.lifetime = .keepAlways
        add(shot)
        XCTAssertEqual(pickers.count, 1, "one task picker while \(state)")
        for (label, frame) in controls {
            let matches = app.buttons.matching(NSPredicate(format: "label == %@", label))
            XCTAssertEqual(matches.count, 1, "one \(label) control while \(state)")
            XCTAssertGreaterThanOrEqual(frame.width, Self.minimumTouchTarget, "\(label) width while \(state): \(frame)")
            XCTAssertGreaterThanOrEqual(frame.height, Self.minimumTouchTarget, "\(label) height while \(state): \(frame)")
        }
        for (label, frame) in placed {
            XCTAssertTrue(window.contains(frame), "\(label) leaves the window while \(state): \(frame) in \(window)")
            XCTAssertLessThanOrEqual(frame.maxY, floor, "\(label) reaches under the tab bar while \(state): \(frame)")
        }
        assertNoOverlap(placed, state: state)
        assertFinishPrecedesCancel(controls, state: state)
    }

    private func assertNoOverlap(_ placed: [(String, CGRect)], state: String) {
        for (index, (label, frame)) in placed.enumerated() {
            for (otherLabel, other) in placed.dropFirst(index + 1) {
                XCTAssertFalse(frame.intersects(other),
                               "\(label) overlaps \(otherLabel) while \(state): \(frame) and \(other)")
            }
        }
    }

    /// Finish stays left of Cancel in a shared row and above it in stacked
    /// rows. The test runs left to right, in English. Swapping the pair
    /// would put Cancel where the person expects Finish.
    private func assertFinishPrecedesCancel(_ controls: [(String, CGRect)], state: String) {
        guard let finish = controls.first(where: { $0.0 == "Finish timer" })?.1,
              let cancel = controls.first(where: { $0.0 == "Cancel timer" })?.1 else { return }
        XCTAssertTrue(finish.maxX <= cancel.minX || finish.maxY <= cancel.minY,
                      "Finish must come before Cancel while \(state): \(finish) and \(cancel)")
    }
}
