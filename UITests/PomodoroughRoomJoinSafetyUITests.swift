import XCTest

@MainActor
final class PomodoroughRoomJoinSafetyUITests: XCTestCase {
    func testFailedJoinKeepsSheetAndLeavesWorkspaceUnchanged() {
        continueAfterFailure = false
        let app = makeApplication()
        defer { app.terminate() }
        app.launch()

        XCTAssertTrue(app.buttons["Start focus"].waitQuickly(timeout: 10))
        openJoinSheet(app)

        // Empty invite must not start a join.
        XCTAssertFalse(app.buttons["Validate and join"].isEnabled)
        app.terminate()

        // Malformed invite fails fast in local invite decoding, before any
        // networking: deterministic failed join without a slow peer. The
        // invite arrives via launch-environment prefill, not the keyboard:
        // unresolved hypothesis is that focusing a field may hang
        // narrow-simulator main threads (requires physical-SE verification
        // and an Apple Feedback filing), while the regression under test
        // (failed join keeps the sheet) needs no keys.
        app.launchEnvironment["POMODOROUGH_UI_TEST_INVITE"] = "not-a-valid-invite"
        app.launch()

        XCTAssertTrue(app.buttons["Start focus"].waitQuickly(timeout: 10))
        openJoinSheet(app)

        XCTAssertTrue(app.buttons["Validate and join"].isEnabled)
        app.buttons["Validate and join"].tap()

        // Regression guard for the dismissal race: the sheet must still be
        // here after the failure (no silent workspace switch behind it) and
        // Cancel must be usable again.
        assertFailedJoinKeepsSheet(app)

        // Workspace untouched: back on the idle local timer.
        XCTAssertTrue(app.buttons["Start focus"].waitQuickly(timeout: 5))
    }

