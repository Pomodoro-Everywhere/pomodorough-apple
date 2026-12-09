import XCTest

@MainActor
private var sharedResetApp: XCUIApplication?
@MainActor
private var sharedResetContentSize: String?
@MainActor
private var sharedResetDisableAnimations: Bool?

/// A silent app on a reset profile in US English, optionally at a forced
/// text size, launched and waiting on the Timer screen (or onboarding when
/// `showOnboarding` is true). Reuses the running simulator process via
/// `pomodorough://ui-test-reset` when both text size and animation mode match,
/// avoiding ~10s per-test cold launches while preserving authentic UIKit
/// Dynamic Type safe areas and animation quiescence.
@MainActor
func launchResetTestApplication(
    contentSize: String? = nil,
    environment: [String: String] = [:],
    showOnboarding: Bool = false,
    disableAnimations: Bool = true
) -> XCUIApplication {
    var resolvedEnv: [String: String] = [
        "POMODOROUGH_UI_TEST_RESET": "1",
        "POMODOROUGH_UI_TEST_DISABLE_ANIMATIONS": disableAnimations ? "1" : "0",
    ]
    if !showOnboarding {
        resolvedEnv["POMODOROUGH_UI_TEST_SKIP_ONBOARDING"] = "1"
    }
    resolvedEnv.merge(environment) { _, new in new }
    let readyButton = showOnboarding ? "Not now" : "Start focus"
    let targetSize = contentSize ?? "UICTContentSizeCategoryL"
    if XCUIDevice.shared.orientation != .portrait {
        XCUIDevice.shared.orientation = .portrait
    }
    if let app = sharedResetApp, app.state == .runningForeground,
       sharedResetContentSize == targetSize,
       sharedResetDisableAnimations == disableAnimations {
        let token = UUID().uuidString
        if let url = uiTestResetURL(contentSize: nil, environment: resolvedEnv, resetToken: token) {
            XCUIDevice.shared.system.open(url)
            if app.windows["pomodorough-reset-\(token)"].waitQuickly(timeout: 10),
               app.buttons[readyButton].waitQuickly(timeout: 15) {
                return app
            }
        }
        invalidateSharedResetApp(app)
    } else if let app = sharedResetApp {
        invalidateSharedResetApp(app)
    }
    return coldLaunchResetApplication(
        contentSize: contentSize,
        targetSize: targetSize,
        disableAnimations: disableAnimations,
        environment: resolvedEnv,
        readyButton: readyButton
    )
}

@MainActor
private func coldLaunchResetApplication(
    contentSize: String?,
    targetSize: String,
    disableAnimations: Bool,
    environment: [String: String],
    readyButton: String
) -> XCUIApplication {
    let app = silentTestApplication()
    app.launchArguments = [
        "-AppleLanguages", "(en)",
        "-AppleLocale", "en_US",
    ]
    if let contentSize {
        app.launchArguments += ["-UIPreferredContentSizeCategoryName", contentSize]
    }
    app.launchEnvironment.merge(environment) { _, new in new }
    app.launch()
    sharedResetApp = app
    sharedResetContentSize = targetSize
    sharedResetDisableAnimations = disableAnimations
    if app.buttons[readyButton].waitQuickly(timeout: 30) { return app }
    // A fresh runtime can refuse the first launch after install.
    app.terminate()
    app.launch()
    XCTAssertTrue(app.buttons[readyButton].waitQuickly(timeout: 30))
    return app
}

/// Terminates `app` and clears the warm-reuse cache. Use after tests that
/// launch with non-resettable process arguments (such as forced RTL), raise
/// system alerts, or explicitly kill and relaunch the app.
@MainActor
func invalidateSharedResetApp(_ app: XCUIApplication? = nil) {
    app?.terminate()
    if let shared = sharedResetApp, shared !== app {
        shared.terminate()
    }
    sharedResetApp = nil
    sharedResetContentSize = nil
    sharedResetDisableAnimations = nil
}

private func uiTestResetURL(
    contentSize: String?,
    environment: [String: String],
    resetToken: String
) -> URL? {
    var payload: [String: Any] = ["environment": environment, "resetToken": resetToken]
    if let contentSize { payload["contentSize"] = contentSize }
    guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) else { return nil }
    let encoded = data.base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
    return URL(string: "pomodorough://ui-test-reset?payload=\(encoded)")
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
func waitUntilHittable(
    _ element: XCUIElement,
    in app: XCUIApplication? = nil,
    timeout: TimeInterval = 10
) -> Bool {
    waitUntil(timeout: timeout) {
        guard element.exists else { return false }
        let frame = element.frame
        guard frame.width > 0, frame.height > 0 else { return false }
        if let app, !app.windows.firstMatch.frame.intersects(frame) { return false }
        return element.isHittable
    }
}

@MainActor
func waitUntilAbsent(_ element: XCUIElement, timeout: TimeInterval = 10) -> Bool {
    waitUntil(timeout: timeout) { !element.exists }
}

/// Returns true only when `element` currently exists and is hittable.
/// Checking `exists` first avoids XCUITest's multi-second implicit wait on
/// absent controls when asserting a bar or button is hidden.
@MainActor
func isElementHittable(_ element: XCUIElement) -> Bool {
    guard element.exists else { return false }
    let frame = element.frame
    guard frame.width > 0, frame.height > 0 else { return false }
    return element.isHittable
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
