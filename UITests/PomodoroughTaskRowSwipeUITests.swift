import XCTest

// R54-AU04: a vertical drag that starts on a Today task row must scroll the
// Today list without moving the row sideways, row actions must stay separate
// between completing and starting focus, and deleting from the row menu must
// open the undo banner and restore on Undo (including in RTL).
@MainActor
final class PomodoroughTaskRowSwipeUITests: XCTestCase {
    func testBoardFocusMovesBetweenTasksAndUpdatesTimer() {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        let app = launchToday(with: ["Outline", "Review"], contentSize: "UICTContentSizeCategoryL")
        tapRowAction("Start", forTask: "Outline", in: app)
        XCTAssertTrue(app.buttons["Pause"].waitQuickly(timeout: 10))
        XCTAssertEqual(activeTaskLabel(in: app), "Outline")

        tapRowAction("Start", forTask: "Review", in: app)
        XCTAssertTrue(app.buttons["Pause"].exists, "queueing another task must not interrupt active focus")
        let finish = app.buttons["Finish timer"]
        XCTAssertTrue(revealWholly(finish, in: app))
        finish.tap()
        let skip = app.buttons["Skip to Focus"]
        XCTAssertTrue(skip.waitQuickly(timeout: 10))
        skip.tap()
        let start = app.buttons["Start focus"]
        XCTAssertTrue(start.waitQuickly(timeout: 10))
        start.tap()
        XCTAssertTrue(app.buttons["Pause"].waitQuickly(timeout: 10))
        XCTAssertEqual(activeTaskLabel(in: app), "Review")
    }

    func testTaskCompletionAndStartingFocusAreSeparateActions() {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        let app = launchToday(with: ["Outline", "Review"], contentSize: "UICTContentSizeCategoryL")
        tapRowAction("Done", forTask: "Outline", in: app)
        XCTAssertTrue(app.buttons["Start focus"].exists, "completing a task must not start the timer")
        XCTAssertTrue(app.staticTexts["1 done"].waitQuickly(timeout: 10))

        tapRowAction("Start", forTask: "Review", in: app)
        XCTAssertTrue(app.buttons["Pause"].waitQuickly(timeout: 10))
        XCTAssertEqual(activeTaskLabel(in: app), "Review")
    }

    func testVerticalDragStartingOnTaskRowScrollsBoardAtAccessibilityXXXL() {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        let titles = ["AU04 one", "AU04 two", "AU04 three", "AU04 four", "AU04 five"]
        let app = launchToday(with: titles, contentSize: "UICTContentSizeCategoryAccessibilityXXXL")
        let row = bringUpperRowToMiddle(of: titles, in: app)
        let restingX = row.frame.minX
        let distance = app.scrollViews.firstMatch.frame.height * 0.1
        let start = settledMidY(of: row)
        drag(row.coordinate(withNormalizedOffset: .init(dx: 0.5, dy: 0.5)), dy: -distance)
        let raised = settledMidY(of: row)
        XCTAssertLessThan(raised, start - distance / 2, "an upward drag that starts on a row must scroll Today")
        drag(row.coordinate(withNormalizedOffset: .init(dx: 0.5, dy: 0.5)), dy: distance)
        XCTAssertGreaterThan(
            settledMidY(of: row), raised + distance / 2,
            "a downward drag that starts on a row must scroll Today"
        )
        XCTAssertEqual(row.frame.minX, restingX, accuracy: 0.5, "a vertical drag must not move the row sideways")
        XCTAssertFalse(app.buttons["Undo"].exists, "a vertical drag must not delete")
    }

    func testPartialAndFullSwipeDeleteActionsAndUndo() {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        let app = launchToday(with: ["AU04 partial", "AU04 full"], contentSize: "UICTContentSizeCategoryL")
        assertRowRevealCollapseAndDelete(named: "AU04 partial", in: app)
        assertRowDeleteAndUndo(named: "AU04 full", in: app)
    }

