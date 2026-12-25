import SwiftUI

/// Per-device appearance choice stored locally and never synchronized.
enum AppAppearancePreference: String, CaseIterable, Identifiable, Sendable {
    static let storageKey = "appearance.preference"

    case system
    case light
    case dark

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: String(localized: "System")
        case .light: String(localized: "Light")
        case .dark: String(localized: "Dark")
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }
}
