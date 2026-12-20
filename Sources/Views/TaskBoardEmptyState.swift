import SwiftUI

struct TaskBoardEmptyState: View {
    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "signpost.right.and.left")
                .font(.title2)
                .foregroundStyle(PomodoroughTheme.signal)
                .accessibilityHidden(true)
            Text("No tasks yet")
                .font(.headline)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 20)
        .padding(.vertical, 30)
        .accessibilityElement(children: .combine)
    }
}

#if DEBUG
#Preview {
    TaskBoardEmptyState()
}
#endif
