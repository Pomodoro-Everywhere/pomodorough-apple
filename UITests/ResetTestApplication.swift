import XCTest

@MainActor
private var sharedResetApp: XCUIApplication?
@MainActor
private var sharedResetContentSize: String?
@MainActor
private var sharedResetFailureObserver: SharedResetFailureObserver?

private final class SharedResetFailureObserver: NSObject, XCTestObservation {
    func testCaseDidFinish(_ testCase: XCTestCase) {
        guard testCase.testRun?.hasSucceeded == false else { return }
        MainActor.assumeIsolated {
            invalidateSharedResetApp()
        }
    }
}

@MainActor
private func installSharedResetFailureObserverIfNeeded() {
    guard sharedResetFailureObserver == nil else { return }
    let observer = SharedResetFailureObserver()
    sharedResetFailureObserver = observer
    XCTestObservationCenter.shared.addTestObserver(observer)
}

/// A silent app on a reset profile in US English, optionally at a forced
/// text size, launched and waiting on the Timer screen (or onboarding when
/// `showOnboarding` is true). Reuses the running simulator process via
/// `pomodorough://ui-test-reset` whenever the text size matches (toggling
/// `UIView.setAnimationsEnabled` in-process), avoiding ~10s per-test cold
/// launches while preserving authentic UIKit Dynamic Type safe areas.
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
    installSharedResetFailureObserverIfNeeded()
    let readyButton = showOnboarding ? "Not now" : "Start focus"
    let targetSize = contentSize ?? "UICTContentSizeCategoryL"
    if XCUIDevice.shared.orientation != .portrait {
        invalidateSharedResetApp()
        XCUIDevice.shared.orientation = .portrait
    }
    if let app = sharedResetApp, app.state == .runningForeground,
       sharedResetContentSize == targetSize {
        let token = UUID().uuidString
        if let url = uiTestResetURL(contentSize: nil, environment: resolvedEnv, resetToken: token) {
            XCUIDevice.shared.system.open(url)
            let ackID = "pomodorough-reset-\(token)"
            let ready = waitForSnapshot(timeout: 15, in: app) { snap in
                snap.first(type: .window) { $0.identifier == ackID } != nil
                    && snap.button(matching: readyButton) != nil
                    ? true : nil
            }
            if ready == true { return app }
        }
        invalidateSharedResetApp(app)
    } else if let app = sharedResetApp {
        invalidateSharedResetApp(app)
    }
    return coldLaunchResetApplication(
        contentSize: contentSize,
        targetSize: targetSize,
        environment: resolvedEnv,
        readyButton: readyButton
    )
}

@MainActor
private func coldLaunchResetApplication(
    contentSize: String?,
    targetSize: String,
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

    /// Returns once two consecutive samples match, or after ten seconds. A
    /// view that slides in first reports frames it does not keep.
    @MainActor
    func waitUntilFrameSettles() {
        let deadline = Date().addingTimeInterval(10)
        var last = frame
        while Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
            let next = frame
            if next == last { return }
            last = next
        }
    }

    /// `isHittable` once the element stopped moving. Asking while the screen
    /// still turns fails the test instead of answering no.
    @MainActor
    var isHittableAtRest: Bool {
        waitUntilFrameSettles()
        return isHittable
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
        return element.isHittableAtRest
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
    return element.isHittableAtRest
}

@MainActor
extension XCUIApplication {
    func openTodaySettings() {
        let settings = buttons["today.settings-button"]
        XCTAssertTrue(waitUntilHittable(settings))
        settings.tap()
        XCTAssertTrue(navigationBars["Settings"].waitQuickly(timeout: 5))
    }

    func openMountainsTab() {
        openTab("Mountains")
        XCTAssertTrue(navigationBars["Mountains"].waitQuickly(timeout: 10))
    }

    func openTodayTab() {
        openTab("Today")
        XCTAssertTrue(buttons["today.settings-button"].waitQuickly(timeout: 10))
    }

    private func openTab(_ name: String) {
        let tab = tabBars.buttons[name]
        XCTAssertTrue(waitUntilHittable(tab, in: self), "Missing \(name) tab")
        tab.tap()
    }