    // IOS18-06: a pasted invite grows the field to ten lines, which pushed
    // "Validate and join" under the keyboard until the sheet was scrolled.
    func testValidateAndJoinStaysAboveTheKeyboardWithALongInvite() {
        continueAfterFailure = false
        let app = makeApplication()
        defer { app.terminate() }
        app.launch()
        XCTAssertTrue(app.buttons["Start focus"].waitQuickly(timeout: 10))
        openJoinSheet(app)
        let field = app.textViews["Room invite"].exists ? app.textViews["Room invite"] : app.textFields["Room invite"]
        XCTAssertTrue(field.waitQuickly(timeout: 5))
        field.tap()
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.waitQuickly(timeout: 10))
        field.typeText("pomodorough1." + String(repeating: "abcdefghij", count: 40))
        let join = app.buttons["Validate and join"]
        XCTAssertTrue(join.waitQuickly(timeout: 5))
        XCTAssertTrue(join.isEnabled)
        let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        screenshot.name = "ios18-06-join-keyboard"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        XCTAssertTrue(join.isHittable, "the join action is visible while typing")
        XCTAssertLessThanOrEqual(
            join.frame.maxY, keyboard.frame.minY + 1,
            "the join action \(join.frame) sits above the keyboard \(keyboard.frame)"
        )
    }

    // R55-AU03: the whole yellow bar of "Validate and join" answers a tap,
    // not only its label in the middle. A malformed invite fails in local
    // decoding, so the visible error proves the action ran without network.
    func testValidateAndJoinAnswersATapNearTheLeadingEdgeOfItsBar() {
        assertValidateAndJoinAnswersTap(at: .leadingMiddle)
    }

    func testValidateAndJoinAnswersATapNearTheTrailingEdgeOfItsBar() {
        assertValidateAndJoinAnswersTap(at: .trailingMiddle)
    }

    func testValidateAndJoinAnswersATapNearTheTopEdgeOfItsBar() {
        assertValidateAndJoinAnswersTap(at: .topTrailing)
    }

    func testValidateAndJoinAnswersATapNearTheBottomEdgeOfItsBar() {
        assertValidateAndJoinAnswersTap(at: .bottomLeading)
    }

    private func assertValidateAndJoinAnswersTap(at point: BarTapPoint) {
        continueAfterFailure = true
        let app = makeApplication()
        app.launchEnvironment["POMODOROUGH_UI_TEST_INVITE"] = "not-a-valid-invite"
        defer { app.terminate() }
        app.launch()
        XCTAssertTrue(app.buttons["Start focus"].waitQuickly(timeout: 10))
        openJoinSheet(app)
        let join = app.buttons["Validate and join"]
        guard join.waitQuickly(timeout: 5), join.isEnabled, revealWholly(join, in: app) else {
            return XCTFail("join sheet with a prefilled invite did not show its join button: \(join.frame)")
        }
        // The yellow bar is measured where it is drawn, independently of
        // the button's own frame.
        guard let bar = try? RenderedPixels.bar(
            throughY: join.frame.midY, of: app.screenshot(), app: app, matching: isTicketGold
        ) else {
            return XCTFail("no yellow bar drawn through \(join.frame)")
        }
        let target = point.point(in: bar)
        let button = join.frame
        tap(join, atAppPoint: target)
        XCTAssertTrue(
            app.staticTexts["Join room error"].waitQuickly(timeout: 5),
            "tap at \(target) on bar \(bar) did nothing"
        )
        XCTAssertGreaterThanOrEqual(button.height, 44, "touch target \(button)")
        XCTAssertTrue(
            button.insetBy(dx: -1, dy: -1).contains(bar.insetBy(dx: 1, dy: 1)),
            "button \(button) covers bar \(bar)"
        )
    }

    // R55-AU05: on short phones (iPhone SE) the docked "Validate and join"
    // covered most of the focused invite field while typing, and the error
    // shown after a failed validation made the dock tall enough to hide the
    // field completely.
    func testInviteFieldStaysAboveTheDockWhileTypingAndAfterAFailedJoin() {
        continueAfterFailure = false
        let app = makeApplication()
        defer { app.terminate() }
        app.launch()
        XCTAssertTrue(app.buttons["Start focus"].waitQuickly(timeout: 10))
        openJoinSheet(app)
        let field = app.textViews["Room invite"].exists ? app.textViews["Room invite"] : app.textFields["Room invite"]
        XCTAssertTrue(field.waitQuickly(timeout: 5))
        field.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitQuickly(timeout: 10))
        // Malformed, so the join fails in local invite decoding.
        field.typeText("not-a-valid-invite")
        assertInviteFieldVisible(field, in: app, context: "while typing", screenshot: "R55-AU05-typing")
        app.buttons["Validate and join"].tap()
        XCTAssertTrue(app.staticTexts["Join room error"].waitQuickly(timeout: 10))
        XCTAssertTrue(app.keyboards.firstMatch.exists, "the keyboard stays up after the failed join")
        assertInviteFieldVisible(field, in: app, context: "after a failed join", screenshot: "R55-AU05-failed-join")
    }

    // R55-AU05: at the largest text size the field is taller than the space
    // above the dock on short phones. The sheet must keep the field's bottom,
    // where the typed line and caret sit, above the dock; aligning the
    // field's top or centre hides that line.
    func testTypedLineStaysAboveTheDockAtTheLargestTextSize() {
        continueAfterFailure = false
        let app = makeApplication(contentSize: "UICTContentSizeCategoryAccessibilityXXXL")
        defer { app.terminate() }
        app.launch()
        XCTAssertTrue(app.buttons["Start focus"].waitQuickly(timeout: 30))
        openJoinSheet(app)
        let field = app.textViews["Room invite"].exists ? app.textViews["Room invite"] : app.textFields["Room invite"]
        XCTAssertTrue(field.waitQuickly(timeout: 5))
        field.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitQuickly(timeout: 10))
        field.typeText("not-a-valid-invite")
        assertTypedLineVisible(field, in: app, context: "short invite", screenshot: "R55-AU05-ax5-typing")
        // Grows the field to its ten-line limit.
        field.typeText(String(repeating: "abcdefghij", count: 12))
        assertTypedLineVisible(field, in: app, context: "long invite", screenshot: "R55-AU05-ax5-long-invite")
    }

    // R55-AU05: the sheet scrolls to the field only after the user focuses
    // it or a join fails. On open, accessibility text sizes keep the heading
    // in view instead of jumping to the field.
    func testSheetOpensAtTheHeadingAtTheFirstAccessibilityTextSize() {
        assertSheetOpensAtTheHeading(contentSize: "UICTContentSizeCategoryAccessibilityM")
    }

    func testSheetOpensAtTheHeadingAtTheLargestTextSize() {
        assertSheetOpensAtTheHeading(contentSize: "UICTContentSizeCategoryAccessibilityXXXL")
    }

    private func assertSheetOpensAtTheHeading(contentSize: String) {
        continueAfterFailure = false
        let app = makeApplication(contentSize: contentSize)
        defer { app.terminate() }
        app.launch()
        XCTAssertTrue(app.buttons["Start focus"].waitQuickly(timeout: 30))
        openJoinSheet(app)
        let field = app.textViews["Room invite"].exists ? app.textViews["Room invite"] : app.textFields["Room invite"]
        XCTAssertTrue(field.waitQuickly(timeout: 5))
        let heading = app.staticTexts["PEER TRANSFER"]
        XCTAssertTrue(heading.waitQuickly(timeout: 5))
        let dock = app.otherElements["join-room-actions"]
        XCTAssertTrue(dock.waitQuickly(timeout: 5), "Missing the docked join actions")
        waitUntilFrameSettles(field)
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "R55-AU05-open-\(contentSize)"
        shot.lifetime = .keepAlways
        add(shot)
        XCTAssertFalse(app.keyboards.firstMatch.exists, "nothing is focused on open")
        let visible = unobscuredRegion(dock: dock, in: app)
        XCTAssertTrue(visible.contains(heading.frame), "\(contentSize): heading \(heading.frame) outside \(visible)")
    }

    // R55-AU14, R55-AU15: on short phones the keyboard and the docked
    // actions left no room for the invite field: at the largest text sizes
    // after a failed join in portrait, and at every size in landscape. The
    // field must stay reachable and show its typed line while typing and
    // after a failed join.
    func testInviteFieldFitsInPortraitAtTheDefaultTextSize() {
        assertInviteFieldFits(orientation: .portrait, contentSize: nil)
    }

    func testInviteFieldFitsInPortraitAtTheLargestStandardTextSize() {
        assertInviteFieldFits(orientation: .portrait, contentSize: "UICTContentSizeCategoryXXXL")
    }

    func testInviteFieldFitsInPortraitAtTheThirdAccessibilityTextSize() {
        assertInviteFieldFits(orientation: .portrait, contentSize: "UICTContentSizeCategoryAccessibilityXL")
    }

    func testInviteFieldFitsInPortraitAtTheLargestTextSize() {
        assertInviteFieldFits(orientation: .portrait, contentSize: "UICTContentSizeCategoryAccessibilityXXXL")
    }

    func testInviteFieldFitsInLandscapeAtTheDefaultTextSize() {
        assertInviteFieldFits(orientation: .landscapeLeft, contentSize: nil)
    }

    func testInviteFieldFitsInLandscapeAtTheLargestStandardTextSize() {
        assertInviteFieldFits(orientation: .landscapeLeft, contentSize: "UICTContentSizeCategoryXXXL")
    }

    func testInviteFieldFitsInLandscapeAtTheThirdAccessibilityTextSize() {
        assertInviteFieldFits(orientation: .landscapeLeft, contentSize: "UICTContentSizeCategoryAccessibilityXL")
    }

    func testInviteFieldFitsInLandscapeAtTheLargestTextSize() {
        assertInviteFieldFits(orientation: .landscapeLeft, contentSize: "UICTContentSizeCategoryAccessibilityXXXL")
    }

    private static let malformedInvite = "not-a-valid-invite"

    private func assertInviteFieldFits(orientation: UIDeviceOrientation, contentSize: String?) {
        continueAfterFailure = false
        let app = contentSize.map { makeApplication(contentSize: $0) } ?? makeApplication()
        defer { app.terminate() }
        app.launch()
        XCTAssertTrue(app.buttons["Start focus"].waitQuickly(timeout: 30))
        openJoinSheet(app)
        rotate(to: orientation)
        let field = app.textViews["Room invite"].exists ? app.textViews["Room invite"] : app.textFields["Room invite"]
        XCTAssertTrue(field.waitQuickly(timeout: 5))
        field.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitQuickly(timeout: 10))
        // Malformed, so the join fails in local invite decoding.
        field.typeText(Self.malformedInvite)
        let label = "\(orientation == .portrait ? "portrait" : "landscape")-\(contentSize ?? "default")"
        let allowTopClip = orientation != .portrait && contentSize == "UICTContentSizeCategoryAccessibilityXXXL"
        assertInviteFieldReachable(field, in: app, context: "\(label)-typing", allowTopClip: allowTopClip)
        app.buttons["Validate and join"].tap()
        XCTAssertTrue(app.staticTexts["Join room error"].waitQuickly(timeout: 10))
        XCTAssertTrue(app.keyboards.firstMatch.exists, "the keyboard stays up after the failed join")
        // Actions that do not fit the dock sit below the field, so the tap
        // on "Validate and join" scrolled the field away, and the error stays
        // in view. The user scrolls back to the field.
        scrollBack(to: field, in: app, allowTopClip: allowTopClip)
        assertInviteFieldReachable(field, in: app, context: "\(label)-failed-join", allowTopClip: allowTopClip)
    }

    private func rotate(to orientation: UIDeviceOrientation) {
        guard XCUIDevice.shared.orientation != orientation else { return }
        XCUIDevice.shared.orientation = orientation
        addTeardownBlock { @MainActor in XCUIDevice.shared.orientation = .portrait }
    }

    /// Waits for the sheet to finish scrolling, then asserts that the field
    /// takes taps, that the docked actions do not cover it, and that it lies
    /// between the navigation bar and the keyboard. Where wrapped text plus
    /// padding is taller than the landscape slot, its bottom (the typed line
    /// and caret) must stay above the keyboard.
    private func assertInviteFieldReachable(
        _ field: XCUIElement, in app: XCUIApplication, context: String, allowTopClip: Bool
    ) {
        let actions = app.otherElements["join-room-actions"]
        XCTAssertTrue(actions.waitQuickly(timeout: 5), "Missing the join actions")
        let deadline = Date().addingTimeInterval(6)
        var lastRegion = keyboardFreeRegion(in: app)
        var problem = inviteFieldProblem(field, actions: actions, region: lastRegion, allowTopClip: allowTopClip)
        while problem != nil, Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
            lastRegion = keyboardFreeRegion(in: app)
            problem = inviteFieldProblem(field, actions: actions, region: lastRegion, allowTopClip: allowTopClip)
        }
        waitUntilFrameSettles(field)
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "R55-AU14AU15-\(context)"
        shot.lifetime = .keepAlways
        add(shot)
        let finalRegion = keyboardFreeRegion(in: app)
        print("FIT|\(context)|field=\(field.frame)|actions=\(actions.frame)|region=\(finalRegion)")
        if let finalProblem = inviteFieldProblem(field, actions: actions, region: finalRegion, allowTopClip: allowTopClip) {
            XCTFail("\(context): \(finalProblem)")
        }
        XCTAssertEqual(field.value as? String, Self.malformedInvite, "\(context): the field shows the typed invite")
    }

    /// Says why the field is out of reach, or returns nil when it is not.
    private func inviteFieldProblem(
        _ field: XCUIElement, actions: XCUIElement, region: CGRect, allowTopClip: Bool
    ) -> String? {
        let frame = field.frame
        let covered = frame.intersection(actions.frame).height
        if !field.isHittable { return "field \(frame) takes no taps" }
        if covered > Self.frameRoundingError { return "actions \(actions.frame) cover \(covered) pt of field \(frame)" }
        let tolerance = region.insetBy(dx: -Self.frameRoundingError, dy: -Self.frameRoundingError)
        if !allowTopClip {
            return tolerance.contains(frame) ? nil : "field \(frame) outside \(region)"
        }
        // Wrapped AX5 text plus field padding exceeds the short landscape slot:
        // at least a touch target of its bottom, where the typed line sits,
        // shows between the navigation bar and the keyboard.
        let shown = frame.maxY - max(frame.minY, region.minY)
        if frame.maxY > tolerance.maxY || shown < Self.minimumTouchTarget {
            return "typed line of field \(frame) hidden, region \(region)"
        }
        return nil
    }

    private static let minimumTouchTarget: CGFloat = 44

    /// Drags the sheet content in the margin beside the field, in short
    /// strokes that stay inside the free region, until the field is in
    /// reach. Each stroke stays shorter than the slack the field has in the
    /// region, so a stroke cannot carry the field past it.
    private func scrollBack(to field: XCUIElement, in app: XCUIApplication, allowTopClip: Bool) {
        let actions = app.otherElements["join-room-actions"]
        waitUntilFrameSettles(field)
        for _ in 0..<Self.maximumScrollBackStrokes {
            let region = keyboardFreeRegion(in: app)
            guard inviteFieldProblem(field, actions: actions, region: region, allowTopClip: allowTopClip) != nil else {
                break
            }
            let frame = field.frame
            let slack = frame.minY > 0 && frame.height < region.height ? region.height - frame.height : region.height
            let step = min(region.height / 3, max(region.height / 6, slack * 0.75))
            let dragDown = frame.minY < region.minY
            let origin = app.coordinate(withNormalizedOffset: .zero)
            let marginX = max(region.minX + 4, frame.minX - 18)
            let startY = dragDown ? region.minY + region.height / 10 : region.maxY - region.height / 10
            let start = origin.withOffset(CGVector(dx: marginX, dy: startY))
            let end = start.withOffset(CGVector(dx: 0, dy: dragDown ? step : -step))
            start.press(forDuration: 0.1, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.1)
            waitUntilFrameSettles(field)
        }
    }

    private static let maximumScrollBackStrokes = 16

    /// From the bottom of the navigation bar to the top of the keyboard
    /// (including its input assistant bar when shown), or to the bottom of
    /// the window when no keyboard shows.
    private func keyboardFreeRegion(in app: XCUIApplication) -> CGRect {
        let window = app.windows.firstMatch.frame
        let top = app.navigationBars["Join room"].frame.maxY
        let keyboard = app.keyboards.firstMatch
        let hasKeyboard = keyboard.exists
        var bottom = hasKeyboard ? keyboard.frame.minY : window.maxY
        if hasKeyboard {
            let assistant = app.otherElements["SystemInputAssistantView"]
            if assistant.exists {
                bottom = min(bottom, assistant.frame.minY)
            }
        }
        return CGRect(x: window.minX, y: top, width: window.width, height: max(0, bottom - top))
    }

    private func makeApplication(contentSize: String) -> XCUIApplication {
        let app = makeApplication()
        app.launchArguments += ["-UIPreferredContentSizeCategoryName", contentSize]
        return app
    }

    private func makeApplication() -> XCUIApplication {
        let app = silentTestApplication()
        // Sheet keyboard avoidance and ScrollViewReader scroll-to-field rely on
        // standard keyboard transition animations.
        app.launchEnvironment["POMODOROUGH_UI_TEST_DISABLE_ANIMATIONS"] = nil
        app.launchArguments = [
            "-permission-introduction-completed-v1", "YES",
            "-AppleLanguages", "(en)",
            "-AppleLocale", "en_US",
        ]
        app.launchEnvironment["POMODOROUGH_UI_TEST_RESET"] = "1"
        return app
    }

    private func openJoinSheet(_ app: XCUIApplication) {
        app.buttons["Account"].tap()
        XCTAssertTrue(app.buttons["Network"].waitQuickly(timeout: 5))
        app.buttons["Network"].tap()
        app.buttons["Join with invite"].tap()
        XCTAssertTrue(app.navigationBars["Join room"].waitQuickly(timeout: 5))
    }

    /// The whole field lies between the navigation bar and the docked
    /// actions (and the keyboard), and its centre takes taps. Waits for the
    /// sheet to finish scrolling, then asserts once.
    private func assertInviteFieldVisible(
        _ field: XCUIElement, in app: XCUIApplication, context: String, screenshot name: String
    ) {
        let dock = app.otherElements["join-room-actions"]
        XCTAssertTrue(dock.waitQuickly(timeout: 5), "Missing the docked join actions")
        let deadline = Date().addingTimeInterval(5)
        while !isInviteFieldVisible(field, dock: dock, in: app), Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
        let visible = unobscuredRegion(dock: dock, in: app)
        XCTAssertTrue(visible.contains(field.frame), "\(context): field \(field.frame) outside \(visible)")
        XCTAssertTrue(field.isHittable, "\(context): the field takes taps")
    }

    private func isInviteFieldVisible(_ field: XCUIElement, dock: XCUIElement, in app: XCUIApplication) -> Bool {
        unobscuredRegion(dock: dock, in: app).contains(field.frame) && field.isHittable
    }

    /// The field's bottom edge lies between the navigation bar and the
    /// docked actions (and the keyboard). Use it where the whole field
    /// cannot fit. Waits for the sheet to stop scrolling, so a frame passing
    /// through the region mid-animation does not count.
    private func assertTypedLineVisible(
        _ field: XCUIElement, in app: XCUIApplication, context: String, screenshot name: String
    ) {
        let dock = app.otherElements["join-room-actions"]
        XCTAssertTrue(dock.waitQuickly(timeout: 5), "Missing the docked join actions")
        waitUntilFrameSettles(field)
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
        let visible = unobscuredRegion(dock: dock, in: app)
        let bottom = field.frame.maxY
        XCTAssertGreaterThan(bottom, visible.minY, "\(context): field \(field.frame) bottom under the bar, \(visible)")
        XCTAssertLessThanOrEqual(
            bottom, visible.maxY + Self.frameRoundingError,
            "\(context): field \(field.frame) bottom under the dock, \(visible)"
        )
    }

    /// Returns once the frame has held still for two consecutive samples, or
    /// after ten seconds.
    private func waitUntilFrameSettles(_ element: XCUIElement) {
        let deadline = Date().addingTimeInterval(10)
        var last = element.frame
        var stillSamples = 0
        while stillSamples < 2, Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
            let frame = element.frame
            stillSamples = frame == last ? stillSamples + 1 : 0
            last = frame
        }
    }

    /// Frames on 3x screens carry floating-point error.
    private static let frameRoundingError: CGFloat = 0.001

    /// From the bottom of the navigation bar to the top of the docked
    /// actions or the keyboard, whichever is higher.
    private func unobscuredRegion(dock: XCUIElement, in app: XCUIApplication) -> CGRect {
        let window = app.windows.firstMatch.frame
        let top = app.navigationBars["Join room"].frame.maxY
        var bottom = dock.frame.minY
        let keyboard = app.keyboards.firstMatch
        if keyboard.exists { bottom = min(bottom, keyboard.frame.minY) }
        return CGRect(x: window.minX, y: top, width: window.width, height: max(0, bottom - top))
    }

    private func assertFailedJoinKeepsSheet(_ app: XCUIApplication) {
        XCTAssertTrue(app.staticTexts["Join room error"].waitQuickly(timeout: 5))
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        dumpRoomJoinDiagnostics(app, "post-failure")
        XCTAssertTrue(app.navigationBars["Join room"].exists)
        let cancel = app.buttons["Cancel"]
        XCTAssertTrue(cancel.exists)
        XCTAssertTrue(cancel.isEnabled)
        cancel.tap()
    }

    private func dumpRoomJoinDiagnostics(_ app: XCUIApplication, _ context: String) {
        let sheet = app.navigationBars["Join room"]
        let cancel = app.buttons["Cancel"]
        print("ROOM-JOIN-DIAG \(context): navBar=\(sheet.exists) alerts=\(app.alerts.count) cancel=\(cancel.exists)")
        if !sheet.exists {
            print("ROOM-JOIN-DIAG hierarchy:\n" + app.debugDescription)
        }
    }
}
