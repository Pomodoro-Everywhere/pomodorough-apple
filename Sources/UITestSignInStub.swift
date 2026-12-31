#if DEBUG && os(iOS)
import Foundation

/// UI-test sign-in without Google or the network. The DEBUG launch
/// environment `POMODOROUGH_UI_TEST_SIGN_IN_AS=<email>` selects it: the app
/// runs its own sign-in path, and this stub answers as Google and as the
/// server. Every request that is not part of signing in fails with 503.
enum UITestSignInStub {
    static let environmentKey = "POMODOROUGH_UI_TEST_SIGN_IN_AS"

    @MainActor
    static func model(environment: [String: String], roomStore: IrohRoomStore) -> AppModel {
        guard let email = environment[environmentKey] else { return AppModel(roomStore: roomStore) }
        UITestSignInServer.email = email
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [UITestSignInServer.self]
        return AppModel(
            api: APIClient(
                session: URLSession(configuration: configuration),
                keychain: UITestCredentialStore()
            ),
            roomStore: roomStore,
            googleIdentityProvider: UITestGoogleIdentityProvider()
        )
    }
}

private struct UITestGoogleIdentityProvider: GoogleIdentityProviding {
    func identityToken(nonce: String) async throws -> String { "ui-test" }
    func handle(_ url: URL) -> Bool { false }
    func signOut() {}
}

/// Credentials in memory: an unsigned simulator build has no Keychain.
private final class UITestCredentialStore: TokenStoring, LogoutRevocationStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var pair: TokenPair?
    private var obligations: [LogoutRevocationObligation] = []

    func load() throws -> TokenPair? { lock.withLock { pair } }
    func save(_ tokens: TokenPair) throws { lock.withLock { pair = tokens } }
    func delete() throws { lock.withLock { pair = nil } }

    func load() throws -> [LogoutRevocationObligation] { lock.withLock { obligations } }
    func append(_ obligation: LogoutRevocationObligation) throws {
        lock.withLock { obligations.append(obligation) }
    }
    func replace(_ obligation: LogoutRevocationObligation) throws {
        lock.withLock { obligations = obligations.map { $0.id == obligation.id ? obligation : $0 } }
    }
    func remove(id: UUID) throws { lock.withLock { obligations.removeAll { $0.id == id } } }
}

private final class UITestSignInServer: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var email = ""

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url else { return }
        let body = Self.body(for: url.path)
        guard let response = HTTPURLResponse(
            url: url, statusCode: body == nil ? 503 : 200, httpVersion: nil,
            headerFields: ["Content-Type": "application/json"]
        ) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data((body ?? "{}").utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    private static func body(for path: String) -> String? {
        let expiry = "2099-01-01T00:00:00Z"
        switch path {
        case "/api/v1/auth/google/challenge":
            return #"{"challenge":"ui-test","nonce":"ui-test","expiresAt":"\#(expiry)"}"#
        case "/api/v1/auth/google/exchange":
            return #"{"accessToken":"ui-test","accessTokenExpiresAt":"\#(expiry)","#
                + #""refreshToken":"ui-test","refreshTokenExpiresAt":"\#(expiry)"}"#
        case "/api/v1/me":
            return #"{"user":{"id":"ui-test-account","email":"\#(email)","name":"UI test","avatarUrl":""},"csrfToken":""}"#
        default:
            return nil
        }
    }
}
#endif
