import SwiftUI

struct MountainsScreen: View {
    let model: AppModel
    let openToday: () -> Void
    var initialRange: MountainsRange = .day
    var initialAnchor: Date = .now

    @State private var range: MountainsRange
    @State private var anchor: Date
    @State private var selectedPeakIndex: Int?
    @FocusState private var ridgeFocused: Bool

    init(
        model: AppModel,
        openToday: @escaping () -> Void,
        initialRange: MountainsRange = .day,
        initialAnchor: Date = .now
    ) {
        self.model = model
        self.openToday = openToday
        self.initialRange = initialRange
        self.initialAnchor = initialAnchor
        _range = State(initialValue: initialRange)
        _anchor = State(initialValue: initialAnchor)
    }

    static func ridgeHeight(for size: CGSize) -> CGFloat {
        guard size.height > 0 else { return 180 }
        return max(150, min(300, size.height * 0.34))
    }

    var body: some View {
        let spans = MountainsSpans.build(range: range, anchor: anchor)
        let output = model.landscape(for: spans)
        GeometryReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    rangePicker
                    periodHeader(spans: spans)
                    if let output {
                        ridgeBox(output: output, height: Self.ridgeHeight(for: proxy.size))
                        selectedPeakCard(output: output, spans: spans)
                        accessibleList(output: output, spans: spans)
                    }
                }
                .padding()
                .frame(maxWidth: 880)
                .frame(maxWidth: .infinity)
            }
        }
        .avoidsDisplayDivisions()
        .background(TimerBackdrop())
        .navigationTitle("Mountains")
        .inlineNavigationTitleIfSupported()
        .onChange(of: range) { selectedPeakIndex = nil }
        .onChange(of: anchor) { selectedPeakIndex = nil }
    }

    private var rangePicker: some View {
        Picker("Range", selection: $range) {
            ForEach(MountainsRange.allCases) { option in
                Text(option.title).tag(option)
            }
        }
        .pickerStyle(.segmented)
        .accessibilityIdentifier("mountains.range-picker")
    }

    private func periodHeader(spans: [LocalLandscapeSpan]) -> some View {
        HStack {
            Button {
                anchor = MountainsSpans.shift(anchor: anchor, range: range, step: -1)
            } label: {
                Image(systemName: "chevron.left")
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Previous \(range.title.lowercased())")

            Spacer()

            Text(MountainsSpans.title(for: range, anchor: anchor, spans: spans))
                .font(.headline)
                .multilineTextAlignment(.center)

            Spacer()

            Button {
                anchor = MountainsSpans.shift(anchor: anchor, range: range, step: 1)
            } label: {
                Image(systemName: "chevron.right")
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Next \(range.title.lowercased())")
        }
    }

    private func ridgeBox(output: CoreLandscapeOutput, height: CGFloat) -> some View {
        let nowLine = range == .day ? MountainsSpans.nowFraction(in: output.window, now: .now) : nil
        return MountainsRidgeView(
            landscape: output,
            nowFraction: nowLine,
            selectedPeakIndex: selectedPeakIndex,
            interactive: true,
            onSelectPeak: { selectedPeakIndex = $0 }
        )
        .frame(maxWidth: .infinity, minHeight: height, maxHeight: height)
        .background(.background.opacity(0.65), in: .rect(cornerRadius: 18))
        .clipShape(.rect(cornerRadius: 18))
        .focusable()
        .focused($ridgeFocused)
        .onKeyPress(.leftArrow) { stepSelection(-1, count: output.peaks.count) }
        .onKeyPress(.rightArrow) { stepSelection(1, count: output.peaks.count) }
        .accessibilityIdentifier("mountains.ridge")
    }

    @ViewBuilder
    private func selectedPeakCard(output: CoreLandscapeOutput, spans: [LocalLandscapeSpan]) -> some View {
        if let index = selectedPeakIndex, output.peaks.indices.contains(index) {
            let peak = output.peaks[index]
            VStack(alignment: .leading, spacing: 6) {
                Text(peakTitle(peak, spans: spans))
                    .font(.headline)
                Text(peakDetail(peak))
                    .font(.subheadline)
                    .foregroundStyle(PomodoroughTheme.secondaryText)
                if let spanIndex = peak.span, spans.indices.contains(spanIndex),
                   let nextRange = spans[spanIndex].drillDownRange {
                    Button("Open \(spans[spanIndex].label)") {
                        anchor = spans[spanIndex].drillDownAnchor
                        range = nextRange
                    }
                    .buttonStyle(.bordered)
                    .frame(minHeight: 44)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.background, in: .rect(cornerRadius: 16))
            .accessibilityIdentifier("mountains.selected-peak")
        }
    }

    private func accessibleList(output: CoreLandscapeOutput, spans: [LocalLandscapeSpan]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if output.peaks.isEmpty {
                Text("Flat land — no completed focus in this span.")
                    .font(.subheadline)
                    .foregroundStyle(PomodoroughTheme.secondaryText)
                    .padding(.vertical, 8)
            } else {
                ForEach(Array(output.peaks.enumerated()), id: \.element.id) { index, peak in
                    peakListRow(peak: peak, index: index, spans: spans)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityIdentifier("mountains.list")
    }

    private func peakListRow(
        peak: CoreLandscapePeak,
        index: Int,
        spans: [LocalLandscapeSpan]
    ) -> some View {
        Button {
            if let spanIndex = peak.span, spans.indices.contains(spanIndex),
               let nextRange = spans[spanIndex].drillDownRange {
                anchor = spans[spanIndex].drillDownAnchor
                range = nextRange
            } else {
                selectedPeakIndex = index
            }
        } label: {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(peakTitle(peak, spans: spans))
                        .font(.body.weight(selectedPeakIndex == index ? .semibold : .regular))
                    Text(peakDetail(peak))
                        .font(.caption)
                        .foregroundStyle(PomodoroughTheme.secondaryText)
                }
                Spacer(minLength: 8)
                Text(TaskTimeText.compact(peak.elapsedMs))
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(PomodoroughTheme.secondaryText)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .background(
                selectedPeakIndex == index ? PomodoroughTheme.signalText.opacity(0.08) : Color.clear,
                in: .rect(cornerRadius: 12)
            )
        }
        .buttonStyle(.plain)
    }

    private func peakTitle(_ peak: CoreLandscapePeak, spans: [LocalLandscapeSpan]) -> String {
        if let spanIndex = peak.span, spans.indices.contains(spanIndex) {
            return spans[spanIndex].label
        }
        if let historyId = peak.historyId,
           let item = model.history.first(where: { $0.id == historyId }) {
            return model.taskContext(for: item)
        }
        return String(localized: "Focus")
    }

    private func peakDetail(_ peak: CoreLandscapePeak) -> String {
        Self.peakDetail(peak, history: model.history)
    }

    static func peakDetail(_ peak: CoreLandscapePeak, history: [HistoryItem]) -> String {
        if let sessions = peak.sessions {
            return String(localized: "\(sessions) sessions · \(TaskTimeText.compact(peak.elapsedMs))")
        }
        let matchedItem = peak.historyId.flatMap { id in history.first { $0.id == id } }
        let knownStart = matchedItem != nil ? matchedItem?.knownStartedAt : peak.startedAt
        if let started = knownStart, let ended = peak.endedAt {
            let startText = started.formatted(date: .omitted, time: .shortened)
            let endText = ended.formatted(date: .omitted, time: .shortened)
            return String(localized: "\(startText) – \(endText)")
        }
        if let ended = peak.endedAt {
            return ended.formatted(date: .omitted, time: .shortened)
        }
        return TaskTimeText.compact(peak.elapsedMs)
    }

    private func stepSelection(_ delta: Int, count: Int) -> KeyPress.Result {
        guard count > 0 else { return .ignored }
        if let current = selectedPeakIndex {
            selectedPeakIndex = min(count - 1, max(0, current + delta))
        } else {
            selectedPeakIndex = delta >= 0 ? 0 : count - 1
        }
        return .handled
    }
}
