import Charts
import SwiftUI

struct CompletedFocusChartEntry: Identifiable {
    let summary: CompletedFocusSummary
    let index: Int

    var id: String { summary.id }
    var color: Color { CompletedFocusBreakdownScreen.badgeColor(at: index) }
    var labelColor: Color { CompletedFocusBreakdownScreen.badgeLabelColor(at: index) }

    static func entries(for summaries: [CompletedFocusSummary]) -> [Self] {
        summaries.enumerated().map { Self(summary: $0.element, index: $0.offset) }
    }
}

struct CompletedFocusBreakdownScreen: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let model: AppModel

    private static let chartColors = [
        PomodoroughTheme.platform,
        PomodoroughTheme.signal,
        PomodoroughTheme.ticket,
        PomodoroughTheme.mint,
        PomodoroughTheme.steel,
        PomodoroughTheme.danger
    ]

    /// Chart height follows the visible container so SE through iPad each
    /// get a proportional pie inside the scrolling parent. Width alone made
    /// a landscape phone's pie taller than the screen (IOS27-20), so the
    /// shorter of the width-derived height and a share of the visible
    /// height wins. The floor keeps narrow phones legible but never lifts
    /// the pie above that visible share; the cap stops wide screens
    /// stretching it.
    static let chartAspectRatio: CGFloat = 1.35
    static let chartVisibleHeightShare: CGFloat = 0.8
    static let chartMinHeight: CGFloat = 220
    static let chartMaxHeight: CGFloat = 380

    static func chartHeight(for container: CGSize) -> CGFloat {
        guard container.width > 0, container.height > 0 else { return 0 }
        let visibleCap = container.height * chartVisibleHeightShare
        let fitted = min(container.width / chartAspectRatio, visibleCap)
        let floor = min(chartMinHeight, visibleCap)
        return min(max(fitted, floor), chartMaxHeight)
    }

    /// Numbered-slice badge fill per position; the label partner comes
    /// from badgeLabelColor(at:) and every pair clears WCAG AA 4.5:1.
    static func badgeColor(at index: Int) -> Color {
        chartColors[index % chartColors.count]
    }

    var body: some View {
        let summaries = model.completedFocusSummaries()
        let entries = CompletedFocusChartEntry.entries(for: summaries)
        Group {
            if summaries.isEmpty {
                ContentUnavailableView(
                    "No completed focus yet",
                    systemImage: "chart.pie",
                    description: Text("Finish a focus timer to see its time here.")
                )
                .accessibilityRepresentation {
                    Text("No completed focus yet")
                        .accessibilityValue("Finish a focus timer to see its time here.")
                }
            } else {
                breakdown(summaries, entries: entries)
            }
        }
        .avoidsDisplayDivisions()
        .navigationTitle("Completed focus")
        .animateChange(of: summaries)
        .inlineNavigationTitleIfSupported()
    }

    private func breakdown(
        _ summaries: [CompletedFocusSummary], entries: [CompletedFocusChartEntry]
    ) -> some View {
        GeometryReader { proxy in
            ScrollView {
                VStack(spacing: 24) {
                    totals(summaries)
                    chart(entries, height: Self.chartHeight(for: proxy.size))
                    taskList(entries)
                }
                .padding()
                .padding(.bottom, TabBarScrollInset.bottom(
                    safeBottom: proxy.safeAreaInsets.bottom,
                    isAccessibilitySize: dynamicTypeSize.isAccessibilitySize
                ))
                .frame(maxWidth: 680)
                .frame(maxWidth: .infinity)
            }
        }
    }

    private func totalPomodoros(in summaries: [CompletedFocusSummary]) -> Int {
        summaries.reduce(0) { $0 + $1.completedPomodoros }
    }

    private func totalTimeMs(in summaries: [CompletedFocusSummary]) -> Int64 {
        summaries.reduce(0) { $0 + $1.timeSpentMs }
    }

    private func totals(_ summaries: [CompletedFocusSummary]) -> some View {
        let totalPomodoros = totalPomodoros(in: summaries)
        let totalTimeMs = totalTimeMs(in: summaries)
        // R55-AU04: at accessibility sizes the totals keep their natural
        // width, so the card spans the content width with them at its
        // leading edge, like the chart and the task list below it.
        return FocusTotalsMetrics(countLabel: "COMPLETED", count: totalPomodoros, timeSpentMs: totalTimeMs)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .foregroundStyle(PomodoroughTheme.panelInk)
        .background(PomodoroughTheme.panel, in: .rect(cornerRadius: 20))
        .accessibilityRepresentation {
            Text("Completed focus summary")
                .accessibilityValue(
                    "\(totalPomodoros) completed pomodoros, \(TaskTimeText.spoken(totalTimeMs)) total"
                )
        }
    }

    // IOS27-17: each sector used to be its own VoiceOver element. Charts
    // gave them frames wider than the screen, and they repeated the task
    // list below, which already reads each slice's title, count and time.
    // Charts keeps its sector elements under accessibilityElement(children:
    // .ignore), so the chart is hidden and one element with the chart's own
    // frame stands in for it.
    private func chart(_ entries: [CompletedFocusChartEntry], height: CGFloat) -> some View {
        chartContent(entries)
            .accessibilityHidden(true)
            .frame(maxWidth: .infinity)
            .frame(height: height)
            .overlay {
                Color.clear
                    .accessibilityElement()
                    .accessibilityLabel("Completed focus time by task")
                    .accessibilityAddTraits(.isImage)
            }
    }

    private func chartContent(_ entries: [CompletedFocusChartEntry]) -> some View {
        Chart(entries) { entry in
            SectorMark(
                angle: .value("Completed focus minutes", Double(entry.summary.timeSpentMs) / 60_000),
                angularInset: 1.5
            )
            .foregroundStyle(by: .value("Task", entry.id))
            .annotation(position: .overlay) {
                Text("\(entry.index + 1)")
                    .font(.caption2.monospacedDigit().bold())
                    .foregroundStyle(entry.labelColor)
                    .accessibilityHidden(true)
            }
        }
        .chartForegroundStyleScale(
            domain: entries.map(\.id),
            range: entries.map(\.color)
        )
        // The numbered task list is the legend; duplicate titles retain separate ID-keyed rows.
        .chartLegend(.hidden)
    }

    static func accessibilityLabel(for summary: CompletedFocusSummary) -> String {
        summary.taskTitle
    }

    /// Looks up the catalog plural for `%lld completed pomodoros, %@`; a plain
    /// String literal is verbatim and would speak "1 completed pomodoros".
    static func accessibilityValue(for summary: CompletedFocusSummary) -> String {
        let spoken = TaskTimeText.spoken(summary.timeSpentMs)
        return String(localized: "\(summary.completedPomodoros) completed pomodoros, \(spoken)")
    }

    private func taskList(_ entries: [CompletedFocusChartEntry]) -> some View {
        LazyVStack(spacing: 0) {
            ForEach(entries) { entry in
                let summary = entry.summary
                if entry.index > 0 {
                    Divider()
                }
                taskRow(entry)
                .padding(.horizontal, 16)
                .padding(.vertical, 13)
                .accessibilityElement(children: .combine)
                .accessibilityLabel(Self.accessibilityLabel(for: summary))
                .accessibilityValue(Self.accessibilityValue(for: summary))
            }
        }
        .background(.background, in: .rect(cornerRadius: 18))
        .overlay {
            RoundedRectangle(cornerRadius: 18)
                .stroke(PomodoroughTheme.steel.opacity(0.45), lineWidth: 1)
        }
        .accessibilityElement(children: .contain)
    }

    /// R55-AU04: at accessibility sizes the badge and the time share a line
    /// above the title, so the title wraps between words at the full row
    /// width instead of inside them in a narrow column.
    private func taskRow(_ entry: CompletedFocusChartEntry) -> some View {
        MarkedValueRow(spacing: 12, minimumValueGap: 12) {
            ChartBadge(entry: entry)
        } details: {
            VStack(alignment: .leading, spacing: 3) {
                Text(entry.summary.taskTitle)
                    .font(.body.weight(.semibold))
                Text("\(entry.summary.completedPomodoros) completed")
                    .font(.caption)
                    .foregroundStyle(PomodoroughTheme.secondaryText)
            }
        } value: {
            Text(TaskTimeText.compact(entry.summary.timeSpentMs))
                .font(.body.monospacedDigit().weight(.semibold))
        }
    }

    private func chartLabelColor(at index: Int) -> Color {
        Self.badgeLabelColor(at: index)
    }

    /// Numbered-slice badge label per position: porcelain on the dark
    /// platform/danger slices, platformDeep on the bright signal, ticket,
    /// mint, and steel slices. Every pair clears WCAG AA 4.5:1 for small
    /// text (see badge contrast pins); vivid fills stay decorative only.
    static func badgeLabelColor(at index: Int) -> Color {
        switch index % chartColors.count {
        case 0, 5: PomodoroughTheme.porcelain
        default: PomodoroughTheme.platformDeep
        }
    }

    /// sRGB partners of badgeColor(at:) for the contrast audit, sourced
    /// from the same theme tuples as the shipped Colors.
    static func badgeSliceSRGB(at index: Int) -> (red: Double, green: Double, blue: Double) {
        switch index % 6 {
        case 0: PomodoroughTheme.platformSRGB
        case 1: PomodoroughTheme.signalSRGB
        case 2: PomodoroughTheme.ticketSRGB
        case 3: PomodoroughTheme.mintSRGB
        case 4: PomodoroughTheme.steelSRGB
        default: PomodoroughTheme.dangerSRGB
        }
    }

    /// sRGB partner of badgeLabelColor(at:) for the contrast audit.
    static func badgeLabelSRGB(at index: Int) -> (red: Double, green: Double, blue: Double) {
        switch index % 6 {
        case 0, 5: PomodoroughTheme.porcelainSRGB
        default: PomodoroughTheme.platformDeepSRGB
        }
    }
}

/// Contrast-safe numbered-slice badge shared by the chart annotations
/// and the task list. Diameter follows Dynamic Type instead of a fixed
/// 22pt circle so larger text never clips.
struct ChartBadge: View {
    @ScaledMetric(relativeTo: .caption2) private var diameter: CGFloat = 22

    let entry: CompletedFocusChartEntry

    var body: some View {
        Text("\(entry.index + 1)")
            .font(.caption2.monospacedDigit().bold())
            .foregroundStyle(entry.labelColor)
            .frame(width: diameter, height: diameter)
            .background(entry.color, in: .circle)
            .accessibilityHidden(true)
    }
}

#if DEBUG
#Preview {
    NavigationStack {
        CompletedFocusBreakdownScreen(model: AppModel.preview(.populated))
    }
}
#endif
