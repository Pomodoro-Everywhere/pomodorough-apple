import XCTest

// IOS27-06: the undo window for a deleted task has no time limit. It ends
// when the user chooses Undo or Delete now, deletes another task, opens
// Account, or leaves the Tasks screen. The banner used to commit the
// deletion after five seconds. The window is durable: a process killed
// inside it finishes the deletion at the next start.
@MainActor
final class PomodoroughTaskDeletionUndoUITests: XCTestCase {
    /// Longer than the five-second timeout the undo window used to have.
    private static let formerTimeout: TimeInterval = 7
    /// System minimum touch target, in points.
    private static let minimumTouchTarget: CGFloat = 44

    func testUndoBannerOutlastsFormerTimeoutAndCommitsOnBoundaries() {
        continueAfterFailure = false
        let app = launchTasks(
            contentSize: "UICTContentSizeCategoryL",
            seededTasks: ["R2 keep me", "R2 dismiss me", "R2 leave me", "R2 account fence"]
        )

        // Outlasts former 5s timeout, stays reachable above tab bar, and Undo restores.
        let keepRow = deleteSeededTask(named: "R2 keep me", in: app)
        Thread.sleep(forTimeInterval: Self.formerTimeout)
        let undo = undoButton(in: app)
        let deleteNow = deleteNowButton(in: app)
        guard let snap = UITestSnapshot.capture(app) else { return XCTFail("Missing undo banner snapshot") }
        let undoFrame = assertSnapshotReachable(id: "task-deletion.undo", button: undo, in: snap)
        let dismissFrame = assertSnapshotReachable(id: "task-deletion.delete-now", button: deleteNow, in: snap)
        XCTAssertNotNil(snap.staticText(matching: "Deleted “R2 keep me”"))
        XCTAssertEqual(snap.button(matching: "task-deletion.delete-now")?.label, "Delete now", "the second button says what it does")
        assertBannerClearsComposer(undo: undoFrame, dismiss: dismissFrame, in: snap)
        if isUITestEvidenceRequested() {
            attachScreenshot(named: "r2-undo-banner-after-former-timeout")
        }
        undo.tap()
        XCTAssertNotNil(waitForSnapshot(timeout: 5, in: app) { next in
            next.button(matching: "task-deletion.undo") == nil
                && next.staticText(matching: "R2 keep me") != nil ? true : nil
        }, "Undo must close the banner and restore the row")
        _ = keepRow

        // Delete now commits immediately.
        let dismissRow = deleteSeededTask(named: "R2 dismiss me", in: app)
        deleteNowButton(in: app).tap()
        XCTAssertNotNil(waitForSnapshot(timeout: 5, in: app) { next in
            next.button(matching: "task-deletion.undo") == nil
                && next.staticText(matching: "R2 dismiss me") == nil ? true : nil
        }, "Delete now must close the banner and finish the deletion")
        _ = dismissRow

        // Leaving Tasks screen ends the undo window and commits.
        let leaveRow = deleteSeededTask(named: "R2 leave me", in: app)
        app.tabBars.buttons["Timer"].tap()
        XCTAssertTrue(app.buttons["Start focus"].waitQuickly(timeout: 10))
        app.tabBars.buttons["Tasks"].tap()
        let afterLeave = waitForSnapshot(timeout: 10, in: app) { next in
            next.first { $0.label == "New task" } != nil ? next : nil
        }
        XCTAssertNotNil(afterLeave)
        XCTAssertNil(afterLeave?.button(matching: "task-deletion.undo"), "leaving the Tasks screen must end the undo window")
        XCTAssertNil(afterLeave?.staticText(matching: "R2 leave me"), "leaving the Tasks screen must finish the deletion")
        _ = leaveRow

        // Opening Account ends the undo window and commits.
        let accountRow = deleteSeededTask(named: "R2 account fence", in: app)
        app.buttons["Account"].firstMatch.tap()
        let done = app.buttons["Done"].firstMatch
        XCTAssertTrue(done.waitQuickly(timeout: 10), "Account must open")
        done.tap()
        let afterAccount = waitForSnapshot(timeout: 10, in: app) { next in
            next.first { $0.label == "New task" } != nil ? next : nil
        }
        XCTAssertNotNil(afterAccount)
        XCTAssertNil(afterAccount?.button(matching: "task-deletion.undo"), "opening Account must end the undo window")
        XCTAssertNil(afterAccount?.staticText(matching: "R2 account fence"), "opening Account must finish the deletion")
        _ = accountRow
    }

    func testKillDuringUndoWindowCommitsPendingAndKeepsUndoneTask() {
        continueAfterFailure = false
        let app = launchTasks(
            contentSize: "UICTContentSizeCategoryL",
            seededTasks: ["R2 undone window", "R2 killed window"]
        )

        let undoneRow = deleteSeededTask(named: "R2 undone window", in: app)
        undoButton(in: app).tap()
        XCTAssertTrue(undoneRow.waitQuickly(timeout: 5))

        _ = deleteSeededTask(named: "R2 killed window", in: app)
        app.terminate()
        app.launchArguments = [
            "-AppleLanguages", "(en)",
            "-AppleLocale", "en_US",
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryL",
        ]
        app.launchEnvironment["POMODOROUGH_UI_TEST_RESET"] = nil
        app.launchEnvironment["POMODOROUGH_UI_TEST_SEED"] = nil
        launchUntilTimer(app)
        app.tabBars.buttons["Tasks"].tap()
        XCTAssertTrue(composerField(in: app).waitQuickly(timeout: 10))

        XCTAssertTrue(app.staticTexts["R2 undone window"].waitQuickly(timeout: 10), "Undo must survive a restart")
        XCTAssertFalse(app.staticTexts["R2 killed window"].exists, "a deleted task must not come back")
        XCTAssertFalse(undoButton(in: app).exists)
    }

