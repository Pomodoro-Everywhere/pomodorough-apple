import SwiftUI

struct HistoryRow: View {
    /// R56-AP10: clearance around the phase abbreviation scales with the
    /// caption glyph so the circle grows past 44 pt at accessibility sizes
    /// instead of clipping the scaled text.
    @ScaledMetric(relativeTo: .caption) private var phaseMarkPadding: CGFloat = 6

    let item: HistoryItem
    let taskContext: String

    var body: some View {
        rowLayout
            .accessibilityRepresentation {
                Text("\(item.phase.title), \(taskContext), \(item.statusText), \(item.spokenDurationText)")
                    .accessibilityValue(
                        item.date?.formatted(date: .abbreviated, time: .shortened) ?? String(localized: "Time not recorded")
                    )
            }
    }

    private var rowLayout: some View {
        MarkedValueRow(spacing: 14) {
            phaseMark
        } details: {
            details
        } value: {
            durationPill
        }
    }

    private var phaseMark: some View {
        Text(verbatim: TimerPhase.shortBreak.abbreviation)
            .hidden()
            .overlay {
                Text(item.phase.abbreviation)
            }
            .font(.caption.monospaced().bold())
            .lineLimit(1)
            .foregroundStyle(PomodoroughTheme.porcelain)
            .padding(phaseMarkPadding)
            .frame(minWidth: 44, minHeight: 44)
            .background(PomodoroughTheme.platform, in: .circle)
            .accessibilityHidden(true)
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(item.phase.title).font(.headline)
            Text(taskContext)
                .font(.subheadline)
                .foregroundStyle(PomodoroughTheme.secondaryText)
            statusLine
                .font(.caption)
                .foregroundStyle(PomodoroughTheme.secondaryText)
        }
    }

    /// R55-AU07: the status and the date share a line only while both fit
    /// whole. Side by side in a narrower line they split its width, and at
    /// the largest text sizes the status word broke ("Complet-/ed").
    private var statusLine: some View {
        ViewThatFits(in: .horizontal) {
            HStack {
                statusAndDate
            }
            VStack(alignment: .leading, spacing: 4) {
                statusAndDate
            }
        }
    }

    @ViewBuilder private var statusAndDate: some View {
        Text(item.statusText)
        if let date = item.date { Text(date, format: .dateTime.month(.abbreviated).day().hour().minute()) }
    }

    private var durationPill: some View {
        Text(item.durationText.localizedUppercase)
            .font(.caption.monospaced().bold())
            .foregroundStyle(PomodoroughTheme.porcelain)
            .padding(8)
            .background(PomodoroughTheme.platform, in: .rect(cornerRadius: 7))
    }
}

/// IOS27-14, R55-AU04: Arrivals and Completed focus rows show a mark, the
/// row's text and a value. Below accessibility sizes they share one line
/// with the value at the trailing edge. At accessibility sizes the mark and
/// the value share one line above the text, so the text takes the full row
/// width and wraps between words, and neither mark is centred far down a
/// long row.
struct MarkedValueRow<Mark: View, Details: View, Value: View>: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let spacing: CGFloat
    /// The smallest gap between the text and the value on one line; nil
    /// keeps the system spacing.
    var minimumValueGap: CGFloat?
    @ViewBuilder let mark: Mark
    @ViewBuilder let details: Details
    @ViewBuilder let value: Value

    var body: some View {
        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: spacing) {
                    mark
                    value
                }
                details
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            HStack(spacing: spacing) {
                mark
                details
                Spacer(minLength: minimumValueGap)
                value
            }
        }
    }
}

#if DEBUG
#Preview {
    HistoryRow(item: PreviewFixtures.history[0], taskContext: "Preview task")
        .padding()
}
#endif
