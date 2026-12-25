import SwiftUI

/// The one thing a break asks for, shown large under the dial.
enum BreakSuggestion: CaseIterable, Equatable, Sendable {
    case stand, drink, lookFar

    /// Every device shows the same suggestion: the sum of the UTF-8 bytes of
    /// the timer ID, modulo 3, in table order.
    static func pick(forTimerID id: String) -> BreakSuggestion {
        let sum = id.utf8.reduce(0) { $0 + Int($1) }
        return allCases[sum % allCases.count]
    }

    /// The suggestion for a running break, or nil outside breaks.
    static func current(for timer: CanonicalTimer?) -> BreakSuggestion? {
        guard let timer, timer.phase.isBreak else { return nil }
        return pick(forTimerID: timer.id)
    }

    var text: String {
        switch self {
        case .stand: String(localized: "break.suggestion.stand", defaultValue: "Stand up. Stretch.")
        case .drink: String(localized: "break.suggestion.drink", defaultValue: "Drink some water.")
        case .lookFar: String(localized: "break.suggestion.look-far", defaultValue: "Look at something far away.")
        }
    }
}

/// During a running break the whole app goes to the break sky of the dial
/// spec. High-contrast settings keep their own colours.
enum BreakNight {
    static func theme(for phase: TimerPhase?, contrast: ColorSchemeContrast) -> DialTheme? {
        guard contrast != .increased else { return nil }
        switch phase {
        case .shortBreak: return DialSpec.shortBreak
        case .longBreak: return DialSpec.longBreak
        case .focus, nil: return nil
        }
    }

    /// The dial's own transition time and easing; none with Reduce Motion.
    static func animation(reduceMotion: Bool) -> Animation? {
        guard !reduceMotion else { return nil }
        let curve = DialSpec.transitionEasing
        return .timingCurve(curve[0], curve[1], curve[2], curve[3], duration: DialSpec.transitionSeconds)
    }
}

extension EnvironmentValues {
    /// The break sky the app shows while a break runs, or nil by day.
    @Entry var breakNight: DialTheme? = nil
}

struct BreakNightScheme: ViewModifier {
    let model: AppModel
    @Environment(\.colorSchemeContrast) private var contrast
    @AppStorage(AppAppearancePreference.storageKey, store: DefaultStorageLocation.defaults)
    private var appearance = AppAppearancePreference.system

    func body(content: Content) -> some View {
        let night = BreakNight.theme(for: model.activeTimer?.phase, contrast: contrast)
        content
            .environment(\.breakNight, night)
            .preferredColorScheme(night != nil ? .dark : appearance.colorScheme)
    }
}

extension View {
    /// Lists stay usable during a break but step back to secondary emphasis.
    func dimmedDuringBreak(_ night: DialTheme?) -> some View {
        foregroundStyle(night == nil ? HierarchicalShapeStyle.primary : .secondary)
    }
}

extension AppModel {
    /// "Continue" after a break: focus on the given task, started by the person.
    @discardableResult
    func continueFocus(on task: UUID?) -> Bool {
        guard activeTimer == nil, !isWorkspaceMutationBlocked,
              selectedTaskID == task || selectFocusTask(task, from: .timerControls),
              selectedPhase == .focus || selectPhase(.focus, from: .timerControls),
              selectedPhase == .focus, selectedTaskID == task else { return false }
        return start()
    }
}

struct BreakSuggestionText: View {
    let suggestion: BreakSuggestion

    var body: some View {
        Text(suggestion.text)
            .font(.title2.weight(.semibold))
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("break-suggestion")
    }
}