    func testRightToLeftSwipeFollowsTheFingerAndRevealsDelete() {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        let rightToLeft = ["-AppleTextDirection", "YES", "-NSForceRightToLeftWritingDirection", "YES"]
        let app = launchToday(with: ["AU04 mirrored"], contentSize: "UICTContentSizeCategoryL", extraArguments: rightToLeft)
        defer { invalidateSharedResetApp(app) }
        let header = app.staticTexts["Today"].firstMatch
        let settings = app.buttons["today.settings-button"]
        XCTAssertTrue(header.waitQuickly(timeout: 10))
        XCTAssertTrue(settings.waitQuickly(timeout: 10))
        XCTAssertGreaterThan(header.frame.midX, settings.frame.midX, "RTL mirrors the Today top bar")

        deleteRowViaMenu(named: "AU04 mirrored", in: app)
        let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        screenshot.name = "ios18-03-rtl-row-delete"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        XCTAssertTrue(app.buttons["task-deletion.undo"].waitQuickly(timeout: 5))
    }

    // MARK: - Helpers

    private func assertRowRevealCollapseAndDelete(named name: String, in app: XCUIApplication) {
        let row = revealRow(named: name, in: app)
        let more = app.buttons["More actions, \(name)"]
        row.tap()
        XCTAssertTrue(more.waitQuickly(timeout: 5), "tapping a row must reveal its action strip")
        XCTAssertFalse(app.buttons["Undo"].exists, "revealing row actions must not delete")
        row.tap()
        XCTAssertTrue(waitUntilAbsent(more, timeout: 5), "tapping an open row must collapse its action strip")
        deleteRowViaMenu(named: name, in: app)
        XCTAssertTrue(waitUntilAbsent(row, timeout: 5), "the deleted row must leave Today")
    }

    private func assertRowDeleteAndUndo(named name: String, in app: XCUIApplication) {
        deleteRowViaMenu(named: name, in: app)
        let row = app.buttons[name]
        XCTAssertTrue(waitUntilAbsent(row, timeout: 10), "the deleted row must leave Today")
        app.buttons["task-deletion.undo"].tap()
        XCTAssertTrue(row.waitQuickly(timeout: 10), "Undo must restore the row")
    }

    private func deleteRowViaMenu(named title: String, in app: XCUIApplication) {
        let row = revealRow(named: title, in: app)
        let more = app.buttons["More actions, \(title)"]
        if !more.exists {
            row.tap()
            if !more.waitQuickly(timeout: 2) {
                row.tap()
            }
        }
        XCTAssertTrue(more.waitQuickly(timeout: 5), "tapping \(title) must reveal More actions")
        revealAboveUndoBanner(more, matching: "More actions, \(title)", in: app)
        XCTAssertTrue(waitUntilHittable(more, in: app, timeout: 5))
        let deleteItem = app.buttons["Delete"]
        more.tap()
        if !deleteItem.waitQuickly(timeout: 5) {
            more.tap()
            XCTAssertTrue(deleteItem.waitQuickly(timeout: 5), "row menu must expose Delete")
        }
        deleteItem.tap()
        XCTAssertTrue(app.staticTexts["Deleted “\(title)”"].waitQuickly(timeout: 5))
    }

    private func tapRowAction(_ action: String, forTask title: String, in app: XCUIApplication) {
        let row = revealRow(named: title, in: app)
        let more = app.buttons["More actions, \(title)"]
        if !more.exists { row.tap() }
        let button = app.buttons[action].firstMatch
        for _ in 0..<4 where !isElementHittable(button) { app.swipeUp() }
        XCTAssertTrue(waitUntilHittable(button, in: app, timeout: 5), "row action \(action) must be reachable")
        button.tap()
    }

    private func revealRow(named title: String, in app: XCUIApplication) -> XCUIElement {
        let row = app.buttons[title]
        revealAboveUndoBanner(row, matching: title, in: app)
        return row
    }

