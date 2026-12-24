import Foundation
import SwiftUI
#if os(iOS)
import UIKit
#endif

struct TimerRunningHint: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let model: AppModel

    var body: some View {
        if model.activeTimer?.status == .running {
            TimelineView(.everyMinute) { _ in
                if let hint = model.runningTimerHint() {
                    Text(hint)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(PomodoroughTheme.panelDetail)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .transition(reduceMotion ? .identity : .asymmetric(
                insertion: .opacity.animation(.easeOut(duration: 0.14).delay(0.08)),
                removal: .opacity.animation(.easeIn(duration: 0.08))
            ))
        }
    }
}

struct TimerTaskPicker: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @Environment(\.portraitTimerFocus) private var portraitTimerFocus
    @Environment(\.backToItOffer) private var backToItOffer
    @Bindable var model: AppModel
    let layout: TimerLayout
    var showsRunningHint = true
    var isPortraitFocused = false

    @State private var creatingTask = false
    @State private var choice: FocusAssignment?
    @State private var cachedHint: String?

    private var focused: Bool {
        #if os(iOS)
        isPortraitFocused && model.activeTimer?.status == .running
        #else
        portraitTimerFocus.wrappedValue && model.activeTimer?.status == .running
        #endif
    }

    private var embedsHint: Bool {
        focused && layout == .portrait && Self.opensFromWholeRow(for: dynamicTypeSize)
    }

    var body: some View {
        // While a finished break asks "Back to it?", the question owns the
        // task choice; a second task row would compete with it.
        if TimerControlSet.resolve(offerPresent: backToItOffer != nil, isTimerActive: model.isTimerActive) == .timer {
            pickerColumn
        }
    }

    private var pickerColumn: some View {
        VStack {
            if showsRunningHint && !embedsHint { TimerRunningHint(model: model) }
            pickerBody(for: dynamicTypeSize)
            if let timer = model.activeTimer, timer.phase == .focus, displayedTaskID != model.selectedTaskID {
                let next = Self.menuTitle(selectedID: model.selectedTaskID, tasks: model.tasks)
                Text("Next focus: \(next)").font(.subheadline).foregroundStyle(PomodoroughTheme.panelDetail)
            } else if let task = model.continueTask {
                HStack {
                    Button("Continue \(task.title)") {
                        model.selectFocusTask(task.id, from: .timerControls)
                    }
                    Button("Dismiss", systemImage: "xmark") { model.dismissContinue() }
                        .labelStyle(.iconOnly)
                        .frame(minWidth: 44, minHeight: 44)
                }
                .tint(PomodoroughTheme.panelAccent)
            }
        }
        .animateChange(of: model.continueTask)
        .focusAssignmentDialog(model: model, choice: $choice)
        .sheet(isPresented: $creatingTask) {
            TimerTaskComposer(model: model)
        }
    }

    @ViewBuilder
    func pickerBody(for dynamicTypeSize: DynamicTypeSize) -> some View {
        if Self.opensFromWholeRow(for: dynamicTypeSize), layout == .portrait {
            // IOS27-05: the whole box is the menu's label, so a tap on the
            // caption or the padding opens it, not only the title line.
            taskMenu(label: portraitMorphingRow(for: dynamicTypeSize))
                .onChange(of: model.activeTimer?.status, initial: true) {
                    if let hint = model.runningTimerHint() { cachedHint = hint }
                }
        } else if Self.opensFromWholeRow(for: dynamicTypeSize) {
            if focused {
                taskMenu(label: minimalTitle.frame(minHeight: Self.minimumTouchTarget))
            } else {
                taskMenu(label: pickerBox(for: dynamicTypeSize))
            }
        } else if focused {
            taskMenu(label: minimalTitle.frame(minHeight: Self.minimumTouchTarget))
        } else {
            pickerBox(for: dynamicTypeSize)
        }
    }

    private func portraitMorphingRow(for dynamicTypeSize: DynamicTypeSize) -> some View {
        PortraitTaskRowLayout(focused: focused, showsHint: showsRunningHint, minHeight: 48) {
            Label("Focus task", systemImage: "checklist")
                .font(.caption.monospacedDigit().bold())
                .foregroundStyle(PomodoroughTheme.panelDetail)
                .labelStyle(.titleAndIcon)
                .opacity(focused ? 0 : 1)
                .animation(crossfadeAnimation(visible: !focused), value: focused)
                .accessibilityHidden(true)
            Text(selectedTitle)
                .font(.body)
                .fontWeight(focused ? .semibold : .regular)
                .foregroundStyle(focused ? PomodoroughTheme.panelInk : PomodoroughTheme.panelAccent)
                .lineLimit(focused ? 2 : 1)
                .minimumScaleFactor(Self.pickerScaleFactor(for: dynamicTypeSize))
                .allowsTightening(true)
                .multilineTextAlignment(focused ? .center : .trailing)
                .truncationMode(.tail)
                .fixedSize(horizontal: false, vertical: true)
            Image(systemName: "chevron.up.chevron.down")
                .font(.footnote.bold())
                .foregroundStyle(PomodoroughTheme.panelAccent)
                .opacity(focused ? 0 : 1)
                .animation(crossfadeAnimation(visible: !focused), value: focused)
                .accessibilityHidden(true)
            portraitHintLabel
        }
        .padding(.horizontal, 14)
        .background(
            PomodoroughTheme.panelInset.opacity(focused ? 0 : 0.58),
            in: .rect(cornerRadius: 12)
        )
        .contentShape(.rect(cornerRadius: 12))
    }

    private func crossfadeAnimation(visible: Bool) -> Animation? {
        guard !reduceMotion else { return nil }
        return visible ? .easeOut(duration: 0.20).delay(0.14) : .easeIn(duration: 0.12)
    }

    private var portraitHintLabel: some View {
        let visibleHint = focused && showsRunningHint
        return TimelineView(.everyMinute) { _ in
            let hintText = model.runningTimerHint() ?? cachedHint ?? " "
            let a11yHint = visibleHint ? hintText : ""
            Text(verbatim: hintText)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(PomodoroughTheme.panelDetail)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityHidden(!visibleHint)
                .accessibilityLabel(Text(verbatim: a11yHint))
        }
        .geometryGroup()
        .opacity(visibleHint ? 1 : 0)
        .scaleEffect(focused ? 1 : 0.90)
        .animation(crossfadeAnimation(visible: visibleHint), value: visibleHint)
        .accessibilityHidden(!visibleHint)
    }

    private var minimalTitle: some View {
        Text(selectedTitle)
            .font(.headline)
            .lineLimit(2)
            .multilineTextAlignment(.center)
            .foregroundStyle(PomodoroughTheme.panelInk)
    }

    /// System minimum touch target. The landscape row is shorter than the
    /// portrait one but never below this (R55-AU10: it was 40 pt).
    static let minimumTouchTarget: CGFloat = 44

    /// iOS at standard text sizes wraps the whole row in the menu trigger.
    /// Accessibility sizes keep the single header above the tappable task row
    /// (R56-AP15), and macOS keeps its native pull-down.
    static func opensFromWholeRow(for dynamicTypeSize: DynamicTypeSize) -> Bool {
        #if os(iOS)
        !dynamicTypeSize.isAccessibilitySize
        #else
        false
        #endif
    }

    private static func reservesAccessibleTitleLines(for dynamicTypeSize: DynamicTypeSize) -> Bool {
        #if os(iOS)
        dynamicTypeSize.isAccessibilitySize
        #else
        false
        #endif
    }

    private func pickerBox(for dynamicTypeSize: DynamicTypeSize) -> some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 8) {
                    pickerContent(for: dynamicTypeSize)
                }
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) { pickerContent(for: dynamicTypeSize) }
                    VStack(alignment: .leading, spacing: 8) { pickerContent(for: dynamicTypeSize) }
                }
            }
        }
        .padding(.horizontal, 14)
        .fixedSize(horizontal: false, vertical: true)
        .frame(minHeight: layout == .landscape ? Self.minimumTouchTarget : 48)
        .background(PomodoroughTheme.panelInset.opacity(0.58), in: .rect(cornerRadius: 12))
        .contentShape(.rect(cornerRadius: 12))
    }

    /// Full Dynamic Type range: the menu title wraps at accessibility
    /// sizes instead of shrinking to an unreadable scale. The native
    /// menu Picker reports single-line ideal but renders hyphenated
    /// two-line Unassigned at XXXL, so the title below carries its own
    /// two-line floor inside the control (R48-AP09).
    static func pickerLineLimit(for dynamicTypeSize: DynamicTypeSize) -> Int? {
        dynamicTypeSize.isAccessibilitySize ? nil : 1
    }

    /// No sub-0.75 shrink: accessibility sizes stay at full scale,
    /// standard sizes tighten slightly before ViewThatFits stacks.
    static func pickerScaleFactor(for dynamicTypeSize: DynamicTypeSize) -> CGFloat {
        dynamicTypeSize.isAccessibilitySize ? 1.0 : 0.75
    }

    /// Intrinsic-width containment: the stacked accessibility layout
    /// uses leading alignment so the single-line title starts at the
    /// container edge and truncates inside it. The single-row standard
    /// layout keeps trailing alignment.
    static func pickerAlignment(for dynamicTypeSize: DynamicTypeSize) -> Alignment {
        dynamicTypeSize.isAccessibilitySize ? .leading : .trailing
    }

    /// Single-line titles share the stack alignment so truncation stays
    /// inside instead of pushing past the opposite edge.
    static func pickerMultilineAlignment(for dynamicTypeSize: DynamicTypeSize) -> TextAlignment {
        dynamicTypeSize.isAccessibilitySize ? .leading : .trailing
    }

    /// Two-line floor for the rendered menu title at accessibility
    /// sizes. Derived from the menu font for the current Dynamic Type,
    /// not a fixed height, so full scale is preserved. The floor lives
    /// inside the menu label: the old outside-stack reserve left room
    /// in the card while the native control still clipped its second
    /// line. macOS windows are wide enough that no floor is needed.
    static func pickerTitleMinHeight(for dynamicTypeSize: DynamicTypeSize) -> CGFloat {
        #if os(iOS)
        guard dynamicTypeSize.isAccessibilitySize else { return 0 }
        return menuFont(for: dynamicTypeSize).lineHeight * 2
        #else
        return 0
        #endif
    }

    /// Minimum height for the menu trigger label. At iOS accessibility sizes
    /// the selected-task row is the tap target and guarantees at least the
    /// 44 pt system touch minimum alongside the two-line title floor.
    static func menuTriggerMinHeight(for dynamicTypeSize: DynamicTypeSize) -> CGFloat {
        #if os(iOS)
        let titleFloor = pickerTitleMinHeight(for: dynamicTypeSize)
        guard dynamicTypeSize.isAccessibilitySize else { return titleFloor }
        return max(minimumTouchTarget, titleFloor)
        #else
        return 0
        #endif
    }

    /// Displayed menu title for a selection. No task covers nil and
    /// stale identifiers so the control never renders a blank title.
    /// Long titles pass through verbatim; wrapping is handled by the
    /// multiline label, never by truncation in the model. Pure and
    /// nonisolated so background unit probes never trip MainActor.
    nonisolated static func menuTitle(selectedID: UUID?, tasks: [FocusTask]) -> String {
        guard let selectedID else { return String(localized: "No task") }
        return tasks.first(where: { $0.id == selectedID })?.title ?? String(localized: "No task")
    }

    #if os(iOS)
    /// Menu title font at the current Dynamic Type, from the system
    /// preferred body font so the floor tracks the rendered size.
    static func menuFont(for dynamicTypeSize: DynamicTypeSize) -> UIFont {
        let category = contentSizeCategory(for: dynamicTypeSize)
        let traits = UITraitCollection(preferredContentSizeCategory: category)
        return UIFont.preferredFont(forTextStyle: .body, compatibleWith: traits)
    }

    /// DynamicTypeSize to UIContentSizeCategory for font measurement.
    /// Table-driven to keep complexity low; unknown future sizes fall
    /// back to large rather than failing closed on rendering.
    static func contentSizeCategory(for dynamicTypeSize: DynamicTypeSize) -> UIContentSizeCategory {
        Self.sizeCategoryTable[dynamicTypeSize] ?? .large
    }

    private static let sizeCategoryTable: [DynamicTypeSize: UIContentSizeCategory] = [
        .xSmall: .extraSmall,
        .small: .small,
        .medium: .medium,
        .large: .large,
        .xLarge: .extraLarge,
        .xxLarge: .extraExtraLarge,
        .xxxLarge: .extraExtraExtraLarge,
        .accessibility1: .accessibilityMedium,
        .accessibility2: .accessibilityLarge,
        .accessibility3: .accessibilityExtraLarge,
        .accessibility4: .accessibilityExtraExtraLarge,
        .accessibility5: .accessibilityExtraExtraExtraLarge,
    ]
    #endif

    @ViewBuilder
    private func pickerContent(for dynamicTypeSize: DynamicTypeSize) -> some View {
        Label("Focus task", systemImage: "checklist")
            .font(.caption.monospacedDigit().bold())
            .foregroundStyle(PomodoroughTheme.panelDetail)
            .labelStyle(.titleAndIcon)
            .accessibilityHidden(true)
        if Self.opensFromWholeRow(for: dynamicTypeSize) {
            menuLabel(for: dynamicTypeSize)
        } else {
            taskMenu(label: menuLabel(for: dynamicTypeSize))
        }
    }

    private var displayedTaskID: UUID? {
        if let timer = model.activeTimer, timer.phase == .focus {
            return timer.taskId.flatMap(UUID.init(uuidString:))
        }
        return model.selectedTaskID
    }

    private var selectedTitle: String {
        Self.menuTitle(selectedID: displayedTaskID, tasks: model.tasks)
    }

    private func taskMenu(label: some View) -> some View {
        Menu {
            Button("New task", systemImage: "plus") { creatingTask = true }
                .disabled(model.isWorkspaceMutationBlocked)
            Divider()
            menuOptions
        } label: {
            label
        }
        .tint(PomodoroughTheme.panelAccent)
        .accessibilityLabel(String(localized: "Focus task, \(selectedTitle)"))
        .accessibilityHint("Choose a task for this focus or the next one.")
    }

    /// IOS27-18: an inline picker, so the open menu checks the current
    /// task. Plain buttons drew no selection mark.
    private var menuOptions: some View {
        Picker("Focus task", selection: focusTaskSelection) {
            Text("No task").tag(UUID?.none)
            ForEach(model.tasks.filter { task in
                task.id == displayedTaskID || (!model.taskBoardDone.contains(task.id)
                    && task.id != model.pendingTaskDeletion.entry?.id)
            }) { task in
                Text(task.title).tag(Optional(task.id))
            }
        }
        .pickerStyle(.inline)
    }

    /// IOS27-24: this picker is one of the timer's own controls, so its
    /// choice counts as timer use; the Tasks screen's choice does not.
    private var focusTaskSelection: Binding<UUID?> {
        Binding(
            get: { displayedTaskID },
            set: { id in
                if let timer = model.activeTimer, timer.phase == .focus {
                    choice = FocusAssignment(id: id, timerID: timer.id, surface: .timerControls)
                } else {
                    model.selectFocusTask(id, from: .timerControls)
                }
            }
        )
    }

    private func menuLabel(for dynamicTypeSize: DynamicTypeSize) -> some View {
        HStack(spacing: 6) {
            Text(selectedTitle)
                .lineLimit(Self.pickerLineLimit(for: dynamicTypeSize))
                .modifier(AccessibleTaskTitleLines(
                    reservesLines: Self.reservesAccessibleTitleLines(for: dynamicTypeSize)
                ))
                .minimumScaleFactor(Self.pickerScaleFactor(for: dynamicTypeSize))
                .allowsTightening(true)
                .multilineTextAlignment(Self.pickerMultilineAlignment(for: dynamicTypeSize))
                .truncationMode(.tail)
                .fixedSize(horizontal: false, vertical: true)
            Image(systemName: "chevron.up.chevron.down")
                .font(.footnote.bold())
                .accessibilityHidden(true)
        }
        .foregroundStyle(PomodoroughTheme.panelAccent)
        .frame(maxWidth: .infinity, alignment: Self.pickerAlignment(for: dynamicTypeSize))
        .frame(minHeight: Self.menuTriggerMinHeight(for: dynamicTypeSize))
        .fixedSize(horizontal: false, vertical: true)
        .contentShape(.rect)
    }
}

