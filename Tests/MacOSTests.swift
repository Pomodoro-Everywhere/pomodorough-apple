#if os(macOS)
import AppKit
import CryptoKit
import Foundation
import SwiftUI
import Testing
@testable import Pomodorough

@Suite("macOS")
@MainActor
struct MacOSTests {
    @Test func destinationStateSurvivesSectionRoundTrips() {
        let state = MacOSDestinationState()
        state.taskDraft = "Preserve this task"
        state.networkRoomName = "Design room"
        state.isCreatingRoom = true

        state.selectedTab = .mountains
        state.selectedTab = .today
        state.selectedTab = .settings
        state.selectedTab = .mountains

        #expect(state.taskDraft == "Preserve this task")
        #expect(state.networkRoomName == "Design room")
        #expect(state.isCreatingRoom)
    }

    @Test func googleOAuthAuthorizationURLUsesPKCEStateNonceAndExactRedirect() throws {
        let verifier = "known-verifier"
        let url = try MacGoogleOAuthContract.authorizationURL(
            clientID: "client-id",
            redirectURI: "com.example:/oauth2callback",
            nonce: "nonce-value",
            state: "state-value",
            verifier: verifier
        )
        let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        let query = Dictionary(
            uniqueKeysWithValues: try #require(components.queryItems).compactMap { item in
                item.value.map { (item.name, $0) }
            }
        )
        let expectedChallenge = Data(SHA256.hash(data: Data(verifier.utf8)))
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")