    /// Opens the typed start field from its button on Today. The field takes
    /// the keyboard focus by itself.
    @discardableResult
    func openTypedStart() -> XCUIElement {
        let trigger = buttons["today.typed-start-button"]
        XCTAssertTrue(trigger.waitQuickly(timeout: 10))
        XCTAssertTrue(revealWholly(trigger, in: self))
        trigger.tap()
        let field = textFields["typed-start-field"]
        XCTAssertTrue(field.waitQuickly(timeout: 10))
        XCTAssertTrue(
            waitUntil(predicate: NSPredicate(format: "hasKeyboardFocus == true"), object: field),
            "opening the typed start field must focus it"
        )
        // The rising keyboard pushes the field up; a tap aimed before that
        // lands on the keyboard.
        field.waitUntilFrameSettles()
        return field
    }

    func closeTypedStart() {
        let close = buttons["typed-start-close"]
        XCTAssertTrue(waitUntilHittable(close, in: self))
        close.tap()
        XCTAssertTrue(buttons["today.typed-start-button"].waitQuickly(timeout: 5))
    }

    func openTodayAccount() {
        openSettingsLink("Account & notifications", title: "Account")
    }

    func openTodayNetwork() {
        openSettingsLink("Sync & rooms", title: "Sync")
    }

    private func openSettingsLink(_ label: String, title: String) {
        openTodaySettings()
        let link = buttons.matching(NSPredicate(format: "label == %@", label)).firstMatch
        for _ in 0..<10 where !isElementHittable(link) { swipeUp() }
        XCTAssertTrue(waitUntilHittable(link), "Missing Settings link: \(label)")
        link.tap()
        XCTAssertTrue(navigationBars[title].waitQuickly(timeout: 5))
    }
}

