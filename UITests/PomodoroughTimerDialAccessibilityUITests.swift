import XCTest

// IOS27-09: the dial's VoiceOver elements were a substitute representation
// that took its intrinsic text size, so "Focus timer" was a 90x20 pt frame
// in the dial's top-left corner and touch exploration on the countdown read
// nothing. The timer element must now cover the visible countdown, and the
// progress element must sit on the visible progress dots.
//
// The probe launch (POMODOROUGH_UI_TEST_DIAL) exposes the rendered digits
// and dots; the production launch exposes only the VoiceOver elements. The
// layout is the same in both, so the frames can be compared.
@MainActor
final class PomodoroughTimerDialAccessibilityUITests: XCTestCase {
    private struct DialFrames {
        let readout: CGRect
        let progress: CGRect
    }

    func testTimerElementCoversTheCountdownInPortrait() {
        assertDialElementsMatchRenderedReadout(contentSize: "UICTContentSizeCategoryL", orientation: .portrait)
    }

    func testTimerElementCoversTheCountdownAtAccessibilityXXXL() {
        assertDialElementsMatchRenderedReadout(
            contentSize: "UICTContentSizeCategoryAccessibilityXXXL", orientation: .portrait
        )
    }

    func testTimerElementCoversTheCountdownInLandscape() {
        assertDialElementsMatchRenderedReadout(contentSize: "UICTContentSizeCategoryL", orientation: .landscapeLeft)
    }

    // R55-AU13: the progress dots are read-only. The system audit flagged
    // them as a too-small touch target, and as clipped text once the
    // Text itself became the element. VoiceOver must still read their
    // label and value.
    private enum TimerScreenPose: String {
        case idlePortrait, idleLandscape, running
    }

    func testProgressPassesTheAuditInPortrait() {
        assertProgressPassesTheAudit(.idlePortrait, contentSize: "UICTContentSizeCategoryL")
    }

    func testProgressPassesTheAuditInPortraitAtAccessibilityXXXL() {
        assertProgressPassesTheAudit(.idlePortrait, contentSize: "UICTContentSizeCategoryAccessibilityXXXL")
    }

    func testProgressPassesTheAuditInLandscape() {
        assertProgressPassesTheAudit(.idleLandscape, contentSize: "UICTContentSizeCategoryL")
    }

    func testProgressPassesTheAuditInLandscapeAtAccessibilityXXXL() {
        assertProgressPassesTheAudit(.idleLandscape, contentSize: "UICTContentSizeCategoryAccessibilityXXXL")
    }

    func testProgressPassesTheAuditWhileRunning() {
        assertProgressPassesTheAudit(.running, contentSize: "UICTContentSizeCategoryL")
    }

    func testProgressPassesTheAuditWhileRunningAtAccessibilityXXXL() {
        assertProgressPassesTheAudit(.running, contentSize: "UICTContentSizeCategoryAccessibilityXXXL")
    }

    /// What the audit sees: the screen's pose and its text size.
    private struct AuditScene: CustomStringConvertible {
        let pose: TimerScreenPose
        let contentSize: String

        /// The landscape screen scrolls only at accessibility sizes.
        var isScrolledLandscape: Bool { pose == .idleLandscape && contentSize.contains("Accessibility") }
        var description: String { "\(pose) at \(contentSize)" }
    }

    private func assertProgressPassesTheAudit(_ pose: TimerScreenPose, contentSize: String) {
        continueAfterFailure = true
        XCUIDevice.shared.orientation = .portrait
        let app = launchResetTestApplication(contentSize: contentSize)
        defer {
            if pose == .idleLandscape { XCUIDevice.shared.orientation = .portrait }
            app.terminate()
        }
        if pose == .idleLandscape { rotate(app, to: .landscapeLeft) }
        if pose == .running {
            app.buttons["Start focus"].tap()
            XCTAssertTrue(app.buttons["Pause"].waitForExistence(timeout: 10))
        }
        let progress = labelled("Pomodoro progress", in: app)
        guard progress.waitForExistence(timeout: 10), dragWhollyIntoWindow(progress, in: app) else {
            return XCTFail("Pomodoro progress is not on screen in \(pose): \(progress.frame)")
        }
        _ = settledFrame(of: progress)
        let scene = AuditScene(pose: pose, contentSize: contentSize)
        if scene.isScrolledLandscape { Thread.sleep(forTimeInterval: 1.0) }
        // The reset profile has no completed focus runs.
        XCTAssertEqual(progress.value as? String, "0 of 4 toward the next long break, 0 completed today")
        XCTAssertEqual(progress.elementType, .staticText, "the dots read as text, not as a control")
        XCTAssertEqual(progressAuditIssues(in: app, scene: scene), [], "audit in \(scene) at \(progress.frame)")
    }

