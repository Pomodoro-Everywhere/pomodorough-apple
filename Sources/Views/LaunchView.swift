import SwiftUI

struct LaunchView: View {
    static var loadingAccessibilityLabel: String {
        String(localized: "Loading workspace")
    }

    var body: some View {
        ZStack {
            PomodoroughTheme.panel.ignoresSafeArea()
            VStack {
                RouteClockMark()
                ProgressView()
                    .tint(PomodoroughTheme.panelAccent)
                    .accessibilityLabel(Self.loadingAccessibilityLabel)
            }
            .padding(.horizontal)
        }
    }
}

#if DEBUG
#Preview {
    LaunchView()
}
#endif
