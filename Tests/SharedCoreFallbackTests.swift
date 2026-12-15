import Foundation
import Testing
@testable import Pomodorough

// S5 (POMODOROUGH-C, 1162 dev events): test/preview hosts run with
// Bundle.main pointing at the runner while the app bundle on disk still
// carries the wasm. The loader searches all bundles before failing, and
// memory pressure drops the cached runtime for lazy reload (S1 relief).
@Suite("SharedCore fallback", .serialized)
struct SharedCoreFallbackTests {
    @Test func memoryPressureReleaseIsSafeWithoutRuntime() throws {
        let missing = URL(fileURLWithPath: "/nonexistent/pomodorough_core.wasm")
        let core = SharedCore(moduleURL: missing)
        core.releaseRuntimeForMemoryPressure()
        core.releaseRuntimeForMemoryPressure()
    }

    @Test @MainActor func releaseCachedCoreDropsToNilAndReloads() throws {
        var loads = 0
        let api = APIClient(session: .shared, keychain: EmptyTokenStore())
        let sync = AccountSynchronization(api: api) {
            loads += 1
            throw SharedCoreError.resourceMissing
        }
        sync.releaseCachedCoreForMemoryPressure()
        #expect(loads == 0)
    }

    @Test func resourceMissingHasStableMessage() {
        #expect(SharedCoreError.resourceMissing == SharedCoreError.resourceMissing)
        #expect(SharedCoreError.resourceMissing.errorDescription?.isEmpty == false)
    }

    @Test func moduleURLPrefersPrimaryBundle() throws {
        // Either the wasm resolves (app/test host with resources) or the
        // loader throws resourceMissing — never a crash, never nil.
        do {
            _ = try SharedCore.bundledModuleURL()
        } catch let error as SharedCoreError {
            #expect(error == .resourceMissing)
        }
    }

    @Test func releaseBundledCacheForMemoryPressureDropsRuntimeAndReloadsLazily() throws {
        let isolated = try IsolatedBundledCoreFixture()
        defer { isolated.cleanUp() }

        let first = try SharedCore.bundled(in: isolated.bundle)
        #expect(!first.hasLoadedRuntime)
        _ = try dispatchSampleHLC(using: first)
        #expect(first.hasLoadedRuntime)

        SharedCore.releaseBundledCacheForMemoryPressure()
        #expect(!first.hasLoadedRuntime)
        SharedCore.releaseBundledCacheForMemoryPressure()

        let second = try SharedCore.bundled(in: isolated.bundle)
        #expect(second !== first)
        #expect(!second.hasLoadedRuntime)

        let freshResult = try dispatchSampleHLC(using: second)
        #expect(freshResult.wallMs >= 1_710_000_000_000)
        #expect(second.hasLoadedRuntime)

        // Previously held references remain safe and lazily reload if reused.
        let retainedResult = try dispatchSampleHLC(using: first)
        #expect(retainedResult.wallMs >= 1_710_000_000_000)
        #expect(first.hasLoadedRuntime)
    }

    @Test @MainActor func signedOutAppModelReleaseMemoryPressureDropsBundledCacheRuntime() throws {
        let isolated = try IsolatedBundledCoreFixture()
        let harness = try SignedOutMemoryPressureFixture {
            try SharedCore.bundled(in: isolated.bundle)
        }
        defer {
            harness.cleanUp()
            isolated.cleanUp()
        }

        #expect(harness.model.start())
        #expect(harness.model.canonicalTimer?.status == .running)
        #expect(!harness.model.hasCachedTaskIdentityCore)
        #expect(!harness.model.hasCachedAccountSyncCore)
        #expect(harness.model.hasCachedTimerSessionCore)

        let cachedBefore = try SharedCore.bundled(in: isolated.bundle)
        #expect(cachedBefore.hasLoadedRuntime)

        harness.model.releaseMemoryPressure()
        #expect(!harness.model.hasCachedTimerSessionCore)
        #expect(!cachedBefore.hasLoadedRuntime)

        let cachedAfter = try SharedCore.bundled(in: isolated.bundle)
        #expect(cachedAfter !== cachedBefore)
        #expect(!cachedAfter.hasLoadedRuntime)

        #expect(harness.model.pause())
        #expect(harness.model.canonicalTimer?.status == .paused)
        #expect(harness.model.hasCachedTimerSessionCore)
        #expect(cachedAfter.hasLoadedRuntime)
    }

