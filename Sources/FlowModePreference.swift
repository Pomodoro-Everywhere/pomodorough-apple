import Foundation

enum FlowModePreference {
    static let storageKey = "flow.keep-counting-after-zero"
    static let maxOpenEndedDurationMs: Int64 = 14_400_000
    static let maxOpenEndedDuration: TimeInterval = 14_400

    static func isEnabled(in defaults: UserDefaults = DefaultStorageLocation.defaults) -> Bool {
        defaults.bool(forKey: storageKey)
    }

    static func setEnabled(_ enabled: Bool, in defaults: UserDefaults = DefaultStorageLocation.defaults) {
        defaults.set(enabled, forKey: storageKey)
    }

    static var settingTitle: String {
        String(localized: "Keep counting after zero")
    }

    static var flowLabel: String {
        String(localized: "Flow")
    }

    static var softZeroAlertMessage: String {
        String(localized: "Planned time reached. Still counting.")
    }

    static func overtimeText(_ overtime: TimeInterval) -> String {
        let seconds = max(0, Int64(floor(overtime)))
        let formatted = String.localizedStringWithFormat(
            String(localized: "timer.time.minutes_seconds", defaultValue: "%1$02lld:%2$02lld"),
            seconds / 60,
            seconds % 60
        )
        return "+\(formatted)"
    }

    static func secondLapProgress(elapsed: TimeInterval, planned: TimeInterval) -> Double {
        guard planned > 0, elapsed > planned else { return 0 }
        let lap = (elapsed - planned) / planned
        let fraction = lap.truncatingRemainder(dividingBy: 1)
        return fraction == 0 ? 1 : fraction
    }
}
