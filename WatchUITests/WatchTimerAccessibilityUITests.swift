import UIKit
import XCTest

/// WCH-02, WCH-03 and WCH-04 on a watch simulator with no paired iPhone, so
/// the phone is unreachable and the timer comes from the seeded cache.
@MainActor
final class WatchTimerAccessibilityUITests: XCTestCase {
    private let largestTextSize = "UICTContentSizeCategoryAccessibilityXXXL"

    func testPauseAndFinishAccessibilityFramesCoverTheVisibleControls() throws {
        let app = try launch(snapshot: .running)
        let pause = app.buttons["Pause"]
        XCTAssertTrue(pause.waitForExistence(timeout: 10))
        XCTAssertGreaterThan(pause.frame.midX, app.frame.midX)
        XCTAssertGreaterThan(pause.frame.midY, app.frame.midY)
        attachScreenshot(app, named: "wch04-running")
        let dial = app.descendants(matching: .any)["Focus, Running"]
        XCTAssertGreaterThanOrEqual(dial.frame.width, app.frame.width * 0.95)
        openFinish(dial, in: app, primary: pause)
    }

    private func openFinish(_ dial: XCUIElement, in app: XCUIApplication, primary: XCUIElement) {
        let finish = app.buttons["Finish timer"]
        XCTAssertTrue(isFullyVisible(primary, in: app))
        XCTAssertGreaterThanOrEqual(primary.frame.height, 43.5)
        XCTAssertGreaterThanOrEqual(primary.frame.width, 43.5)
        XCTAssertFalse(finish.exists)
        dial.press(forDuration: 0.8)
        XCTAssertTrue(finish.waitForExistence(timeout: 3))
        attachScreenshot(app, named: "actions")
        scrollUntilVisible(finish, in: app)
        XCTAssertTrue(isFullyVisible(finish, in: app))
        XCTAssertGreaterThanOrEqual(finish.frame.height, 43.5)
        XCTAssertGreaterThanOrEqual(finish.frame.width, 43.5)
        let cancel = app.buttons["Cancel"]
        scrollUntilVisible(cancel, in: app)
        cancel.tap()
        XCTAssertTrue(finish.waitForNonExistence(timeout: 3))
        XCTAssertTrue(primary.waitForExistence(timeout: 3))
    }

    func testYesterdayProgressIsHiddenOnCachedPausedTimer() throws {
        let app = try launch(snapshot: .yesterday)
        let dial = app.descendants(matching: .any)["Focus, Paused"]
        XCTAssertTrue(dial.waitForExistence(timeout: 10))
        attachScreenshot(app, named: "yesterday")
        XCTAssertEqual(dial.value as? String, "100:00 remaining")
    }

    func testIdleLongPressKeepsStartAvailable() throws {
        let app = try launch(snapshot: .idle)
        let start = app.buttons["Start"]
        XCTAssertTrue(start.waitForExistence(timeout: 10))
        app.descendants(matching: .any)["Focus, Ready"].press(forDuration: 0.8)
        XCTAssertFalse(app.buttons["Short break"].exists)
        XCTAssertFalse(app.buttons["Finish timer"].exists)
        XCTAssertTrue(start.isHittable)
    }

    func testUnreachablePhoneIsAnIconInTheLeadingCorner() throws {
        let app = try launch(snapshot: .running)
        let notice = app.descendants(matching: .any)["iPhone unreachable, showing last synced timer"]
        XCTAssertTrue(notice.waitForExistence(timeout: 10))
        XCTAssertTrue(app.descendants(matching: .any)["Focus, Running"].exists)
        XCTAssertFalse(app.staticTexts["Not connected"].exists)
        XCTAssertLessThan(notice.frame.maxX, app.frame.midX)
        XCTAssertLessThan(notice.frame.maxY, app.frame.height / 4)
        XCTAssertGreaterThanOrEqual(notice.frame.height, 10)
    }

    /// WCH-02: at the largest text size on the 40 mm watch, "Try again"
    /// can be reached without a phone, and the message stays on the screen.
    func testTryAgainIsReachableAtTheLargestTextSize() throws {
        let app = try launch(snapshot: nil, textSize: largestTextSize)
        let tryAgain = app.buttons["Try again"]
        XCTAssertTrue(tryAgain.waitForExistence(timeout: 10))
        attachScreenshot(app, named: "wch02-no-phone-axxxl")
        let message = app.staticTexts["Open Pomodorough on iPhone"]
        XCTAssertTrue(message.exists)
        XCTAssertGreaterThanOrEqual(message.frame.minX, app.frame.minX, "message frame \(message.frame)")
        XCTAssertLessThanOrEqual(message.frame.maxX, app.frame.maxX, "message frame \(message.frame)")
        scrollUntilVisible(tryAgain, in: app)
        attachScreenshot(app, named: "wch02-no-phone-axxxl-scrolled")
        XCTAssertTrue(isFullyVisible(tryAgain, in: app), "Try again \(tryAgain.frame) in \(app.frame)")
    }

    /// WCH-02: at the largest text size on the 40 mm watch, "Pomodorough"
    /// does not break in the middle. Kept whole, the message takes three
    /// lines ("Open", "Pomodorough", "on iPhone"). A plain wrapping text
    /// hyphenates the name instead ("Pomodor-", "ough on") and takes four,
    /// because "Open Pomo-" does not fit on one line either. XCUI exposes
    /// no line count, so the test counts the rows of white text in a
    /// screenshot of the message.
    func testPhoneMessageKeepsPomodoroughWholeAtTheLargestTextSize() throws {
        let app = try launch(snapshot: nil, textSize: largestTextSize)
        let message = app.staticTexts["Open Pomodorough on iPhone"]
        XCTAssertTrue(message.waitForExistence(timeout: 10))
        scrollUntilVisible(message, in: app)
        attachScreenshot(app, named: "wch02-message-axxxl")
        let lines = try XCTUnwrap(TextLineCounter.lineCount(of: message.frame, in: app))
        XCTAssertTrue((2...3).contains(lines), "message \(message.frame) shows \(lines) lines")
    }

