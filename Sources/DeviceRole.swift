import SwiftUI

/// "This device is": a per-device presentation choice. It is stored only in
/// this device's defaults, is never synced, and never creates a timer command.
enum DeviceRole: String, CaseIterable, Identifiable, Sendable {
    case full, dial, remote

    static let storageKey = "device.role"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .full: String(localized: "device.role.full", defaultValue: "Everything")
        case .dial: String(localized: "device.role.dial", defaultValue: "A clock")
        case .remote: String(localized: "device.role.remote", defaultValue: "A remote")
        }
    }

    /// A clock keeps the screen awake only while its timer runs.
    static func keepsScreenAwake(role: DeviceRole, timer: CanonicalTimer?) -> Bool {
        role == .dial && timer?.status == .running
    }

    /// Phone and tablet offer the clock when another device runs the timer.
    static func offersClock(role: DeviceRole, startedElsewhere: Bool) -> Bool {
        role == .full && startedElsewhere
    }
}

/// How long a tap on the clock shows its controls.
enum ClockControls {
    static let visibleSeconds: Double = 5
}

extension PersistedTimerState {
    /// True when the timer's owner is a different device. A start this
    /// device queued records this device as owner before the server answers.
    func startedElsewhere(_ timer: CanonicalTimer) -> Bool {
        guard let owner = localTimerOwners[timer.id] ?? timer.startedByDeviceId else { return false }
        return owner != deviceId
    }
}

/// The top-bar offer to turn this device into a clock.
struct ShowAsClockButton: View {
    @AppStorage(DeviceRole.storageKey, store: DefaultStorageLocation.defaults)
    private var role = DeviceRole.full

    var body: some View {
        Button("Show as clock", systemImage: "clock") { role = .dial }
            .accessibilityIdentifier("show-as-clock")
    }
}

/// The settings row that picks this device's role.
struct DeviceRolePicker: View {
    @AppStorage(DeviceRole.storageKey, store: DefaultStorageLocation.defaults)
    private var role = DeviceRole.full

    var body: some View {
        Picker("This device is", selection: $role) {
            ForEach(DeviceRole.allCases) { Text($0.title).tag($0) }
        }
        .accessibilityIdentifier("device-role")
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background, in: .rect(cornerRadius: 22))
    }
}

/// One tap back to the whole app from a clock or a remote.
struct BackToEverythingButton: View {
    let leave: () -> Void

    var body: some View {
        Button(action: leave) {
            Label(DeviceRole.full.title, systemImage: "square.grid.2x2")
                .frame(minHeight: 44)
        }
        .buttonStyle(.bordered)
        .keyboardShortcut(.cancelAction) // Escape leaves the clock or the remote.
        .accessibilityIdentifier("device-role.everything")
    }
}
