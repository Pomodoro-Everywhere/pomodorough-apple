import XCTest
import UIKit

// IOS27-19: the phone landscape Timer hides the tab bar and the toolbar.
// A labelled control brings them back without rotating the phone.
@MainActor
final class PomodoroughLandscapeChromeUITests: XCTestCase {
    /// System minimum touch target, in points.
    private static let minimumTouchTarget: CGFloat = 44

    // R55-AU01 & IOS27-19: on the smallest phones the landscape control column
    // was taller than the card, and Show tabs restores the tab bar and toolbar
    // without rotating back to portrait.
    func testLandscapeTimerControlsStayApartAndShowTabsRestoresChrome() throws {
        try assertLandscapeTimerControlsFit(contentSize: "UICTContentSizeCategoryL", checkTasksRoute: true)
    }

    func testLandscapeTimerControlsStayApartAndInsideWindowAtXXXL() throws {
        try assertLandscapeTimerControlsFit(contentSize: "UICTContentSizeCategoryXXXL", checkTasksRoute: false)
    }

    func testTappingRunningLandscapeCountdownRevealsTabsWithoutPausing() throws {
        try XCTSkipIf(UIDevice.current.userInterfaceIdiom == .pad, "regular landscape stacks the card")
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        let app = launchResetTestApplication(contentSize: "UICTContentSizeCategoryL",
                                             environment: ["POMODOROUGH_UI_TEST_LAYOUT": "1"])
        defer {
            invalidateSharedResetApp(app)
            XCUIDevice.shared.orientation = .portrait
        }
        app.buttons["Start focus"].tap()
        XCTAssertTrue(app.buttons["Pause"].waitQuickly(timeout: 10))
        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(waitUntil(timeout: 10) {
            app.frame.width > app.frame.height && app.buttons["timer.show-tabs"].isHittable
        })
        let countdown = app.descendants(matching: .any)["Focus timer"].firstMatch
        assertSettled(countdown)
        countdown.tap()
        XCTAssertTrue(app.tabBars.buttons["Tasks"].waitQuickly(timeout: 10))
        XCTAssertTrue(app.buttons["Pause"].isHittable)
    }