    private func revealAboveUndoBanner(_ element: XCUIElement, matching key: String, in app: XCUIApplication) {
        let scroll = app.scrollViews.firstMatch
        for _ in 0..<8 {
            if let snap = UITestSnapshot.capture(app) {
                let top = scroll.exists ? scroll.frame.minY : snap.windowFrame.minY
                let undoTop = snap.button(matching: "task-deletion.undo")?.frame.minY ?? snap.windowFrame.maxY
                let bannerTextTop = snap.first(type: .staticText) { $0.label.hasPrefix("Deleted “") }?.frame.minY
                    ?? snap.windowFrame.maxY
                let bottom = min(snap.windowFrame.maxY, min(undoTop, bannerTextTop) - 24)
                if let frame = snap.button(matching: key)?.frame,
                   !frame.isEmpty, frame.minY >= top, frame.maxY <= bottom, element.isHittable {
                    return
                }
            }
            if scroll.exists {
                let start = scroll.coordinate(withNormalizedOffset: .init(dx: 0.5, dy: 0.55))
                start.press(
                    forDuration: 0.02,
                    thenDragTo: scroll.coordinate(withNormalizedOffset: .init(dx: 0.5, dy: 0.2)),
                    withVelocity: .fast,
                    thenHoldForDuration: 0.05
                )
            } else {
                app.swipeUp()
            }
        }
        XCTAssertTrue(revealWholly(element, in: app), "control must be reachable: \(key)")
    }

    private func activeTaskLabel(in app: XCUIApplication) -> String {
        let active = app.staticTexts["today.active-task"]
        for _ in 0..<4 where !active.exists { app.swipeDown() }
        XCTAssertTrue(active.waitQuickly(timeout: 10), "active task caption must appear on Today")
        return active.label
    }

    private func launchToday(
        with titles: [String], contentSize: String, extraArguments: [String] = []
    ) -> XCUIApplication {
        let app: XCUIApplication
        if extraArguments.isEmpty {
            app = launchResetTestApplication(
                contentSize: contentSize,
                environment: ["POMODOROUGH_UI_TEST_SEED": uiTestSeedJSON(tasks: titles)]
            )
        } else {
            invalidateSharedResetApp()
            app = silentTestApplication()
            app.launchArguments = [
                "-permission-introduction-completed-v1", "YES",
                "-AppleLanguages", "(en)",
                "-AppleLocale", "en_US",
                "-UIPreferredContentSizeCategoryName", contentSize,
            ] + extraArguments
            app.launchEnvironment["POMODOROUGH_UI_TEST_RESET"] = "1"
            app.launchEnvironment["POMODOROUGH_UI_TEST_SEED"] = uiTestSeedJSON(tasks: titles)
            launchSwipeApp(app)
        }
        XCTAssertTrue(app.buttons["Start focus"].waitQuickly(timeout: 10))
        return app
    }

    private func launchSwipeApp(_ app: XCUIApplication) {
        app.launch()
        if app.buttons["Start focus"].waitQuickly(timeout: 30) { return }
        app.terminate()
        app.launch()
        XCTAssertTrue(app.buttons["Start focus"].waitQuickly(timeout: 30))
    }

    private func bringUpperRowToMiddle(of titles: [String], in app: XCUIApplication) -> XCUIElement {
        let scroll = app.scrollViews.firstMatch
        let band = (scroll.frame.minY + scroll.frame.height * 0.35)...(scroll.frame.minY + scroll.frame.height * 0.65)
        for _ in 0..<12 {
            if let row = upperRow(of: titles, in: app) {
                let y = settledMidY(of: row)
                if band.contains(y) { return row }
                if y < band.lowerBound {
                    drag(scroll.coordinate(withNormalizedOffset: .init(dx: 0.5, dy: 0.25)), dy: scroll.frame.height * 0.2)
                    continue
                }
            }
            drag(scroll.coordinate(withNormalizedOffset: .init(dx: 0.5, dy: 0.75)), dy: -scroll.frame.height * 0.3)
        }
        XCTFail("upper task row never reached the middle of Today")
        return app.buttons[titles[0]]
    }

    private func upperRow(of titles: [String], in app: XCUIApplication) -> XCUIElement? {
        titles
            .map { app.buttons[$0] }
            .filter { $0.exists && !$0.frame.isEmpty }
            .min { $0.frame.minY < $1.frame.minY }
    }

    private func settledMidY(of element: XCUIElement) -> CGFloat {
        var last = element.frame.midY
        for _ in 0..<20 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.08))
            let next = element.frame.midY
            if abs(next - last) < 0.5 { return next }
            last = next
        }
        XCTFail("Today scroll view never settled")
        return last
    }

    private func drag(_ start: XCUICoordinate, dy: CGFloat) {
        start.press(
            forDuration: 0.05,
            thenDragTo: start.withOffset(.init(dx: 0, dy: dy)),
            withVelocity: .slow,
            thenHoldForDuration: 0.3
        )
    }
}
