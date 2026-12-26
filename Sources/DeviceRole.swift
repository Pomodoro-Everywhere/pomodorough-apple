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
        ViewThatFits(in: .horizontal) {
            HStack {
                Text("This device is")
                    .font(.headline)
                Spacer(minLength: 12)
                rolePicker
            }
            VStack(alignment: .leading, spacing: 8) {
                Text("This device is")
                    .font(.headline)
                rolePicker
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background, in: .rect(cornerRadius: 22))
    }

    private var rolePicker: some View {
        Picker("This device is", selection: $role) {
            ForEach(DeviceRole.allCases) { Text($0.title).tag($0) }
        }
        .labelsHidden()
        .accessibilityLabel("This device is")
        .accessibilityIdentifier("device-role")
    }
}

/// One tap back to the whole app from a clock or a remote.
struct BackToEverythingButton: View {
    let leave: () -> Void

    var body: some View {
        Button(action: leave) {
            Label(DeviceRole.full.title, systemImage: "square.grid.2x2")
                .font(.subheadline.weight(.semibold))
                .frame(minHeight: DeviceRemoteLayout.minimumTouchTarget)
        }
        .neutralGlassButtonStyle()
        .keyboardShortcut(.cancelAction) // Escape leaves the clock or the remote.
        .accessibilityIdentifier("device-role.everything")
    }
}

/// Geometry-derived proportions for the remote screen so controls are large
/// and thumb-reachable without hardcoded layout sizes.
struct DeviceRemoteLayout: Equatable, Sendable {
    static let minimumTouchTarget: CGFloat = 44

    let primaryMinHeight: CGFloat
    let secondaryMinHeight: CGFloat
    let contentMaxWidth: CGFloat

    init(containerSize: CGSize) {
        let width = max(0, containerSize.width)
        let height = max(0, containerSize.height)
        primaryMinHeight = max(Self.minimumTouchTarget, min(height * 0.12, width * 0.22))
        secondaryMinHeight = max(Self.minimumTouchTarget, min(height * 0.075, width * 0.14))
        contentMaxWidth = min(width, max(width * 0.6, height * 0.85))
    }
}

/// Neutral glass control style matching TimerControls' secondary glass
/// buttons: translucent glass on iOS/macOS 26+, neutral sky fill on older
/// releases. Keeps controls clear of the coral accent tint.
private struct NeutralGlassButtonModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme

    private var appearance: PomodoroughTheme.Appearance {
        colorScheme == .dark ? .dark : .light
    }

    private var glassLabel: Color {
        let label = PomodoroughTheme.glassSecondaryLabelSRGB(for: appearance)
        return Color(red: label.red, green: label.green, blue: label.blue)
    }

    private var fallbackLabel: Color {
        let label = PomodoroughTheme.secondaryFallbackLabelSRGB(for: appearance)
        return Color(red: label.red, green: label.green, blue: label.blue)
    }

    func body(content: Content) -> some View {
        if #available(iOS 26, macOS 26, *) {
            content
                .buttonStyle(.glass)
                .tint(PomodoroughTheme.porcelain.opacity(0.16))
                .foregroundStyle(glassLabel)
                .buttonBorderShape(.capsule)
        } else {
            content
                .buttonStyle(.borderedProminent)
                .tint(PomodoroughTheme.sky)
                .foregroundStyle(fallbackLabel)
                .buttonBorderShape(.capsule)
        }
    }
}

extension View {
    func neutralGlassButtonStyle() -> some View {
        modifier(NeutralGlassButtonModifier())
    }
}