    private func assertLandscapeTimerControlsFit(contentSize: String, checkTasksRoute: Bool) throws {
        try XCTSkipIf(UIDevice.current.userInterfaceIdiom == .pad, "regular landscape stacks the card")
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        let app = launchResetTestApplication(
            contentSize: contentSize,
            environment: ["POMODOROUGH_UI_TEST_LAYOUT": "1"]
        )
        defer {
            invalidateSharedResetApp(app)
            XCUIDevice.shared.orientation = .portrait
        }
        app.buttons["Start focus"].tap()
        XCTAssertTrue(app.buttons["Pause"].waitQuickly(timeout: 10))
        XCUIDevice.shared.orientation = .landscapeLeft
        let show = app.buttons["timer.show-tabs"]
        let ready = waitForSnapshot(timeout: 10, in: app) { snap -> (CGRect, String, Bool)? in
            guard snap.frame.width > snap.frame.height,
                  let showSnap = snap.button(matching: "timer.show-tabs"),
                  let pauseSnap = snap.button(matching: "Pause"),
                  pauseSnap.frame.height >= Self.minimumTouchTarget,
                  snap.frame.contains(pauseSnap.frame) else { return nil }
            let tasksTab = snap.first(type: .tabBar).flatMap {
                UITestSnapshot(root: $0).button(matching: "Tasks")
            }
            return (showSnap.frame, showSnap.label, tasksTab != nil && !tasksTab!.frame.isEmpty)
        }
        guard let (showFrame, showLabel, tasksVisible) = ready else {
            return XCTFail("landscape Pause and Show tabs must settle inside rotated window")
        }
        XCTAssertFalse(tasksVisible && isElementHittable(app.tabBars.buttons["Tasks"]), "the landscape card hides the tab bar")
        XCTAssertEqual(showLabel, "Show tabs")
        XCTAssertGreaterThanOrEqual(showFrame.width, Self.minimumTouchTarget)
        XCTAssertGreaterThanOrEqual(showFrame.height, Self.minimumTouchTarget)
        assertSettled(app.buttons["Finish timer"])
        assertControlsApart(["Pause", "Finish timer", "Cancel timer", "Show tabs"], state: "running", in: app)
        tapControl("Pause", expecting: "Resume", in: app)
        assertControlsApart(["Resume", "Finish timer", "Cancel timer", "Show tabs"], state: "paused", in: app)
        show.tap()
        XCTAssertNotNil(waitForSnapshot(timeout: 10, in: app) { snap in
            snap.button(matching: "Account") != nil
                && snap.button(matching: "timer.show-tabs") == nil
                && snap.button(matching: "timer.hide-tabs") != nil
                && snap.first(type: .tabBar).flatMap({ UITestSnapshot(root: $0).button(matching: "Tasks") }) != nil
                ? true : nil
        }, "Show tabs restores the tab bar, toolbar, and Hide tabs button while hiding itself")
        assertControlsApart(["Resume", "Finish timer", "Cancel timer"], state: "paused-tabs", in: app)
        app.buttons["timer.hide-tabs"].tap()
        XCTAssertNotNil(waitForSnapshot(timeout: 10, in: app) { snap in
            snap.button(matching: "timer.show-tabs") != nil
                && snap.button(matching: "timer.hide-tabs") == nil
                ? true : nil
        }, "Hide tabs hides the tab bar and toolbar and restores Show tabs")
        show.tap()
        XCTAssertNotNil(waitForSnapshot(timeout: 10, in: app) { snap in
            snap.button(matching: "timer.hide-tabs") != nil
                && snap.first(type: .tabBar).flatMap({ UITestSnapshot(root: $0).button(matching: "Tasks") }) != nil
                ? true : nil
        })
        tapControl("Resume", expecting: "Pause", in: app)
        assertControlsApart(["Pause", "Finish timer", "Cancel timer"], state: "running-tabs", in: app)
        // The lowest band of Finish is where Cancel used to take the tap.
        app.buttons["Finish timer"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.9)).tap()
        XCTAssertTrue(app.buttons["Start short break"].waitQuickly(timeout: 10),
                      "a tap on the lower part of Finish must finish the focus, not cancel it")
        assertControlsApart(["Start short break", "Skip to Focus"], state: "idle-tabs", in: app)
        if checkTasksRoute {
            app.tabBars.buttons["Tasks"].tap()
            XCTAssertTrue(app.descendants(matching: .any)["New task"].waitQuickly(timeout: 10))
        }
    }

    // iOS 18 exposes the landscape hierarchy while the window is still rotating.
    private func assertSettled(_ element: XCUIElement) {
        var previous = CGRect.zero
        XCTAssertTrue(waitUntil {
            let frame = element.frame
            defer { previous = frame }
            return !frame.isEmpty && frame == previous && element.isHittable
        }, "The rotated control must settle and accept taps")
    }

    private func tapControl(_ label: String, expecting successor: String, in app: XCUIApplication) {
        for _ in 0..<2 {
            let button = app.buttons[label]
            XCTAssertTrue(waitUntilHittable(button, in: app, timeout: 5))
            button.tap()
            if app.buttons[successor].waitQuickly(timeout: 5) { return }
        }
        XCTFail("\(label) must become \(successor)")
    }

    /// Each control exists once, meets the touch target, lies inside the
    /// window and above a shown tab bar, and overlaps neither another
    /// control nor the task picker. The picker obeys the same bounds.
    private func assertControlsApart(_ labels: [String], state: String, in app: XCUIApplication) {
        guard let snap = UITestSnapshot.capture(app) else { return XCTFail("Missing snapshot while \(state)") }
        let window = snap.frame
        let tabBar = snap.first(type: .tabBar)
        let tabsShown = tabBar.map { bar in
            !bar.frame.isEmpty && window.intersects(bar.frame)
                && UITestSnapshot(root: bar).button(matching: "Tasks") != nil
        } ?? false
        let floor = tabsShown ? (tabBar?.frame.minY ?? window.maxY) : window.maxY
        let pickers = snap.all(type: .button) { $0.label.hasPrefix("Focus task") }
        let controlMatches = labels.map { label in
            (label, snap.all(type: .button) { $0.label == label })
        }
        let controls = controlMatches.map { ($0.0, $0.1.first?.frame ?? .zero) }
        let hints = snap.all(type: .staticText) { $0.label.hasPrefix("Ends at ") }
        XCTAssertEqual(hints.count, labels.contains("Pause") ? 1 : 0, "end time while \(state)")
        let completionHints = snap.all(type: .staticText) { $0.label.hasPrefix("Finish counts elapsed focus time.") }
        XCTAssertEqual(completionHints.count, labels.contains("Finish timer") ? 1 : 0, "completion hint while \(state)")
        var placed = [("Focus task picker", pickers.first?.frame ?? .zero)] + controls
        placed.append(contentsOf: hints.map { ("End time", $0.frame) })
        placed.append(contentsOf: completionHints.map { ("Completion hint", $0.frame) })
        let geometry = snap.staticText(matching: "AP01-layout")?.value as? String ?? ""
        print("AU01_OBSERVED \(state) geometry=\(geometry) window=\(window) floor=\(floor) frames=\(placed)")
        if isUITestEvidenceRequested() {
            let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            shot.name = "R55-AU01-\(state)"
            shot.lifetime = .keepAlways
            add(shot)
        }
        XCTAssertEqual(pickers.count, 1, "one task picker while \(state)")
        for (label, matches) in controlMatches {
            let frame = matches.first?.frame ?? .zero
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
        assertShowTabsBelowControls(controls, state: state)
    }

    private func assertShowTabsBelowControls(_ controls: [(String, CGRect)], state: String) {
        guard let showTabs = controls.first(where: { $0.0 == "Show tabs" })?.1,
              let finish = controls.first(where: { $0.0 == "Finish timer" })?.1,
              let cancel = controls.first(where: { $0.0 == "Cancel timer" })?.1 else { return }
        XCTAssertGreaterThanOrEqual(showTabs.minY, finish.maxY, "Show tabs must sit below Finish while \(state)")
        XCTAssertGreaterThanOrEqual(showTabs.minY, cancel.maxY, "Show tabs must sit below Cancel while \(state)")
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