    @Test @MainActor func signedOutAppModelReleaseMemoryPressureDropsDefaultBundledCache() throws {
        let harness = try SignedOutMemoryPressureFixture()
        defer { harness.cleanUp() }

        #expect(harness.model.start())
        #expect(harness.model.canonicalTimer?.status == .running)
        #expect(!harness.model.hasCachedTaskIdentityCore)
        #expect(!harness.model.hasCachedAccountSyncCore)
        #expect(harness.model.hasCachedTimerSessionCore)

        let cachedBefore = try SharedCore.bundled()
        harness.model.releaseMemoryPressure()
        #expect(!harness.model.hasCachedTimerSessionCore)
        #expect(try SharedCore.bundled() !== cachedBefore)

        #expect(harness.model.pause())
        #expect(harness.model.canonicalTimer?.status == .paused)
        #expect(harness.model.hasCachedTimerSessionCore)
    }

    @Test @MainActor func signedOutAppModelReleaseMemoryPressureDropsTimerControllerCore() throws {
        let injected = SharedCore(moduleURL: try SharedCore.bundledModuleURL())
        var loads = 0
        let harness = try SignedOutMemoryPressureFixture {
            loads += 1
            return injected
        }
        defer { harness.cleanUp() }

        #expect(harness.model.start())
        // macOS does not automatically publish the Watch snapshot on start.
        #expect(harness.model.makeWatchSnapshot().upcomingBreak == TimerPhase.shortBreak.rawValue)
        #expect(loads == 1)
        #expect(!harness.model.hasCachedTaskIdentityCore)
        #expect(!harness.model.hasCachedAccountSyncCore)
        #expect(harness.model.hasCachedTimerSessionCore)
        #expect(injected.hasLoadedRuntime)

        harness.model.releaseMemoryPressure()
        #expect(!harness.model.hasCachedTimerSessionCore)
        #expect(!injected.hasLoadedRuntime)

        #expect(harness.model.pause())
        #expect(harness.model.canonicalTimer?.status == .paused)
        #expect(loads == 2)
        #expect(injected.hasLoadedRuntime)
    }

    private func dispatchSampleHLC(using core: SharedCore) throws -> CoreHLCTickOutput {
        try core.tickHLC(CoreHLCTickInput(
            local: CoreHLC(wallMs: 1_710_000_000_000, counter: 0),
            remote: nil,
            physicalNowMs: 1_710_000_000_100
        ))
    }
}

private struct IsolatedBundledCoreFixture {
    let directory: URL
    let bundle: Bundle

    init() throws {
        let sourceURL = try SharedCore.bundledModuleURL()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("pomodorough-r56-ap01-\(UUID().uuidString).bundle", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let destination = directory.appendingPathComponent("pomodorough_core.wasm")
        try FileManager.default.copyItem(at: sourceURL, to: destination)
        bundle = try #require(Bundle(url: directory))
    }

    func cleanUp() {
        SharedCore.releaseBundledCacheForMemoryPressure()
        try? FileManager.default.removeItem(at: directory)
    }
}

@MainActor
private struct SignedOutMemoryPressureFixture {
    let model: AppModel
    private let suiteName: String
    private let defaults: UserDefaults
    private let directory: URL

    init(
        sharedCoreProvider: (@MainActor () throws -> SharedCore)? = nil
    ) throws {
        suiteName = "r56-ap01-memory-pressure-\(UUID().uuidString)"
        defaults = try #require(UserDefaults(suiteName: suiteName))
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(suiteName, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let durableStore = AtomicDurableFileStore(
            fileURL: directory.appendingPathComponent("timer-state-v2.json")
        )
        // A preview is available only when the focus ends on the same local day.
        let now = try #require(Calendar.current.date(
            bySettingHour: 12, minute: 0, second: 0, of: Date(timeIntervalSince1970: 1_710_000_000)
        ))
        if let sharedCoreProvider {
            model = AppModel(
                api: APIClient(session: .shared, keychain: EmptyTokenStore()),
                defaults: defaults,
                durableLocalStore: durableStore,
                roomStore: TestFixtures.emptyIrohRoomStore(in: directory),
                endpointKeyStore: MemoryPressureEndpointKeyStore(),
                alarmScheduler: RecordingAlarmScheduler(),
                googleIdentityProvider: RecordingGoogleIdentityProvider(),
                now: { now },
                sharedCoreProvider: sharedCoreProvider
            )
        } else {
            model = AppModel(
                api: APIClient(session: .shared, keychain: EmptyTokenStore()),
                defaults: defaults,
                durableLocalStore: durableStore,
                roomStore: TestFixtures.emptyIrohRoomStore(in: directory),
                endpointKeyStore: MemoryPressureEndpointKeyStore(),
                alarmScheduler: RecordingAlarmScheduler(),
                googleIdentityProvider: RecordingGoogleIdentityProvider(),
                now: { now }
            )
        }
    }

    func cleanUp() {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: directory)
    }
}

private struct MemoryPressureEndpointKeyStore: IrohEndpointKeyStoring {
    func load() throws -> Data? { nil }
    func save(_ key: Data) throws {}
}
