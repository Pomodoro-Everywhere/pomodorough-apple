import XCTest

// Network screen room controls and the Join room sheet, light appearance,
// fresh install with no room.
@MainActor
final class PomodoroughNetworkFormUITests: XCTestCase {
    /// System minimum touch target, in points.
    private static let minimumTouchTarget: CGFloat = 44

    override func setUp() {
        super.setUp()
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        XCUIDevice.shared.appearance = .light
    }

    // IOS27-10: typed invite text keeps its exact case and spelling.
    // Synthesized typing bypasses the keyboard's capitals and corrections,
    // so the spelling checker's red underline is the observable symptom.
    func testInviteFieldKeepsTypedTextExact() throws {
        let app = launchNetworkScreen()
        openJoinSheet(in: app)
        let invite = inviteField(in: app)
        invite.tap()
        let typed = "pomodorough1.notarealinvite tset "
        invite.typeText(typed)
        let value = invite.value as? String ?? ""
        XCTAssertEqual(value, typed, "invite field changed the typed text")
        // The checker marks a word a moment after it ends.
        RunLoop.current.run(until: Date().addingTimeInterval(2))
        attach(named: "IOS27-10-invite-typed")
        let marks = try spellingMarkRuns(in: invite, app: app)
        XCTAssertLessThan(marks.map(\.width).reduce(0, +), 10,
            "spelling marks under the invite: \(marks.map { "\($0.width)x\($0.height)" })")
    }

    /// Red column runs in the field that are not the caret. The caret is
    /// one run a line tall and a few pixels wide; on an SE the typed text
    /// wraps, so it can sit anywhere in the field. A spelling mark is a
    /// row of short dots under a word.
    private func spellingMarkRuns(in field: XCUIElement, app: XCUIApplication) throws -> [RenderedPixels.ColumnRun] {
        let runs = try RenderedPixels.columnRuns(in: field.frame, of: XCUIScreen.main.screenshot(), app: app) { red, green, blue in
            red >= 200 && green <= 110 && blue <= 110
        }
        return runs.filter { $0.height < $0.width * 4 }
    }

    private func launchNetworkScreen() -> XCUIApplication {
        let app = launchResetTestApplication(contentSize: "UICTContentSizeCategoryL")
        let account = app.buttons["Account"]
        XCTAssertTrue(waitUntilHittable(account))
        account.tap()
        let network = app.buttons["Network"]
        XCTAssertTrue(network.waitQuickly(timeout: 10))
        network.tap()
        XCTAssertTrue(app.buttons["Pomodorough Cloud"].waitQuickly(timeout: 10))
        return app
    }

    private func openJoinSheet(in app: XCUIApplication) {
        let join = app.buttons["Join with invite"]
        XCTAssertTrue(join.waitQuickly(timeout: 10))
        for _ in 0..<6 where !join.isHittable { app.swipeUp() }
        join.tap()
        XCTAssertTrue(app.navigationBars["Join room"].waitQuickly(timeout: 10))
    }

    private func inviteField(in app: XCUIApplication) -> XCUIElement {
        let field = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@ AND (elementType == %d OR elementType == %d)",
                "Room invite", XCUIElement.ElementType.textField.rawValue,
                XCUIElement.ElementType.textView.rawValue))
            .firstMatch
        XCTAssertTrue(field.waitQuickly(timeout: 10), "invite field exists")
        return field
    }

    private func attach(named name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
