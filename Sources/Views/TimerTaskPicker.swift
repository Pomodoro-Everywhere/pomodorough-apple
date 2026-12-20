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
    @Bindable var model: AppModel
    let layout: TimerLayout
    var showsRunningHint = true

    @State private var creatingTask = false
    @State private var choice: FocusAssignment?

    var body: some View {
        VStack {
            if showsRunningHint { TimerRunningHint(model: model) }
            taskChoice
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
    private var taskChoice: some View {
        let minimal = portraitTimerFocus.wrappedValue && model.activeTimer?.status == .running
        if Self.opensFromWholeRow(for: dynamicTypeSize) {
            // Keep one Menu identity and row height across focused/unfocused
            // portrait states, sequencing opacity so the two labels never
            // ghost over each other mid-transition.
            taskMenu(label: ZStack {
                pickerBox(for: dynamicTypeSize)
                    .opacity(minimal ? 0 : 1)
                    .animation(sequentialOpacityAnimation(visible: !minimal), value: minimal)
                    .accessibilityHidden(minimal)
                Text(selectedTitle)
                    .font(.headline)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(PomodoroughTheme.panelInk)
                    .frame(maxWidth: .infinity, minHeight: layout == .landscape ? Self.minimumTouchTarget : 48)
                    .opacity(minimal ? 1 : 0)
                    .animation(sequentialOpacityAnimation(visible: minimal), value: minimal)
                    .accessibilityHidden(!minimal)
            })
        } else {
            pickerBody(for: dynamicTypeSize)
        }
    }

    private func sequentialOpacityAnimation(visible: Bool) -> Animation? {
        guard !reduceMotion else { return nil }
        return visible ? .easeOut(duration: 0.15).delay(0.08) : .easeIn(duration: 0.08)
    }

    @ViewBuilder
    func pickerBody(for dynamicTypeSize: DynamicTypeSize) -> some View {
        if Self.opensFromWholeRow(for: dynamicTypeSize) {
            // IOS27-05: the whole box is the menu's label, so a tap on the
            // caption or the padding opens it, not only the title line.
            taskMenu(label: pickerBox(for: dynamicTypeSize))
        } else {
            pickerBox(for: dynamicTypeSize)
        }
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
            .font(.caption.monospaced().bold())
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
