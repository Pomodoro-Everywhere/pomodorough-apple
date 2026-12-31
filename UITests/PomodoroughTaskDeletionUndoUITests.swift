import XCTest

// IOS27-06: the undo window for a deleted task has no time limit. It ends
// when the user chooses Undo or Delete now, deletes another task, opens
// Settings, or leaves Today. The banner used to commit the deletion after
// five seconds. The window is durable: a process killed inside it finishes
// the deletion at the next start.
@MainActor
final class PomodoroughTaskDeletionUndoUITests: XCTestCase {
    /// Longer than the five-second timeout the undo window used to have.
    private static let formerTimeout: TimeInterval = 7
    /// System minimum touch target, in points.
    private static let minimumTouchTarget: CGFloat = 44

    func testUndoBannerOutlastsFormerTimeoutAndCommitsOnBoundaries() {
        continueAfterFailure = false
        let app = launchToday(
            contentSize: "UICTContentSizeCategoryL",
            seededTasks: ["R2 keep me", "R2 dismiss me", "R2 leave me", "R2 settings fence"]
        )

        assertOutlastsTimeoutAndUndoRestores(named: "R2 keep me", in: app)
        assertDeleteNowCommitsImmediately(named: "R2 dismiss me", in: app)
        assertLeavingTodayCommits(named: "R2 leave me", in: app)
        assertOpeningSettingsCommits(named: "R2 settings fence", in: app)
    }

    func testKillDuringUndoWindowCommitsPendingAndKeepsUndoneTask() {
        continueAfterFailure = false
        let app = launchToday(
            contentSize: "UICTContentSizeCategoryL",
            seededTasks: ["R2 undone window", "R2 killed window"]
        )

        deleteSeededTask(named: "R2 undone window", in: app)
        undoButton(in: app).tap()
        XCTAssertTrue(app.buttons["R2 undone window"].waitQuickly(timeout: 5))

        deleteSeededTask(named: "R2 killed window", in: app)
        app.terminate()
        app.launchArguments = [
            "-AppleLanguages", "(en)",
            "-AppleLocale", "en_US",
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryL",
        ]
        app.launchEnvironment["POMODOROUGH_UI_TEST_RESET"] = nil
        app.launchEnvironment["POMODOROUGH_UI_TEST_SEED"] = nil
        launchUntilTimer(app)
        let restored = app.buttons["R2 undone window"]
        XCTAssertTrue(restored.waitQuickly(timeout: 10), "Undo must survive a restart")
        XCTAssertFalse(app.buttons["R2 killed window"].exists, "a deleted task must not come back")
        XCTAssertFalse(undoButton(in: app).exists)
    }

    func testUndoBannerActionsStayReachableAtAccessibilityXXXL() {
        continueAfterFailure = false
        let app = launchToday(
            contentSize: "UICTContentSizeCategoryAccessibilityXXXL",
            seededTasks: ["R2 large text"]
        )
        deleteSeededTask(named: "R2 large text", in: app)

        let undo = undoButton(in: app)
        let deleteNow = deleteNowButton(in: app)
        guard let snap = settledBannerSnapshot(in: app) else { return XCTFail("Missing XXXL undo banner snapshot") }
        let undoFrame = assertSnapshotReachable(id: "task-deletion.undo", button: undo, in: snap)
        let dismissFrame = assertSnapshotReachable(id: "task-deletion.delete-now", button: deleteNow, in: snap)
        XCTAssertFalse(undoFrame.intersects(dismissFrame), "Undo and Delete now must not overlap")
        if isUITestEvidenceRequested() {
            attachScreenshot(named: "r2-undo-banner-xxxl")
        }

        undo.tap()
        XCTAssertNotNil(waitForSnapshot(timeout: 5, in: app) { next in
            next.button(matching: "task-deletion.undo") == nil
                && next.button(matching: "R2 large text") != nil ? true : nil
        }, "Undo must restore the row")
    }

    // MARK: - Boundary Assertions

    private func assertOutlastsTimeoutAndUndoRestores(named title: String, in app: XCUIApplication) {
        deleteSeededTask(named: title, in: app)
        Thread.sleep(forTimeInterval: Self.formerTimeout)
        let undo = undoButton(in: app)
        let deleteNow = deleteNowButton(in: app)
        guard let snap = UITestSnapshot.capture(app) else { return XCTFail("Missing undo banner snapshot") }
        _ = assertSnapshotReachable(id: "task-deletion.undo", button: undo, in: snap)
        _ = assertSnapshotReachable(id: "task-deletion.delete-now", button: deleteNow, in: snap)
        XCTAssertNotNil(snap.staticText(matching: "Deleted “\(title)”"))
        XCTAssertEqual(snap.button(matching: "task-deletion.delete-now")?.label, "Delete now")
        if isUITestEvidenceRequested() {
            attachScreenshot(named: "r2-undo-banner-after-former-timeout")
        }
        undo.tap()
        XCTAssertNotNil(waitForSnapshot(timeout: 5, in: app) { next in
            next.button(matching: "task-deletion.undo") == nil
                && next.button(matching: title) != nil ? true : nil
        }, "Undo must close the banner and restore the row")
    }