private struct TimerTaskComposer: View {
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool
    @State private var title = ""
    @State private var saving = false
    @State private var assignment: FocusAssignment?
    let model: AppModel

    var body: some View {
        NavigationStack {
            Form {
                TextField("Task name", text: $title)
                    .focused($focused)
                    .onSubmit(create)
                    .disabled(saving)
                if let error = model.errorMessage { Text(error) }
            }
            .navigationTitle("New task")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", role: .cancel) { dismiss() }.disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Create", action: create).disabled(!canCreate)
                }
            }
        }
        .focusAssignmentDialog(model: model, choice: $assignment) { dismiss() }
        .onAppear { focused = true }
        .interactiveDismissDisabled(saving)
    }

    private var canCreate: Bool {
        !saving && !FocusTask.isBlankDraft(title) && !model.isWorkspaceMutationBlocked
    }

    private func create() {
        guard canCreate else { return }
        if let timer = model.activeTimer, timer.phase == .focus {
            guard let task = model.prepareTask(title) else { return }
            assignment = FocusAssignment(id: task.id, timerID: timer.id, surface: .timerControls, newTask: task)
            return
        }
        saving = true
        Task {
            if await model.addTask(title, selectForTimer: true) { dismiss() }
            saving = false
        }
    }
}

private struct PortraitTaskRowLayout: Layout {
    let focused: Bool
    let showsHint: Bool
    let minHeight: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 0
        guard subviews.count == 4 else { return CGSize(width: width, height: minHeight) }
        let leading = subviews[0].sizeThatFits(.unspecified)
        let chevron = subviews[2].sizeThatFits(.unspecified)
        let hint = showsHint ? subviews[3].sizeThatFits(ProposedViewSize(width: width, height: nil)) : .zero
        let unfocusedTitle = subviews[1].sizeThatFits(ProposedViewSize(
            width: max(0, width - leading.width - chevron.width - 18),
            height: nil
        ))
        let focusedTitle = subviews[1].sizeThatFits(ProposedViewSize(width: width, height: nil))
        let focusedHeight = (showsHint ? hint.height + 2 : 0) + focusedTitle.height
        let unfocusedHeight = max(leading.height, unfocusedTitle.height, chevron.height)
        return CGSize(width: width, height: max(minHeight, focusedHeight, unfocusedHeight))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 4 else { return }
        let leading = subviews[0].sizeThatFits(.unspecified)
        let chevron = subviews[2].sizeThatFits(.unspecified)
        let widthProposal = ProposedViewSize(width: bounds.width, height: nil)
        let hint = showsHint ? subviews[3].sizeThatFits(widthProposal) : .zero
        let titleMaxWidth = focused ? bounds.width : max(0, bounds.width - leading.width - chevron.width - 18)
        let titleProposal = ProposedViewSize(width: titleMaxWidth, height: nil)
        let title = subviews[1].sizeThatFits(titleProposal)
        let hintBlock = showsHint ? hint.height + 2 : 0
        let stackTop = bounds.midY - (hintBlock + title.height) / 2

