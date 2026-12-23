import SwiftUI

extension EnvironmentValues {
    @Entry var narrowTaskBoard = false
}

struct TaskBoardHeader: View {
    @Environment(\.narrowTaskBoard) private var narrowTaskBoard
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
#if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
#endif

    var body: some View {
        if showsColumns && !narrowTaskBoard {
            HStack(spacing: TaskBoardColumns.spacing) {
                Text("Task")
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text("Finished")
                    .containerRelativeFrame(
                        .horizontal,
                        count: TaskBoardColumns.totalSpans,
                        span: TaskBoardColumns.finishedSpan,
                        spacing: TaskBoardColumns.spacing,
                        alignment: .center
                    )
                Text("Time")
                    .containerRelativeFrame(
                        .horizontal,
                        count: TaskBoardColumns.totalSpans,
                        span: TaskBoardColumns.timeSpan,
                        spacing: TaskBoardColumns.spacing,
                        alignment: .center
                    )
            }
            .font(.caption2.monospacedDigit().bold())
            .foregroundStyle(PomodoroughTheme.panelDetail)
            .padding(.horizontal)
            .padding(.vertical)
            .background(PomodoroughTheme.panelInset)
            .accessibilityHidden(true)
        }
    }

    private var showsColumns: Bool {
#if os(iOS)
        !dynamicTypeSize.isAccessibilitySize && horizontalSizeClass != .compact
#else
        !dynamicTypeSize.isAccessibilitySize
#endif
    }
}

/// Shared proportional column definition for the task board header and
/// rows. Spans are hundredths of the container width, so both views scale
/// together across phone, split-view, and iPad widths with no
/// fixed-point columns. Spacing matches the row/header HStack spacing.
enum TaskBoardColumns {
    static let spacing: CGFloat = 10
    static let totalSpans = 100
    static let finishedSpan = 17
    static let timeSpan = 19

    static var finishedFraction: CGFloat {
        CGFloat(finishedSpan) / CGFloat(totalSpans)
    }

    static var timeFraction: CGFloat {
        CGFloat(timeSpan) / CGFloat(totalSpans)
    }

    struct Widths: Equatable {
        let finished: CGFloat
        let time: CGFloat
    }

    static func widths(for totalWidth: CGFloat) -> Widths {
        guard totalWidth > 0 else { return Widths(finished: 0, time: 0) }
        return Widths(
            finished: totalWidth * finishedFraction,
            time: totalWidth * timeFraction
        )
    }
}

#if DEBUG
#Preview {
    TaskBoardHeader()
}
#endif