        #expect(components.scheme == "https")
        #expect(components.host == "accounts.google.com")
        #expect(components.path == "/o/oauth2/v2/auth")
        #expect(query == [
            "client_id": "client-id",
            "redirect_uri": "com.example:/oauth2callback",
            "response_type": "code",
            "scope": "openid email profile",
            "nonce": "nonce-value",
            "state": "state-value",
            "code_challenge": expectedChallenge,
            "code_challenge_method": "S256",
            "include_granted_scopes": "true",
        ])
    }

    @Test func googleOAuthCallbackValidatesStateCodeAndProviderErrors() throws {
        let valid = try #require(URL(string: "com.example:/oauth2callback?state=expected&code=code-value"))
        #expect(try MacGoogleOAuthContract.authorizationCode(
            from: valid,
            expectedState: "expected"
        ) == "code-value")

        let mismatch = try #require(URL(string: "com.example:/oauth2callback?state=wrong&code=code-value"))
        #expect(throws: AppError.self) {
            try MacGoogleOAuthContract.authorizationCode(from: mismatch, expectedState: "expected")
        }
        let missingCode = try #require(URL(string: "com.example:/oauth2callback?state=expected"))
        #expect(throws: AppError.self) {
            try MacGoogleOAuthContract.authorizationCode(from: missingCode, expectedState: "expected")
        }
        let declined = try #require(URL(string: "com.example:/oauth2callback?error=access_denied&error_description=User%20cancelled"))
        #expect(throws: GoogleConsentCallbackError.declined) {
            try MacGoogleOAuthContract.authorizationCode(from: declined, expectedState: "expected")
        }
        let rejected = try #require(URL(string: "com.example:/oauth2callback?error=server_error&error_description=Private%20detail"))
        #expect(throws: GoogleConsentCallbackError.rejected) {
            try MacGoogleOAuthContract.authorizationCode(from: rejected, expectedState: "expected")
        }
    }

    /// L2: declining Google consent is a cancelled sign-in, so nothing is
    /// shown; any other Google error shows the authored sentence, never
    /// Google's text.
    @Test func googleConsentCallbackErrorsShowNoProviderText() {
        #expect(UserFacingFailure.isCancelledSignIn(GoogleConsentCallbackError.declined))
        #expect(!UserFacingFailure.isCancelledSignIn(GoogleConsentCallbackError.rejected))
        let sentence = UserFacingFailure.sentence(for: GoogleConsentCallbackError.rejected, during: .signIn)
        #expect(sentence == "Sign-in did not finish. Try again.")
    }

    @Test func googleOAuthTokenRequestUsesSortedEscapedFormContract() throws {
        let request = try MacGoogleOAuthContract.tokenRequest(
            code: "code +/value",
            clientID: "client:id",
            redirectURI: "com.example:/oauth2 callback",
            verifier: "verify~value"
        )

        #expect(request.url?.absoluteString == "https://oauth2.googleapis.com/token")
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/x-www-form-urlencoded")
        #expect(String(decoding: try #require(request.httpBody), as: UTF8.self) ==
            "client_id=client%3Aid&code=code%20%2B%2Fvalue&code_verifier=verify~value&grant_type=authorization_code&redirect_uri=com.example%3A%2Foauth2%20callback")
    }

    @Test func googleOAuthExchangeUsesInjectedTransportAndReturnsIDToken() async throws {
        let response = try #require(HTTPURLResponse(
            url: URL(string: "https://oauth2.googleapis.com/token")!,
            statusCode: 200,
            httpVersion: nil,
            headerFields: ["Content-Type": "application/json"]
        ))
        let transport = RecordingGoogleOAuthTransport(
            data: Data(#"{"id_token":"identity-token"}"#.utf8),
            response: response
        )

        let token = try await MacGoogleOAuthContract.exchangeCode(
            "authorization-code",
            clientID: "client-id",
            redirectURI: "com.example:/oauth2callback",
            verifier: "verifier",
            transport: transport
        )

        #expect(token == "identity-token")
        #expect(transport.requests.count == 1)
    }

    @Test(arguments: [400, 500])
    func googleOAuthExchangeRejectsHTTPFailure(statusCode: Int) async throws {
        let response = try #require(HTTPURLResponse(
            url: URL(string: "https://oauth2.googleapis.com/token")!,
            statusCode: statusCode,
            httpVersion: nil,
            headerFields: nil
        ))
        let transport = RecordingGoogleOAuthTransport(data: Data(), response: response)

        await #expect(throws: AppError.self) {
            try await MacGoogleOAuthContract.exchangeCode(
                "code",
                clientID: "client",
                redirectURI: "com.example:/oauth2callback",
                verifier: "verifier",
                transport: transport
            )
        }
    }

    @Test(arguments: [#"{}"#, #"{"id_token":""}"#])
    func googleOAuthExchangeRejectsMissingIDToken(body: String) async throws {
        let response = try #require(HTTPURLResponse(
            url: URL(string: "https://oauth2.googleapis.com/token")!,
            statusCode: 200,
            httpVersion: nil,
            headerFields: nil
        ))
        let transport = RecordingGoogleOAuthTransport(data: Data(body.utf8), response: response)

        await #expect(throws: AppError.self) {
            try await MacGoogleOAuthContract.exchangeCode(
                "code",
                clientID: "client",
                redirectURI: "com.example:/oauth2callback",
                verifier: "verifier",
                transport: transport
            )
        }
    }

    @Test func googleOAuthCallbackKeepsFirstDuplicateSecurityParameter() throws {
        let callback = try #require(URL(string:
            "com.example:/oauth2callback?state=expected&state=wrong&code=first&code=second"
        ))

        #expect(try MacGoogleOAuthContract.authorizationCode(
            from: callback,
            expectedState: "expected"
        ) == "first")
    }

    @Test func googleOAuthExchangePropagatesTransportCancellation() async {
        await #expect(throws: CancellationError.self) {
            try await MacGoogleOAuthContract.exchangeCode(
                "code",
                clientID: "client",
                redirectURI: "com.example:/oauth2callback",
                verifier: "verifier",
                transport: CancellingGoogleOAuthTransport()
            )
        }
    }

    @Test func macOSIdentityAdapterRejectsAppCallbackAndSignOutIsIdempotent() throws {
        let callback = try #require(URL(string: "com.example:/oauth2callback?code=unused"))
        let provider = SystemGoogleIdentityProvider()

        #expect(!provider.handle(callback))
        provider.signOut()
        provider.signOut()
    }

    @Test @MainActor
    func alarmSchedulerUsesNotificationsWithoutAlarmKit() async throws {
        let notifications = RecordingNotificationBackend()
        notifications.authorizationResult = true
        notifications.canScheduleResult = true
        let scheduler = TimerAlarmScheduler(
            notifications: notifications,
            alarms: RecordingSystemAlarmBackend()
        )
        let timerID = "timer-83a06d73-1d2d-441e-afc2-e36da0518613"

        try await scheduler.requestAuthorization()
        try await scheduler.schedule(timerID: timerID, phase: .focus, duration: 60)
        try await scheduler.pause(timerID: timerID)
        try await scheduler.resume(timerID: timerID, phase: .focus, duration: 30)
        try await scheduler.cancel(timerID: timerID)

        #expect(SystemTimerNotificationBackend().isSupported)
        #expect(notifications.operations == [
            .requestAuthorization,
            .canSchedule,
            .schedule(identifier: "pomodorough.\(timerID)", phase: .focus, duration: 60),
            .remove(identifier: "pomodorough.\(timerID)"),
            .canSchedule,
            .schedule(identifier: "pomodorough.\(timerID)", phase: .focus, duration: 30),
            .remove(identifier: "pomodorough.\(timerID)"),
        ])
    }

    @Test func timerControlsUseInactiveStyleOnlyWhenWindowIsInactive() {
        #expect(TimerControls.usesInactiveStyle(for: .inactive))
        #expect(!TimerControls.usesInactiveStyle(for: .active))
        #expect(!TimerControls.usesInactiveStyle(for: .key))
    }

    @Test func inactiveFinishAndCancelLabelsRenderWithContrast() throws {
        let size = CGSize(width: 400, height: 80)
        let view = TimerControls(
            model: AppModel.preview(.running),
            layout: .landscape,
            group: .secondaryOnly,
            finishCancelArrangement: .oneRow
        )
        .frame(width: size.width, height: size.height)
        .background(.white)
        .environment(\.colorScheme, .light)
        .environment(\.controlActiveState, .inactive)
        let rendering = try lightRendering(of: view, size: size)

        for half in [0 ..< rendering.pixelsWide / 2, rendering.pixelsWide / 2 ..< rendering.pixelsWide] {
            let lines = contrastByTextLine(in: rendering, columns: half, fill: PomodoroughTheme.skySRGB)
            #expect(lines.count == 1)
            #expect(lines.allSatisfy { $0 >= 4.5 })
        }
    }

    @Test func conflictPreviewLinesRenderWithContrast() throws {
        let size = CGSize(width: 700, height: 260)
        let model = AppModel.preview(.resolving)
        let view = HistoryConflictPreview(model: model)
            .frame(width: size.width, height: size.height)
            .background(PomodoroughTheme.panel)
            .environment(\.colorScheme, .light)
        let rendering = try lightRendering(of: view, size: size)

        let lines = contrastByTextLine(
            in: rendering, columns: 0 ..< rendering.pixelsWide, fill: PomodoroughTheme.skySRGB
        )
        let previews = [model.localPreview, model.accountPreview].compactMap { $0 }
        #expect(lines.count == previews.reduce(0) { $0 + ($1.taskTitles.isEmpty ? 4 : 5) })
        #expect(lines.allSatisfy { $0 >= 4.5 })
    }

    @Test(arguments: [6.0, 100.0])
    func inactiveSecondaryCapsuleTakesClicksAcrossItsWidth(x: Double) throws {
        var clicks = 0
        let size = CGSize(width: 200, height: 44)
        let button = Button { clicks += 1 } label: {
            Text("Finish").frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .buttonStyle(MacOSInactiveSecondaryButtonStyle(labelColor: .black))
        .frame(width: size.width, height: size.height)
        let window = offscreenWindow(showing: button, size: size)
        // SwiftUI delivers clicks only in an ordered window; keep it off the displays.
        window.setFrameOrigin(CGPoint(x: -5000, y: -5000))
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))

        try sendMouseEvent(.leftMouseDown, at: CGPoint(x: x, y: size.height / 2), to: window)
        try sendMouseEvent(.leftMouseUp, at: CGPoint(x: x, y: size.height / 2), to: window)
        #expect(clicks == 1)
    }

    private func sendMouseEvent(_ type: NSEvent.EventType, at location: CGPoint, to window: NSWindow) throws {
        window.sendEvent(try #require(NSEvent.mouseEvent(
            with: type,
            location: location,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: type == .leftMouseDown ? 1 : 0
        )))
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    }

    private func offscreenWindow<V: View>(showing view: V, size: CGSize) -> NSWindow {
        let host = NSHostingView(rootView: view)
        host.frame = CGRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        return window
    }

    private func lightRendering<V: View>(of view: V, size: CGSize) throws -> NSBitmapImageRep {
        let host = try #require(offscreenWindow(showing: view, size: size).contentView)
        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        return rep
    }

    /// The best ink contrast of each text line: a run of pixel rows that hold
    /// anything darker than `fill`. Invisible text yields no line at all.
    private func contrastByTextLine(
        in rep: NSBitmapImageRep,
        columns: Range<Int>,
        fill: (red: Double, green: Double, blue: Double)
    ) -> [Double] {
        let fillLuminance = PomodoroughTheme.relativeLuminance(red: fill.red, green: fill.green, blue: fill.blue)
        var lines: [Double] = []
        var line: Double?
        for y in 0 ..< rep.pixelsHigh {
            let darkest = columns.compactMap { luminance(in: rep, x: $0, y: y) }.min() ?? fillLuminance
            let contrast = PomodoroughTheme.contrastRatio(lighter: max(fillLuminance, darkest), darker: darkest)
            if contrast > 1.1 {
                line = max(line ?? 0, contrast)
            } else if let finished = line {
                lines.append(finished)
                line = nil
            }
        }
        return lines + [line].compactMap { $0 }
    }

    private func luminance(in rep: NSBitmapImageRep, x: Int, y: Int) -> Double? {
        guard let color = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return nil }
        return PomodoroughTheme.relativeLuminance(
            red: Double(color.redComponent),
            green: Double(color.greenComponent),
            blue: Double(color.blueComponent)
        )
    }
}

private struct CancellingGoogleOAuthTransport: GoogleOAuthTokenExchangeTransport {
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        throw CancellationError()
    }
}
#endif
