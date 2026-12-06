import XCTest

@MainActor
func silentTestApplication() -> XCUIApplication {
    let app = XCUIApplication()
    // UI app runs in another process: XCTest detection does not cross over,
    // so every launch needs this explicit flag. It stays independent of
    // POMODOROUGH_UI_TEST_RESET on purpose; callers may clear RESET later
    // and silence must survive. Key must match TestAudioSuppression.silenceKey.
    app.launchEnvironment["POMODOROUGH_SILENCE_AUDIO"] = "1"
    // Same reason: without it the UI-tested app binds its Iroh endpoint on
    // the public n0 relays. Must match IrohEndpointNetworkDefault.
    app.launchEnvironment["POMODOROUGH_UI_TEST_IROH_NETWORK"] = "direct-only"
    // Disable UIKit animations during UI tests so XCUITest idle waits do not
    // stall on transition animations. Tests that exercise animations clear it.
    app.launchEnvironment["POMODOROUGH_UI_TEST_DISABLE_ANIMATIONS"] = "1"
    return app
}
