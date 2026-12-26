import XCTest
import UIKit

@MainActor
final class PomodoroughAccessibilityUITests: XCTestCase {
    func testTimerProductionDivisionsAvoidCountdownAndActions() throws {
        continueAfterFailure = false
        let env = ProcessInfo.processInfo.environment
        let pose = env["TEST_RUNNER_POMODOROUGH_AP07_POSE"] ?? env["POMODOROUGH_AP07_POSE"]
        let category = env["TEST_RUNNER_POMODOROUGH_AP07_TEXT"] ?? env["POMODOROUGH_AP07_TEXT"] ?? "UICTContentSizeCategoryL"
        let app: XCUIApplication
        // The dial probe reads its launch environment once and changes VoiceOver grouping.
        invalidateSharedResetApp()
        if pose != nil {
            app = makeApplication()
            app.launchEnvironment["POMODOROUGH_UI_TEST_HINGE"] = "1"
            app.launchEnvironment["POMODOROUGH_UI_TEST_DIAL"] = "1"
            app.launchArguments += ["-UIPreferredContentSizeCategoryName", category]
            launchAndWaitForTimer(app)
        } else {
            app = launchResetTestApplication(
                contentSize: category,
                environment: [
                    "POMODOROUGH_UI_TEST_HINGE": "1",
                    "POMODOROUGH_UI_TEST_DIAL": "1",
                ]
            )
        }
        defer { invalidateSharedResetApp(app) }
        if let pose {
            let closedArea = app.frame.width * app.frame.height
            XCTAssertLessThan(app.frame.width, app.frame.height)
            print("AP07_READY Closed -> \(pose)")
            let unfolded = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                app.frame.width * app.frame.height > closedArea
            }, object: app)
            XCTAssertEqual(XCTWaiter().wait(for: [unfolded], timeout: 120), .completed)
        }
        try assertTimerAvoidsDivisions(app, pose: pose, state: "idle", actions: ["Start focus", "Skip to Short break"])
        app.buttons["Start focus"].tap()
        try assertTimerAvoidsDivisions(app, pose: pose, state: "running", actions: ["Pause", "Finish timer", "Cancel timer"])
        app.buttons["Pause"].tap()
        try assertTimerAvoidsDivisions(app, pose: pose, state: "paused", actions: ["Resume", "Finish timer", "Cancel timer"])
        app.buttons["Resume"].tap()
        XCTAssertTrue(app.buttons["Pause"].waitQuickly(timeout: 10))
        app.buttons["Finish timer"].tap()
        XCTAssertTrue(app.buttons["Start short break"].waitQuickly(timeout: 10))
        app.buttons["Skip to Focus"].tap()
        app.buttons["Start focus"].tap()
        app.buttons["Cancel timer"].tap()
        XCTAssertTrue(app.buttons["Start focus"].waitQuickly(timeout: 10))
    }

    private func assertTimerAvoidsDivisions(
        _ app: XCUIApplication, pose: String?, state: String, actions: [String]
    ) throws {
        let primary = app.buttons[actions[0]]
        XCTAssertTrue(primary.waitQuickly(timeout: 10))
        let probe = app.staticTexts["AP07-divisions"]
        XCTAssertTrue(probe.waitQuickly(timeout: 10), "Missing production geometry adapter")
        let expectedDivisions = pose == "Book"
        XCTAssertTrue(waitUntil(timeout: 15) {
            let value = probe.value as? String ?? ""
            return value.isEmpty != expectedDivisions && primary.isHittable
        })
        let divisions = try divisionFrames(probe.value as? String ?? "")
        XCTAssertEqual(!divisions.isEmpty, expectedDivisions)
        let countdown = app.staticTexts["AP08-countdown-digits"]
        XCTAssertTrue(countdown.waitQuickly(timeout: 10), "Measure rendered countdown, not accessibility substitute")
        // Report before asserting so a crossing still leaves measured frames.
        print("AP07_OBSERVED \(pose ?? "phone") \(state) divisions=\(divisions) countdown=\(countdown.frame) actions=\(actions.map { app.buttons[$0].frame })")
        attachNavigationEvidence("AP07-\(pose ?? "phone")-\(state)", in: app)
        for element in [countdown] + actions.map({ app.buttons[$0] }) {
            XCTAssertTrue(element.exists)
            XCTAssertGreaterThan(element.frame.width, 0)
            XCTAssertGreaterThan(element.frame.height, 0)
            for division in divisions {
                XCTAssertFalse(element.frame.intersects(division), "\(element.label) \(element.frame) crosses \(division)")
            }
        }
    }

    private func divisionFrames(_ value: String) throws -> [CGRect] {
        try value.split(separator: "|").map { row in
            let fields = row.split(separator: ",").compactMap { Double($0) }
            XCTAssertEqual(fields.count, 4)
            guard fields.count == 4 else { throw NSError(domain: "AP07-divisions", code: 1) }
            return CGRect(x: fields[0], y: fields[1], width: fields[2], height: fields[3])
        }
    }

    // R48-AP08: every secondary timer action renders in each timer state.
    // Contrast itself is pinned by SecondaryButtonContrastTests against the
    // actual fills (sky fallback, glass composites) in both appearances;
    // this test supplies the rendered-pixel evidence for Skip, Finish, and
    // Cancel on iOS 18 (fallback) and iOS 27 (glass), in dark/light via the
    // matrix, at standard and XXXL sizes via AP08_TEXT, with Increase
    // Contrast via the matrix. Reduce Motion behavior is unchanged.
    func testSecondaryButtonsRenderSkipFinishCancel() throws {
        continueAfterFailure = false
        let env = ProcessInfo.processInfo.environment
        let category = env["TEST_RUNNER_POMODOROUGH_AP08_TEXT"] ?? env["POMODOROUGH_AP08_TEXT"] ?? "UICTContentSizeCategoryL"
        let app = launchResetTestApplication(contentSize: category)
        try assertSecondaryVisible(app, labels: ["Skip to Short break"], name: "AP08-idle-Skip")
        app.buttons["Start focus"].tap()
        try assertSecondaryVisible(app, labels: ["Finish timer", "Cancel timer"], name: "AP08-running-Finish-Cancel")
        app.buttons["Pause"].tap()
        try assertSecondaryVisible(app, labels: ["Finish timer", "Cancel timer"], name: "AP08-paused-Finish-Cancel")
        app.buttons["Resume"].tap()
        XCTAssertTrue(app.buttons["Pause"].waitQuickly(timeout: 10))
        app.buttons["Finish timer"].tap()
        XCTAssertTrue(app.buttons["Start short break"].waitQuickly(timeout: 10))
        app.buttons["Skip to Focus"].tap()
        app.buttons["Start focus"].tap()
        app.buttons["Cancel timer"].tap()
        XCTAssertTrue(app.buttons["Start focus"].waitQuickly(timeout: 10))
    }

    private func assertSecondaryVisible(_ app: XCUIApplication, labels: [String], name: String) throws {
        for label in labels {
            let button = app.buttons[label]
            XCTAssertTrue(button.waitQuickly(timeout: 10), "Missing secondary \(label)")
            for _ in 0..<4 where button.exists && !button.isHittable {
                app.swipeUp()
            }
            XCTAssertTrue(button.isHittable, "Secondary not hittable \(label)")
            XCTAssertGreaterThan(button.frame.width, 0)
            XCTAssertGreaterThan(button.frame.height, 0)
        }
        print("AP08_OBSERVED \(name) frames=\(labels.map { app.buttons[$0].frame })")
        attachNavigationEvidence(name, in: app)
    }

    // XCTest has no Duo pose API. Run on a Closed Duo with
    // TEST_RUNNER_POMODOROUGH_DUO_POSE=Open (or Book), then select that
    // Device Hub pose after AP01_READY. A real display transition is required;
    // a timeout fails instead of treating a static unfolded launch as coverage.
    // The environment names the requested pose, not observed hinge state.
    // External evidence must verify Closed and the selected Open/Book pose,
    // then require this exact test to pass with zero skips in the xcresult.
    func testDuoClosedToUnfoldedKeepsNavigationReachable() throws {
        let pose = ProcessInfo.processInfo.environment["POMODOROUGH_DUO_POSE"]
        try XCTSkipUnless(pose == "Open" || pose == "Book", "Requires external Duo pose driver")
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        invalidateSharedResetApp()
        let app = makeApplication()
        defer { invalidateSharedResetApp(app) }
        launchAndWaitForTimer(app)
        let closedFrame = app.frame
        XCTAssertLessThan(closedFrame.width, closedFrame.height)
        assertPrimaryNavigationReachable(in: app)
        print("AP01_READY Closed -> \(pose ?? "") frame=\(closedFrame)")
        let unfolded = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            // XCTest can report the unfolded app in portrait coordinates.
            // Rotation alone preserves area; switching displays increases it.
            app.frame.width * app.frame.height > closedFrame.width * closedFrame.height
        }, object: app)
        XCTAssertEqual(XCTWaiter().wait(for: [unfolded], timeout: 120), .completed)
        print("AP01_UNFOLDED \(pose ?? "") frame=\(app.frame)")
        attachNavigationEvidence("AP01-\(pose ?? "")", in: app)
        assertPrimaryNavigationReachable(in: app)
    }

    func testPhoneLandscapeTimerChromeRestoresNavigationOnPortrait() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        let app = launchResetTestApplication(
            contentSize: "UICTContentSizeCategoryL",
            disableAnimations: false
        )
        defer { XCUIDevice.shared.orientation = .portrait }
        app.buttons["Start focus"].tap()
        XCTAssertTrue(app.buttons["Pause"].waitQuickly(timeout: 5))
        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(waitUntil(timeout: 10) {
            app.frame.width > app.frame.height && app.buttons["today.settings-button"].isHittable
        })
        XCTAssertTrue(revealWholly(app.buttons["Pause"], in: app))
        _ = toggleTimerPrimaryControl(expectedCurrent: "Pause", in: app)
        attachNavigationEvidence("AP01-phone-landscape", in: app)
        XCUIDevice.shared.orientation = .portrait
        XCTAssertTrue(waitUntil(timeout: 10) { app.frame.height > app.frame.width })
        assertPrimaryNavigationReachable(in: app)
        XCTAssertTrue(app.buttons["Resume"].exists)
    }

    func testPhoneLandscapeTimerTabSelectionShowsResponsiveCard() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        let app = launchResetTestApplication(
            contentSize: "UICTContentSizeCategoryL",
            disableAnimations: false
        )
        defer { XCUIDevice.shared.orientation = .portrait }
        var expectedControl = "Start focus"
        for route in ["Mountains", "Settings", "Mountains", "Settings"] {
            openTodayRoute(route, in: app)
            XCUIDevice.shared.orientation = .landscapeLeft
            XCTAssertTrue(waitUntil(timeout: 10) { app.frame.width > app.frame.height })
            returnToToday(from: route, in: app)
            expectedControl = toggleTimerPrimaryControl(expectedCurrent: expectedControl, in: app)
            XCUIDevice.shared.orientation = .portrait
            let portraitReady = waitForSnapshot(timeout: 10, in: app) { snap in
                snap.frame.height > snap.frame.width
                    && snap.button(matching: "today.settings-button") != nil
                    && snap.button(matching: "today.mountains-strip") != nil
                    ? true : nil
            }
            XCTAssertEqual(portraitReady, true, "Portrait chrome must return after \(route)")
        }
        attachNavigationEvidence("IOS18-01-portrait-after-landscape-tab-selection", in: app)
    }

    private func openTodayRoute(_ route: String, in app: XCUIApplication) {
        if route == "Settings" {
            app.openTodaySettings()
            return
        }
        let strip = app.buttons["today.mountains-strip"]
        XCTAssertTrue(waitUntilHittable(strip, in: app, timeout: 10))
        strip.tap()
        XCTAssertTrue(app.navigationBars["Mountains"].waitQuickly(timeout: 10))
    }

    private func returnToToday(from route: String, in app: XCUIApplication) {
        if route == "Settings" {
            let done = app.buttons["Done"]
            XCTAssertTrue(waitUntilHittable(done, in: app, timeout: 10))
            done.tap()
        } else {
            let back = app.navigationBars["Mountains"].buttons.firstMatch
            XCTAssertTrue(waitUntilHittable(back, in: app, timeout: 10))
            back.tap()
        }
        XCTAssertTrue(app.buttons["today.settings-button"].waitQuickly(timeout: 10))
    }

    /// Proves the main thread still serves input: the tapped control must
    /// turn into its successor.
    private func toggleTimerPrimaryControl(
        expectedCurrent: String, in app: XCUIApplication, snapshot: UITestSnapshot? = nil
    ) -> String {
        let successors = [("Start focus", "Pause"), ("Pause", "Resume"), ("Resume", "Pause")]
        let snap = snapshot ?? UITestSnapshot.capture(app)
        let pair: (String, String)? =
            successors.first(where: { $0.0 == expectedCurrent && (snap?.button(matching: $0.0) != nil) })
            ?? successors.first(where: { $0.0 != expectedCurrent && (snap?.button(matching: $0.0) != nil) })
            ?? successors.first(where: { app.buttons[$0.0].exists })
        guard let (current, successor) = pair else {
            XCTFail("Today shows no primary control")
            return expectedCurrent
        }
        for _ in 0..<2 {
            let control = app.buttons[current]
            _ = revealWholly(control, in: app)
            control.tap()
            if app.buttons[successor].waitQuickly(timeout: 5) { return successor }
        }
        XCTFail("\(current) must become \(successor)")
        return successor
    }

    private func assertPrimaryNavigationReachable(in app: XCUIApplication) {
        XCTAssertTrue(app.buttons["today.settings-button"].waitQuickly(timeout: 5))
        XCTAssertTrue(app.buttons["today.mountains-strip"].waitQuickly(timeout: 5))
        app.buttons["today.mountains-strip"].tap()
        XCTAssertTrue(app.navigationBars["Mountains"].waitQuickly(timeout: 5))
        app.navigationBars["Mountains"].buttons.firstMatch.tap()
        XCTAssertTrue(app.buttons["today.settings-button"].waitQuickly(timeout: 5))

        app.openTodayAccount()
        app.navigationBars["Account"].buttons.firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitQuickly(timeout: 5))
        let syncLink = app.buttons["Sync & rooms"].firstMatch
        for _ in 0..<6 where !isElementHittable(syncLink) { app.swipeUp() }
        XCTAssertTrue(waitUntilHittable(syncLink, in: app, timeout: 5))
        syncLink.tap()
        XCTAssertTrue(app.navigationBars["Sync"].waitQuickly(timeout: 5))
        app.navigationBars["Sync"].buttons.firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitQuickly(timeout: 5))
        app.buttons["Done"].tap()
        waitForDisappearance(of: app.navigationBars["Settings"], timeout: 5)
    }

    private func attachNavigationEvidence(
        _ name: String, in app: XCUIApplication, includeHierarchy: Bool = true, force: Bool = false
    ) {
        guard force || isUITestEvidenceRequested() else { return }
        let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        screenshot.name = name
        screenshot.lifetime = .keepAlways
        add(screenshot)
        guard includeHierarchy else { return }
        let hierarchy = XCTAttachment(string: app.debugDescription)
        hierarchy.name = "\(name)-hierarchy"
        hierarchy.lifetime = .keepAlways
        add(hierarchy)
    }

    func testCreatingFocusTaskReturnsToIdleTimer() {
        continueAfterFailure = false
        let app = launchResetTestApplication()
        planTodayTask(named: "Prepare slides", in: app)
        XCTAssertTrue(app.buttons["Start focus"].exists)
    }

    func testMiniTimerFollowsActiveFocusAcrossTabs() {
        continueAfterFailure = false
        let app = launchResetTestApplication()
        startTypedFocus(named: "Prepare slides", in: app)
        XCTAssertTrue(app.buttons["Pause"].waitForExistence(timeout: 5))
        attachNavigationEvidence("focus-deadline", in: app, includeHierarchy: false, force: true)
        let clock = app.buttons["miniTimer.clock"]
        XCTAssertFalse(clock.exists)
        let strip = app.buttons["today.mountains-strip"]
        waitForHittable(strip, in: app, timeout: 5)
        strip.tap()
        XCTAssertTrue(app.navigationBars["Mountains"].waitQuickly(timeout: 5))
        XCTAssertTrue(clock.waitForExistence(timeout: 5))
        XCTAssertTrue(clock.label.contains("Prepare slides"))
        attachNavigationEvidence("mini-focus", in: app, includeHierarchy: false, force: true)
        app.buttons["miniTimer.toggle"].tap()
        XCTAssertTrue(waitUntil(timeout: 5) { app.buttons["miniTimer.toggle"].label == "Resume" })
        app.buttons["miniTimer.toggle"].tap()
        XCTAssertTrue(waitUntil(timeout: 5) { app.buttons["miniTimer.toggle"].label == "Pause" })
        clock.tap()
        XCTAssertTrue(app.buttons["Pause"].waitForExistence(timeout: 5))
        XCTAssertFalse(clock.exists)
    }

    private func planTodayTask(named title: String, in app: XCUIApplication) {
        let field = app.textFields["typed-start-field"]
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        XCTAssertTrue(revealWholly(field, in: app))
        field.tap()
        field.typeText("+ \(title)")
        let submit = app.buttons["Run typed command"]
        XCTAssertTrue(submit.waitQuickly(timeout: 5))
        submit.tap()
        XCTAssertTrue(app.buttons[title].waitQuickly(timeout: 5))
    }

    private func startTypedFocus(named title: String, in app: XCUIApplication) {
        let field = app.textFields["typed-start-field"]
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        XCTAssertTrue(revealWholly(field, in: app))
        field.tap()
        field.typeText(title)
        let submit = app.buttons["Run typed command"]
        XCTAssertTrue(submit.waitQuickly(timeout: 5))
        submit.tap()
    }

    func testVoiceOverUsesOneElementPerTimerTaskAndPhaseControl() {
        continueAfterFailure = false
        let app = launchResetTestApplication()

        if let snap = UITestSnapshot.capture(app) {
            XCTAssertEqual(snap.all { $0.label == "Focus timer" }.count, 1)
            XCTAssertNotNil(snap.button(matching: "Start focus"))
            XCTAssertEqual(snap.all(type: .button) { $0.identifier == "today.settings-button" }.count, 1)
            XCTAssertEqual(snap.all(type: .button) { $0.identifier == "today.mountains-strip" }.count, 1)
            XCTAssertEqual(snap.all { $0.identifier == "typed-start-field" }.count, 1)
        } else {
            XCTFail("Missing Today snapshot")
        }

        app.openTodaySettings()
        let patternSnap = waitForSnapshot(timeout: 5, in: app) { snap in
            snap.button(matching: "Focus") != nil ? snap : nil
        }
        guard let patternSnap else { return XCTFail("Missing Settings pattern snapshot") }
        assertPhaseControls(label: "Focus", value: "25 minutes", in: patternSnap)
        assertPhaseControls(label: "Short break", value: "5 minutes", in: patternSnap)
        assertPhaseControls(label: "Long break", value: "15 minutes", in: patternSnap)
        app.buttons["Done"].tap()
        waitForDisappearance(of: app.navigationBars["Settings"], timeout: 5)
    }

    // R55-AU03: an unselected phase row has a clear fill; its frame reaches
    // the stepper and the empty part between the phase name and the stepper
    // selects it across the row's full height.
    func testPhaseRowFrameAndTapsAcrossEdges() {
        continueAfterFailure = false
        let app = launchResetTestApplication()
        let (phase, stepper) = openLongBreakRow(app)
        let row = phase.frame, step = stepper.frame
        XCTAssertGreaterThanOrEqual(row.maxX, step.minX - step.width, "row \(row) stops short of the stepper \(step)")
        XCTAssertLessThanOrEqual(row.maxX, step.minX, "row \(row) overlaps the stepper \(step)")
        XCTAssertGreaterThanOrEqual(row.height, 44, "touch target \(row)")

        let shot = app.screenshot()
        guard let indicator = try? RenderedPixels.rowRuns(
            atY: row.midY, from: row.minX, to: step.minX,
            of: shot, app: app, matching: isSteel
        ).first, let rows = try? RenderedPixels.columnRun(
            atX: (indicator.lowerBound + indicator.upperBound) / 2, throughY: row.midY,
            of: shot, app: app, matching: isSteel
        ) else {
            return XCTFail("no steel indicator drawn in \(row)")
        }

        let focus = app.buttons.matching(NSPredicate(format: "label == %@", "Focus")).firstMatch
        for fraction: CGFloat in [0.5, 0.06, 0.94] {
            XCTAssertFalse(phase.isSelected)
            let target = CGPoint(
                x: indicator.lowerBound + (step.minX - indicator.lowerBound) * 0.85,
                y: rows.lowerBound + (rows.upperBound - rows.lowerBound) * fraction
            )
            tap(phase, atAppPoint: target)
            XCTAssertTrue(
                waitForSelection(phase),
                "tap at \(target) (fraction \(fraction)) between \(row) and \(step) did not select the phase"
            )
            focus.tap()
            XCTAssertTrue(waitUntil(timeout: 3) { !phase.isSelected })
        }
    }

    /// Opens the Pattern tab and brings the unselected Long break row and
    /// its stepper wholly on screen.
    private func openLongBreakRow(_ app: XCUIApplication) -> (phase: XCUIElement, stepper: XCUIElement) {
        app.buttons["Settings"].tap()
        let phase = app.buttons.matching(NSPredicate(format: "label == %@", "Long break")).firstMatch
        let stepper = app.buttons["Reduce Long break duration"]
        XCTAssertTrue(phase.waitQuickly(timeout: 5))
        XCTAssertTrue(revealWholly(phase, in: app), "Long break row is not on screen: \(phase.frame)")
        XCTAssertTrue(stepper.exists)
        return (phase, stepper)
    }

    private func waitForSelection(_ element: XCUIElement) -> Bool {
        waitUntil(timeout: 3) { element.isSelected }
    }

    func testTimerControlsFitAboveTabsWithoutScrolling() {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        let app = launchResetTestApplication(contentSize: "UICTContentSizeCategoryL")
        defer { XCUIDevice.shared.orientation = .portrait }
        guard let initial = waitForSnapshot(timeout: 5, in: app, { snap in
            snap.button(matching: "Start focus") != nil ? snap : nil
        }) else {
            return XCTFail("Missing Today screen")
        }
        let portraitAppFrame = initial.windowFrame

        assertButtonsFit(["Start focus", "Skip to Short break"], portraitAppFrame: portraitAppFrame, in: app)
        app.buttons["Skip to Short break"].tap()
        assertButtonsFit(["Start short break", "Skip to Focus"], portraitAppFrame: portraitAppFrame, in: app)
        app.buttons["Skip to Focus"].tap()
        assertButtonsFit(["Start focus"], portraitAppFrame: portraitAppFrame, in: app)
        app.openTodaySettings()
        XCTAssertTrue(app.buttons["Long break"].waitQuickly(timeout: 10))
        app.buttons["Long break"].tap()
        app.buttons["Done"].tap()
        assertButtonsFit(["Start long break", "Skip to Focus"], portraitAppFrame: portraitAppFrame, in: app)
        app.buttons["Skip to Focus"].tap()
        assertButtonsFit(["Start focus", "Skip to Short break"], portraitAppFrame: portraitAppFrame, in: app)
        app.buttons["Start focus"].tap()
        assertButtonsFit(["Pause", "Finish timer", "Cancel timer"], portraitAppFrame: portraitAppFrame, in: app)
        app.buttons["Pause"].tap()
        assertButtonsFit(["Resume", "Finish timer", "Cancel timer"], portraitAppFrame: portraitAppFrame, in: app)

        XCUIDevice.shared.orientation = .landscapeLeft
        let landscapeReady = waitForSnapshot(timeout: 5, in: app) { snap -> CGRect? in
            guard snap.frame.width > snap.frame.height,
                  let resume = snap.button(matching: "Resume"),
                  resume.frame.height > 0 else { return nil }
            return snap.windowFrame
        }
        XCTAssertNotNil(landscapeReady)
        XCTAssertTrue(revealWholly(app.buttons["Finish timer"], in: app))
        assertButtonsFit(["Resume", "Finish timer", "Cancel timer"], usePortraitFrame: false, portraitAppFrame: portraitAppFrame, in: app)
        XCUIDevice.shared.orientation = .portrait
        XCTAssertNotNil(waitForSnapshot(timeout: 5, in: app) { snap in
            snap.frame.height > snap.frame.width && snap.button(matching: "Resume") != nil ? true : nil
        })
        assertButtonsFit(["Resume"], portraitAppFrame: portraitAppFrame, in: app)
    }

    private func assertButtonsFit(
        _ labels: [String],
        usePortraitFrame: Bool = true,
        portraitAppFrame: CGRect,
        in app: XCUIApplication
    ) {
        let minHeight: CGFloat = {
            if #available(iOS 27, *) { return 43.5 }
            if #available(iOS 26, *) { return 18 }
            return 43.5
        }()
        let matched = waitForSnapshot(timeout: 10, in: app) { snap -> (CGRect, [(String, CGRect)])? in
            var pairs: [(String, CGRect)] = []
            for label in labels {
                let candidates = snap.all(type: .button) { $0.label.contains(label) }
                guard let best = candidates.max(by: { $0.frame.height < $1.frame.height }),
                      best.frame.width > 0, best.frame.height >= minHeight else { return nil }
                pairs.append((label, best.frame))
            }
            return (snap.windowFrame, pairs)
        }
        guard let (bounds, pairs) = matched else {
            attachNavigationEvidence("short-buttons-\(labels.joined(separator: "-"))", in: app, includeHierarchy: false, force: true)
            return XCTFail("Buttons did not settle with height >= \(minHeight): \(labels)")
        }
        let frameBounds = usePortraitFrame ? portraitAppFrame : bounds
        for (label, buttonFrame) in pairs {
            XCTAssertGreaterThanOrEqual(buttonFrame.height, minHeight, "\(label) height \(buttonFrame)")
            XCTAssertGreaterThanOrEqual(buttonFrame.minX, 0)
            XCTAssertLessThanOrEqual(buttonFrame.maxX, frameBounds.width)
            XCTAssertTrue(frameBounds.contains(buttonFrame), "\(label) escapes app frame: \(buttonFrame) in \(frameBounds)")
        }
    }

    func testAccessibilityExtraExtraExtraLargeKeepsCoreTasksReachable() {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        let app = launchResetTestApplication(contentSize: "UICTContentSizeCategoryAccessibilityXXXL")

        XCTAssertTrue(app.staticTexts["Today"].exists)
        attachNavigationEvidence("AP10-XXXL-before-scroll", in: app)
        _ = revealAccessibleTimerControl("Start focus", in: app)
        XCTAssertTrue(app.buttons["Start focus"].isHittable)
        exerciseAccessibleTimer(in: app)

        let field = app.textFields["typed-start-field"]
        XCTAssertTrue(field.waitQuickly(timeout: 5))

        app.openTodaySettings()
        let patternSnap = waitForSnapshot(timeout: 5, in: app) { snap in
            snap.first { $0.label == "Focus duration" } != nil ? snap : nil
        }
        let focusDuration = patternSnap?.first { $0.label == "Focus duration" }
        XCTAssertEqual(focusDuration?.value as? String, "25 minutes")
        XCTAssertNotNil(patternSnap?.button(matching: "Reduce Focus duration"))
        XCTAssertNotNil(patternSnap?.button(matching: "Increase Focus duration"))
        app.buttons["Done"].tap()
        waitForDisappearance(of: app.navigationBars["Settings"], timeout: 5)
    }

    private func exerciseAccessibleTimer(in app: XCUIApplication) {
        let actions = [
            ("Start focus", "Focus timer", "Running"),
            ("Pause", "Focus timer", "Paused"),
            ("Resume", "Focus timer", "Running"),
            ("Finish timer", "Short break timer", "Idle"),
            ("Skip to Focus", "Focus timer", "Idle"),
            ("Start focus", "Focus timer", "Running"),
            ("Cancel timer", "Focus timer", "Idle"),
        ]
        var cachedViewport: CGRect?
        let origin = app.coordinate(withNormalizedOffset: .zero)
        for (action, timer, status) in actions {
            let revealed = revealAccessibleTimerControl(action, in: app, viewport: cachedViewport)
            cachedViewport = revealed.viewport
            // A physical tap at the visible control, without XCTest auto-scroll.
            let tapFrame = revealed.frame
            if tapFrame.isEmpty {
                app.buttons[action].coordinate(withNormalizedOffset: .init(dx: 0.5, dy: 0.5)).tap()
            } else {
                origin.withOffset(.init(dx: tapFrame.midX, dy: tapFrame.midY)).tap()
            }
            let delivered = waitForSnapshot(timeout: 15, in: app) { snap in
                let value = snap.first { $0.label == timer }?.value as? String
                return value?.hasSuffix(status) == true ? true : nil
            } == true
            print("AP10_TAP action=\(action) frame=\(tapFrame) delivered=\(delivered)")
            if !delivered {
                attachNavigationEvidence("AP10-tap-noop-\(action)", in: app, force: true)
            }
            XCTAssertTrue(delivered, "\(action) must produce \(timer), \(status)")
        }
        guard let finalSnap = UITestSnapshot.capture(app) else { return XCTFail("Missing final snapshot") }
        let progress = finalSnap.first { $0.label == "Pomodoro progress" }
        XCTAssertEqual(progress?.value as? String,
                       "3 sessions until a long break, 1 completed today",
                       "Finish records one focus; Cancel must not complete another")
        XCTAssertNil(finalSnap.button(matching: "Pause"))
        XCTAssertNil(finalSnap.button(matching: "Resume"))
        attachNavigationEvidence("AP10-XXXL-cancelled", in: app)
    }

    private func accessibleTimerViewport(in app: XCUIApplication, from existing: UITestSnapshot? = nil) -> CGRect {
        guard let snap = existing ?? UITestSnapshot.capture(app),
              let scroll = snap.first(type: .scrollView) else {
            XCTFail("Missing Today scroll view")
            return .zero
        }
        let viewport = scroll.frame.intersection(snap.windowFrame)
        print("AP10_VIEWPORT scroll=\(scroll.frame) window=\(snap.windowFrame) viewport=\(viewport)")
        return viewport
    }

    /// R54-AU05: at accessibility text sizes the primary control (Start, Pause
    /// or Resume) is docked above the tab bar, outside the scrolling card.
    /// The card is readable only above the dock.
    private func primaryControlDockFrame(in app: XCUIApplication) -> CGRect? {
        let dock = app.otherElements["timer-primary-control-dock"]
        return dock.exists ? dock.frame : nil
    }

    /// A docked control is visible without scrolling and never moves.
    /// Membership is read from the dock's subtree, not its frame: on a short
    /// phone a card control scrolled behind the dock also lies inside the
    /// dock frame, and treating it as docked skipped the scroll it needs.
    private func isDocked(_ control: XCUIElement, in app: XCUIApplication) -> Bool {
        let dock = app.otherElements["timer-primary-control-dock"]
        guard dock.exists, control.exists else { return false }
        return dock.descendants(matching: control.elementType)
            .matching(NSPredicate(format: "label == %@", control.label)).firstMatch.exists
    }

    @discardableResult
    private func revealAccessibleTimerControl(
        _ label: String, in app: XCUIApplication, viewport initialViewport: CGRect? = nil
    ) -> (viewport: CGRect?, frame: CGRect) {
        let first = waitForSnapshot(timeout: 5, in: app) { snap -> (UITestSnapshot, any XCUIElementSnapshot)? in
            snap.button(matching: label).map { (snap, $0) }
        }
        guard let (firstSnap, firstButton) = first else {
            XCTFail("Missing \(label)")
            return (initialViewport, .zero)
        }
        if let dock = firstSnap.other(matching: "timer-primary-control-dock"),
           firstSnap.hasSubtree(in: dock, type: .button, matching: label) {
            return (initialViewport, firstButton.frame)
        }
        // XXXL needs scrolling on short phones and unfolded Duo. Gestures
        // stay inside measured content, clear of navigation and tab/rail
        // chrome; never shrink the user's text.
        var viewport = initialViewport ?? accessibleTimerViewport(in: app, from: firstSnap)
        XCTAssertGreaterThan(viewport.height, 0)
        XCTAssertGreaterThan(viewport.width, 0)
        var moved = false
        var before = firstButton.frame
        let button = app.buttons[label]
        let scroll = app.scrollViews.firstMatch
        var lastDragMoved = true
        for attempt in 0..<8 {
            if attempt > 0 { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05)) }
            let frame = settledControlFrame(label: label, button: button, in: app)
            let inside = frame.minX >= viewport.minX && frame.maxX <= viewport.maxX
                && frame.minY >= viewport.minY && frame.maxY <= viewport.maxY
            if inside && button.isHittable { return (viewport, frame) }
            let below = frame.midY >= viewport.midY
            let method = lastDragMoved || !scroll.exists ? "drag" : "element-swipe"
            if method == "drag" {
                dragTimerContent(app, within: viewport, up: below)
            } else if below { scroll.swipeUp() } else { scroll.swipeDown() }
            let afterSnap = UITestSnapshot.capture(app)
            let after = afterSnap?.button(matching: label)?.frame ?? button.frame
            let didMove = abs(after.minX - before.minX) > 0.5 || abs(after.minY - before.minY) > 0.5
            if !didMove { viewport = accessibleTimerViewport(in: app, from: afterSnap) }
            lastDragMoved = method == "drag" ? didMove : true
            moved = moved || didMove
            print("AP10_GESTURE label=\(label) attempt=\(attempt) method=\(method) before=\(before) after=\(after) moved=\(didMove) viewport=\(viewport)")
            before = after
        }
        attachNavigationEvidence("AP10-unreachable-\(label)", in: app, force: true)
        if moved {
            XCTFail("\(label) not fully visible and hittable after bounded content scrolling")
        } else {
            XCTFail("AP10 gesture delivery failure: content did not move after 8 synthesized gestures for \(label). Infra/adapter blocker, not proof the control is unreachable.")
        }
        return (viewport, before)
    }

    /// Waits for a control's spring transition to settle before tapping its frame.
    private func settledControlFrame(label: String, button: XCUIElement, in app: XCUIApplication) -> CGRect {
        var previous = UITestSnapshot.capture(app)?.button(matching: label)?.frame ?? button.frame
        for _ in 0..<12 {
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.06))
            let next = UITestSnapshot.capture(app)?.button(matching: label)?.frame ?? button.frame
            if !next.isEmpty,
               abs(next.minX - previous.minX) < 0.5,
               abs(next.minY - previous.minY) < 0.5,
               abs(next.height - previous.height) < 0.5 {
                return next
            }
            previous = next
        }
        return previous
    }

    /// Drags the timer card by 55% of the viewport in the side gutter, using
    /// press-drag-hold clear of the countdown so SE iOS 18 moves cleanly.
    /// The hold before release stops momentum, so each step is bounded.
    private func dragTimerContent(_ app: XCUIApplication, within viewport: CGRect, up: Bool) {
        let origin = app.coordinate(withNormalizedOffset: .zero)
        let gutterX = viewport.minX + viewport.width * 0.06
        let half = viewport.height * 0.55 / 2 * (up ? 1 : -1)
        let start = origin.withOffset(.init(dx: gutterX, dy: viewport.midY + half))
        let end = origin.withOffset(.init(dx: gutterX, dy: viewport.midY - half))
        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: XCUIGestureVelocity(rawValue: 350), thenHoldForDuration: 0.12)
    }

    func testEveryPrimaryRouteExposesAccountAndNetworkHierarchy() {
        continueAfterFailure = false
        let app = launchResetTestApplication()

        app.openTodayAccount()
        let timerAlertLimits = app.descendants(matching: .any)["account.timer-alert-limits"]
        scrollIntoHierarchy(timerAlertLimits, in: app)
        XCTAssertTrue(timerAlertLimits.exists, "Missing timer alert limits in Account")
        app.navigationBars["Account"].buttons.firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitQuickly(timeout: 5))

        let syncLink = app.buttons["Sync & rooms"].firstMatch
        for _ in 0..<8 where !isElementHittable(syncLink) { app.swipeUp() }
        XCTAssertTrue(waitUntilHittable(syncLink, in: app, timeout: 5))
        syncLink.tap()
        XCTAssertTrue(app.navigationBars["Sync"].waitQuickly(timeout: 5))
        app.navigationBars["Sync"].buttons.firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitQuickly(timeout: 5))
        app.buttons["Done"].tap()
        waitForDisappearance(of: app.navigationBars["Settings"], timeout: 5)

        let strip = app.buttons["today.mountains-strip"]
        XCTAssertTrue(waitUntilHittable(strip, in: app, timeout: 5))
        strip.tap()
        XCTAssertTrue(app.navigationBars["Mountains"].waitQuickly(timeout: 5))
        app.navigationBars["Mountains"].buttons.firstMatch.tap()
        XCTAssertTrue(app.buttons["today.settings-button"].waitQuickly(timeout: 5))
    }

    func testForcedRTLTestConfigurationMirrorsAndKeepsEnglishRoutesReachable() {
        continueAfterFailure = false
        invalidateSharedResetApp()
        let app = makeApplication()
        defer { invalidateSharedResetApp(app) }
        app.launchArguments += [
            "-NSForceRightToLeftWritingDirection", "YES",
            "-AppleTextDirection", "YES",
        ]
        app.launch()

        XCTAssertTrue(app.buttons["today.settings-button"].waitQuickly(timeout: 10))
        XCTAssertTrue(app.buttons["today.mountains-strip"].exists)
        XCTAssertTrue(app.buttons["Start focus"].exists)
        let header = app.staticTexts["Today"].firstMatch
        XCTAssertTrue(header.waitQuickly(timeout: 5))
        XCTAssertGreaterThan(header.frame.midX, app.buttons["today.settings-button"].frame.midX)
    }

    func testTaskDeleteTargetEdgesAndCorners() {
        assertTaskDeleteTargetPerimeter(contentSize: "UICTContentSizeCategoryL")
    }

    func testTaskDeleteTargetEdgesAndCornersAtAccessibilityXXXL() {
        assertTaskDeleteTargetPerimeter(contentSize: "UICTContentSizeCategoryAccessibilityXXXL")
    }

    private func assertTaskDeleteTargetPerimeter(contentSize: String) {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        let titles = ["AP03 target", "AP03 neighbor"]
        let app = launchResetTestApplication(
            contentSize: contentSize,
            environment: ["POMODOROUGH_UI_TEST_SEED": uiTestSeedJSON(tasks: titles)]
        )
        let perimeter: [CGVector] = [
            .init(dx: 0.05, dy: 0.05), .init(dx: 0.5, dy: 0.05),
            .init(dx: 0.95, dy: 0.05), .init(dx: 0.95, dy: 0.5),
            .init(dx: 0.95, dy: 0.95), .init(dx: 0.5, dy: 0.95),
            .init(dx: 0.05, dy: 0.95), .init(dx: 0.05, dy: 0.5),
        ]
        guard let todaySnap = waitForSnapshot(timeout: 5, in: app, { snap in
            snap.first(type: .scrollView) != nil ? snap : nil
        }), let scrollFrame = todaySnap.first(type: .scrollView)?.frame else {
            return XCTFail("Today screen did not settle")
        }
        let visibleTop = scrollFrame.minY
        let visibleBottom = min(scrollFrame.maxY, todaySnap.windowFrame.maxY)
        let scrollHeight = scrollFrame.height
        let half = perimeter.count / 2
        for (titleIndex, title) in titles.enumerated() {
            let slice = titleIndex == 0 ? perimeter[..<half] : perimeter[half...]
            var buttonFrame = revealTaskDeleteButton(
                named: title, visibleTop: visibleTop, visibleBottom: visibleBottom,
                scrollHeight: scrollHeight, in: app
            )
            for (offset, point) in slice.enumerated() {
                if offset > 0 && !(buttonFrame.minY > visibleTop && buttonFrame.maxY < visibleBottom) {
                    buttonFrame = revealTaskDeleteButton(
                        named: title, visibleTop: visibleTop, visibleBottom: visibleBottom,
                        scrollHeight: scrollHeight, in: app
                    )
                }
                buttonFrame = assertTaskDeleteTap(
                    point, named: title, frame: buttonFrame, in: app,
                    attachEvidence: titleIndex == 0 && offset == 0
                )
            }
        }
        app.terminate()
        app.launchArguments = [
            "-AppleLanguages", "(en)",
            "-AppleLocale", "en_US",
            "-UIPreferredContentSizeCategoryName", contentSize,
        ]
        app.launchEnvironment["POMODOROUGH_UI_TEST_RESET"] = nil
        app.launchEnvironment["POMODOROUGH_UI_TEST_SEED"] = nil
        launchAndWaitForTimer(app)
        for title in titles {
            _ = revealTaskDeleteButton(
                named: title, visibleTop: visibleTop, visibleBottom: visibleBottom,
                scrollHeight: scrollHeight, in: app
            )
            XCTAssertTrue(app.buttons[title].exists)
        }
    }

    @discardableResult
    private func revealTaskDeleteButton(
        named title: String,
        visibleTop: CGFloat,
        visibleBottom: CGFloat,
        scrollHeight: CGFloat,
        in app: XCUIApplication
    ) -> CGRect {
        let row = app.buttons[title]
        let deleteID = "More actions, \(title)"
        let button = app.buttons[deleteID]
        let scroll = app.scrollViews.firstMatch
        let midVisibleY = (visibleTop + visibleBottom) / 2
        for _ in 0..<14 {
            if !button.exists, row.exists, row.isHittable {
                row.tap()
                RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
            }
            let matches = UITestSnapshot.capture(app)?.all(type: .button) {
                $0.identifier == deleteID || $0.label == deleteID
            } ?? []
            let frame = matches.first?.frame ?? .zero
            if frame.minY > visibleTop && frame.maxY < visibleBottom && button.isHittable {
                XCTAssertEqual(matches.count, 1)
                return frame
            }
            let targetFrame = frame != .zero ? frame : (row.exists ? row.frame : .zero)
            let scrollUp = targetFrame == .zero || targetFrame.minY > visibleTop
            let distance = targetFrame == .zero
                ? scrollHeight * 0.55
                : min(scrollHeight * 0.55, max(scrollHeight * 0.25, abs(targetFrame.midY - midVisibleY)))
            let start = scroll.coordinate(withNormalizedOffset: .init(dx: 0.5, dy: scrollUp ? 0.72 : 0.28))
            start.press(
                forDuration: 0.02,
                thenDragTo: start.withOffset(.init(dx: 0, dy: (scrollUp ? -1 : 1) * distance)),
                withVelocity: .fast,
                thenHoldForDuration: 0.05
            )
        }
        XCTFail("Task delete button not fully visible: \(title)")
        return .zero
    }

    private func assertTaskDeleteTap(
        _ point: CGVector, named title: String, frame: CGRect, in app: XCUIApplication, attachEvidence: Bool = false
    ) -> CGRect {
        let width = max(44, frame.width)
        let height = max(44, frame.height)
        let location = CGVector(dx: frame.midX + (point.dx - 0.5) * width,
                                dy: frame.midY + (point.dy - 0.5) * height)
        print("AP03 title=\(title) frame=\(frame) tap=\(location)")
        app.coordinate(withNormalizedOffset: .zero).withOffset(location).tap()
        let deleteAction = app.buttons["Delete"]
        XCTAssertTrue(deleteAction.waitQuickly(timeout: 5), "Perimeter tap missed \(title) menu at \(point)")
        deleteAction.tap()
        let deleted = waitForSnapshot(timeout: 5, in: app) { snap in
            snap.button(matching: "Undo") != nil
                && snap.staticText(matching: "Deleted “\(title)”") != nil ? true : nil
        } == true
        XCTAssertTrue(deleted, "Perimeter tap missed \(title) at \(point)")
        if attachEvidence && isUITestEvidenceRequested() {
            let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            attachment.name = "AP03-\(title)-\(point.dx)-\(point.dy)"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        app.buttons["Undo"].tap()
        let deleteID = "More actions, \(title)"
        let restored = waitForSnapshot(timeout: 5, in: app) { snap in
            snap.button(matching: "Undo") == nil && snap.button(matching: title) != nil ? snap : nil
        }
        XCTAssertNotNil(restored, "Undo must restore \(title)")
        if let existing = restored?.button(matching: deleteID) {
            return existing.frame
        }
        app.buttons[title].tap()
        let reopenedFrame = waitForSnapshot(timeout: 5, in: app) { snap in
            snap.button(matching: deleteID)?.frame
        }
        XCTAssertNotNil(reopenedFrame, "Reopening \(title) must restore its delete button")
        return reopenedFrame ?? frame
    }

    private func createTaskForDeletionTest(named title: String, in app: XCUIApplication) {
        app.buttons["Tasks"].tap()
        let field = elements(labelled: "New task", in: app).firstMatch
        XCTAssertTrue(field.waitQuickly(timeout: 15))
        field.tap()
        field.typeText(title)
        app.buttons["Add task"].tap()
    }

    private func waitForDisappearance(of element: XCUIElement, timeout: TimeInterval) {
        XCTAssertTrue(waitUntilAbsent(element, timeout: timeout))
    }

    private func waitForHittable(_ element: XCUIElement, in app: XCUIApplication? = nil, timeout: TimeInterval) {
        XCTAssertTrue(waitUntilHittable(element, in: app, timeout: timeout))
    }

    /// R52-U02: Duo Book at XXXL must keep the selected task title out
    /// of Start. The settled audit pair intersected by ~14.3pt with
    /// `Write release notes`. The aside secondary now sizes the picker
    /// to its intrinsic height and scrolls the combined unit when the
    /// panel is bounded. Requires the external Duo Book pose driver,
    /// same gate as the Duo navigation test.
    func testDuoBookSelectedTitleAvoidsStartAtXXXL() throws {
        let env = ProcessInfo.processInfo.environment
        let pose = env["TEST_RUNNER_POMODOROUGH_DUO_POSE"] ?? env["POMODOROUGH_DUO_POSE"]
        try XCTSkipUnless(pose == "Book", "Requires external Duo Book pose driver")
        continueAfterFailure = false
        let app = makeApplication()
        // R55-AU02: the fold probe lets the control walk below keep every
        // control off the fold.
        app.launchEnvironment["POMODOROUGH_UI_TEST_HINGE"] = "1"
        app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        defer { app.terminate() }
        launchAndWaitForTimer(app)
        try assertPickerAvoidsStart(app, state: "U02-Unassigned", title: "No task")
        let title = "Write release notes"
        createTaskForDeletionTest(named: title, in: app)
        app.buttons["Timer"].tap()
        XCTAssertTrue(app.buttons["Start focus"].waitQuickly(timeout: 5))
        selectPickerTask(named: title, in: app)
        try assertPickerAvoidsStart(app, state: "U02-selected", title: title)
        // R55-AU02: the panel must still scroll every control into reach
        // once a timer runs or pauses and Finish and Cancel join it.
        tapBookControl(.labelled("Start focus"), expecting: "Pause", in: app)
        revealBookControls(BookControl.running, state: "U02-running", in: app)
        tapBookControl(.labelled("Pause"), expecting: "Resume", in: app)
        revealBookControls(BookControl.paused, state: "U02-paused", in: app)
    }

    private func assertPickerAvoidsStart(_ app: XCUIApplication, state: String, title: String) throws {
        let picker = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Focus task")).firstMatch
        XCTAssertTrue(picker.waitQuickly(timeout: 10), "Missing picker Focus task")
        XCTAssertTrue(picker.label.contains(title), "picker must show \(title), got \(picker.label)")
        let start = app.buttons["Start focus"]
        XCTAssertTrue(start.waitQuickly(timeout: 10), "Missing Start focus")
        print("U02_OBSERVED \(state) picker=\(picker.frame) start=\(start.frame)")
        attachNavigationEvidence("U02-Book-XXXL-\(state)", in: app)
        XCTAssertFalse(picker.frame.intersects(start.frame),
                       "title overlaps Start: picker=\(picker.frame) start=\(start.frame)")
        XCTAssertLessThanOrEqual(picker.frame.maxY, start.frame.minY,
                                "title must stack above Start: picker=\(picker.frame) start=\(start.frame)")
        XCTAssertTrue(start.isHittable, "Start not hittable at Book XXXL")
    }

    // R55-AU02: on the half-open Duo at AX4 and AX5 the controls beside the
    // fold outgrew the card and sat in a nested panel scroll view. Below a
    // conflict banner that panel collapsed to a few points and hid the
    // picker and Start. Every control must scroll wholly into view, stay
    // hittable and stay off the fold while idle, running and paused.
    // L is the non-accessibility control. Same external Book pose gate as
    // the R52-U02 test above.
    func testDuoBookTimerControlsReachableAtLarge() throws {
        try assertDuoBookControlsReachable(contentSize: "UICTContentSizeCategoryL")
    }

    func testDuoBookTimerControlsReachableAtAccessibilityXXL() throws {
        try assertDuoBookControlsReachable(contentSize: "UICTContentSizeCategoryAccessibilityXXL")
    }

    func testDuoBookTimerControlsReachableAtAccessibilityXXXL() throws {
        try assertDuoBookControlsReachable(contentSize: "UICTContentSizeCategoryAccessibilityXXXL")
    }

    func testDuoBookIdleControlsReachableBelowConflictBannerAtAccessibilityXXL() throws {
        try assertDuoBookControlsReachable(
            contentSize: "UICTContentSizeCategoryAccessibilityXXL",
            conflict: "A synchronized change was rejected."
        )
    }

    func testDuoBookIdleControlsReachableBelowConflictBannerAtAccessibilityXXXL() throws {
        try assertDuoBookControlsReachable(
            contentSize: "UICTContentSizeCategoryAccessibilityXXXL",
            conflict: "A synchronized change was rejected."
        )
    }

    /// A Timer control found by its accessibility label. The task picker's
    /// label starts with "Focus task" and ends with the selected task.
    private enum BookControl {
        case labelled(String)
        case picker

        static let idle: [BookControl] = [.picker, .labelled("Start focus"), .labelled("Skip to Short break")]
        static let running: [BookControl] = [.picker, .labelled("Pause"), .labelled("Finish timer"), .labelled("Cancel timer")]
        static let paused: [BookControl] = [.picker, .labelled("Resume"), .labelled("Finish timer"), .labelled("Cancel timer")]

        var name: String {
            switch self {
            case .labelled(let label): label
            case .picker: "Focus task"
            }
        }

        func element(in app: XCUIApplication) -> XCUIElement {
            switch self {
            case .labelled(let label): app.buttons[label]
            case .picker: app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Focus task")).firstMatch
            }
        }
    }

    private func assertDuoBookControlsReachable(contentSize: String, conflict: String? = nil) throws {
        let env = ProcessInfo.processInfo.environment
        let pose = env["TEST_RUNNER_POMODOROUGH_DUO_POSE"] ?? env["POMODOROUGH_DUO_POSE"]
        try XCTSkipUnless(pose == "Book", "Requires external Duo Book pose driver")
        continueAfterFailure = false
        let app = makeApplication()
        app.launchEnvironment["POMODOROUGH_UI_TEST_HINGE"] = "1"
        if let conflict { app.launchEnvironment["POMODOROUGH_UI_TEST_CONFLICT"] = conflict }
        app.launchArguments += ["-UIPreferredContentSizeCategoryName", contentSize]
        defer { app.terminate() }
        launchAndWaitForTimer(app)
        try assertBookFold(in: app)
        if let conflict {
            let banner = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", conflict)).firstMatch
            XCTAssertTrue(banner.waitQuickly(timeout: 5), "conflict banner must show")
        }
        revealBookControls(BookControl.idle, state: "idle", in: app)
        tapBookControl(.labelled("Start focus"), expecting: "Pause", in: app)
        revealBookControls(BookControl.running, state: "running", in: app)
        tapBookControl(.labelled("Pause"), expecting: "Resume", in: app)
        revealBookControls(BookControl.paused, state: "paused", in: app)
        tapBookControl(.labelled("Cancel timer"), expecting: "Start focus", in: app)
        tapBookControl(.labelled("Start focus"), expecting: "Finish timer", in: app)
        tapBookControl(.labelled("Finish timer"), expecting: "Start short break", in: app)
    }

    /// The probe must report a vertical division through the window; a
    /// launch in another posture would pass without the aside panel.
    private func assertBookFold(in app: XCUIApplication) throws {
        let probe = app.staticTexts["AP07-divisions"]
        XCTAssertTrue(probe.waitQuickly(timeout: 10), "Missing production geometry adapter")
        let measured = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            !(probe.value as? String ?? "").isEmpty
        }, object: probe)
        XCTAssertEqual(XCTWaiter().wait(for: [measured], timeout: 15), .completed, "the Duo must be half-open")
        let divisions = try divisionFrames(probe.value as? String ?? "")
        XCTAssertTrue(divisions.contains { $0.height > $0.width }, "Book needs a vertical division: \(divisions)")
    }

    private func revealBookControls(_ controls: [BookControl], state: String, in app: XCUIApplication) {
        for control in controls {
            let button = revealBookControl(control, state: state, in: app)
            print("AU02_OBSERVED \(state) \(control.name)=\(button.frame) viewport=\(bookControlViewport(in: app))")
        }
        assertBookControlsApart(controls, state: state, in: app)
        attachNavigationEvidence("AU02-Book-\(state)", in: app)
    }

    /// Reachable is not enough: a squeezed panel can stack controls on top
    /// of each other, or a collapsed split can lay them across the fold.
    /// All frames are read at one scroll offset, so they compare directly.
    private func assertBookControlsApart(_ controls: [BookControl], state: String, in app: XCUIApplication) {
        let frames = controls.map { ($0.name, $0.element(in: app).frame) }
        let divisions: [CGRect]
        do {
            divisions = try divisionFrames(app.staticTexts["AP07-divisions"].value as? String ?? "")
        } catch {
            return XCTFail("unreadable fold geometry while \(state): \(error)")
        }
        for (index, (name, frame)) in frames.enumerated() {
            for division in divisions where Self.overlapArea(frame, division) > 1 {
                XCTFail("\(name) lies on the fold while \(state): \(frame) on \(division)")
            }
            for (other, otherFrame) in frames[(index + 1)...] where Self.overlapArea(frame, otherFrame) > 1 {
                XCTFail("\(name) overlaps \(other) while \(state): \(frame) and \(otherFrame)")
            }
        }
    }

    /// Area shared by two frames; edges that only touch share none. Callers
    /// allow one square point for rounding in reported frames.
    private static func overlapArea(_ first: CGRect, _ second: CGRect) -> CGFloat {
        let shared = first.intersection(second)
        return shared.isNull ? 0 : shared.width * shared.height
    }

    private func tapBookControl(_ control: BookControl, expecting next: String, in app: XCUIApplication) {
        revealBookControl(control, state: "before tapping \(control.name)", in: app).tap()
        XCTAssertTrue(app.buttons[next].waitQuickly(timeout: 10), "\(control.name) must lead to \(next)")
    }

    /// Drags until the control lies wholly inside the visible viewport and
    /// answers a hit test there. A cut-off control still reports its whole
    /// frame, so only the viewport shows the cut. The outer card scroll
    /// moves first, from the dial side, until the panel is wholly in view
    /// or stops moving; then the panel itself scrolls.
    @discardableResult
    private func revealBookControl(_ control: BookControl, state: String, in app: XCUIApplication) -> XCUIElement {
        let button = control.element(in: app)
        XCTAssertTrue(button.waitQuickly(timeout: 10), "Missing \(control.name) while \(state)")
        var outerScrollSettled = false
        for _ in 0..<12 {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.35))
            let frame = button.frame
            let viewport = bookControlViewport(in: app)
            XCTAssertGreaterThan(viewport.height, 0, "no visible room for the controls while \(state)")
            if viewport.insetBy(dx: -0.5, dy: -0.5).contains(frame) && button.isHittable { return button }
            let up = frame.midY > viewport.midY
            let timerViewport = accessibleTimerViewport(in: app)
            let panelFrame = bookAsidePanel(in: app)?.frame
            if let panelFrame, !outerScrollSettled, !timerViewport.insetBy(dx: -0.5, dy: -0.5).contains(panelFrame) {
                let dialSide = timerViewport.divided(atDistance: max(0, panelFrame.minX - timerViewport.minX), from: .minXEdge).slice
                dragBookContent(app, within: dialSide, up: up)
                outerScrollSettled = bookAsidePanel(in: app)?.frame == panelFrame
                continue
            }
            dragBookContent(app, within: bookControlDragArea(viewport, in: app), up: up)
        }
        attachNavigationEvidence("AU02-unreachable-\(control.name)", in: app)
        XCTFail("\(control.name) never lies wholly in view while \(state): \(button.frame) in \(bookControlViewport(in: app))")
        return button
    }

    /// Drags through the middle of the area at the default speed, from the
    /// window's origin. On the half-open Duo the application element keeps
    /// its portrait frame while the window and every element frame are
    /// landscape, so offsets from the application's origin land elsewhere
    /// and the drags that dragTimerContent makes scroll nothing.
    private func dragBookContent(_ app: XCUIApplication, within area: CGRect, up: Bool) {
        let window = app.windows.firstMatch
        let origin = window.coordinate(withNormalizedOffset: .zero).withOffset(.init(dx: -window.frame.minX, dy: -window.frame.minY))
        let half = area.height * 0.35 / 2 * (up ? 1 : -1)
        let start = origin.withOffset(.init(dx: area.midX, dy: area.midY + half))
        let end = origin.withOffset(.init(dx: area.midX, dy: area.midY - half))
        start.press(forDuration: 0.1, thenDragTo: end, withVelocity: .default, thenHoldForDuration: 0.3)
    }

    /// The Timer viewport clear of the navigation bar and the tab bar or
    /// rail, cut to the height of the Book aside panel when it is on screen.
    /// Only the height is cut: the panel's width is never in question here.
    private func bookControlViewport(in app: XCUIApplication) -> CGRect {
        let viewport = accessibleTimerViewport(in: app)
        guard let panel = bookAsidePanel(in: app) else { return viewport }
        let top = max(viewport.minY, panel.frame.minY)
        let bottom = min(viewport.maxY, panel.frame.maxY)
        return CGRect(x: viewport.minX, y: top, width: viewport.width, height: max(0, bottom - top))
    }

    /// Drags start inside the aside panel when it is on screen: a drag on
    /// the dial side moves only the outer card scroll. They run along the
    /// panel's leading edge, through the full-width buttons and clear of
    /// the inset task picker, so a drag never starts on the picker's menu.
    /// Without the panel the drag runs on the dial side of the fold, never
    /// on the fold itself.
    private func bookControlDragArea(_ viewport: CGRect, in app: XCUIApplication) -> CGRect {
        guard let panel = bookAsidePanel(in: app) else { return dialSide(of: viewport, in: app) }
        let area = viewport.intersection(panel.frame)
        guard !area.isNull, area.width > 0 else { return viewport }
        return area.divided(atDistance: area.width * 0.04, from: .minXEdge).slice
    }

    private func dialSide(of viewport: CGRect, in app: XCUIApplication) -> CGRect {
        let probe = app.staticTexts["AP07-divisions"]
        let value = probe.exists ? probe.value as? String ?? "" : ""
        let fold = (try? divisionFrames(value))?.filter { $0.intersects(viewport) }.map(\.minX).min()
        guard let fold, fold > viewport.minX else { return viewport }
        return viewport.divided(atDistance: fold - viewport.minX, from: .minXEdge).slice
    }

    /// A scroll view nested in the Book aside panel, if the build has one:
    /// it is narrower than the Timer scroll view. A build with the nested
    /// scroll view gets a fair walk, with drags inside the panel; a build
    /// without it scrolls the Timer scroll view only.
    private func bookAsidePanel(in app: XCUIApplication) -> XCUIElement? {
        let outer = app.scrollViews.firstMatch.frame
        return app.scrollViews.allElementsBoundByIndex.first { scroll in
            let frame = scroll.frame
            return frame.width > 0 && frame.width < outer.width * 0.75 && outer.intersects(frame)
        }
    }

    private func pickerViewport(in app: XCUIApplication) -> CGRect {
        let scroll = app.scrollViews.firstMatch
        XCTAssertTrue(scroll.exists)
        let top = max(scroll.frame.minY, app.navigationBars.firstMatch.frame.maxY)
        var bottom = min(scroll.frame.maxY, app.buttons["Timer"].frame.minY)
        if let dock = primaryControlDockFrame(in: app) { bottom = min(bottom, dock.minY) }
        return CGRect(x: scroll.frame.minX, y: top, width: scroll.frame.width, height: bottom - top)
    }

    private func revealPicker(_ picker: XCUIElement, in app: XCUIApplication) {
        if isDocked(picker, in: app) { return }
        for _ in 0..<30 {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.35))
            let frame = picker.frame
            let viewport = pickerViewport(in: app)
            XCTAssertGreaterThan(viewport.height, 0)
            let correction: CGFloat
            if frame.height > viewport.height {
                correction = viewport.maxY - frame.maxY
            } else {
                if viewport.contains(frame) { return }
                correction = viewport.midY - frame.midY
            }
            if abs(correction) < 1 { return }
            let origin = app.coordinate(withNormalizedOffset: .zero)
            let travel = min(max(abs(correction), 12), viewport.height * 0.15)
            let direction: CGFloat = correction > 0 ? 1 : -1
            let gutterX = viewport.minX + viewport.width * 0.06
            let start = origin.withOffset(.init(dx: gutterX, dy: viewport.midY))
            let end = origin.withOffset(.init(dx: gutterX, dy: viewport.midY + direction * travel))
            start.press(forDuration: 0.08, thenDragTo: end, withVelocity: XCUIGestureVelocity(rawValue: 140), thenHoldForDuration: 0.25)
        }
    }

    private func selectPickerTask(named title: String, in app: XCUIApplication) {
        let picker = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Focus task")).firstMatch
        XCTAssertTrue(picker.waitQuickly(timeout: 5))
        revealPicker(picker, in: app)
        picker.tap()
        let option = app.buttons[title]
        if option.waitQuickly(timeout: 5) {
            option.tap()
            return
        }
        let menuItem = app.menuItems[title]
        XCTAssertTrue(menuItem.waitQuickly(timeout: 5), "Missing picker option \(title)")
        menuItem.tap()
    }

    private func makeApplication() -> XCUIApplication {
        let app = silentTestApplication()
        app.launchArguments = [
            "-permission-introduction-completed-v1", "YES",
            "-AppleLanguages", "(en)",
            "-AppleLocale", "en_US",
        ]
        app.launchEnvironment["POMODOROUGH_UI_TEST_RESET"] = "1"
        return app
    }

    private func launchAndWaitForTimer(_ app: XCUIApplication) {
        app.launch()
        // Cold simulators can take well over ten seconds from install to
        // first frame; waiting longer here only delays genuine failures.
        if app.buttons["Start focus"].waitQuickly(timeout: 30) { return }
        // Fresh runtimes can refuse the very first install/launch
        // ("Unknown application display identifier", SE/iOS 18 release
        // runs); one bounded relaunch converges once install settles.
        app.terminate()
        app.launch()
        XCTAssertTrue(app.buttons["Start focus"].waitQuickly(timeout: 30))
    }

    private func elements(labelled label: String, in app: XCUIApplication) -> XCUIElementQuery {
        app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", label))
    }

    private func scrollIntoHierarchy(_ element: XCUIElement, in app: XCUIApplication) {
        for _ in 0..<4 {
            if element.exists { return }
            app.swipeUp()
        }
    }

    private func assertPhaseControls(label: String, value: String, in snap: UITestSnapshot) {
        // Phase select, duration readout, and both steppers stay
        // independently reachable so Voice Control can target each one.
        // Query buttons (not any-descendant): the button's own label text
        // is exposed as a child StaticText, so an any-type query counts one
        // control twice.
        let matches = snap.all(type: .button) { $0.label == label }
        XCTAssertEqual(matches.count, 1, "Expected one phase button for \(label)")
        let duration = snap.all { $0.label == "\(label) duration" }
        XCTAssertEqual(duration.count, 1, "Expected one duration readout for \(label)")
        XCTAssertEqual(duration.first?.value as? String, value)
        XCTAssertEqual(snap.all { $0.label == "Reduce \(label) duration" }.count, 1)
        XCTAssertEqual(snap.all { $0.label == "Increase \(label) duration" }.count, 1)
    }
}
