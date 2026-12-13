import SwiftUI

struct LaunchView: View {
    var body: some View {
        ZStack {
            PomodoroughTheme.platform.ignoresSafeArea()
            VStack {
                RouteClockMark()
                ProgressView()
                    .tint(PomodoroughTheme.ticket)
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
