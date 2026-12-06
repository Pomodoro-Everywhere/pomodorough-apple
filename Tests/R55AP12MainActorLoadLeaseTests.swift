import Testing
@testable import Pomodorough

// R55-AP12: ordering rules of MainActorLoadLease, on private instances so
// the shared lease of the running suite is never touched. Every wait polls
// with a bound, so a broken lease fails an expectation instead of hanging.
@Suite("R55-AP12 main-actor load lease")
struct R55AP12MainActorLoadLeaseTests {
    private struct Thrown: Error {}

    // Returns as soon as the condition holds; the bound only stops a broken
    // lease from hanging the run.
    private func eventually(_ condition: @Sendable () async -> Bool) async throws -> Bool {
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try await Task.sleep(for: .milliseconds(10))
        }
        return await condition()
    }

    @Test func timeBoundedWaitsForRunningHeavy() async throws {
        let lease = MainActorLoadLease()
        await lease.acquire(.heavy)
        let acquired = LockedTestValue(false)
        Task { await lease.acquire(.timeBounded); acquired.value = true }
        #expect(try await eventually { await lease.waitingCount(.timeBounded) == 1 || acquired.value })
        #expect(acquired.value == false)
        await lease.release(.heavy)
        #expect(try await eventually { acquired.value })
    }

    @Test func heavyWaitsForQueuedAndRunningTimeBounded() async throws {
        let lease = MainActorLoadLease()
        await lease.acquire(.heavy)
        let order = LockedTestValue<[String]>([])
        Task { await lease.acquire(.timeBounded); order.value += ["bounded"] }
        #expect(try await eventually { await lease.waitingCount(.timeBounded) == 1 || !order.value.isEmpty })
        Task { await lease.acquire(.heavy); order.value += ["heavy"] }
        #expect(try await eventually { await lease.waitingCount(.heavy) == 1 || !order.value.isEmpty })
        #expect(order.value.isEmpty)
        await lease.release(.heavy)
        #expect(try await eventually { order.value == ["bounded"] })
        #expect(await lease.waitingCount(.heavy) == 1)
        #expect(order.value == ["bounded"])
        await lease.release(.timeBounded)
        #expect(try await eventually { order.value == ["bounded", "heavy"] })
    }

    @Test func sameKindRunsTogether() async throws {
        let lease = MainActorLoadLease()
        let done = LockedTestValue(false)
        Task {
            await lease.acquire(.timeBounded)
            await lease.acquire(.timeBounded)
            await lease.release(.timeBounded)
            await lease.release(.timeBounded)
            await lease.acquire(.heavy)
            await lease.acquire(.heavy)
            await lease.release(.heavy)
            await lease.release(.heavy)
            done.value = true
        }
        #expect(try await eventually { done.value })
    }

    @Test func throwingScopeReleasesTheLease() async throws {
        let lease = MainActorLoadLease()
        let trait = MainActorLoad(kind: .timeBounded, lease: lease)
        let test = try #require(Test.current)
        await #expect(throws: Thrown.self) {
            try await trait.provideScope(for: test, testCase: nil) { throw Thrown() }
        }
        let acquired = LockedTestValue(false)
        Task { await lease.acquire(.heavy); acquired.value = true }
        #expect(try await eventually { acquired.value })
    }
}