    /// Every audit issue on the dots, under their label or their glyphs,
    /// and every issue the audit ties to no element, except the known ones.
    /// The two image-based types run apart, so each audit stays within its
    /// own deadline.
    private func progressAuditIssues(in app: XCUIApplication, scene: AuditScene) -> [String] {
        let rest = XCUIAccessibilityAuditType.all.subtracting([.contrast, .elementDetection])
        return [.contrast, .elementDetection, rest].flatMap { types in
            auditIssuesRetryingTimeouts(of: types, in: app, scene: scene)
        }
    }

    /// The contrast audit of the scrolled landscape screen at accessibility
    /// sizes can outlast the audit's own deadline ("Audit failed to complete
    /// in time", code -56), on the base and the fix alike. Only that error is
    /// retried, and the third timeout fails the test, so the audit always
    /// runs to the end or the test says it did not.
    private func auditIssuesRetryingTimeouts(
        of types: XCUIAccessibilityAuditType, in app: XCUIApplication, scene: AuditScene
    ) -> [String] {
        let attempts = 3
        for attempt in 1...attempts {
            do {
                return try XCTContext.runActivity(named: "Audit \(types.rawValue), attempt \(attempt)") { _ in
                    try auditIssues(of: types, in: app, scene: scene)
                }
            } catch let error as NSError where error.isAuditTimeout && attempt < attempts {
                Thread.sleep(forTimeInterval: 1.0)
                continue
            } catch {
                XCTFail("accessibility audit of \(types.rawValue) did not run, attempt \(attempt): \(error)")
                return []
            }
        }
        return []
    }

    private func auditIssues(
        of types: XCUIAccessibilityAuditType, in app: XCUIApplication, scene: AuditScene
    ) throws -> [String] {
        var issues: [String] = []
        var waivedUnattributedIssue = false
        try app.performAccessibilityAudit(for: types) { issue in
            guard let element = issue.element else {
                // At most one per audit, so the dots' own issue cannot hide
                // behind the known one when both lose their element.
                if !waivedUnattributedIssue, self.isKnownUnattributedIssue(issue, in: scene) {
                    waivedUnattributedIssue = true
                } else {
                    issues.append("no element: \(issue.compactDescription)")
                }
                return true
            }
            guard !self.isKnownIssue(issue, of: element, in: scene) else { return true }
            if element.label == "Pomodoro progress" || element.label.isProgressGlyphs {
                issues.append("\(element.label): \(issue.compactDescription)")
            }
            // Issues of other elements are not judged here.
            return true
        }
        return issues
    }

    /// An issue the audit ties to no element that another element owns.
    /// The portrait and running screens can report a contrast issue with
    /// no element. It stays when the dots are hidden from accessibility.
    /// The scrolled landscape screen at accessibility sizes reports
    /// inaccessible text with no element. It stays when the dots are not
    /// drawn. The base reports both too.
    private func isKnownUnattributedIssue(_ issue: XCUIAccessibilityAuditIssue, in scene: AuditScene) -> Bool {
        switch issue.auditType {
        case .contrast: scene.pose != .idleLandscape
        case .elementDetection: scene.isScrolledLandscape
        default: false
        }
    }

    /// The landscape face sizes its labels from the dial, not from Dynamic
    /// Type, and the audit flags every one of them. VoiceOver never reads
    /// the glyph text, which the dots' element replaces.
    private func isKnownIssue(
        _ issue: XCUIAccessibilityAuditIssue, of element: XCUIElement, in scene: AuditScene
    ) -> Bool {
        issue.auditType == .dynamicType && scene.pose == .idleLandscape && element.label.isProgressGlyphs
    }