        subviews[0].place(
            at: CGPoint(x: focused ? bounds.minX - 24 : bounds.minX, y: bounds.midY),
            anchor: .leading,
            proposal: .unspecified
        )
        subviews[1].place(
            at: CGPoint(
                x: focused ? bounds.midX : bounds.maxX - chevron.width - 6 - title.width / 2,
                y: focused ? stackTop + hintBlock + title.height / 2 : bounds.midY
            ),
            anchor: .center,
            proposal: titleProposal
        )
        subviews[2].place(
            at: CGPoint(x: focused ? bounds.maxX + 16 : bounds.maxX, y: bounds.midY),
            anchor: .trailing,
            proposal: .unspecified
        )
        subviews[3].place(
            at: CGPoint(
                x: bounds.midX,
                y: focused && showsHint ? stackTop + hint.height / 2 : stackTop + hint.height / 2 - 6
            ),
            anchor: .center,
            proposal: widthProposal
        )
    }
}

private struct AccessibleTaskTitleLines: ViewModifier {
    let reservesLines: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if reservesLines {
            content.lineLimit(2...)
        } else {
            content
        }
    }
}

#if DEBUG
#Preview {
    TimerTaskPicker(model: AppModel.preview(), layout: .portrait)
        .padding()
        .foregroundStyle(PomodoroughTheme.porcelain)
        .background(PomodoroughTheme.platform)
}
#endif
