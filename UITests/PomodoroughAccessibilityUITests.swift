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
        if pose != nil {
            invalidateSharedResetApp()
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
        defer { if pose != nil { invalidateSharedResetApp(app) } }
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
        // IOS18-01 specifically exercises animated tab transitions in landscape.
        let app = launchResetTestApplication(
            contentSize: "UICTContentSizeCategoryL",
            environment: ["POMODOROUGH_UI_TEST_LAYOUT": "1"],
            disableAnimations: false
        )
        defer { XCUIDevice.shared.orientation = .portrait }
        app.buttons["Start focus"].tap()
        XCTAssertTrue(app.buttons["Pause"].waitQuickly(timeout: 5))
        XCUIDevice.shared.orientation = .landscapeLeft
        let compactLandscape = try waitForLandscapeEligibility(in: app)
        try XCTSkipUnless(compactLandscape, "Measured regular x regular landscape keeps native chrome; phone-only assertion is ineligible")
        waitForHittable(app.buttons["Pause"], in: app, timeout: 5)
        XCTAssertFalse(isElementHittable(app.buttons["Tasks"]))
        XCTAssertFalse(isElementHittable(app.buttons["Account"]))
        _ = toggleTimerPrimaryControl(expectedCurrent: "Pause", in: app)
        attachNavigationEvidence("AP01-phone-landscape", in: app)
        XCUIDevice.shared.orientation = .portrait
        assertPrimaryNavigationReachable(in: app)
        XCTAssertTrue(app.buttons["Resume"].exists)
    }

    // IOS18-01: iOS 18 animates a newly selected tab from its stale
    // portrait frame to the rotated size. A layout decision that moved
    // with bar visibility flipped chrome without end when one animation
    // frame landed on a near-square size, and the main thread never came
    // back. Only some frames land there, so every other tab takes two turns.
    func testPhoneLandscapeTimerTabSelectionShowsResponsiveCard() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        // IOS18-01 specifically exercises animated tab transitions in landscape.
        let app = launchResetTestApplication(
            contentSize: "UICTContentSizeCategoryL",
            environment: ["POMODOROUGH_UI_TEST_LAYOUT": "1"],
            disableAnimations: false
        )
        defer { XCUIDevice.shared.orientation = .portrait }
        var expectedControl = "Start focus"
        for route in ["Tasks", "Pattern", "Arrivals", "Tasks", "Pattern", "Arrivals"] {
            waitForHittable(app.buttons[route], timeout: 10)
            app.buttons[route].tap()
            XCUIDevice.shared.orientation = .landscapeLeft
            expectedControl = try selectTimerTabInPhoneLandscape(
                from: route, expectedControl: expectedControl, in: app
            )
            XCUIDevice.shared.orientation = .portrait
            waitForHittable(app.buttons["Tasks"], timeout: 10)
            waitForHittable(app.buttons["Account"], timeout: 10)
        }
        attachNavigationEvidence("IOS18-01-portrait-after-landscape-tab-selection", in: app)
    }

    private func selectTimerTabInPhoneLandscape(
        from route: String, expectedControl: String, in app: XCUIApplication
    ) throws -> String {
        XCTAssertTrue(
            waitUntil(timeout: 10) { app.frame.width > app.frame.height },
            "Rotation must reach landscape before tapping Timer tab"
        )
        let timerTab = app.tabBars.buttons["Timer"]
        waitForHittable(timerTab, in: app, timeout: 10)
        timerTab.tap()
        let compactLandscape = try waitForLandscapeEligibility(in: app)
        try XCTSkipUnless(compactLandscape, "Measured regular x regular landscape keeps native chrome; phone-only assertion is ineligible")
        XCTAssertFalse(isElementHittable(app.buttons["Tasks"]), "Phone landscape Timer hides the tab bar after \(route)")
        XCTAssertFalse(isElementHittable(app.buttons["Account"]), "Phone landscape Timer hides the toolbar after \(route)")
        return toggleTimerPrimaryControl(expectedCurrent: expectedControl, in: app)
    }

    /// Proves the main thread still serves input: the tapped control must
    /// turn into its successor. A synthesized tap sometimes reaches UIKit
    /// without firing the button action, so the control gets a second tap;
    /// a blocked main thread fails both.
    private func toggleTimerPrimaryControl(expectedCurrent: String, in app: XCUIApplication) -> String {
        let successors = [("Start focus", "Pause"), ("Pause", "Resume"), ("Resume", "Pause")]
        let pair: (String, String)? =
            successors.first(where: { $0.0 == expectedCurrent && app.buttons[$0.0].exists })
            ?? successors.first(where: { $0.0 != expectedCurrent && app.buttons[$0.0].exists })
        guard let (current, successor) = pair else {
            XCTFail("Landscape Timer shows no primary control")
            return expectedCurrent
        }
        for _ in 0..<2 {
            waitForHittable(app.buttons[current], timeout: 5)
            app.buttons[current].tap()
            if app.buttons[successor].waitQuickly(timeout: 5) { return successor }
        }
        XCTFail("\(current) must become \(successor)")
        return successor
    }

    private func waitForLandscapeEligibility(in app: XCUIApplication) throws -> Bool {
        let probe = app.staticTexts["AP01-layout"]
        XCTAssertTrue(probe.waitQuickly(timeout: 5), "Missing DEBUG layout inputs")
        let reachedLandscape = waitUntil(timeout: 10) {
            let fields = (probe.value as? String ?? "").split(separator: "|")
            guard fields.count == 5, let width = Double(fields[0]),
                  let height = Double(fields[1]) else { return false }
            return width > height && height > 0 && app.frame.width > app.frame.height
        }
        XCTAssertTrue(reachedLandscape,
                      "Rotation must reach measured landscape before eligibility is checked")
        let inputs = try XCTUnwrap(probe.value as? String)
        let fields = inputs.split(separator: "|").map(String.init)
        XCTAssertEqual(fields.count, 5)
        guard fields.count == 5 else { throw NSError(domain: "AP01-layout", code: 1) }
        XCTAssertTrue(["compact", "regular"].contains(fields[2]))
        XCTAssertTrue(["compact", "regular"].contains(fields[3]))
        XCTAssertEqual(fields[4], "false", "Compatibility run must use standard Dynamic Type")
        let compact = fields[2] == "compact" || fields[3] == "compact"
        print("AP01_ELIGIBILITY compact=\(compact) inputs=\(inputs)")
        return compact
    }

    private func assertPrimaryNavigationReachable(in app: XCUIApplication) {
        let destinations = [("Tasks", "Task board"), ("Pattern", "Focus duration"),
                            ("Arrivals", "No arrivals yet"), ("Timer", "Focus timer")]
        for (route, content) in destinations {
            let tab = app.buttons[route]
            XCTAssertTrue(tab.waitQuickly(timeout: 5), "Missing \(route)")
            waitForHittable(tab, timeout: 5)
            tab.tap()
            XCTAssertTrue(elements(labelled: content, in: app).firstMatch.waitQuickly(timeout: 5))
            waitForHittable(app.buttons["Account"], timeout: 5)
            app.buttons["Account"].tap()
            XCTAssertTrue(app.navigationBars["Account"].waitQuickly(timeout: 5))
            XCTAssertTrue(app.buttons["Network"].exists)
            app.buttons["Done"].tap()
            waitForDisappearance(of: app.navigationBars["Account"], timeout: 5)
        }
    }

    private func attachNavigationEvidence(_ name: String, in app: XCUIApplication, includeHierarchy: Bool = true) {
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

    func testVoiceOverUsesOneElementPerTimerTaskAndPhaseControl() {
        continueAfterFailure = false
        let app = launchResetTestApplication()

        XCTAssertEqual(elements(labelled: "Focus timer", in: app).count, 1)
        XCTAssertTrue(app.buttons["Start focus"].exists)
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Focus task")).count, 1)
        assertOneElementPerTab(in: app)

        app.buttons["Tasks"].tap()
        XCTAssertEqual(elements(labelled: "Task board", in: app).count, 1)
        XCTAssertEqual(elements(labelled: "New task", in: app).count, 1)
        XCTAssertEqual(elements(labelled: "No tasks yet", in: app).count, 1)

        app.buttons["Pattern"].tap()
        assertPhaseControls(label: "Focus", value: "25 minutes", in: app)
        assertPhaseControls(label: "Short break", value: "5 minutes", in: app)
        assertPhaseControls(label: "Long break", value: "15 minutes", in: app)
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

        let focus = app.buttons.matching(NSPredicate(format: "label == %@", "Focus")).firstMatch
        for fraction: CGFloat in [0.5, 0.06, 0.94] {
            XCTAssertFalse(phase.isSelected)
            let shot = app.screenshot()
            let indicator = try? RenderedPixels.rowRuns(
                atY: phase.frame.midY, from: phase.frame.minX, to: stepper.frame.minX,
                of: shot, app: app, matching: isSteel
            ).first
            guard let indicator, let rows = try? RenderedPixels.columnRun(
                atX: (indicator.lowerBound + indicator.upperBound) / 2, throughY: phase.frame.midY,
                of: shot, app: app, matching: isSteel
            ) else {
                return XCTFail("no steel indicator drawn in \(phase.frame)")
            }
            let target = CGPoint(
                x: indicator.lowerBound + (stepper.frame.minX - indicator.lowerBound) * 0.85,
                y: rows.lowerBound + (rows.upperBound - rows.lowerBound) * fraction
            )
            tap(phase, atAppPoint: target)
            XCTAssertTrue(
                waitForSelection(phase),
                "tap at \(target) (fraction \(fraction)) between \(phase.frame) and \(stepper.frame) did not select the phase"
            )
            focus.tap()
            XCTAssertTrue(waitUntil(timeout: 3) { !phase.isSelected })
        }
    }

    /// Opens the Pattern tab and brings the unselected Long break row and
    /// its stepper wholly on screen.
    private func openLongBreakRow(_ app: XCUIApplication) -> (phase: XCUIElement, stepper: XCUIElement) {
        app.buttons["Pattern"].tap()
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
        XCTAssertTrue(app.buttons["Timer"].waitQuickly(timeout: 5))
        let portraitAppFrame = app.frame
        let portraitTabs: [(String, CGRect)] = ["Timer", "Tasks", "Pattern", "Arrivals"].compactMap { route in
            let other = app.buttons[route]
            return other.exists ? (route, other.frame) : nil
        }

        func assertVisible(_ label: String, aboveTabs: Bool = true, containerFrame: CGRect? = nil) {
            // CONTAINS, not ==: the iOS 26 glass container can expose the
            // control under a decorated label variant while also leaking
            // the inner text as a second small element. Drive the tallest
            // match, which is the tappable control.
            let query = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", label))
            XCTAssertTrue(query.firstMatch.waitQuickly(timeout: 5))
            let candidates = query.allElementsBoundByIndex
            let button: XCUIElement
            var buttonFrame: CGRect
            if candidates.count <= 1 {
                button = query.firstMatch
                buttonFrame = button.frame
            } else {
                let measured = candidates.map { ($0, $0.frame) }
                let best = measured.max(by: { $0.1.height < $1.1.height })
                button = best?.0 ?? query.firstMatch
                buttonFrame = best?.1 ?? button.frame
            }
            if !button.isHittable || buttonFrame.width <= 0 || buttonFrame.height <= 0 {
                waitForHittable(button, timeout: 5)
                buttonFrame = button.frame
            }
            let measuresStyleSizedElement: Bool = {
                if #available(iOS 27, *) { return true }
                if #available(iOS 26, *) { return false }
                return true
            }()
            if measuresStyleSizedElement {
                if buttonFrame.height < 43.5 {
                    let tallEnough = waitUntil(timeout: 10) {
                        buttonFrame = button.frame
                        return buttonFrame.height >= 43.5
                    }
                    if !tallEnough {
                        let shot = XCUIScreen.main.screenshot()
                        let attachment = XCTAttachment(screenshot: shot)
                        attachment.lifetime = .keepAlways
                        attachment.name = "short-button-\(label)"
                        add(attachment)
                        print("SHORTBUTTON label=\(label) matches=\(candidates.count) frame=\(buttonFrame) hittable=\(button.isHittable)")
                    }
                    XCTAssertTrue(tallEnough)
                }
            } else {
                XCTAssertGreaterThanOrEqual(buttonFrame.height, 18)
            }
            let frameBounds = containerFrame ?? (aboveTabs ? portraitAppFrame : app.frame)
            XCTAssertGreaterThanOrEqual(buttonFrame.minX, 0)
            XCTAssertLessThanOrEqual(buttonFrame.maxX, frameBounds.width)
            XCTAssertTrue(
                frameBounds.contains(buttonFrame),
                "\(label) escapes app frame: \(buttonFrame) in \(frameBounds)"
            )
            if aboveTabs {
                for (route, tabFrame) in portraitTabs {
                    XCTAssertFalse(
                        buttonFrame.intersects(tabFrame),
                        "\(label) overlaps \(route): \(buttonFrame) vs \(tabFrame)"
                    )
                }
            }
        }

        assertVisible("Start focus")
        assertVisible("Skip to Short break")
        app.buttons["Skip to Short break"].tap()
        assertVisible("Start short break")
        assertVisible("Skip to Focus")
        app.buttons["Skip to Focus"].tap()
        assertVisible("Start focus")
        // Breaks return to focus: long break is selectable from Pattern.
        app.buttons["Pattern"].tap()
        // Slow simulators can swallow a tab tap; retapping is idempotent.
        if !app.buttons["Long break"].waitQuickly(timeout: 10) {
            app.buttons["Pattern"].tap()
        }
        XCTAssertTrue(app.buttons["Long break"].waitQuickly(timeout: 10))
        app.buttons["Long break"].tap()
        app.buttons["Timer"].tap()
        assertVisible("Start long break")
        assertVisible("Skip to Focus")
        app.buttons["Skip to Focus"].tap()
        assertVisible("Start focus")
        assertVisible("Skip to Short break")
        app.buttons["Start focus"].tap()
        assertVisible("Pause")
        assertVisible("Finish timer")
        assertVisible("Cancel timer")
        let focusTaskPicker = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Focus task")).firstMatch
        XCTAssertTrue(focusTaskPicker.waitQuickly(timeout: 5))
        XCTAssertTrue(focusTaskPicker.isHittable)
        app.buttons["Pause"].tap()
        assertVisible("Resume")
        assertVisible("Finish timer")
        assertVisible("Cancel timer")

        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(waitUntil(timeout: 5) { app.frame.width > app.frame.height })
        waitForHittable(app.buttons["Resume"], in: app, timeout: 5)
        let landscapeFrame = app.frame
        assertVisible("Resume", aboveTabs: false, containerFrame: landscapeFrame)
        assertVisible("Finish timer", aboveTabs: false, containerFrame: landscapeFrame)
        assertVisible("Cancel timer", aboveTabs: false, containerFrame: landscapeFrame)
        XCUIDevice.shared.orientation = .portrait
        XCTAssertTrue(waitUntil(timeout: 5) { app.frame.height > app.frame.width })
        XCTAssertTrue(app.buttons["Timer"].waitQuickly(timeout: 5))
        assertVisible("Resume")
    }

    func testAccessibilityExtraExtraExtraLargeKeepsCoreTasksReachable() {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        let app = launchResetTestApplication(contentSize: "UICTContentSizeCategoryAccessibilityXXXL")

        XCTAssertTrue(app.navigationBars["Timer"].exists)
        attachNavigationEvidence("AP10-XXXL-before-scroll", in: app)
        revealAccessibleTimerControl("Start focus", in: app)
        XCTAssertTrue(app.buttons["Start focus"].isHittable)
        exerciseAccessibleTimer(in: app)

        app.buttons["Tasks"].tap()
        XCTAssertTrue(elements(labelled: "Task board", in: app).firstMatch.waitQuickly(timeout: 5))
        XCTAssertTrue(elements(labelled: "New task", in: app).firstMatch.exists)

        app.buttons["Pattern"].tap()
        let focusDuration = elements(labelled: "Focus duration", in: app).firstMatch
        XCTAssertTrue(focusDuration.waitQuickly(timeout: 5))
        XCTAssertEqual(focusDuration.value as? String, "25 minutes")
        XCTAssertTrue(app.buttons["Reduce Focus duration"].exists)
        XCTAssertTrue(app.buttons["Increase Focus duration"].exists)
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
        for (action, timer, status) in actions {
            revealAccessibleTimerControl(action, in: app)
            // A physical tap at the visible control, without XCTest auto-scroll.
            let target = app.buttons[action]
            let tapFrame = target.frame
            let wasHittable = target.isHittable
            target.coordinate(withNormalizedOffset: .init(dx: 0.5, dy: 0.5)).tap()
            let readout = elements(labelled: timer, in: app).firstMatch
            let delivered = waitUntil(timeout: 15) {
                (readout.value as? String)?.hasSuffix(status) == true
            }
            print("AP10_TAP action=\(action) frame=\(tapFrame) hittableBefore=\(wasHittable) delivered=\(delivered)")
            if !delivered {
                attachNavigationEvidence("AP10-tap-noop-\(action)", in: app)
            }
            XCTAssertTrue(delivered, "\(action) must produce \(timer), \(status)")
        }
        let progress = elements(labelled: "Pomodoro progress", in: app).firstMatch
        XCTAssertEqual(progress.value as? String,
                       "1 of 4 toward the next long break, 1 completed today",
                       "Finish records one focus; Cancel must not complete another")
        XCTAssertFalse(app.buttons["Pause"].exists)
        XCTAssertFalse(app.buttons["Resume"].exists)
        attachNavigationEvidence("AP10-XXXL-cancelled", in: app)
    }

    // R48-AP10: derive the Timer content viewport from measured chrome.
    // Phones arrange the routes in a bottom tab bar (wide X spread);
    // unfolded Duo arranges them in a right-side vertical rail (tall Y
    // spread). The old helper used the rail's minY as a bottom edge and
    // truncated the usable scroll viewport.
    private func accessibleTimerViewport(in app: XCUIApplication) -> CGRect {
        let scroll = app.scrollViews.firstMatch
        XCTAssertTrue(scroll.exists)
        let scrollFrame = scroll.frame
        let navBar = app.navigationBars.firstMatch
        let navMaxY = navBar.exists ? navBar.frame.maxY : scrollFrame.minY
        var bottom = scrollFrame.maxY
        var right = scrollFrame.maxX
        var chrome = ""
        var seen: [CGRect] = []
        for route in ["Timer", "Tasks", "Pattern", "Arrivals"] {
            let tab = app.buttons[route]
            guard tab.exists else { continue }
            let frame = tab.frame
            guard frame.width > 0, frame.height > 0 else { continue }
            seen.append(frame)
            chrome += "\(route)=\(frame) "
        }
        if seen.count >= 2 {
            var minX = seen[0].minX, maxX = seen[0].minX
            var minY = seen[0].minY, maxY = seen[0].minY
            for frame in seen.dropFirst() {
                minX = min(minX, frame.minX); maxX = max(maxX, frame.minX)
                minY = min(minY, frame.minY); maxY = max(maxY, frame.minY)
            }
            if maxX - minX > maxY - minY {
                bottom = min(bottom, minY)
                chrome += "[bottom-bar] "
            } else {
                right = min(right, minX)
                chrome += "[side-rail] "
            }
        }
        if let dock = primaryControlDockFrame(in: app) {
            bottom = min(bottom, dock.minY)
            chrome += "dock=\(dock) "
        }
        let top = max(scrollFrame.minY, navMaxY)
        let viewport = CGRect(x: scrollFrame.minX, y: top,
                              width: right - scrollFrame.minX, height: bottom - top)
        print("AP10_VIEWPORT scroll=\(scrollFrame) chrome=[\(chrome)] viewport=\(viewport)")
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

    private func isDockedButton(labelled label: String, in app: XCUIApplication) -> Bool {
        let dock = app.otherElements["timer-primary-control-dock"]
        return dock.exists && dock.buttons[label].exists
    }

    private func revealAccessibleTimerControl(_ label: String, in app: XCUIApplication) {
        let button = app.buttons[label]
        XCTAssertTrue(button.waitQuickly(timeout: 5), "Missing \(label)")
        if isDockedButton(labelled: label, in: app) { return }
        // XXXL needs scrolling on short phones and unfolded Duo. Gestures
        // stay inside measured content, clear of navigation and tab/rail
        // chrome; never shrink the user's text.
        var viewport = accessibleTimerViewport(in: app)
        XCTAssertGreaterThan(viewport.height, 0)
        XCTAssertGreaterThan(viewport.width, 0)
        var moved = false
        var before = button.frame
        let scroll = app.scrollViews.firstMatch
        // Drags travel a bounded share of the viewport, so a short phone needs
        // more of them than four. An element swipe only follows a drag that
        // did not move the content, and the next attempt drags again.
        var lastDragMoved = true
        for attempt in 0..<8 {
            if attempt > 0 {
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
            }
            let frame = button.frame
            let inside = frame.minX >= viewport.minX && frame.maxX <= viewport.maxX
                && frame.minY >= viewport.minY && frame.maxY <= viewport.maxY
            if button.isHittable && inside { return }
            let below = frame.midY >= viewport.midY
            let method = lastDragMoved || !scroll.exists ? "drag" : "element-swipe"
            if method == "drag" {
                dragTimerContent(app, within: viewport, up: below)
            } else if below { scroll.swipeUp() } else { scroll.swipeDown() }
            let after = button.frame
            let didMove = abs(after.minX - before.minX) > 0.5 || abs(after.minY - before.minY) > 0.5
            if !didMove {
                viewport = accessibleTimerViewport(in: app)
            }
            lastDragMoved = method == "drag" ? didMove : true
            moved = moved || didMove
            print("AP10_GESTURE label=\(label) attempt=\(attempt) method=\(method) before=\(before) after=\(after) moved=\(didMove) viewport=\(viewport)")
            before = after
        }
        attachNavigationEvidence("AP10-unreachable-\(label)", in: app)
        if moved {
            XCTFail("\(label) not fully visible and hittable after bounded content scrolling")
        } else {
            XCTFail("AP10 gesture delivery failure: content did not move after 8 synthesized gestures for \(label). Infra/adapter blocker, not proof the control is unreachable.")
        }
    }

    /// Drags the timer card by 35% of the viewport in the side gutter, the
    /// same slow press-drag-hold that revealPicker uses. On SE iOS 18 a quick
    /// drag from the countdown left the card still; this one moved it.
    /// The hold before release stops momentum, so each step is bounded.
    private func dragTimerContent(_ app: XCUIApplication, within viewport: CGRect, up: Bool) {
        let origin = app.coordinate(withNormalizedOffset: .zero)
        let gutterX = viewport.minX + viewport.width * 0.06
        let half = viewport.height * 0.35 / 2 * (up ? 1 : -1)
        let start = origin.withOffset(.init(dx: gutterX, dy: viewport.midY + half))
        let end = origin.withOffset(.init(dx: gutterX, dy: viewport.midY - half))
        start.press(forDuration: 0.08, thenDragTo: end, withVelocity: XCUIGestureVelocity(rawValue: 140), thenHoldForDuration: 0.25)
    }

    func testEveryPrimaryRouteExposesAccountAndNetworkHierarchy() {
        continueAfterFailure = false
        let app = launchResetTestApplication()

        for route in ["Timer", "Tasks", "Pattern", "Arrivals"] {
            app.buttons[route].tap()
            XCTAssertTrue(app.buttons["Account"].waitQuickly(timeout: 5), "Missing Account on \(route)")
            app.buttons["Account"].tap()
            XCTAssertTrue(app.navigationBars["Account"].waitQuickly(timeout: 5))
            XCTAssertTrue(app.buttons["Network"].exists)
            let timerAlertLimits = app.descendants(matching: .any)["account.timer-alert-limits"]
            scrollIntoHierarchy(timerAlertLimits, in: app)
            XCTAssertTrue(timerAlertLimits.exists, "Missing timer alert limits on \(route)")
            app.buttons["Done"].tap()
            waitForDisappearance(of: app.navigationBars["Account"], timeout: 5)
        }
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

        XCTAssertTrue(app.buttons["Account"].waitQuickly(timeout: 10))
        for route in ["Timer", "Tasks", "Pattern", "Arrivals"] {
            XCTAssertTrue(app.buttons[route].exists, "Missing RTL route \(route)")
        }
        XCTAssertGreaterThan(app.buttons["Timer"].frame.midX, app.buttons["Arrivals"].frame.midX)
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
        app.buttons["Tasks"].tap()
        let perimeter: [CGVector] = [
            .init(dx: 0.05, dy: 0.05), .init(dx: 0.5, dy: 0.05),
            .init(dx: 0.95, dy: 0.05), .init(dx: 0.95, dy: 0.5),
            .init(dx: 0.95, dy: 0.95), .init(dx: 0.5, dy: 0.95),
            .init(dx: 0.05, dy: 0.95), .init(dx: 0.05, dy: 0.5),
        ]
        // Group taps by row so accessibility text sizes scroll once between
        // rows instead of toggling back and forth on every point.
        let visibleBottom = app.buttons["Tasks"].frame.minY
        let visibleTop = app.navigationBars.firstMatch.frame.maxY
        let half = perimeter.count / 2
        for (titleIndex, title) in titles.enumerated() {
            let slice = titleIndex == 0 ? perimeter[..<half] : perimeter[half...]
            var buttonFrame = revealTaskDeleteButton(named: title, visibleTop: visibleTop, visibleBottom: visibleBottom, in: app)
            XCTAssertEqual(app.buttons.matching(identifier: "Delete \(title)").count, 1)
            for (offset, point) in slice.enumerated() {
                if offset > 0 {
                    buttonFrame = revealTaskDeleteButton(named: title, visibleTop: visibleTop, visibleBottom: visibleBottom, in: app)
                }
                assertTaskDeleteTap(point, named: title, frame: buttonFrame, in: app, attachEvidence: titleIndex == 0 && offset == 0)
            }
        }
        // Check persisted cancellation, not just an unchanged row snapshot.
        app.terminate()
        app.launchArguments = [
            "-AppleLanguages", "(en)",
            "-AppleLocale", "en_US",
            "-UIPreferredContentSizeCategoryName", contentSize,
        ]
        app.launchEnvironment["POMODOROUGH_UI_TEST_RESET"] = nil
        app.launchEnvironment["POMODOROUGH_UI_TEST_SEED"] = nil
        launchAndWaitForTimer(app)
        app.buttons["Tasks"].tap()
        for title in titles {
            _ = revealTaskDeleteButton(named: title, visibleTop: visibleTop, visibleBottom: visibleBottom, in: app)
            XCTAssertTrue(app.staticTexts[title].exists)
        }
    }

    @discardableResult
    private func revealTaskDeleteButton(
        named title: String, visibleTop: CGFloat, visibleBottom: CGFloat, in app: XCUIApplication
    ) -> CGRect {
        let button = app.buttons["Delete \(title)"]
        let scroll = app.scrollViews.firstMatch
        for _ in 0..<12 {
            let frame = button.exists ? button.frame : .zero
            if frame.minY > visibleTop && frame.maxY < visibleBottom && button.isHittable {
                return frame
            }
            let start = scroll.coordinate(withNormalizedOffset: .init(dx: 0.5, dy: 0.5))
            let direction: CGFloat = frame != .zero && frame.minY <= visibleTop ? 1 : -1
            start.press(forDuration: 0.01, thenDragTo: start.withOffset(
                .init(dx: 0, dy: direction * scroll.frame.height * 0.2)
            ))
        }
        XCTFail("Task delete button not fully visible: \(title)")
        return .zero
    }

    private func assertTaskDeleteTap(
        _ point: CGVector, named title: String, frame: CGRect, in app: XCUIApplication, attachEvidence: Bool = false
    ) {
        let button = app.buttons["Delete \(title)"]
        // Derive the intended minimum target around the measured control, even
        // when the broken baseline exposes only the 19x21-point icon.
        let width = max(44, frame.width)
        let height = max(44, frame.height)
        let location = CGVector(dx: frame.midX + (point.dx - 0.5) * width,
                                dy: frame.midY + (point.dy - 0.5) * height)
        print("AP03 title=\(title) frame=\(frame) tap=\(location)")
        app.coordinate(withNormalizedOffset: .zero).withOffset(location).tap()
        let undo = app.buttons["Undo"]
        XCTAssertTrue(undo.waitQuickly(timeout: 5), "Perimeter tap missed \(title) at \(point)")
        XCTAssertTrue(app.staticTexts["Deleted “\(title)”"].exists)
        if attachEvidence {
            let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            attachment.name = "AP03-\(title)-\(point.dx)-\(point.dy)"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        undo.tap()
        waitForDisappearance(of: undo, timeout: 5)
        XCTAssertTrue(app.staticTexts[title].waitQuickly(timeout: 5))
        XCTAssertTrue(button.exists)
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

    private func assertOneElementPerTab(in app: XCUIApplication) {
        for label in ["Timer", "Tasks", "Pattern", "Arrivals"] {
            let matches = app.buttons.matching(NSPredicate(format: "label == %@", label))
            XCTAssertEqual(matches.count, 1, "Expected one accessibility action for \(label)")
        }
    }

    private func assertPhaseControls(label: String, value: String, in app: XCUIApplication) {
        // Phase select, duration readout, and both steppers stay
        // independently reachable so Voice Control can target each one.
        // Query buttons (not any-descendant): the button's own label text
        // is exposed as a child StaticText, so an any-type query counts one
        // control twice.
        let matches = app.buttons.matching(NSPredicate(format: "label == %@", label))
        XCTAssertEqual(matches.count, 1, "Expected one phase button for \(label)")
        let duration = elements(labelled: "\(label) duration", in: app)
        XCTAssertEqual(duration.count, 1, "Expected one duration readout for \(label)")
        XCTAssertEqual(duration.firstMatch.value as? String, value)
        XCTAssertEqual(elements(labelled: "Reduce \(label) duration", in: app).count, 1)
        XCTAssertEqual(elements(labelled: "Increase \(label) duration", in: app).count, 1)
    }
}
