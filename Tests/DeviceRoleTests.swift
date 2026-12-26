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

    @Test func remoteLayoutSizesControlsFromGeometryAboveTouchFloor() {
        let phone = DeviceRemoteLayout(containerSize: CGSize(width: 402, height: 780))
        let landscape = DeviceRemoteLayout(containerSize: CGSize(width: 780, height: 340))
        let tiny = DeviceRemoteLayout(containerSize: .zero)
        for layout in [phone, landscape, tiny] {
            #expect(layout.primaryMinHeight >= DeviceRemoteLayout.minimumTouchTarget)
            #expect(layout.secondaryMinHeight >= DeviceRemoteLayout.minimumTouchTarget)
            #expect(layout.primaryMinHeight >= layout.secondaryMinHeight)
        }
        #expect(phone.primaryMinHeight > phone.secondaryMinHeight)
        #expect(phone.primaryMinHeight > landscape.primaryMinHeight)
        #expect(phone.contentMaxWidth == 402)
        #expect(landscape.contentMaxWidth < 780)
    }

    @Test func remoteAndBackButtonUseNeutralGlassWithoutAccentBordered() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let roleSource = try String(contentsOf: root.appendingPathComponent("Sources/DeviceRole.swift"), encoding: .utf8)
        let screenSource = try String(contentsOf: root.appendingPathComponent("Sources/Views/DeviceRoleScreens.swift"), encoding: .utf8)
        #expect(roleSource.contains(".neutralGlassButtonStyle()"))
        #expect(!roleSource.contains(".buttonStyle(.bordered)"))
        #expect(screenSource.contains("Spacer(minLength: 0)"))
        #expect(screenSource.contains(".neutralGlassButtonStyle()"))
        #expect(!screenSource.contains(".buttonStyle(.bordered)"))
        #expect(screenSource.contains(".idleDisplaySleepDisabled"))
        #expect(roleSource.contains(#"Text("This device is")"#))
        #expect(roleSource.contains(".labelsHidden()"))
    }
}
