import Foundation
import Testing
@testable import Pomodorough

@MainActor
@Suite("Device roles")
struct DeviceRoleTests {
    @Test func rolesKeepTheirStoredNamesAndTitles() {
        #expect(DeviceRole.allCases.map(\.rawValue) == ["full", "dial", "remote"])
        #expect(DeviceRole.storageKey == "device.role")
        #expect(DeviceRole.full.title == "Everything")
        #expect(DeviceRole.dial.title == "A clock")
        #expect(DeviceRole.remote.title == "A remote")
        #expect(ClockControls.visibleSeconds == 5)
    }

    @Test func onlyARunningClockKeepsTheScreenAwake() {
        let running = TestFixtures.timer(status: .running, elapsed: 0)
        let paused = TestFixtures.timer(status: .paused, elapsed: 0)
        #expect(DeviceRole.keepsScreenAwake(role: .dial, timer: running))
        #expect(!DeviceRole.keepsScreenAwake(role: .dial, timer: paused))
        #expect(!DeviceRole.keepsScreenAwake(role: .dial, timer: nil))
        #expect(!DeviceRole.keepsScreenAwake(role: .full, timer: running))
        #expect(!DeviceRole.keepsScreenAwake(role: .remote, timer: running))
    }

    @Test func theClockIsOfferedOnlyForAnotherDevicesTimer() {
        #expect(DeviceRole.offersClock(role: .full, startedElsewhere: true))
        #expect(!DeviceRole.offersClock(role: .full, startedElsewhere: false))
        #expect(!DeviceRole.offersClock(role: .dial, startedElsewhere: true))
        #expect(!DeviceRole.offersClock(role: .remote, startedElsewhere: true))
    }

    @Test func ownershipPrefersTheLocalRecordOverTheTimer() {
        var state = TimerControlFixture.state(seededTimerStatus: nil)
        var timer = TestFixtures.timer(status: .running, elapsed: 0, timerID: "owned")
        #expect(!state.startedElsewhere(timer))
        timer.startedByDeviceId = "other-device"
        #expect(state.startedElsewhere(timer))
        state.localTimerOwners["owned"] = state.deviceId
        #expect(!state.startedElsewhere(timer))
        timer.startedByDeviceId = state.deviceId
        state.localTimerOwners["owned"] = "other-device"
        #expect(state.startedElsewhere(timer))
    }

    @Test func aTimerThisDeviceStartsIsNotFromElsewhere() throws {
        let fixture = try TimerControlFixture(seededTimerStatus: nil)
        defer { fixture.cleanUp() }
        let model = fixture.model
        #expect(!model.activeTimerStartedElsewhere)
        #expect(model.start())
        #expect(model.activeTimer != nil)
        #expect(!model.activeTimerStartedElsewhere)
    }
}
