import SwiftUI

struct TaskBoardMetric: View {
    let label: String
    let value: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.caption2.monospacedDigit().bold())
                .foregroundStyle(PomodoroughTheme.sky)
            Text(value)
                .font(.system(.title, design: .rounded, weight: .black))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .contentTransition(.numericText())
                .animateChange(of: value)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue(value)
    }
}

/// IOS27-16, R55-AU04: the count and focus-time totals of the Task board
/// and Completed focus cards. Below accessibility sizes they split the card
/// in two beside a rule. At accessibility sizes each keeps its natural width
/// and they share a line only when both fit, otherwise they stack, so a
/// label never breaks inside a word.
struct FocusTotalsMetrics: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let countLabel: String
    let count: Int
    let timeSpentMs: Int64

    var body: some View {
        if dynamicTypeSize.isAccessibilitySize {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 18) { naturalWidthMetrics }
                VStack(alignment: .leading, spacing: 14) { naturalWidthMetrics }
            }
        } else {
            HStack(spacing: 0) {
                countMetric
                Divider()
                    .overlay(PomodoroughTheme.steel.opacity(0.5))
                    .padding(.horizontal, 18)
                timeMetric
            }
        }
    }

    @ViewBuilder
    private var naturalWidthMetrics: some View {
        countMetric.fixedSize()
        timeMetric.fixedSize()
    }

    private var countMetric: TaskBoardMetric {
        TaskBoardMetric(label: countLabel, value: "\(count)")
    }

    private var timeMetric: TaskBoardMetric {
        TaskBoardMetric(label: "FOCUS TIME", value: TaskTimeText.compact(timeSpentMs))
    }
}

#if DEBUG
#Preview {
    TaskBoardMetric(label: "FOCUS TIME", value: "1h 15m")
        .padding()
        .foregroundStyle(PomodoroughTheme.porcelain)
        .background(PomodoroughTheme.platform)
}
#endif
