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
        state.showsCompletedFocusBreakdown = true

        state.selectedTab = .tasks
        state.selectedTab = .timer
        state.selectedTab = .network
        state.selectedTab = .history

        #expect(state.taskDraft == "Preserve this task")
        #expect(state.networkRoomName == "Design room")
        #expect(state.isCreatingRoom)
        #expect(state.showsCompletedFocusBreakdown)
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

    @Test func inactiveTimerControlsAndConflictPreviewRenderWithContrast() throws {
        let timerView = TimerControls(model: AppModel.preview(.running), layout: .landscape)
            .padding(24)
            .background(PomodoroughTheme.panel)
            .environment(\.colorScheme, .light)
            .environment(\.controlActiveState, .inactive)
        let timerBitmap = try renderLightBitmap(timerView, size: CGSize(width: 520, height: 140))
        #expect(hasDarkInkPixel(timerBitmap))
        #expect(hasSaturatedAccentPixel(timerBitmap))

        let conflictView = HistoryResolutionView(model: AppModel.preview(.resolving))
            .environment(\.colorScheme, .light)
        let conflictBitmap = try renderLightBitmap(conflictView, size: CGSize(width: 560, height: 520))
        #expect(hasDarkInkPixel(conflictBitmap))
    }

    private func renderLightBitmap<V: View>(_ view: V, size: CGSize) throws -> NSBitmapImageRep {
        let host = NSHostingView(rootView: view)
        host.appearance = NSAppearance(named: .aqua)
        host.frame = CGRect(origin: .zero, size: size)
        let window = NSWindow(
            contentRect: CGRect(origin: .zero, size: size),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        return rep
    }

    private func hasDarkInkPixel(_ rep: NSBitmapImageRep) -> Bool {
        for y in stride(from: 0, to: rep.pixelsHigh, by: 2) {
            for x in stride(from: 0, to: rep.pixelsWide, by: 2) {
                guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                let lum = PomodoroughTheme.relativeLuminance(
                    red: Double(c.redComponent),
                    green: Double(c.greenComponent),
                    blue: Double(c.blueComponent)
                )
                if lum < 0.12 { return true }
            }
        }
        return false
    }

    private func hasSaturatedAccentPixel(_ rep: NSBitmapImageRep) -> Bool {
        for y in stride(from: 0, to: rep.pixelsHigh, by: 2) {
            for x in stride(from: 0, to: rep.pixelsWide, by: 2) {
                guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                let hi = max(c.redComponent, max(c.greenComponent, c.blueComponent))
                let lo = min(c.redComponent, min(c.greenComponent, c.blueComponent))
                if hi - lo > 0.35 { return true }
            }
        }
        return false
    }
}

private struct CancellingGoogleOAuthTransport: GoogleOAuthTokenExchangeTransport {
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        throw CancellationError()
    }
}
#endif
