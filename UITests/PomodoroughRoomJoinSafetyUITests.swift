import XCTest

@MainActor
final class PomodoroughRoomJoinSafetyUITests: XCTestCase {
    func testFailedJoinKeepsSheetAndLeavesWorkspaceUnchanged() {
        continueAfterFailure = false
        let app = launchJoinApp()
        openJoinSheet(app)

        // Empty invite must not start a join.
        XCTAssertFalse(app.buttons["Validate and join"].isEnabled)

        // Malformed invite fails fast in local invite decoding, before any
        // networking: deterministic failed join without a slow peer. The
        // invite arrives via launch-environment prefill, not the keyboard:
        // unresolved hypothesis is that focusing a field may hang
        // narrow-simulator main threads (requires physical-SE verification
        // and an Apple Feedback filing), while the regression under test
        // (failed join keeps the sheet) needs no keys.
        let prefilled = launchJoinApp(environment: ["POMODOROUGH_UI_TEST_INVITE": "not-a-valid-invite"])
        openJoinSheet(prefilled)

        XCTAssertTrue(prefilled.buttons["Validate and join"].isEnabled)
        prefilled.buttons["Validate and join"].tap()

        // Regression guard for the dismissal race: the sheet must still be
        // here after the failure (no silent workspace switch behind it) and
        // Cancel must be usable again.
        assertFailedJoinKeepsSheet(prefilled)

        // Workspace untouched: back on the idle local timer.
        XCTAssertTrue(prefilled.navigationBars["Sync"].waitQuickly(timeout: 5))
        prefilled.navigationBars["Sync"].buttons.firstMatch.tap()
        XCTAssertTrue(prefilled.navigationBars["Settings"].waitQuickly(timeout: 5))
        prefilled.buttons["Done"].tap()
        XCTAssertTrue(prefilled.buttons["Start focus"].waitQuickly(timeout: 5))
    }