    /// Drags the screen by the element's overhang, from the window's
    /// middle and without a fling, until the element lies wholly inside the
    /// window. A swipe overshoots the short landscape window, and one that
    /// starts near the top edge opens Notification Center.
    private func dragWhollyIntoWindow(_ element: XCUIElement, in app: XCUIApplication) -> Bool {
        let window = app.windows.firstMatch.frame
        for _ in 0..<6 {
            let frame = element.frame
            if window.contains(frame) { return element.isHittable }
            let margin = window.height / 10
            let shift = frame.maxY > window.maxY
                ? window.maxY - frame.maxY - margin
                : window.minY - frame.minY + margin
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: 0, dy: shift)))
        }
        return window.contains(element.frame) && element.isHittable
    }

    private func assertDialElementsMatchRenderedReadout(
        contentSize: String, orientation: UIDeviceOrientation
    ) {
        continueAfterFailure = false
        let rendered = dialFrames(contentSize: contentSize, orientation: orientation, probe: true)
        let voiceOver = dialFrames(contentSize: contentSize, orientation: orientation, probe: false)
        let digits = rendered.readout
        // The two frames come from two launches. On a landscape iOS 18.6 SE
        // the digits' own frame reads up to 1.5 pt below the element that
        // holds them. The old substitute element missed by 60 pt or more.
        XCTAssertTrue(
            voiceOver.readout.insetBy(dx: -2, dy: -2).contains(digits),
            "the timer element \(voiceOver.readout) covers the rendered countdown \(digits)"
        )
        XCTAssertGreaterThanOrEqual(voiceOver.readout.height, 44, "the timer element is a usable touch target")
        XCTAssertEqual(voiceOver.progress.midX, rendered.progress.midX, accuracy: 1)
        XCTAssertEqual(voiceOver.progress.midY, rendered.progress.midY, accuracy: 1)
        XCTAssertGreaterThanOrEqual(voiceOver.progress.width, rendered.progress.width - 1)
    }

    private func dialFrames(contentSize: String, orientation: UIDeviceOrientation, probe: Bool) -> DialFrames {
        XCUIDevice.shared.orientation = .portrait
        let environment = probe ? ["POMODOROUGH_UI_TEST_DIAL": "1"] : [:]
        let app = launchResetTestApplication(contentSize: contentSize, environment: environment)
        defer { app.terminate() }
        if orientation != .portrait { rotate(app, to: orientation) }
        let readout = probe
            ? app.staticTexts["AP08-countdown-digits"]
            : labelled("Focus timer", in: app)
        let progress = labelled("Pomodoro progress", in: app)
        XCTAssertTrue(readout.waitForExistence(timeout: 10))
        XCTAssertTrue(progress.waitForExistence(timeout: 5))
        let frames = DialFrames(readout: settledFrame(of: readout), progress: settledFrame(of: progress))
        let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        screenshot.name = "ios27-09-\(contentSize)-\(orientation.rawValue)-\(probe ? "probe" : "voiceover")"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        return frames
    }

    /// The card animates into place after launch and rotation. A frame read
    /// mid-animation is a point or two off, so wait until two reads agree.
    private func settledFrame(of element: XCUIElement) -> CGRect {
        var frame = element.frame
        for _ in 0..<20 {
            Thread.sleep(forTimeInterval: 0.25)
            let next = element.frame
            if next == frame { return frame }
            frame = next
        }
        XCTFail("\(element) never stopped moving")
        return frame
    }

    private func rotate(_ app: XCUIApplication, to orientation: UIDeviceOrientation) {
        XCUIDevice.shared.orientation = orientation
        let rotated = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in app.frame.width > app.frame.height }, object: app
        )
        XCTAssertEqual(XCTWaiter().wait(for: [rotated], timeout: 10), .completed)
        // Let the landscape card settle before frames are read.
        XCTAssertTrue(app.buttons["Start focus"].waitForExistence(timeout: 10))
    }

    private func labelled(_ label: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", label)).firstMatch
    }
}

private extension NSError {
    /// "Audit failed to complete in time".
    var isAuditTimeout: Bool { domain == "com.apple.xcode.xctest.accessibilityAudit" && code == -56 }
}

private extension String {
    /// The dots' own glyphs. XCUITest lists them as a child of the dots'
    /// element, and the audit can report that child apart from the label.
    var isProgressGlyphs: Bool { !isEmpty && allSatisfy { $0 == "●" || $0 == "○" } }
}