    func testUndoBannerActionsStayReachableAtAccessibilityXXXL() {
        continueAfterFailure = false
        let app = launchTasks(
            contentSize: "UICTContentSizeCategoryAccessibilityXXXL",
            seededTasks: ["R2 large text"]
        )
        let row = deleteSeededTask(named: "R2 large text", in: app)

        let undo = undoButton(in: app)
        let deleteNow = deleteNowButton(in: app)
        guard let snap = UITestSnapshot.capture(app) else { return XCTFail("Missing XXXL undo banner snapshot") }
        let undoFrame = assertSnapshotReachable(id: "task-deletion.undo", button: undo, in: snap)
        let dismissFrame = assertSnapshotReachable(id: "task-deletion.delete-now", button: deleteNow, in: snap)
        XCTAssertFalse(undoFrame.intersects(dismissFrame), "Undo and Delete now must not overlap")
        if isUITestEvidenceRequested() {
            attachScreenshot(named: "r2-undo-banner-xxxl")
        }

        undo.tap()
        XCTAssertNotNil(waitForSnapshot(timeout: 5, in: app) { next in
            next.button(matching: "task-deletion.undo") == nil
                && next.staticText(matching: "R2 large text") != nil ? true : nil
        }, "Undo must restore the row")
        _ = row
    }

    // MARK: - Steps

    private func launchTasks(contentSize: String, seededTasks: [String]) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = launchResetTestApplication(
            contentSize: contentSize,
            environment: ["POMODOROUGH_UI_TEST_SEED": uiTestSeedJSON(tasks: seededTasks)]
        )
        app.tabBars.buttons["Tasks"].tap()
        XCTAssertTrue(composerField(in: app).waitQuickly(timeout: 10))
        return app
    }

    private func launchUntilTimer(_ app: XCUIApplication) {
        app.launch()
        if app.buttons["Start focus"].waitQuickly(timeout: 30) { return }
        // A fresh runtime can refuse the first install and launch.
        app.terminate()
        app.launch()
        XCTAssertTrue(app.buttons["Start focus"].waitQuickly(timeout: 30))
    }

    /// Deletes a seeded task with its row menu, and returns the
    /// row title element, which the open undo window hides.
    private func deleteSeededTask(named title: String, in app: XCUIApplication) -> XCUIElement {
        let row = app.staticTexts[title]
        let more = app.buttons["More actions, \(title)"]
        // At accessibility sizes the lazy board may not create the row until we scroll.
        for _ in 0..<4 where !more.isHittable { app.swipeUp() }
        XCTAssertNotNil(waitForSnapshot(timeout: 10, in: app) { snap in
            snap.staticText(matching: title) != nil ? true : nil
        })
        XCTAssertTrue(more.isHittable, "the row's Delete button must be reachable")
        let deleteTask = app.buttons["Delete task"]
        more.tap()
        if !deleteTask.waitQuickly(timeout: 5) {
            more.tap()
            XCTAssertTrue(deleteTask.waitQuickly(timeout: 5), "the row menu must expose Delete task")
        }
        deleteTask.tap()
        let deleted = waitForSnapshot(timeout: 5, in: app) { snap in
            snap.button(matching: "task-deletion.undo") != nil
                && snap.staticText(matching: title) == nil ? true : nil
        }
        XCTAssertNotNil(deleted, "a pending deletion must open the undo banner and leave the board immediately")
        return row
    }

    private func undoButton(in app: XCUIApplication) -> XCUIElement {
        app.buttons["task-deletion.undo"]
    }

    private func deleteNowButton(in app: XCUIApplication) -> XCUIElement {
        app.buttons["task-deletion.delete-now"]
    }

    private func composerField(in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "New task")).firstMatch
    }

    // MARK: - Assertions

    private func assertSnapshotReachable(id: String, button: XCUIElement, in snap: UITestSnapshot) -> CGRect {
        guard let element = snap.button(matching: id) else {
            XCTFail("\(id) must exist")
            return .zero
        }
        let frame = element.frame
        XCTAssertTrue(button.isHittable, "\(id) must be hittable")
        XCTAssertGreaterThanOrEqual(frame.width, Self.minimumTouchTarget, "\(id) width")
        XCTAssertGreaterThanOrEqual(frame.height, Self.minimumTouchTarget, "\(id) height")
        XCTAssertTrue(snap.windowFrame.contains(frame), "\(id) must stay inside the window")
        return frame
    }

    private func assertBannerClearsComposer(undo: CGRect, dismiss: CGRect, in snap: UITestSnapshot) {
        let banner = undo.union(dismiss)
        for label in ["New task", "Add task"] {
            if let control = snap.first(where: { $0.label == label || $0.identifier == label }) {
                XCTAssertFalse(banner.intersects(control.frame), "the undo banner must not cover \(label)")
            }
        }
        if let tabBar = snap.first(type: .tabBar) {
            XCTAssertLessThanOrEqual(banner.maxY, tabBar.frame.minY, "the undo banner must sit above the tab bar")
        }
    }

    private func attachScreenshot(named name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
