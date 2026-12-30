import SwiftUI

struct TodayTaskRowActions {
    let start: () -> Void
    let togglePlan: () -> Void
    let toggleDone: () -> Void
    let moveUp: (() -> Void)?
    let moveDown: (() -> Void)?
    let rename: (() -> Void)?
    let editEstimate: () -> Void
    let delete: () -> Void
}

struct TodayTaskRow: View {
    let task: FocusTask
    let finishedCount: Int
    let estimate: Int?
    let isPlannedToday: Bool
    let futureDayLabel: String?
    let isActiveTask: Bool
    let isSelected: Bool
    let isDisabled: Bool
    let select: () -> Void
    let actions: TodayTaskRowActions

    @State private var isHovering = false
    @FocusState private var isFocused: Bool
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
#if os(macOS)
    @Environment(\.macTodayLayout) private var macLayout
    private var rowHeight: CGFloat { macLayout?.rowHeight ?? MacTodayLayout.minimumRowHeight }
    private var titleFont: Font { macLayout.map { .system(size: $0.titleSize) } ?? .body }
    private var showsInlineActions: Bool { macLayout?.showsInlineActions == true }
    private let verticalPadding: CGFloat = 0
#else
    private let rowHeight: CGFloat = 44
    private let titleFont = Font.body
    private let showsInlineActions = false
    private let verticalPadding: CGFloat = 6
#endif

    private var showsActions: Bool {
        !showsInlineActions && (isSelected || isHovering || isFocused)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                restingHeader
                if showsInlineActions { actionStrip.fixedSize() }
            }
            if showsActions {
                actionStrip
            }
        }
        .padding(.vertical, verticalPadding)
        .padding(.horizontal, 10)
        .background(rowBackground, in: .rect(cornerRadius: 12))
        .contentShape(.rect)
#if os(macOS)
        .onHover { isHovering = $0 }
        .focusable()
        .focused($isFocused)
#endif
        .draggable(task.id.uuidString)
        .contextMenu { rowMenuItems }
        .accessibilityElement(children: .contain)
        .accessibilityActions { accessibilityRowActions }
        .disabled(isDisabled)
    }

    private var rowBackground: Color {
        if isSelected || isActiveTask {
            return PomodoroughTheme.signalText.opacity(0.08)
        }
        return .clear
    }

    private var restingHeader: some View {
        Button(action: select) {
            HStack(spacing: 10) {
                titleColumn
                Spacer(minLength: 8)
#if !os(macOS)
                SessionMarksView(finished: finishedCount, estimate: estimate)
#endif
                if isPlannedToday {
                    Image(systemName: "line.3.horizontal")
                        .font(.caption)
                        .foregroundStyle(PomodoroughTheme.secondaryText)
                        .accessibilityHidden(true)
                }
            }
            .frame(minHeight: rowHeight)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(rowAccessibilityLabel)
    }

    private var titleColumn: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(task.title)
                .font(titleFont.weight(isActiveTask ? .semibold : .regular))
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
            if let futureDayLabel {
                Text(futureDayLabel)
                    .font(.caption)
                    .foregroundStyle(PomodoroughTheme.secondaryText)
            }
#if os(macOS)
            SessionMarksView(finished: finishedCount, estimate: estimate)
#endif
        }
    }

    private var actionStrip: some View {
        let buttons = Group {
            actionButton(String(localized: "Start"), symbol: "play.fill", prominent: true, action: actions.start)
            actionButton(
                isPlannedToday ? String(localized: "Later") : String(localized: "Do today"),
                symbol: isPlannedToday ? "tray" : "sun.max",
                prominent: false,
                action: actions.togglePlan
            )
            actionButton(String(localized: "Done"), symbol: "checkmark", prominent: false, action: actions.toggleDone)
            moreMenu
        }
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { buttons }
            VStack(alignment: .leading, spacing: 6) { buttons }
        }
        .accessibilityIdentifier("today.task-actions.\(task.id.uuidString.lowercased())")
    }

    private func actionButton(
        _ title: String,
        symbol: String,
        prominent: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .font(.caption.weight(.semibold))
                .lineLimit(1)
                .padding(.horizontal, 10)
                .frame(minHeight: 44)
        }
        .buttonStyle(.bordered)
        .tint(prominent ? PrimaryActionStyle.fill : PomodoroughTheme.steel)
        .foregroundStyle(prominent ? PrimaryActionStyle.label : .primary)
    }

    private var moreMenu: some View {
        Menu { rowMenuItems } label: {
            Image(systemName: "ellipsis.circle")
                .font(.body)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(.rect)
        }
#if os(macOS)
        .menuStyle(.borderlessButton)
#endif
        .accessibilityLabel("More actions, \(task.title)")
    }

    @ViewBuilder
    private var rowMenuItems: some View {
        if let moveUp = actions.moveUp {
            Button("Move up", systemImage: "arrow.up", action: moveUp)
        }
        if let moveDown = actions.moveDown {
            Button("Move down", systemImage: "arrow.down", action: moveDown)
        }
        if let rename = actions.rename {
            Button("Rename", systemImage: "pencil", action: rename)
        }
        Button("Estimate", systemImage: "scope", action: actions.editEstimate)
        Button("Delete", systemImage: "trash", role: .destructive, action: actions.delete)
    }

    @ViewBuilder
    private var accessibilityRowActions: some View {
        Button("Start", action: actions.start)
        Button(isPlannedToday ? "Later" : "Do today", action: actions.togglePlan)
        Button("Done", action: actions.toggleDone)
        if let moveUp = actions.moveUp { Button("Move up", action: moveUp) }
        if let moveDown = actions.moveDown { Button("Move down", action: moveDown) }
        if let rename = actions.rename { Button("Rename", action: rename) }
        Button("Estimate", action: actions.editEstimate)
        Button("Delete", action: actions.delete)
    }

    private var rowAccessibilityLabel: String {
        var parts = [task.title]
        if let estimate {
            parts.append(String(localized: "\(finishedCount) of \(estimate) sessions"))
        } else if finishedCount > 0 {
            parts.append(String(localized: "\(finishedCount) sessions"))
        }
        if let futureDayLabel {
            parts.append(futureDayLabel)
        }
        return ListFormatter.localizedString(byJoining: parts)
    }
}

struct SessionMarksView: View {
    @ScaledMetric(relativeTo: .caption) private var dotSize: CGFloat = 8
    let finished: Int
    let estimate: Int?

    private var totalDots: Int {
        min(12, max(finished, estimate ?? 0))
    }

    var body: some View {
        if totalDots > 0 {
            HStack(spacing: dotSize * 0.5) {
                ForEach(0..<totalDots, id: \.self) { index in
                    Circle()
                        .fill(index < finished ? PomodoroughTheme.signalText : .clear)
                        .overlay {
                            Circle().stroke(PomodoroughTheme.secondaryText, lineWidth: 1.5)
                        }
                        .frame(width: dotSize, height: dotSize)
                }
            }
            .accessibilityHidden(true)
        }
    }
}