    func testPausedControlsAreReachableAtTheLargestTextSize() throws {
        for attempt in 0...1 {
            let seed = Date()
            let app = try launch(snapshot: .paused, textSize: largestTextSize, at: seed)
            let dial = app.descendants(matching: .any)["Focus, Paused"]
            XCTAssertTrue(dial.waitForExistence(timeout: 10))
            let value = dial.value as? String
            // Only a day change during launch invalidates the current-day fixture.
            if attempt == 0, !Calendar.current.isDateInToday(seed) {
                app.terminate()
                continue
            }
            attachScreenshot(app, named: "wch02-paused-axxxl")
            XCTAssertEqual(value, "100:00 remaining, Pomodoro progress: 2/4")
            openFinish(dial, in: app, primary: app.buttons["Resume"])
            return
        }
    }

    private func launch(snapshot: SeededTimer?, textSize: String? = nil, at date: Date = Date()) throws -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        // A string value is not Data, so the app sees no cached snapshot.
        let cachedSnapshot = try snapshot?.plistData(at: date) ?? "none"
        app.launchArguments += ["-watch-timer-snapshot", cachedSnapshot]
        if let textSize {
            app.launchArguments += ["-UIPreferredContentSizeCategoryName", textSize]
        }
        app.launchEnvironment["POMODOROUGH_SILENCE_AUDIO"] = "1"
        app.launch()
        return app
    }

    /// A control cut by the screen edge can still be hittable at its
    /// centre, so reachable here means the whole frame is on screen.
    private func scrollUntilVisible(_ element: XCUIElement, in app: XCUIApplication) {
        for _ in 0..<6 where !isFullyVisible(element, in: app) {
            app.swipeUp()
        }
    }

    private func isFullyVisible(_ element: XCUIElement, in app: XCUIApplication) -> Bool {
        element.isHittable && app.frame.insetBy(dx: -0.5, dy: -0.5).contains(element.frame)
    }

    private func attachScreenshot(_ app: XCUIApplication, named name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

/// Counts lines of light text on the black watch background: each run of
/// screenshot rows that holds a bright pixel is one line. Letters with
/// ascenders and capitals join the dot of "i" to its line.
private enum TextLineCounter {
    @MainActor
    static func lineCount(of frame: CGRect, in app: XCUIApplication) -> Int? {
        guard let screen = app.screenshot().image.cgImage else { return nil }
        let scale = CGFloat(screen.width) / app.frame.width
        let region = frame.offsetBy(dx: -app.frame.minX, dy: -app.frame.minY)
        let pixels = CGRect(
            x: region.minX * scale, y: region.minY * scale,
            width: region.width * scale, height: region.height * scale
        ).integral.intersection(CGRect(x: 0, y: 0, width: screen.width, height: screen.height))
        guard let text = screen.cropping(to: pixels) else { return nil }
        return inkRuns(in: grayscale(text), width: text.width)
    }

    private static func grayscale(_ image: CGImage) -> [UInt8] {
        var gray = [UInt8](repeating: 0, count: image.width * image.height)
        gray.withUnsafeMutableBytes { buffer in
            let context = CGContext(
                data: buffer.baseAddress, width: image.width, height: image.height,
                bitsPerComponent: 8, bytesPerRow: image.width,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
            )
            context?.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        return gray
    }

    /// Anti-aliased edges stay below half brightness, so the gap between
    /// two lines counts as background.
    private static func inkRuns(in gray: [UInt8], width: Int) -> Int {
        guard width > 0 else { return 0 }
        var runs = 0
        var previousRowHasInk = false
        for rowStart in stride(from: 0, to: gray.count, by: width) {
            let hasInk = gray[rowStart..<rowStart + width].contains { $0 > 127 }
            if hasInk && !previousRowHasInk { runs += 1 }
            previousRowHasInk = hasInk
        }
        return runs
    }
}

/// A cached timer in the shape WatchSyncService stores: JSONEncoder output
/// with dates as seconds since the reference date.
private enum SeededTimer: String {
    case yesterday
    case idle
    case running
    case paused

    func plistData(at date: Date) throws -> String {
        let now = date.timeIntervalSinceReferenceDate
        let day = try XCTUnwrap(Calendar.current.dateInterval(of: .day, for: date))
        let sample = self == .yesterday ? day.start.addingTimeInterval(-1) : date
        let countedDay = try XCTUnwrap(Calendar.current.dateInterval(of: .day, for: sample))
        let json: [String: Any] = [
            "phase": "focus",
            "status": self == .yesterday ? "paused" : rawValue,
            "sequence": 1,
            "longBreakProgress": 2,
            "timerId": "watch-ui-test-timer",
            "plannedDurationMs": 6_000_000,
            "elapsedAtAnchorMs": self == .running ? 60_000 : 0,
            "anchorAt": now,
            "selectedPhase": "focus",
            "focusDurationMs": 6_000_000,
            "shortBreakDurationMs": 300_000,
            "longBreakDurationMs": 900_000,
            "updatedAt": now,
            "longBreakProgressDay": try JSONSerialization.jsonObject(with: JSONEncoder().encode(countedDay)),
        ]
        let data = try JSONSerialization.data(withJSONObject: json)
        return "<" + data.map { String(format: "%02x", $0) }.joined() + ">"
    }
}