    // IOS18-06: a pasted invite grows the field to ten lines, which pushed
    // "Validate and join" under the keyboard until the sheet was scrolled.
    func testValidateAndJoinStaysAboveTheKeyboardWithALongInvite() {
        continueAfterFailure = false
        let app = launchJoinApp()
        openJoinSheet(app)
        let field = roomInviteField(in: app)
        field.tap()
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.waitQuickly(timeout: 10))
        field.typeText("pomodorough3." + String(repeating: "abcdefghij", count: 40))
        let join = app.buttons["Validate and join"]
        XCTAssertTrue(join.waitQuickly(timeout: 5))
        XCTAssertTrue(join.isEnabled)
        if isUITestEvidenceRequested() {
            attachScreenshot(named: "ios18-06-join-keyboard")
        }
        XCTAssertTrue(join.isHittable, "the join action is visible while typing")
        XCTAssertLessThanOrEqual(
            join.frame.maxY, keyboard.frame.minY + 1,
            "the join action \(join.frame) sits above the keyboard \(keyboard.frame)"
        )
    }

    // R55-AU03: the whole yellow bar of "Validate and join" answers taps near
    // every edge, not only its label in the middle.
    func testValidateAndJoinAnswersTapsAcrossAllBarEdges() {
        continueAfterFailure = true
        let app = launchJoinApp(environment: ["POMODOROUGH_UI_TEST_INVITE": "not-a-valid-invite"])
        openJoinSheet(app)
        let join = app.buttons["Validate and join"]
        guard join.waitQuickly(timeout: 5), join.isEnabled, revealWholly(join, in: app) else {
            return XCTFail("join sheet with a prefilled invite did not show its join button: \(join.frame)")
        }
        join.waitUntilFrameSettles()
        let button = join.frame
        guard let bar = settledGoldBar(throughY: button.midY, in: app) else {
            return XCTFail("no yellow bar drawn through \(button)")
        }
        XCTAssertGreaterThanOrEqual(button.height, 44, "touch target \(button)")
        XCTAssertTrue(
            button.insetBy(dx: -1, dy: -1).contains(bar.insetBy(dx: 1, dy: 1)),
            "button \(button) covers bar \(bar)"
        )
        for point in [BarTapPoint.leadingMiddle, .trailingMiddle, .topTrailing, .bottomLeading] {
            let target = point.point(in: bar)
            tap(join, atAppPoint: target)
            XCTAssertTrue(
                app.staticTexts["Join room error"].waitQuickly(timeout: 5),
                "tap at \(target) on bar \(bar) did nothing"
            )
        }
    }

    /// The gold bar drawn through `y`, once two screenshots in a row show it in
    /// the same place. The sheet can still slide after the button already
    /// reports its final frame.
    private func settledGoldBar(throughY y: CGFloat, in app: XCUIApplication) -> CGRect? {
        var last: CGRect?
        var settled: CGRect?
        _ = waitUntil(timeout: 10) {
            let bar = try? RenderedPixels.bar(throughY: y, of: app.screenshot(), app: app, matching: isTicketGold)
            defer { last = bar }
            guard let bar, bar == last else { return false }
            settled = bar
            return true
        }
        return settled
    }

    // R55-AU05: on short phones (iPhone SE) the docked "Validate and join"
    // covered most of the focused invite field while typing, and the error
    // shown after a failed validation made the dock tall enough to hide the
    // field completely.
    func testInviteFieldStaysAboveTheDockWhileTypingAndAfterAFailedJoin() {
        continueAfterFailure = false
        let app = launchJoinApp()
        openJoinSheet(app)
        let field = roomInviteField(in: app)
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
        let app = launchJoinApp(contentSize: "UICTContentSizeCategoryAccessibilityXXXL")
        openJoinSheet(app)
        let field = roomInviteField(in: app)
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
        let app = launchJoinApp(contentSize: contentSize)
        openJoinSheet(app)
        let field = roomInviteField(in: app)
        let heading = app.staticTexts["Join an Iroh room"]
        XCTAssertTrue(heading.waitQuickly(timeout: 5))
        let dock = app.otherElements["join-room-actions"]
        XCTAssertTrue(dock.waitQuickly(timeout: 5), "Missing the docked join actions")
        field.waitUntilFrameSettles()
        guard let snap = UITestSnapshot.capture(app) else { return XCTFail("Missing snapshot") }
        let headingFrame = snap.staticText(matching: "Join an Iroh room")?.frame ?? .zero
        let hasKeyboard = app.keyboards.firstMatch.exists
        let visible = unobscuredRegion(in: snap, app: app, hasKeyboard: hasKeyboard)
        let passed = !hasKeyboard && visible.contains(headingFrame)
        if !passed || isUITestEvidenceRequested() {
            attachScreenshot(named: "R55-AU05-open-\(contentSize)")
        }
        XCTAssertFalse(hasKeyboard, "nothing is focused on open")
        XCTAssertTrue(visible.contains(headingFrame), "\(contentSize): heading \(headingFrame) outside \(visible)")
    }

    // R55-AU14, R55-AU15: check both portrait and landscape inside one launch
    // per text size instead of eight separate cold launches.
    func testInviteFieldFitsInBothOrientationsAtTheDefaultTextSize() {
        assertInviteFieldFitsBothOrientations(contentSize: nil)
    }

    func testInviteFieldFitsInBothOrientationsAtTheLargestStandardTextSize() {
        assertInviteFieldFitsBothOrientations(contentSize: "UICTContentSizeCategoryXXXL")
    }

    func testInviteFieldFitsInBothOrientationsAtTheThirdAccessibilityTextSize() {
        assertInviteFieldFitsBothOrientations(contentSize: "UICTContentSizeCategoryAccessibilityXL")
    }

    func testInviteFieldFitsInBothOrientationsAtTheLargestTextSize() {
        assertInviteFieldFitsBothOrientations(contentSize: "UICTContentSizeCategoryAccessibilityXXXL")
    }

    private static let malformedInvite = "not-a-valid-invite"

    private struct InviteFieldMeasurement {
        let field: CGRect
        let actions: CGRect
        let region: CGRect
        let value: String?
        let problem: String?
    }

    private func assertInviteFieldFitsBothOrientations(contentSize: String?) {
        continueAfterFailure = false
        let app = launchJoinApp(contentSize: contentSize)
        defer { XCUIDevice.shared.orientation = .portrait }
        openJoinSheet(app)
        let field = roomInviteField(in: app)
        XCTAssertTrue(revealInviteFieldForTap(field, in: app))
        field.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitQuickly(timeout: 10))
        field.typeText(Self.malformedInvite)
        for orientation in [UIDeviceOrientation.portrait, .landscapeLeft] {
            rotate(to: orientation)
            let label = "\(orientation == .portrait ? "portrait" : "landscape")-\(contentSize ?? "default")"
            let allowTopClip = orientation != .portrait && contentSize == "UICTContentSizeCategoryAccessibilityXXXL"
            let typing = scrollBack(to: field, in: app, allowTopClip: allowTopClip)
            assertInviteFieldReachable(
                field, in: app, context: "\(label)-typing", allowTopClip: allowTopClip, premeasured: typing
            )
            app.buttons["Validate and join"].tap()
            XCTAssertTrue(app.staticTexts["Join room error"].waitQuickly(timeout: 10))
            XCTAssertTrue(app.keyboards.firstMatch.exists, "the keyboard stays up after the failed join")
            let failed = scrollBack(to: field, in: app, allowTopClip: allowTopClip)
            assertInviteFieldReachable(
                field, in: app, context: "\(label)-failed-join", allowTopClip: allowTopClip, premeasured: failed
            )
        }
    }

    private func rotate(to orientation: UIDeviceOrientation) {
        guard XCUIDevice.shared.orientation != orientation else { return }
        XCUIDevice.shared.orientation = orientation
    }

    /// Scrolls the sheet content inside the region between the navigation bar
    /// and the docked actions so drags never start on the dock at AX5.
    private func revealInviteFieldForTap(_ field: XCUIElement, in app: XCUIApplication) -> Bool {
        for _ in 0..<8 {
            guard let snap = UITestSnapshot.capture(app) else { continue }
            let region = unobscuredRegion(in: snap, app: app, hasKeyboard: false)
            let frame = roomInviteSnapshot(in: snap)?.frame ?? field.frame
            if !frame.isEmpty, region.height > 0,
               region.contains(CGPoint(x: frame.midX, y: frame.midY)),
               field.isHittable {
                return true
            }
            guard region.height > 24 else { continue }
            let dragUp = frame.isEmpty || frame.midY > region.midY
            let inset = min(16, region.height * 0.15)
            let startY = dragUp ? region.maxY - inset : region.minY + inset
            let travel = min(region.height * 0.65, max(24, abs(frame.midY - region.midY)))
            let endY = startY + (dragUp ? -travel : travel)
            let origin = app.coordinate(withNormalizedOffset: .zero)
            origin.withOffset(CGVector(dx: region.midX, dy: startY)).press(
                forDuration: 0.05,
                thenDragTo: origin.withOffset(CGVector(dx: region.midX, dy: endY)),
                withVelocity: .slow,
                thenHoldForDuration: 0.08
            )
            field.waitUntilFrameSettles()
        }
        return field.isHittable
    }

    /// Waits for the sheet to finish scrolling, then asserts that the field
    /// takes taps, that the docked actions do not cover it, and that it lies
    /// between the navigation bar and the keyboard. Where wrapped text plus
    /// padding is taller than the landscape slot, its bottom (the typed line
    /// and caret) must stay above the keyboard.
    private func assertInviteFieldReachable(
        _ field: XCUIElement,
        in app: XCUIApplication,
        context: String,
        allowTopClip: Bool,
        premeasured: InviteFieldMeasurement? = nil
    ) {
        var snapshot: InviteFieldMeasurement
        if let premeasured, premeasured.problem == nil {
            snapshot = premeasured
        } else {
            let deadline = Date().addingTimeInterval(6)
            snapshot = measureInviteField(field, in: app, allowTopClip: allowTopClip, checkHittable: true)
            var waited = false
            while snapshot.problem != nil, Date() < deadline {
                waited = true
                RunLoop.current.run(until: Date().addingTimeInterval(0.05))
                snapshot = measureInviteField(field, in: app, allowTopClip: allowTopClip, checkHittable: true)
            }
            if waited {
                field.waitUntilFrameSettles()
                snapshot = measureInviteField(field, in: app, allowTopClip: allowTopClip, checkHittable: true)
            }
        }
        if snapshot.problem != nil || isUITestEvidenceRequested() {
            attachScreenshot(named: "R55-AU14AU15-\(context)")
        }
        print("FIT|\(context)|field=\(snapshot.field)|actions=\(snapshot.actions)|region=\(snapshot.region)")
        if let finalProblem = snapshot.problem {
            XCTFail("\(context): \(finalProblem)")
        }
        XCTAssertEqual(snapshot.value, Self.malformedInvite, "\(context): the field shows the typed invite")
    }

    private func measureInviteField(
        _ field: XCUIElement,
        in app: XCUIApplication,
        allowTopClip: Bool,
        checkHittable: Bool
    ) -> InviteFieldMeasurement {
        guard let snap = UITestSnapshot.capture(app) else {
            return InviteFieldMeasurement(field: .zero, actions: .zero, region: .zero, value: nil, problem: "missing snapshot")
        }
        let region = keyboardFreeRegion(in: snap, app: app)
        let fieldSnap = roomInviteSnapshot(in: snap)
        let actionsSnap = snap.other(matching: "join-room-actions")
        let frame = fieldSnap?.frame ?? (field.exists ? field.frame : .zero)
        let actionsFrame = actionsSnap?.frame ?? .zero
        let value = (fieldSnap?.value as? String) ?? (field.exists ? field.value as? String : nil)
        let problem = inviteFieldProblem(
            field, frame: frame, actionsFrame: actionsFrame, region: region,
            allowTopClip: allowTopClip, checkHittable: checkHittable
        )
        return InviteFieldMeasurement(
            field: frame, actions: actionsFrame, region: region,
            value: value, problem: problem
        )
    }

    /// Says why the field is out of reach, or returns nil when it is not.
    private func inviteFieldProblem(
        _ field: XCUIElement,
        frame: CGRect,
        actionsFrame: CGRect,
        region: CGRect,
        allowTopClip: Bool,
        checkHittable: Bool
    ) -> String? {
        if frame.isEmpty { return "field missing" }
        if actionsFrame.isEmpty { return "join actions missing" }
        let covered = frame.intersection(actionsFrame).height
        if covered > Self.frameRoundingError { return "actions \(actionsFrame) cover \(covered) pt of field \(frame)" }
        let tolerance = region.insetBy(dx: -Self.frameRoundingError, dy: -Self.frameRoundingError)
        if !allowTopClip {
            if !tolerance.contains(frame) { return "field \(frame) outside \(region)" }
        } else {
            // Wrapped AX5 text plus field padding exceeds the short landscape slot:
            // at least a touch target of its bottom, where the typed line sits,
            // shows between the navigation bar and the keyboard.
            let shown = frame.maxY - max(frame.minY, region.minY)
            if frame.maxY > tolerance.maxY || shown < Self.minimumTouchTarget {
                return "typed line of field \(frame) hidden, region \(region)"
            }
        }
        if checkHittable && !field.isHittable { return "field \(frame) takes no taps" }
        return nil
    }

    private static let minimumTouchTarget: CGFloat = 44

    /// Drags the sheet content in the margin beside the field, in bounded
    /// strokes that stay inside the free region, until the field is in reach.
    /// Each stroke aims directly for the target alignment inside `region` so
    /// small adjustments converge in one stroke instead of oscillating.
    private func scrollBack(
        to field: XCUIElement, in app: XCUIApplication, allowTopClip: Bool
    ) -> InviteFieldMeasurement? {
        for attempt in 0..<Self.maximumScrollBackStrokes {
            let snapshot = measureInviteField(field, in: app, allowTopClip: allowTopClip, checkHittable: false)
            if snapshot.problem == nil {
                RunLoop.current.run(until: Date().addingTimeInterval(0.05))
                let confirmed = measureInviteField(field, in: app, allowTopClip: allowTopClip, checkHittable: true)
                if confirmed.problem == nil && confirmed.field == snapshot.field {
                    return confirmed
                }
                if attempt == 0 { continue }
            }
            let frame = snapshot.field
            let region = snapshot.region
            guard !frame.isEmpty, region.height > 0 else {
                RunLoop.current.run(until: Date().addingTimeInterval(0.05))
                continue
            }
            let targetDelta: CGFloat
            if allowTopClip && frame.height >= region.height {
                targetDelta = (region.maxY - 8) - frame.maxY
            } else {
                targetDelta = region.midY - frame.midY
            }
            let dragDown = targetDelta > 0
            let maxStroke = max(24, region.height * 0.7)
            let step = min(maxStroke, max(12, abs(targetDelta)))
            let origin = app.coordinate(withNormalizedOffset: .zero)
            let marginX = max(region.minX + 4, frame.minX - 18)
            let inset = min(12, region.height * 0.1)
            let startY = dragDown ? region.minY + inset : region.maxY - inset
            let start = origin.withOffset(CGVector(dx: marginX, dy: startY))
            let end = start.withOffset(CGVector(dx: 0, dy: dragDown ? step : -step))
            start.press(forDuration: 0.08, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.1)
            field.waitUntilFrameSettles()
        }
        return nil
    }

    private static let maximumScrollBackStrokes = 16

    /// From the bottom of the navigation bar to the top of the keyboard
    /// (including its input assistant bar when shown), or to the bottom of
    /// the window when no keyboard shows. Keyboard windows can live out of
    /// process (InputUI), so read keyboard geometry via `app.keyboards` when
    /// absent from the in-process snapshot.
    private func keyboardFreeRegion(in snap: UITestSnapshot, app: XCUIApplication) -> CGRect {
        let window = snap.windowFrame
        let top = snap.navigationBar(matching: "Join room")?.frame.maxY ?? window.minY
        var bottom = window.maxY
        let hasKeyboard: Bool
        if let keyboard = snap.first(type: .keyboard, where: { $0.frame.height > 0 && $0.frame.minY > top }) {
            hasKeyboard = true
            bottom = keyboard.frame.minY
        } else {
            let keyboard = app.keyboards.firstMatch
            let frame = keyboard.exists ? keyboard.frame : .zero
            hasKeyboard = frame.height > 0 && frame.minY > top
            if hasKeyboard { bottom = frame.minY }
        }
        if hasKeyboard {
            if let assistant = snap.first(type: .other, where: {
                ($0.identifier == "SystemInputAssistantView" || $0.label == "SystemInputAssistantView")
                    && $0.frame.height > 0 && $0.frame.minY > top
            }) {
                bottom = min(bottom, assistant.frame.minY)
            } else {
                let assistant = app.otherElements["SystemInputAssistantView"]
                let frame = assistant.exists ? assistant.frame : .zero
                if frame.height > 0 && frame.minY > top { bottom = min(bottom, frame.minY) }
            }
        }
        return CGRect(x: window.minX, y: top, width: window.width, height: max(0, bottom - top))
    }

    private func roomInviteSnapshot(in snap: UITestSnapshot) -> (any XCUIElementSnapshot)? {
        snap.first {
            $0.label == "Room invite" && ($0.elementType == .textView || $0.elementType == .textField)
        }
    }

    /// Sheet keyboard avoidance and ScrollViewReader scroll-to-field rely on
    /// standard keyboard transition animations.
    private func launchJoinApp(
        contentSize: String? = nil,
        environment: [String: String] = [:]
    ) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        return launchResetTestApplication(
            contentSize: contentSize,
            environment: environment,
            disableAnimations: false
        )
    }

    private func roomInviteField(in app: XCUIApplication) -> XCUIElement {
        let field = app.descendants(matching: .any)
            .matching(NSPredicate(
                format: "label == %@ AND (elementType == %d OR elementType == %d)",
                "Room invite",
                XCUIElement.ElementType.textView.rawValue,
                XCUIElement.ElementType.textField.rawValue
            ))
            .firstMatch
        XCTAssertTrue(field.waitQuickly(timeout: 5))
        return field
    }

    private func openJoinSheet(_ app: XCUIApplication) {
        app.openTodayNetwork()
        let join = app.buttons["Join with invite"]
        XCTAssertTrue(join.waitQuickly(timeout: 5))
        XCTAssertTrue(revealWholly(join, in: app))
        join.tap()
        XCTAssertTrue(app.navigationBars["Join room"].waitQuickly(timeout: 5))
    }

    /// The whole field lies between the navigation bar and the docked
    /// actions (and the keyboard), and its centre takes taps. Waits for the
    /// sheet to finish scrolling, then asserts once.
    private func assertInviteFieldVisible(
        _ field: XCUIElement, in app: XCUIApplication, context: String, screenshot name: String
    ) {
        let result = waitForSnapshot(timeout: 5, in: app) { snap -> (CGRect, CGRect)? in
            guard let fieldFrame = roomInviteSnapshot(in: snap)?.frame,
                  snap.other(matching: "join-room-actions") != nil else { return nil }
            let visible = unobscuredRegion(in: snap, app: app)
            return visible.contains(fieldFrame) ? (fieldFrame, visible) : nil
        }
        let finalSnap = result == nil ? UITestSnapshot.capture(app) : nil
        let fieldFrame = result?.0 ?? finalSnap.flatMap { roomInviteSnapshot(in: $0)?.frame } ?? .zero
        let visible = result?.1 ?? finalSnap.map { unobscuredRegion(in: $0, app: app) } ?? .zero
        let hittable = field.isHittable
        if !visible.contains(fieldFrame) || !hittable || isUITestEvidenceRequested() {
            attachScreenshot(named: name)
        }
        XCTAssertTrue(visible.contains(fieldFrame), "\(context): field \(fieldFrame) outside \(visible)")
        XCTAssertTrue(hittable, "\(context): the field takes taps")
    }

    /// The field's bottom edge lies between the navigation bar and the
    /// docked actions (and the keyboard). Use it where the whole field
    /// cannot fit. Waits for the sheet to stop scrolling, so a frame passing
    /// through the region mid-animation does not count.
    private func assertTypedLineVisible(
        _ field: XCUIElement, in app: XCUIApplication, context: String, screenshot name: String
    ) {
        field.waitUntilFrameSettles()
        guard let snap = UITestSnapshot.capture(app) else { return XCTFail("Missing snapshot") }
        XCTAssertNotNil(snap.other(matching: "join-room-actions"), "Missing the docked join actions")
        let fieldFrame = roomInviteSnapshot(in: snap)?.frame ?? .zero
        let visible = unobscuredRegion(in: snap, app: app)
        let bottom = fieldFrame.maxY
        let passed = bottom > visible.minY && bottom <= visible.maxY + Self.frameRoundingError
        if !passed || isUITestEvidenceRequested() {
            attachScreenshot(named: name)
        }
        XCTAssertGreaterThan(bottom, visible.minY, "\(context): field \(fieldFrame) bottom under the bar, \(visible)")
        XCTAssertLessThanOrEqual(
            bottom, visible.maxY + Self.frameRoundingError,
            "\(context): field \(fieldFrame) bottom under the dock, \(visible)"
        )
    }

    private func attachScreenshot(named name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    /// Frames on 3x screens carry floating-point error.
    private static let frameRoundingError: CGFloat = 0.001

    /// From the bottom of the navigation bar to the top of the docked
    /// actions or the keyboard, whichever is higher.
    private func unobscuredRegion(
        in snap: UITestSnapshot, app: XCUIApplication, hasKeyboard: Bool? = nil
    ) -> CGRect {
        let window = snap.windowFrame
        let top = snap.navigationBar(matching: "Join room")?.frame.maxY ?? window.minY
        var bottom = snap.other(matching: "join-room-actions")?.frame.minY ?? window.maxY
        if hasKeyboard != false {
            if let keyboard = snap.first(type: .keyboard, where: { $0.frame.height > 0 && $0.frame.minY > top }) {
                bottom = min(bottom, keyboard.frame.minY)
            } else {
                let keyboard = app.keyboards.firstMatch
                let frame = keyboard.exists ? keyboard.frame : .zero
                if frame.height > 0 && frame.minY > top { bottom = min(bottom, frame.minY) }
            }
        }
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
