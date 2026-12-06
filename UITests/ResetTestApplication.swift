import XCTest

/// A silent app on a reset profile in US English, optionally at a forced
/// text size, launched and waiting on the Timer screen.
@MainActor
func launchResetTestApplication(
    contentSize: String? = nil,
    environment: [String: String] = [:]
) -> XCUIApplication {
    let app = silentTestApplication()
    app.launchArguments = [
        "-permission-introduction-completed-v1", "YES",
        "-AppleLanguages", "(en)",
        "-AppleLocale", "en_US",
    ]
    if let contentSize {
        app.launchArguments += ["-UIPreferredContentSizeCategoryName", contentSize]
    }
    app.launchEnvironment["POMODOROUGH_UI_TEST_RESET"] = "1"
    app.launchEnvironment.merge(environment) { _, new in new }
    app.launch()
    if app.buttons["Start focus"].waitQuickly(timeout: 30) { return app }
    // A fresh runtime can refuse the first launch after install.
    app.terminate()
    app.launch()
    XCTAssertTrue(app.buttons["Start focus"].waitQuickly(timeout: 30))
    return app
}

/// Polls `condition` immediately and then every `pollInterval` until `timeout`.
/// Unlike `XCTWaiter`/`waitForExistence` (which always wait 1.0s before the
/// first poll), this returns in milliseconds when the UI is already ready.
@MainActor
func waitUntil(
    timeout: TimeInterval = 10,
    pollInterval: TimeInterval = 0.05,
    _ condition: () -> Bool
) -> Bool {
    if condition() { return true }
    let deadline = Date(timeIntervalSinceNow: timeout)
    while Date() < deadline {
        RunLoop.current.run(until: Date(timeIntervalSinceNow: pollInterval))
        if condition() { return true }
    }
    return condition()
}

@MainActor
func waitUntil(
    predicate: NSPredicate,
    object: Any,
    timeout: TimeInterval = 10
) -> Bool {
    waitUntil(timeout: timeout) { predicate.evaluate(with: object) }
}

extension XCUIElement {
    @MainActor
    func waitQuickly(timeout: TimeInterval) -> Bool {
        waitUntil(timeout: timeout) { self.exists }
    }
}

@MainActor
func waitUntilHittable(_ element: XCUIElement, timeout: TimeInterval = 10) -> Bool {
    waitUntil(timeout: timeout) { element.exists && element.isHittable }
}

@MainActor
func waitUntilAbsent(_ element: XCUIElement, timeout: TimeInterval = 10) -> Bool {
    waitUntil(timeout: timeout) { !element.exists }
}

/// Scrolls until the element is hittable and its whole frame lies inside
/// the window, so taps and screenshot reads near its edges land on screen.
@MainActor
func revealWholly(_ element: XCUIElement, in app: XCUIApplication) -> Bool {
    let window = app.windows.firstMatch.frame
    for _ in 0..<6 {
        if element.isHittable && window.contains(element.frame) { return true }
        if element.frame.midY > window.midY { app.swipeUp(velocity: .slow) } else { app.swipeDown(velocity: .slow) }
    }
    return element.isHittable && window.contains(element.frame)
}

/// Taps a point given in app points through the element's own normalised
/// coordinates. Absolute app coordinates are mis-mapped on the open iPhone
/// Duo, where the app frame reports the rotated device space; the offset
/// may fall outside the element's frame.
@MainActor
func tap(_ element: XCUIElement, atAppPoint point: CGPoint) {
    let frame = element.frame
    element.coordinate(withNormalizedOffset: CGVector(
        dx: (point.x - frame.minX) / frame.width,
        dy: (point.y - frame.minY) / frame.height
    )).tap()
}

/// Points inside a drawn bar away from its centred label: the middle of
/// each side twentieth, and rows 3 pt inside the top and bottom edges
/// near opposite ends, clear of the corner radius.
enum BarTapPoint {
    case leadingMiddle, trailingMiddle, topTrailing, bottomLeading

    func point(in bar: CGRect) -> CGPoint {
        let near = bar.minX + bar.width * 0.06, far = bar.maxX - bar.width * 0.06
        switch self {
        case .leadingMiddle: return CGPoint(x: bar.minX + bar.width * 0.05, y: bar.midY)
        case .trailingMiddle: return CGPoint(x: bar.maxX - bar.width * 0.05, y: bar.midY)
        case .topTrailing: return CGPoint(x: far, y: bar.minY + 3)
        case .bottomLeading: return CGPoint(x: near, y: bar.maxY - 3)
        }
    }
}

/// Builds the JSON payload for `POMODOROUGH_UI_TEST_SEED` to seed tasks,
/// focus selection, and completed focus history directly into durable storage.
func uiTestSeedJSON(
    tasks: [String] = [],
    selectedTaskIndex: Int? = nil,
    history: [[String: Any]] = []
) -> String {
    var payload: [String: Any] = [:]
    if !tasks.isEmpty { payload["tasks"] = tasks }
    if let selectedTaskIndex { payload["selectedTaskIndex"] = selectedTaskIndex }
    if !history.isEmpty { payload["history"] = history }
    let data = try! JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
    return String(decoding: data, as: UTF8.self)
}

/// The ticket-gold fill of the app's primary bars, in 0...255 sRGB.
func isTicketGold(_ red: Int, _ green: Int, _ blue: Int) -> Bool {
    abs(red - 245) <= 16 && abs(green - 208) <= 16 && abs(blue - 91) <= 16
}

/// The steel of unselected indicators and card strokes, in 0...255 sRGB.
func isSteel(_ red: Int, _ green: Int, _ blue: Int) -> Bool {
    abs(red - 143) <= 16 && abs(green - 168) <= 16 && abs(blue - 184) <= 16
}