    private func assertDeleteNowCommitsImmediately(named title: String, in app: XCUIApplication) {
        deleteSeededTask(named: title, in: app)
        deleteNowButton(in: app).tap()
        XCTAssertNotNil(waitForSnapshot(timeout: 5, in: app) { next in
            next.button(matching: "task-deletion.undo") == nil
                && next.button(matching: title) == nil ? true : nil
        }, "Delete now must close the banner and finish the deletion")
    }

    private func assertLeavingTodayCommits(named title: String, in app: XCUIApplication) {
        deleteSeededTask(named: title, in: app)
        app.openMountainsTab()
        app.openTodayTab()
        let afterLeave = waitForSnapshot(timeout: 10, in: app) { next in
            next.button(matching: "Start focus") != nil ? next : nil
        }
        XCTAssertNotNil(afterLeave)
        XCTAssertNil(afterLeave?.button(matching: "task-deletion.undo"), "leaving Today must end the undo window")
        XCTAssertNil(afterLeave?.button(matching: title), "leaving Today must finish the deletion")
    }

    private func assertOpeningSettingsCommits(named title: String, in app: XCUIApplication) {
        deleteSeededTask(named: title, in: app)
        app.openTodaySettings()
        let done = app.buttons["Done"].firstMatch
        XCTAssertTrue(done.waitQuickly(timeout: 10), "Settings must open")
        done.tap()
        let afterSettings = waitForSnapshot(timeout: 10, in: app) { next in
            next.button(matching: "Start focus") != nil ? next : nil
        }
        XCTAssertNotNil(afterSettings)
        XCTAssertNil(afterSettings?.button(matching: "task-deletion.undo"), "opening Settings must end the undo window")
        XCTAssertNil(afterSettings?.button(matching: title), "opening Settings must finish the deletion")
    }

    // MARK: - Steps

    private func launchToday(contentSize: String, seededTasks: [String]) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = launchResetTestApplication(
            contentSize: contentSize,
            environment: ["POMODOROUGH_UI_TEST_SEED": uiTestSeedJSON(tasks: seededTasks)]
        )
        XCTAssertTrue(app.buttons["Start focus"].waitQuickly(timeout: 10))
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

    /// Expands a seeded Today task row, deletes it from its row menu, and
    /// waits for the undo banner to appear and hide the row.
    private func deleteSeededTask(named title: String, in app: XCUIApplication) {
        let row = app.buttons[title]
        for _ in 0..<8 where !isElementHittable(row) { app.swipeUp() }
        XCTAssertTrue(revealWholly(row, in: app), "seeded task row must be reachable: \(title)")
        let more = app.buttons["More actions, \(title)"]
        if !more.exists {
            row.tap()
        }
        for _ in 0..<4 where !isElementHittable(more) { app.swipeUp() }
        XCTAssertTrue(waitUntilHittable(more, in: app, timeout: 5), "the row's More actions button must be reachable")
        let deleteAction = app.buttons["Delete"]
        more.tap()
        if !deleteAction.waitQuickly(timeout: 5) {
            more.tap()
            XCTAssertTrue(deleteAction.waitQuickly(timeout: 5), "the row menu must expose Delete")
        }
        deleteAction.tap()
        let deleted = waitForSnapshot(timeout: 5, in: app) { snap in
            snap.button(matching: "task-deletion.undo") != nil
                && snap.button(matching: title) == nil ? true : nil
        }
        XCTAssertNotNil(deleted, "a pending deletion must open the undo banner and leave the list immediately")
    }

    /// The banner slides in from below the window, so its frames count only
    /// once two snapshots in a row agree.
    private func settledBannerSnapshot(in app: XCUIApplication) -> UITestSnapshot? {
        var previous: CGRect?
        return waitForSnapshot(timeout: 5, in: app) { snap in
            guard let frame = snap.button(matching: "task-deletion.undo")?.frame else { return nil }
            defer { previous = frame }
            return frame == previous ? snap : nil
        }
    }

    private func undoButton(in app: XCUIApplication) -> XCUIElement {
        app.buttons["task-deletion.undo"]
    }

    private func deleteNowButton(in app: XCUIApplication) -> XCUIElement {
        app.buttons["task-deletion.delete-now"]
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

    private func attachScreenshot(named name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