/// Scrolls until the element is hittable and its whole frame lies inside
/// the window, so taps and screenshot reads near its edges land on screen.
@MainActor
func revealWholly(_ element: XCUIElement, in app: XCUIApplication) -> Bool {
    // A previous landscape test can still be finishing its rotation back to
    // portrait when the next test opens; re-read the window frame each pass.
    if waitUntil(timeout: 2, {
        let window = app.windows.firstMatch.frame
        let frame = element.frame
        return !window.isEmpty && !frame.isEmpty && window.contains(frame) && element.isHittableAtRest
    }) {
        return true
    }
    let origin = app.coordinate(withNormalizedOffset: .zero)
    for _ in 0..<6 {
        let window = app.windows.firstMatch.frame
        let frame = element.frame
        if !window.isEmpty && !frame.isEmpty && window.contains(frame) && element.isHittableAtRest {
            return true
        }
        let delta = frame.midY - window.midY
        let travel = min(window.height * 0.70, max(window.height * 0.2, abs(delta)))
        let startY = delta > 0 ? window.minY + window.height * 0.82 : window.minY + window.height * 0.18
        let endY = startY + (delta > 0 ? -travel : travel)
        origin.withOffset(CGVector(dx: window.midX, dy: startY)).press(
            forDuration: 0.02,
            thenDragTo: origin.withOffset(CGVector(dx: window.midX, dy: endY)),
            withVelocity: .fast,
            thenHoldForDuration: 0.03
        )
    }
    let window = app.windows.firstMatch.frame
    return !window.isEmpty && window.contains(element.frame) && element.isHittableAtRest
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
    accountEmail: String? = nil,
    tasks: [String] = [],
    selectedTaskIndex: Int? = nil,
    history: [[String: Any]] = []
) -> String {
    var payload: [String: Any] = [:]
    if let accountEmail { payload["accountEmail"] = accountEmail }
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

/// Returns true when the runner requested passing-run screenshot/hierarchy
/// evidence (for external Duo/AP07/AP08 audits). Routine CI runs attach
/// screenshots only on failure to save per-test capture and xcresult upload time.
func isUITestEvidenceRequested() -> Bool {
    let env = ProcessInfo.processInfo.environment
    return env["POMODOROUGH_UI_TEST_EVIDENCE"] == "1"
        || env["TEST_RUNNER_POMODOROUGH_UI_TEST_EVIDENCE"] == "1"
        || env["POMODOROUGH_AP07_POSE"] != nil
        || env["TEST_RUNNER_POMODOROUGH_AP07_POSE"] != nil
        || env["POMODOROUGH_AP08_TEXT"] != nil
        || env["TEST_RUNNER_POMODOROUGH_AP08_TEXT"] != nil
        || env["POMODOROUGH_DUO_POSE"] != nil
        || env["TEST_RUNNER_POMODOROUGH_DUO_POSE"] != nil
}

/// Single-XPC accessibility tree snapshot helpers. One `app.snapshot()` call
/// replaces 5-15 separate `.exists`/`.frame`/`.value`/`.count` XPC roundtrips.
struct UITestSnapshot {
    let root: any XCUIElementSnapshot

    @MainActor
    static func capture(_ app: XCUIApplication) -> UITestSnapshot? {
        guard let root = try? app.snapshot() else { return nil }
        return UITestSnapshot(root: root)
    }

    var frame: CGRect { root.frame }

    var windowFrame: CGRect {
        first(type: .window)?.frame ?? root.frame
    }

    func first(
        type: XCUIElement.ElementType? = nil,
        where predicate: (any XCUIElementSnapshot) -> Bool = { _ in true }
    ) -> (any XCUIElementSnapshot)? {
        var stack: [any XCUIElementSnapshot] = [root]
        while let node = stack.popLast() {
            if (type == nil || node.elementType == type), predicate(node) {
                return node
            }
            for child in node.children.reversed() {
                stack.append(child)
            }
        }
        return nil
    }

    func all(
        type: XCUIElement.ElementType? = nil,
        where predicate: (any XCUIElementSnapshot) -> Bool = { _ in true }
    ) -> [any XCUIElementSnapshot] {
        var matches: [any XCUIElementSnapshot] = []
        var stack: [any XCUIElementSnapshot] = [root]
        while let node = stack.popLast() {
            if (type == nil || node.elementType == type), predicate(node) {
                matches.append(node)
            }
            for child in node.children.reversed() {
                stack.append(child)
            }
        }
        return matches
    }

    func button(matching key: String) -> (any XCUIElementSnapshot)? {
        first(type: .button) { $0.identifier == key || $0.label == key }
    }

    func staticText(matching key: String) -> (any XCUIElementSnapshot)? {
        first(type: .staticText) { $0.identifier == key || $0.label == key }
    }

    func other(matching key: String) -> (any XCUIElementSnapshot)? {
        first(type: .other) { $0.identifier == key || $0.label == key }
    }

    func navigationBar(matching key: String) -> (any XCUIElementSnapshot)? {
        first(type: .navigationBar) { $0.identifier == key || $0.label == key }
    }

    func hasSubtree(in container: any XCUIElementSnapshot, type: XCUIElement.ElementType, matching key: String) -> Bool {
        UITestSnapshot(root: container).first(type: type) { $0.identifier == key || $0.label == key } != nil
    }
}

/// Polls `app.snapshot()` once per interval until `extract` returns a value.
@MainActor
func waitForSnapshot<T>(
    timeout: TimeInterval = 10,
    pollInterval: TimeInterval = 0.15,
    in app: XCUIApplication,
    _ extract: (UITestSnapshot) -> T?
) -> T? {
    if let snap = UITestSnapshot.capture(app), let value = extract(snap) { return value }
    let deadline = Date(timeIntervalSinceNow: timeout)
    while Date() < deadline {
        RunLoop.current.run(until: Date(timeIntervalSinceNow: pollInterval))
        if let snap = UITestSnapshot.capture(app), let value = extract(snap) { return value }
    }
    return UITestSnapshot.capture(app).flatMap(extract)
}

/// The steel of unselected indicators and card strokes, in 0...255 sRGB.
func isSteel(_ red: Int, _ green: Int, _ blue: Int) -> Bool {
    abs(red - 143) <= 16 && abs(green - 168) <= 16 && abs(blue - 184) <= 16
}
