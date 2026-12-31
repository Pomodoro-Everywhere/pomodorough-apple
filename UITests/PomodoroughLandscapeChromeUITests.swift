import XCTest
import UIKit

// R55-AU01: in landscape on phones, Today keeps its timer controls clear of
// each other and inside the window at standard and XXXL sizes, preserves
// Finish-before-Cancel ordering, and tapping the running countdown does not
// pause the timer.
@MainActor
final class PomodoroughLandscapeChromeUITests: XCTestCase {
    /// System minimum touch target, in points.
    private static let minimumTouchTarget: CGFloat = 44

    func testLandscapeTimerControlsStayApartAndShowTabsRestoresChrome() throws {
        try assertLandscapeTimerControlsFit(contentSize: "UICTContentSizeCategoryL", checkComposer: true)
    }

    func testLandscapeTimerControlsStayApartAndInsideWindowAtXXXL() throws {
        try assertLandscapeTimerControlsFit(contentSize: "UICTContentSizeCategoryXXXL", checkComposer: false)
    }

    func testTappingRunningLandscapeCountdownRevealsTabsWithoutPausing() throws {
        try XCTSkipIf(UIDevice.current.userInterfaceIdiom == .pad, "regular landscape stacks the card")
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        let app = launchResetTestApplication(contentSize: "UICTContentSizeCategoryL")
        defer {
            invalidateSharedResetApp(app)
            XCUIDevice.shared.orientation = .portrait
        }
        app.buttons["Start focus"].tap()
        XCTAssertTrue(app.buttons["Pause"].waitQuickly(timeout: 10))
        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(waitUntil(timeout: 10) {
            app.frame.width > app.frame.height && app.buttons["today.settings-button"].isHittable
        })
        let countdown = app.descendants(matching: .any)["Focus timer"].firstMatch
        XCTAssertTrue(countdown.waitQuickly(timeout: 10))
        assertSettled(countdown)
        countdown.tap()
        XCTAssertTrue(app.buttons["today.settings-button"].isHittable)
        XCTAssertTrue(app.tabBars.buttons["Mountains"].isHittable)
        XCTAssertTrue(revealWholly(app.buttons["Pause"], in: app))
    }

    private func assertLandscapeTimerControlsFit(contentSize: String, checkComposer: Bool) throws {
        try XCTSkipIf(UIDevice.current.userInterfaceIdiom == .pad, "regular landscape stacks the card")
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        let app = launchResetTestApplication(contentSize: contentSize)
        defer {
            invalidateSharedResetApp(app)
            XCUIDevice.shared.orientation = .portrait
        }
        app.buttons["Start focus"].tap()
        XCTAssertTrue(app.buttons["Pause"].waitQuickly(timeout: 10))
        XCUIDevice.shared.orientation = .landscapeLeft
        let ready = waitForSnapshot(timeout: 10, in: app) { snap -> Bool? in
            guard snap.frame.width > snap.frame.height,
                  let settings = snap.button(matching: "today.settings-button"),
                  settings.frame.height >= Self.minimumTouchTarget,
                  let pause = snap.button(matching: "Pause"),
                  pause.frame.height >= Self.minimumTouchTarget else { return nil }
            return true
        }
        XCTAssertEqual(ready, true, "landscape Today controls must settle inside rotated window")
        // The controls report their landscape frames while the screen still
        // turns, and asking whether one is hittable then fails the test.
        app.buttons["Finish timer"].waitUntilFrameSettles()
        XCTAssertTrue(revealWholly(app.buttons["Finish timer"], in: app))
        assertControlsApart(["Pause", "Finish timer", "Cancel timer"], state: "running", in: app)
        tapControl("Pause", expecting: "Resume", in: app)
        XCTAssertTrue(revealWholly(app.buttons["Finish timer"], in: app))
        assertControlsApart(["Resume", "Finish timer", "Cancel timer"], state: "paused", in: app)
        tapControl("Resume", expecting: "Pause", in: app)
        XCTAssertTrue(revealWholly(app.buttons["Finish timer"], in: app))
        // The lowest band of Finish is where Cancel used to take the tap.
        app.buttons["Finish timer"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.9)).tap()
        XCTAssertTrue(app.buttons["Start short break"].waitQuickly(timeout: 10),
                      "a tap on the lower part of Finish must finish the focus, not cancel it")
        XCTAssertTrue(revealWholly(app.buttons["Skip to Focus"], in: app))
        assertControlsApart(["Start short break", "Skip to Focus"], state: "idle", in: app)
        if checkComposer {
            XCTAssertTrue(revealWholly(app.openTypedStart(), in: app))
        }
    }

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
            XCTAssertTrue(revealWholly(button, in: app))
            button.tap()
            if app.buttons[successor].waitQuickly(timeout: 5) { return }
        }
        XCTFail("\(label) must become \(successor)")
    }

    private func assertControlsApart(_ labels: [String], state: String, in app: XCUIApplication) {
        guard let snap = UITestSnapshot.capture(app) else { return XCTFail("Missing snapshot while \(state)") }
        let window = snap.windowFrame
        let controlMatches = labels.map { label in
            (label, snap.all(type: .button) { $0.label == label })
        }
        let controls = controlMatches.map { ($0.0, $0.1.first?.frame ?? .zero) }
        if isUITestEvidenceRequested() {
            let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            shot.name = "R55-AU01-\(state)"
            shot.lifetime = .keepAlways
            add(shot)
        }
        for (label, matches) in controlMatches {
            let frame = matches.first?.frame ?? .zero
            XCTAssertEqual(matches.count, 1, "one \(label) control while \(state)")
            XCTAssertGreaterThanOrEqual(frame.width, Self.minimumTouchTarget, "\(label) width while \(state): \(frame)")
            XCTAssertGreaterThanOrEqual(frame.height, Self.minimumTouchTarget, "\(label) height while \(state): \(frame)")
            XCTAssertTrue(window.contains(frame), "\(label) leaves the window while \(state): \(frame) in \(window)")
        }
        assertNoOverlap(controls, state: state)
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

    private func assertFinishPrecedesCancel(_ controls: [(String, CGRect)], state: String) {
        guard let finish = controls.first(where: { $0.0 == "Finish timer" })?.1,
              let cancel = controls.first(where: { $0.0 == "Cancel timer" })?.1 else { return }
        XCTAssertTrue(finish.maxX <= cancel.minX || finish.maxY <= cancel.minY,
                      "Finish must come before Cancel while \(state): \(finish) and \(cancel)")
    }
}
