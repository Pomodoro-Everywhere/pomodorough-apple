import Foundation
import OSLog

enum AccountDeletionOutcome: Equatable, Sendable {
    case committed
    case rejected(String)
    case unknown(String)
}

actor APIClient: LogoutRevoking, LogoutSessionDetaching {
    private static let logger = Logger(
        subsystem: "me.egigoka.pomodorough",
        category: "APIClient"
    )
    private let baseURL: URL
    private let session: URLSession
    private let keychain: any TokenStoring
    nonisolated let logoutRevocationStore: any LogoutRevocationStoring
    private let wallNow: @Sendable () -> Date
    private let uptime: @Sendable () -> TimeInterval
    private var tokens: TokenPair?
    private var refreshTask: Task<TokenPair, Error>?
    private var tokenGeneration = 0
    private var accountDeletionInFlight = false

    init(
        baseURL: URL = URL(string: "https://pomodorough.egigoka.me")!,
        session: URLSession = .shared,
        keychain: any TokenStoring = KeychainStore(),
        logoutRevocationStore: (any LogoutRevocationStoring)? = nil,
        wallNow: @escaping @Sendable () -> Date = { Date() },
        uptime: @escaping @Sendable () -> TimeInterval = { MonotonicClock.continuousUptime() }
    ) {
        self.baseURL = baseURL
        self.session = session
        self.keychain = keychain
        self.logoutRevocationStore = logoutRevocationStore
            ?? (keychain as? any LogoutRevocationStoring)
            ?? KeychainLogoutRevocationStore()
        self.wallNow = wallNow
        self.uptime = uptime
    }

    func restoreTokens() throws -> Bool {
        try installRestoredTokens(keychain.load())
    }

    func restoreTokens(excluding store: any LogoutRevocationStoring) throws -> Bool {
        let loaded = try keychain.load()
        let obligations = try store.load()
        let retiredRefreshTokens = Set(obligations.flatMap {
            [$0.activeCredentialRefreshToken, $0.tokens.refreshToken]
        })
        guard let loaded else { return installRestoredTokens(nil) }
        guard !retiredRefreshTokens.contains(loaded.refreshToken) else {
            _ = installRestoredTokens(nil)
            _ = deleteDetachedCredential(refreshToken: loaded.refreshToken)
            return false
        }
        return installRestoredTokens(loaded)
    }

    private func installRestoredTokens(_ restored: TokenPair?) -> Bool {
        tokens = restored
        tokenGeneration += 1
        refreshTask?.cancel()
        refreshTask = nil
        return restored != nil
    }

    func challenge() async throws -> NativeChallenge {
        try await send("/api/v1/auth/google/challenge", method: "POST", authenticated: false)
    }

    func exchange(_ request: NativeExchangeRequest) async throws -> MeResponse {
        let pair: TokenPair = try await send(
            "/api/v1/auth/google/exchange",
            method: "POST",
            body: request,
            authenticated: false
        )
        tokenGeneration += 1
        refreshTask?.cancel()
        refreshTask = nil
        try keychain.save(pair)
        tokens = pair
        return try await me()
    }

    func me() async throws -> MeResponse {
        try await send("/api/v1/me", authenticated: true)
    }

    func sync(
        _ request: SyncRequest,
        omitOpenEnded: Bool = false
    ) async throws -> TimedHTTPResponse<SyncResponse> {
        let generation = tokenGeneration
        do {
            return try await sendTimed(
                "/api/v1/sync",
                method: "POST",
                body: SyncAPIRequest(request, omitOpenEnded: omitOpenEnded),
                authenticated: true,
                reportsLegacyOpenEndedRejection: !omitOpenEnded
                    && request.commands.contains(where: { $0.openEnded == true })
            )
        } catch is LegacyOpenEndedRejectedError {
            guard generation == tokenGeneration else { throw AppError.unauthorized }
            return try await sync(request, omitOpenEnded: true)
        } catch is DecodingError {
            throw AppError.invalidResponse
        }
    }

    func syncTaskCompletions(
        _ edits: [TaskCompletionEdit], incarnation: String
    ) async throws -> TaskCompletionSnapshot? {
        do {
            let result = try await perform(
                "/api/v1/task-completions", method: "POST", body: ["changes": edits],
                authenticated: true, reportsMissingRoute: true, incarnation: incarnation
            )
            return try JSONDecoder.apiResponse(TaskCompletionSnapshot.self, from: result.data)
        } catch is MissingRouteError {
            return nil
        }
    }

    func syncTaskPlans(
        _ changes: [TaskPlan], incarnation: String
    ) async throws -> TaskPlansSnapshot? {
        do {
            let result = try await perform(
                "/api/v1/task-plans", method: "POST", body: ["changes": changes],
                authenticated: true, reportsMissingRoute: true, incarnation: incarnation
            )
            return try JSONDecoder.apiResponse(TaskPlansSnapshot.self, from: result.data)
        } catch is MissingRouteError {
            return nil
        }
    }

    func bootstrap(_: SyncRequest) async throws -> TimedHTTPResponse<BootstrapResponse> {
        do {
            let response: TimedHTTPResponse<BootstrapResponse> = try await sendTimed(
                "/api/v1/bootstrap",
                authenticated: true,
                reportsMissingRoute: true
            )
            return try response.map { try $0.validatingEmptyAcknowledgements() }
        } catch is MissingRouteError {
            throw AppError.historyReplacementUnavailable
        } catch is DecodingError {
            throw AppError.invalidResponse
        }
    }

    func resolveBootstrap(
        _ request: BootstrapResolveRequest,
        omitOpenEnded: Bool = false
    ) async throws -> TimedHTTPResponse<BootstrapResponse> {
        let generation = tokenGeneration
        do {
            return try await sendTimed(
                "/api/v1/bootstrap/resolve",
                method: "POST",
                body: BootstrapResolveAPIRequest(request, omitOpenEnded: omitOpenEnded),
                authenticated: true,
                reportsMissingRoute: true,
                reportsLegacyOpenEndedRejection: !omitOpenEnded
                    && request.commands.contains(where: { $0.openEnded == true })
            )
        } catch is LegacyOpenEndedRejectedError {
            guard generation == tokenGeneration else { throw AppError.unauthorized }
            return try await resolveBootstrap(request, omitOpenEnded: true)
        } catch is MissingRouteError {
            throw AppError.historyReplacementUnavailable
        } catch is DecodingError {
            throw AppError.invalidResponse
        }
    }

    func syncV2(body: Data) async throws -> TimedHTTPResponse<Data> {
        var request = URLRequest(url: baseURL.appending(path: "/api/v2/sync"))
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(try await validAccessToken())", forHTTPHeaderField: "Authorization")
        let requestWall = wallNow()
        let requestUptime = uptime()
        let (data, response) = try await session.data(for: request)
        let responseUptime = uptime()
        guard let http = response as? HTTPURLResponse else { throw AppError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else {
            if http.statusCode == 401 { throw AppError.unauthorized }
            let message = (try? JSONDecoder.api.decode(APIError.self, from: data).error)
                ?? "Request failed (\(http.statusCode))."
            if http.statusCode == 409 { throw AppError.conflict(message) }
            throw AppError.server(message)
        }
        return TimedHTTPResponse(
            value: data,
            requestWall: requestWall,
            requestUptime: requestUptime,
            responseUptime: responseUptime
        )
    }

    /// Reads one sealed month. The bytes are untrusted until Core verifies them.
    func historySegment(_ id: String) async throws -> Data {
        var request = URLRequest(url: baseURL.appending(path: "/api/v2/sync/segments/\(id)"))
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(try await validAccessToken())", forHTTPHeaderField: "Authorization")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw AppError.invalidResponse }
        guard http.statusCode != 401 else { throw AppError.unauthorized }
        // A reset of the account removes the month. The next page no longer names it.
        guard http.statusCode == 200 else {
            throw AppError.server("History segment request failed (\(http.statusCode)).")
        }
        return data
    }

    func reportSyncV2Divergence(deviceID: String, mismatch: EventLogFingerprintMismatch) async {
        guard let token = try? await validAccessToken() else { return }
        await BackgroundSyncCoordinator.reportDivergence(
            baseURL: baseURL,
            accessToken: token,
            deviceID: deviceID,
            mismatch: mismatch,
            session: session
        )
    }

    func registerPushToken(
        with coordinator: BackgroundSyncCoordinator,
        accountID: String,
        deviceID: String,
        sandbox: Bool
    ) async -> Bool {
        // Reading the credentials may refresh them over the network.
        guard await coordinator.hasAPNsToken else { return false }
        guard let token = try? await validAccessToken() else { return false }
        return await coordinator.registerCurrentTokenIfNeeded(
            baseURL: baseURL,
            accessToken: token,
            accountID: accountID,
            deviceID: deviceID,
            sandbox: sandbox,
            session: session
        )
    }

    func eventLogHeadEvents() async throws -> AsyncThrowingStream<EventLogHeadHint, Error> {
        var request = URLRequest(url: baseURL.appending(path: "/api/v2/stream"))
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(try await validAccessToken())", forHTTPHeaderField: "Authorization")
        let streamRequest = request
        let session = self.session
        return AsyncThrowingStream<EventLogHeadHint, Error>(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let task = Task {
                do {
                    let (bytes, response) = try await session.bytes(for: streamRequest)
                    guard let http = response as? HTTPURLResponse else { throw AppError.invalidResponse }
                    if http.statusCode == 401 { throw AppError.unauthorized }
                    try Self.checkStreamRateLimit(http)
                    guard RevisionStreamResponse.isValid(
                        statusCode: http.statusCode,
                        contentType: http.value(forHTTPHeaderField: "Content-Type")
                    ) else {
                        throw AppError.server("Invalid event log stream response (\(http.statusCode)).")
                    }
                    var decoder = SSEEventLogHeadDecoder()
                    for try await byte in bytes {
                        try Task.checkCancellation()
                        if let hint = try decoder.consume(byte: byte) {
                            continuation.yield(hint)
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func revisionEvents() async throws -> AsyncThrowingStream<Int64, Error> {
        var request = URLRequest(url: baseURL.appending(path: "/api/v1/stream"))
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(try await validAccessToken())", forHTTPHeaderField: "Authorization")
        let streamRequest = request
        let session = self.session

        return AsyncThrowingStream<Int64, Error>(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let task = Task {
                do {
                    let (bytes, response) = try await session.bytes(for: streamRequest)
                    guard let http = response as? HTTPURLResponse else { throw AppError.invalidResponse }
                    if http.statusCode == 401 { throw AppError.unauthorized }
                    try Self.checkStreamRateLimit(http)
                    guard RevisionStreamResponse.isValid(
                        statusCode: http.statusCode,
                        contentType: http.value(forHTTPHeaderField: "Content-Type")
                    ) else {
                        throw AppError.server("Invalid revision stream response (\(http.statusCode)).")
                    }

                    var decoder = SSERevisionStreamDecoder()
                    for try await byte in bytes {
                        try Task.checkCancellation()
                        if let revision = try decoder.consume(byte: byte) {
                            continuation.yield(revision)
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private static func checkStreamRateLimit(_ response: HTTPURLResponse) throws {
        guard response.statusCode == 429 else { return }
        throw RevisionStreamRateLimitError(
            retryAfterSeconds: parseRetryAfterSeconds(response.value(forHTTPHeaderField: "Retry-After"))
        )
    }

    static func parseRetryAfterSeconds(_ header: String?) -> Double? {
        guard let raw = header?.trimmingCharacters(in: .whitespacesAndNewlines),
              let seconds = Double(raw), seconds.isFinite, seconds > 0 else {
            return nil
        }
        return min(max(seconds, 1), 300)
    }

    func logout() async throws {
        _ = try await perform(
            "/api/v1/auth/logout",
            method: "POST",
            body: Optional<String>.none,
            authenticated: true
        )
        try clearTokens()
    }

    func detachLogoutObligation(
        into store: any LogoutRevocationStoring
    ) throws -> LogoutRevocationObligation? {
        guard let tokens else { return nil }
        let obligation = LogoutRevocationObligation(tokens: tokens)
        try store.append(obligation)
        clearInMemoryTokens()
        do {
            try keychain.delete()
        } catch {
            Self.logger.error("detachLogoutObligation keychain delete failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
            SentryCapture.capture(error)
        }
        return obligation
    }

    func deleteDetachedCredential(refreshToken: String) -> Bool {
        do {
            guard let stored = try keychain.load() else { return true }
            guard stored.refreshToken == refreshToken else { return true }
            try keychain.delete()
            return true
        } catch {
            Self.logger.error("deleteDetachedCredential failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
            SentryCapture.capture(error)
            return false
        }
    }

    func revoke(_ obligation: LogoutRevocationObligation) async -> LogoutRevocationResult {
        if obligation.requiresRefresh {
            do {
                let tokens = try await refreshForRevocation(obligation.tokens.refreshToken)
                return .refreshed(tokens)
            } catch AppError.unauthorized {
                return .refreshUnauthorized
            } catch {
                Self.logger.error("revoke refresh failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
                SentryCapture.capture(error)
                return .retry
            }
        }
        return await submitRevocation(accessToken: obligation.tokens.accessToken)
    }

    func deleteAccount(confirmation: String) async -> AccountDeletionOutcome {
        guard !accountDeletionInFlight, let retained = tokens else {
            return .unknown(AppError.unauthorized.localizedDescription)
        }
        accountDeletionInFlight = true
        defer { accountDeletionInFlight = false }
        let generation = tokenGeneration
        refreshTask?.cancel()
        refreshTask = nil
        do {
            var result = try await submitAccountDeletion(confirmation: confirmation, accessToken: retained.accessToken)
            guard generation == tokenGeneration, tokens == retained else { throw AppError.unauthorized }
            if result.response.statusCode == 401 {
                let accessToken = try await refreshedAccessToken(retained, generation: generation)
                guard generation == tokenGeneration else { throw AppError.unauthorized }
                result = try await submitAccountDeletion(confirmation: confirmation, accessToken: accessToken)
                guard generation == tokenGeneration else { throw AppError.unauthorized }
            }
            return accountDeletionOutcome(data: result.data, response: result.response)
        } catch {
            Self.logger.error("deleteAccount failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
            SentryCapture.capture(error)
            return .unknown(UserFacingFailure.sentence(for: error, during: .deleteAccount))
        }
    }

    private func submitAccountDeletion(confirmation: String, accessToken: String) async throws -> (data: Data, response: HTTPURLResponse) {
        var request = URLRequest(url: baseURL.appending(path: "/api/v1/account"))
        request.httpMethod = "DELETE"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONEncoder.api.encode(DeleteAccountRequest(confirmation: confirmation))
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw AppError.server(String(localized: "Account deletion returned an invalid response."))
        }
        return (data, http)
    }

    /// The server's text goes to the log only; the person reads an authored sentence.
    private func accountDeletionOutcome(data: Data, response: HTTPURLResponse) -> AccountDeletionOutcome {
        if response.statusCode == 204 { return .committed }
        let message = (try? JSONDecoder.api.decode(APIError.self, from: data).error)
            ?? "Request failed (\(response.statusCode))."
        let status = response.statusCode
        Self.logger.error("deleteAccount answered \(status, privacy: .public): \(message, privacy: .private)")
        guard (400..<500).contains(status) else {
            return .unknown(UserFacingFailure.sentence(for: AppError.server(message), during: .deleteAccount))
        }
        return .rejected(String(
            localized: "account-deletion.rejected",
            defaultValue: "The server did not accept the account deletion. Check the confirmation, then try again."
        ))
    }

    func clearTokens() throws {
        clearInMemoryTokens()
        try keychain.delete()
    }

    private func clearInMemoryTokens() {
        tokenGeneration += 1
        refreshTask?.cancel()
        refreshTask = nil
        tokens = nil
    }

    private func validAccessToken() async throws -> String {
        guard let tokens else { throw AppError.unauthorized }
        if accountDeletionInFlight || tokens.accessTokenExpiresAt.timeIntervalSinceNow > 30 {
            return tokens.accessToken
        }
        return try await refreshedAccessToken(tokens, generation: tokenGeneration)
    }

    private func refreshedAccessToken(_ tokens: TokenPair, generation: Int) async throws -> String {
        if let refreshTask {
            let pair = try await refreshTask.value
            guard generation == tokenGeneration else { throw AppError.unauthorized }
            return pair.accessToken
        }

        let task = Task { try await refresh(tokens.refreshToken, generation: generation) }
        refreshTask = task
        defer {
            if generation == tokenGeneration { refreshTask = nil }
        }
        let pair = try await task.value
        guard generation == tokenGeneration else { throw AppError.unauthorized }
        return pair.accessToken
    }

    private func refresh(_ refreshToken: String, generation: Int) async throws -> TokenPair {
        let pair: TokenPair = try await send(
            "/api/v1/auth/refresh",
            method: "POST",
            body: RefreshRequest(refreshToken: refreshToken),
            authenticated: false
        )
        try Task.checkCancellation()
        guard generation == tokenGeneration else { throw AppError.unauthorized }
        try keychain.save(pair)
        tokens = pair
        return pair
    }

    private func refreshForRevocation(_ refreshToken: String) async throws -> TokenPair {
        try await send(
            "/api/v1/auth/refresh",
            method: "POST",
            body: RefreshRequest(refreshToken: refreshToken),
            authenticated: false
        )
    }

    private func submitRevocation(accessToken: String) async -> LogoutRevocationResult {
        do {
            _ = try await perform(
                "/api/v1/auth/logout",
                method: "POST",
                body: Optional<String>.none,
                authenticated: false,
                bearerToken: accessToken
            )
            return .revoked
        } catch AppError.unauthorized {
            return .accessUnauthorized
        } catch {
            Self.logger.error("submitRevocation failed: \(DiagnosticPrivacy.publicSummary(error), privacy: .public)")
            SentryCapture.capture(error)
            return .retry
        }
    }

    private func send<Response: Decodable>(
        _ path: String,
        method: String = "GET",
        authenticated: Bool,
        reportsMissingRoute: Bool = false
    ) async throws -> Response {
        try await send(
            path,
            method: method,
            body: Optional<String>.none,
            authenticated: authenticated,
            reportsMissingRoute: reportsMissingRoute
        )
    }

    private func send<Body: Encodable, Response: Decodable>(
        _ path: String,
        method: String = "GET",
        body: Body?,
        authenticated: Bool,
        reportsMissingRoute: Bool = false
    ) async throws -> Response {
        let result = try await perform(
            path,
            method: method,
            body: body,
            authenticated: authenticated,
            reportsMissingRoute: reportsMissingRoute
        )
        return try JSONDecoder.apiResponse(Response.self, from: result.data)
    }

    private func sendTimed<Response: Decodable & Sendable>(
        _ path: String,
        method: String = "GET",
        authenticated: Bool,
        reportsMissingRoute: Bool = false
    ) async throws -> TimedHTTPResponse<Response> {
        try await sendTimed(
            path,
            method: method,
            body: Optional<String>.none,
            authenticated: authenticated,
            reportsMissingRoute: reportsMissingRoute
        )
    }

    private func sendTimed<Body: Encodable, Response: Decodable & Sendable>(
        _ path: String,
        method: String = "GET",
        body: Body?,
        authenticated: Bool,
        reportsMissingRoute: Bool = false,
        reportsLegacyOpenEndedRejection: Bool = false
    ) async throws -> TimedHTTPResponse<Response> {
        let result = try await perform(
            path,
            method: method,
            body: body,
            authenticated: authenticated,
            reportsMissingRoute: reportsMissingRoute,
            reportsLegacyOpenEndedRejection: reportsLegacyOpenEndedRejection,
            capturesTiming: true
        )
        guard let requestWall = result.requestWall,
              let requestUptime = result.requestUptime,
              let responseUptime = result.responseUptime else {
            throw AppError.invalidResponse
        }
        return TimedHTTPResponse(
            value: try JSONDecoder.apiResponse(Response.self, from: result.data),
            requestWall: requestWall,
            requestUptime: requestUptime,
            responseUptime: responseUptime,
            supportsTaskCompletions: result.supportsTaskCompletions,
            supportsTaskPlans: result.supportsTaskPlans,
            supportsOpenEnded: result.supportsOpenEnded
        )
    }

    private func makeURLRequest<Body: Encodable>(
        _ path: String,
        method: String,
        body: Body?,
        authenticated: Bool,
        bearerToken: String?,
        incarnation: String?
    ) async throws -> URLRequest {
        var request = URLRequest(url: baseURL.appending(path: path))
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            request.httpBody = try JSONEncoder.api.encode(body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        if let incarnation {
            request.setValue(incarnation, forHTTPHeaderField: "X-Pomodorough-Account-Incarnation")
        }
        if let bearerToken {
            request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        } else if authenticated {
            request.setValue("Bearer \(try await validAccessToken())", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    private func perform<Body: Encodable>(
        _ path: String,
        method: String,
        body: Body?,
        authenticated: Bool,
        reportsMissingRoute: Bool = false,
        reportsLegacyOpenEndedRejection: Bool = false,
        capturesTiming: Bool = false,
        bearerToken: String? = nil,
        incarnation: String? = nil
    ) async throws -> HTTPResult {
        let request = try await makeURLRequest(
            path, method: method, body: body, authenticated: authenticated,
            bearerToken: bearerToken, incarnation: incarnation
        )
        let requestWall = capturesTiming ? wallNow() : nil
        let requestUptime = capturesTiming ? uptime() : nil
        let (data, response) = try await session.data(for: request)
        let responseUptime = capturesTiming ? uptime() : nil
        guard let http = response as? HTTPURLResponse else { throw AppError.invalidResponse }
        let supportsTaskPlans = http.value(forHTTPHeaderField: "X-Pomodorough-Task-Plans") == "1"
        let supportsOpenEnded = http.value(forHTTPHeaderField: "X-Pomodorough-Open-Ended") == "1" || supportsTaskPlans
        guard (200..<300).contains(http.statusCode) else {
            if http.statusCode == 401 { throw AppError.unauthorized }
            if http.statusCode == 404, reportsMissingRoute { throw MissingRouteError() }
            if http.statusCode == 400, reportsLegacyOpenEndedRejection, !supportsOpenEnded {
                throw LegacyOpenEndedRejectedError()
            }
            let message = (try? JSONDecoder.api.decode(APIError.self, from: data).error) ?? "Request failed (\(http.statusCode))."
            Self.logger.error("\(method, privacy: .public) \(path, privacy: .private) failed \(http.statusCode, privacy: .public): \(message, privacy: .private)")
            if http.statusCode == 409 { throw AppError.conflict(message) }
            throw AppError.server(message)
        }
        return HTTPResult(
            supportsTaskCompletions: http.value(forHTTPHeaderField: "X-Pomodorough-Task-Completions") == "1",
            supportsTaskPlans: supportsTaskPlans,
            supportsOpenEnded: supportsOpenEnded,
            data: data,
            requestWall: requestWall,
            requestUptime: requestUptime,
            responseUptime: responseUptime
        )
    }
}

private struct SyncAPIRequest: Encodable {
    let deviceId: String
    let lastRevision: Int64
    let commands: [TimerCommand]
    let taskOperations: [TaskOperation]
    let durationOperations: [DurationOperation]
    let autoStartOperations: [AutoStartAPIRequest]?
    let selectedTaskOperations: [SelectedTaskAPIRequest]

    init(_ request: SyncRequest, omitOpenEnded: Bool = false) {
        deviceId = request.deviceId
        lastRevision = request.lastRevision
        commands = omitOpenEnded ? request.commands.map(\.withoutOpenEnded) : request.commands
        taskOperations = request.taskOperations
        durationOperations = request.durationOperations
        autoStartOperations = request.autoStartOperations?.map(AutoStartAPIRequest.init)
        selectedTaskOperations = request.selectedTaskOperations.map(SelectedTaskAPIRequest.init)
    }
}

private struct BootstrapResolveAPIRequest: Encodable {
    let requestId: String
    let deviceId: String
    let expectedRevision: Int64
    let strategy: BootstrapResolutionStrategy
    let commands: [TimerCommand]
    let taskOperations: [TaskOperation]
    let durationOperations: [DurationOperation]
    let autoStartOperations: [AutoStartAPIRequest]?
    let selectedTaskOperations: [SelectedTaskAPIRequest]?

    init(_ request: BootstrapResolveRequest, omitOpenEnded: Bool = false) {
        requestId = request.requestId
        deviceId = request.deviceId
        expectedRevision = request.expectedRevision
        strategy = request.strategy
        commands = omitOpenEnded ? request.commands.map(\.withoutOpenEnded) : request.commands
        taskOperations = request.taskOperations
        durationOperations = request.durationOperations
        autoStartOperations = request.autoStartOperations?.map(AutoStartAPIRequest.init)
        selectedTaskOperations = request.selectedTaskOperations?.map(SelectedTaskAPIRequest.init)
    }
}

private struct AutoStartAPIRequest: Encodable {
    let id: UUID
    let enabled: Bool
    let occurredAt: Date
    let hlcWallMs: Int64
    let hlcCounter: Int64

    init(_ operation: AutoStartOperation) {
        id = operation.id
        enabled = operation.enabled
        occurredAt = operation.occurredAt
        hlcWallMs = operation.hlcWallMs
        hlcCounter = operation.hlcCounter
    }
}

private struct SelectedTaskAPIRequest: Encodable {
    let id: UUID
    let taskId: String?
    let occurredAt: Date
    let hlcWallMs: Int64
    let hlcCounter: Int64

    init(_ operation: SelectedTaskOperation) {
        id = operation.id
        taskId = operation.taskId
        occurredAt = operation.occurredAt
        hlcWallMs = operation.hlcWallMs
        hlcCounter = operation.hlcCounter
    }

    private enum CodingKeys: String, CodingKey {
        case id, taskId, occurredAt, hlcWallMs, hlcCounter
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(id, forKey: .id)
        if let taskId {
            try values.encode(taskId, forKey: .taskId)
        } else {
            try values.encodeNil(forKey: .taskId)
        }
        try values.encode(occurredAt, forKey: .occurredAt)
        try values.encode(hlcWallMs, forKey: .hlcWallMs)
        try values.encode(hlcCounter, forKey: .hlcCounter)
    }
}

private struct DeleteAccountRequest: Encodable {
    let confirmation: String
}

struct TimedHTTPResponse<Value: Sendable>: Sendable {
    let value: Value
    let requestWall: Date
    let requestUptime: TimeInterval
    let responseUptime: TimeInterval
    var supportsTaskCompletions = false
    var supportsTaskPlans = false
    var supportsOpenEnded = false

    func map<Mapped: Sendable>(_ transform: (Value) throws -> Mapped) rethrows -> TimedHTTPResponse<Mapped> {
        TimedHTTPResponse<Mapped>(
            value: try transform(value),
            requestWall: requestWall,
            requestUptime: requestUptime,
            responseUptime: responseUptime,
            supportsTaskCompletions: supportsTaskCompletions,
            supportsTaskPlans: supportsTaskPlans,
            supportsOpenEnded: supportsOpenEnded
        )
    }
}

private struct HTTPResult: Sendable {
    let supportsTaskCompletions: Bool
    let supportsTaskPlans: Bool
    let supportsOpenEnded: Bool
    let data: Data
    let requestWall: Date?
    let requestUptime: TimeInterval?
    let responseUptime: TimeInterval?
}

private struct APIError: Decodable { let error: String }
private struct MissingRouteError: Error {}
private struct LegacyOpenEndedRejectedError: Error {}

private extension BootstrapResponse {
    func validatingEmptyAcknowledgements() throws -> Self {
        guard acknowledgements.isEmpty,
              taskAcknowledgements.isEmpty,
              durationAcknowledgements.isEmpty,
              autoStartAcknowledgements.isEmpty,
              selectedTaskAcknowledgements.isEmpty else {
            throw AppError.invalidResponse
        }
        return self
    }
}

extension JSONDecoder {
    static var api: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601WithFractionalSeconds
        return decoder
    }
}

extension JSONEncoder {
    static var api: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601WithFractionalSeconds
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }
}

private extension JSONDecoder.DateDecodingStrategy {
    static var iso8601WithFractionalSeconds: Self {
        .custom { decoder in
            let value = try decoder.singleValueContainer().decode(String.self)
            if let date = APIDateCodec.parse(value) { return date }
            throw DecodingError.dataCorruptedError(in: try decoder.singleValueContainer(), debugDescription: "Invalid RFC 3339 date")
        }
    }
}

private extension JSONEncoder.DateEncodingStrategy {
    static var iso8601WithFractionalSeconds: Self {
        .custom { date, encoder in
            var container = encoder.singleValueContainer()
            guard let value = APIDateCodec.string(from: date) else {
                throw EncodingError.invalidValue(date, .init(
                    codingPath: encoder.codingPath,
                    debugDescription: "Date is outside the supported RFC 3339 range"
                ))
            }
            try container.encode(value)
        }
    }
}
