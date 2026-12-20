import SwiftUI

private struct StateChangeAnimation<Value: Equatable>: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let value: Value

    func body(content: Content) -> some View {
        content.animation(reduceMotion ? nil : .smooth(duration: 0.22), value: value)
    }
}

extension View {
    func animateChange(of value: some Equatable) -> some View {
        modifier(StateChangeAnimation(value: value))
    }

    @ViewBuilder
    func timerChromeHidden(_ hidden: Bool) -> some View {
#if os(iOS)
        toolbar(hidden ? .hidden : .visible, for: .navigationBar)
            .toolbar(hidden ? .hidden : .visible, for: .tabBar)
#else
        self
#endif
    }

    @ViewBuilder
    func inlineNavigationTitleIfSupported() -> some View {
#if os(iOS)
        navigationBarTitleDisplayMode(.inline)
#else
        self
#endif
    }

    func digitalReadoutPanel(cornerRadius: CGFloat) -> some View {
        background(PomodoroughTheme.track, in: .rect(cornerRadius: cornerRadius))
    }
}
