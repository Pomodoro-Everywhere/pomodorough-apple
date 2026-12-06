import Foundation
import Sentry

// Central Sentry entry point for user-visible failure boundaries.
// Errors may contain private payloads. DiagnosticPrivacy bounds identity before
// capture; final SDK hooks also cover automatic events and discard scope data.
enum SentryCapture {
    private final class State: @unchecked Sendable {
        let lock = NSLock()
        var backend: (@Sendable (Error) -> Void)?
        var seenOnceKeys = Set<String>()
        var recurringCounts = [String: Int]()
    }

    private static let state = State()

#if DEBUG
    // Parallel Swift Testing runs every unit test in one process, and a test
    // cannot give itself a private backend or private once/recurring budgets:
    // the budgets are read here, before any backend runs. A test scope binds
    // its own State for its task tree (R55-AP12). Production never binds it
    // and keeps the process-wide state above. The binding reaches only the
    // scope's own task tree: work on a DispatchQueue, in a URLSession
    // delegate callback or in a Task.detached reads the process-wide state.
    @TaskLocal private static var testScopeState: State?

    private static var currentState: State { testScopeState ?? state }

    nonisolated(nonsending)
    static func withTestScope(
        _ operation: nonisolated(nonsending) () async throws -> Void
    ) async rethrows {
        try await $testScopeState.withValue(State(), operation: operation)
    }
#else
    private static var currentState: State { state }
#endif

    // WCErrorDomain 7006 "Watch app is not installed" and 7007 "Not reachable"
    // (WCErrorCodeNotReachable): benign counterpart-state noise. 7006 fires
    // when the paired phone has no watch app (14 prod occurrences);
    // 7007 fires when the counterpart is not reachable at send time —
    // out of range, locked, or backgrounded (POMODOROUGH-38, 8 events,
    // 1 user). Neither is actionable: delivery stays best-effort log-only.
    static let watchAppNotInstalledDomain = "WCErrorDomain"
    static let watchAppNotInstalledCode = 7006
    static let counterpartNotReachableCode = 7007

    static func shouldDrop(domain: String, code: Int) -> Bool {
        guard domain == watchAppNotInstalledDomain else { return false }
        return code == watchAppNotInstalledCode || code == counterpartNotReachableCode
    }

    static func shouldDrop(_ error: Error) -> Bool {
        let reported = error as NSError
        return shouldDrop(domain: reported.domain, code: reported.code)
    }

    static func shouldSuppressForEnvironment(isSimulator: Bool, isTestProcess: Bool) -> Bool {
        isSimulator || isTestProcess
    }

    static var isSimulatorBuild: Bool {
#if targetEnvironment(simulator)
        return true
#else
        return false
#endif
    }

    static var isTestProcess: Bool {
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            return true
        }
#if canImport(ObjectiveC)
        return NSClassFromString("XCTestCase") != nil
#else
        return false
#endif
    }

    // `operation` names the boundary when the capturing file spans several;
    // otherwise DiagnosticPrivacy derives it from the file.
    static func capture(_ error: Error, operation: DiagnosticOperation? = nil, file: StaticString = #fileID) {
        guard !shouldDrop(error) else { return }
        let diagnostic = DiagnosticPrivacy.diagnostic(error, operation: operation, file: file)
        let current = currentState
        let backend: (@Sendable (Error) -> Void)? = current.lock.withLock { current.backend }
        guard let backend else {
            guard !shouldSuppressForEnvironment(isSimulator: isSimulatorBuild, isTestProcess: isTestProcess) else { return }
            SentrySDK.capture(error: diagnostic)
            return
        }
        backend(diagnostic)
    }

    static func captureOnce(
        key: String,
        error: Error,
        operation: DiagnosticOperation? = nil,
        file: StaticString = #fileID
    ) {
        guard !shouldDrop(error) else { return }
        let current = currentState
        let shouldCapture = current.lock.withLock {
            guard !current.seenOnceKeys.contains(key) else { return false }
            current.seenOnceKeys.insert(key)
            return true
        }
        guard shouldCapture else { return }
        capture(error, operation: operation, file: file)
    }

    /// Capped counting for recurring errors (AP123): captureOnce collapses
    /// distinct recurrences to the first per launch, losing the recurrence
    /// signal on hot loops (revision-stream reconnects, unavailable-widget
    /// snapshots). captureRecurring keeps the first `limit` occurrences per
    /// key per launch, then stays silent. The counter saturates at the limit
    /// so a never-quiet loop cannot grow state.
    static func captureRecurring(
        key: String,
        limit: Int = 5,
        error: Error,
        operation: DiagnosticOperation? = nil,
        file: StaticString = #fileID
    ) {
        precondition(limit > 0, "captureRecurring limit must be positive")
        guard !shouldDrop(error) else { return }
        let current = currentState
        let shouldCapture = current.lock.withLock {
            let count = current.recurringCounts[key, default: 0]
            guard count < limit else { return false }
            current.recurringCounts[key] = count + 1
            return true
        }
        guard shouldCapture else { return }
        capture(error, operation: operation, file: file)
    }

#if DEBUG
    static func setTestBackend(_ backend: (@Sendable (Error) -> Void)?) {
        let current = currentState
        current.lock.withLock { current.backend = backend }
    }

    static func resetForTesting() {
        let current = currentState
        current.lock.withLock {
            current.backend = nil
            current.seenOnceKeys.removeAll()
            current.recurringCounts.removeAll()
        }
    }
#endif
}
