import SwiftUI

struct TimerMachineCard: View {
    let model: AppModel
    let layout: TimerLayout
    var usesCompactDial = false
    var minimumHeight: CGFloat? = nil
    /// Measured visible container size for the iOS portrait card, from the
    /// parent GeometryReader. Drives the compact portrait dial width bound
    /// proportionally so short screens stay compact without overflowing narrow
    /// (320pt) windows.
    var portraitContainerSize: CGSize? = nil
    /// Fixed content height for the iOS landscape card, measured by the
    /// parent from available geometry. GeometryReader dials need a bounded
    /// height; inside a vertical ScrollView they collapse to zero.
    var landscapeHeight: CGFloat? = nil
    /// Measured card width for the iOS phone landscape column, from the
    /// same parent geometry. The picker/controls column takes a share of
    /// measured width instead of a fixed width, so it scales across
    /// phone sizes without device-specific constants.
    var landscapeWidth: CGFloat? = nil
    var hinge = TimerHingeLayout(containerSize: .zero, divisions: [])
    /// True while the screen docks Start, Pause and Resume outside the
    /// scrolling portrait card (R54-AU05); the card then leaves them out.
    var docksPrimaryControl = false
    /// Plain value synchronized with portrait tab-bar hiding so the dial and
    /// task row transition on the exact same frame as the tab bar.
    var isPortraitFocused = false
    /// Optional tap action attached only to the non-interactive portrait dial
    /// so revealing hidden tabs never competes with buttons or menus (R56-AP08).
    var onDialTap: (() -> Void)? = nil
    /// Optional action to restore hidden phone-landscape chrome, placed below
    /// the timer buttons so it takes no vertical band above the card.
    var onShowTabs: (() -> Void)? = nil

    /// iOS stretch rule: landscape fills the parent-measured bounded height;
    /// portrait sizes to content inside the vertical ScrollView, where an
    /// unconstrained .infinity would claim the whole scroll extent.
    static func iOSCardMaxHeight(for layout: TimerLayout) -> CGFloat? {
        layout == .landscape ? .infinity : nil
    }

    /// Share of the macOS landscape card width reserved for the dial; the
    /// picker/controls column takes the remainder. Proportional so narrow
    /// windows shrink both instead of collapsing the dial to zero. An even
    /// split keeps the aside wide enough at the default window size for
    /// the task title and the Finish/Cancel pair to render untruncated.
    static let macDialWidthFraction: CGFloat = 0.5

    /// macOS landscape dial diameter from measured geometry: a proportion
    /// of the card width, capped by the card height so the dial never
    /// overflows vertically. No fixed-point deduction.
    static func macDialDiameter(for size: CGSize) -> CGFloat {
        guard size.width > 0, size.height > 0 else { return 0 }
        return max(0, min(size.width * macDialWidthFraction, size.height))
    }

    /// Share of the available portrait screen height reserved for the compact
    /// 1:1 dial on short screens (SE class, compact split-screen). Keeps the
    /// dial proportional to measured geometry while leaving vertical room for
    /// the task picker and controls.
    static let compactPortraitDialHeightFraction: CGFloat = 0.48

    /// Share of measured container height used by the compact landscape dial.
    static let compactDialHeightFraction: CGFloat = 0.375

    /// Width-to-height ratio capping the compact landscape dial on narrow
    /// containers and sizing it when no outer container height is supplied.
    static let compactDialAspectRatio: CGFloat = 2.25

    /// Compact portrait dial maximum width from measured screen geometry:
    /// bounded by a proportional share of available height and by the inner
    /// card width after screen margins and compact card padding, so 320pt
    /// narrow windows never overflow horizontally. Returns nil until measured.
    static func compactPortraitDialMaxWidth(for containerSize: CGSize) -> CGFloat? {
        guard containerSize.width > 0, containerSize.height > 0 else { return nil }
        let horizontalInsets = 2 * (TimerPortraitSpacing.screenMargin + TimerPortraitSpacing.compactControlInset)
        let innerWidth = max(0, containerSize.width - horizontalInsets)
        let heightBound = containerSize.height * compactPortraitDialHeightFraction
        return min(innerWidth, heightBound)
    }

    /// Compact landscape dial height from measured container geometry:
    /// proportional to height and capped by width / aspect ratio so compact
    /// macOS and split-screen windows never clip vertically or stretch tall.
    static func compactDialHeight(for size: CGSize) -> CGFloat {
        guard size.width > 0, size.height > 0 else { return 0 }
        return min(size.height * compactDialHeightFraction, size.width / compactDialAspectRatio)
    }

    var body: some View {
        TimerMachineCardContent(
            model: model,
            layout: layout,
            usesCompactDial: usesCompactDial,
            portraitContainerSize: portraitContainerSize,
            landscapeHeight: landscapeHeight,
            landscapeWidth: landscapeWidth,
            hinge: hinge,
            docksPrimaryControl: docksPrimaryControl,
            isPortraitFocused: isPortraitFocused,
            onDialTap: onDialTap,
            onShowTabs: onShowTabs
        )
        #if os(macOS)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        #else
        .frame(maxWidth: .infinity, minHeight: minimumHeight, maxHeight: Self.iOSCardMaxHeight(for: layout))
        #endif
        .foregroundStyle(PomodoroughTheme.panelInk)
        .background {
            DialSkyTransition(phase: model.activeTimer?.phase ?? model.selectedPhase) { sky in
                RoundedRectangle(cornerRadius: 24)
                    .fill(LinearGradient(
                        colors: [PomodoroughTheme.panel, PomodoroughTheme.panelEdge, PomodoroughTheme.panelEnd],
                        startPoint: .topLeading, endPoint: .bottomTrailing
                    ))
                    .shadow(color: sky.track.opacity(0.22), radius: 16, y: 7)
            }
        }
        .overlay {
            RoundedRectangle(cornerRadius: 24)
                .stroke(.white.opacity(0.18), lineWidth: 1)
        }
    }
}

private struct TimerMachineCardContent: View {
    let model: AppModel
    let layout: TimerLayout
    var usesCompactDial = false
    var portraitContainerSize: CGSize? = nil
    var landscapeHeight: CGFloat? = nil
    var landscapeWidth: CGFloat? = nil
    var hinge = TimerHingeLayout(containerSize: .zero, divisions: [])
    var docksPrimaryControl = false
    var isPortraitFocused = false
    var onDialTap: (() -> Void)? = nil
    var onShowTabs: (() -> Void)? = nil

    var body: some View {
        Group {
            #if os(macOS)
            TimerMachineMacOSCard(model: model, layout: layout, usesCompactDial: usesCompactDial)
            #else
            if layout == .landscape {
                TimerMachineIOSLandscapeCard(
                    model: model,
                    layout: layout,
                    usesCompactDial: usesCompactDial,
                    landscapeHeight: landscapeHeight,
                    landscapeWidth: landscapeWidth,
                    hinge: hinge,
                    onShowTabs: onShowTabs
                )
            } else {
                TimerMachineIOSPortraitCard(
                    model: model,
                    layout: layout,
                    usesCompactDial: usesCompactDial,
                    portraitContainerSize: portraitContainerSize,
                    hinge: hinge,
                    docksPrimaryControl: docksPrimaryControl,
                    isPortraitFocused: isPortraitFocused,
                    onDialTap: onDialTap
                )
            }
            #endif
        }
    }
}

private struct TimerMachineDialSection: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var departure: DialDeparture?
    @State private var dots = FocusDotProgress()

    private struct SkySource: Equatable {
        let phase: TimerPhase
        let timer: CanonicalTimer?
        let minutes: Int
        let completedToday: Int
    }

    let model: AppModel
    let layout: TimerLayout
    var usesCompactDial = false
    var compactHeight: CGFloat? = nil
    var onTap: (() -> Void)? = nil

    private var source: SkySource {
        let timer = model.activeTimer
        let phase = timer?.phase ?? model.selectedPhase
        return SkySource(
            phase: phase,
            timer: timer,
            minutes: timer.map(TimerDial.minutes) ?? model.durationMinutes(for: phase),
            completedToday: model.completedFocusCountToday
        )
    }

    var body: some View {
        let current = source
        VStack(spacing: 8) {
            DialSkyTransition(phase: current.phase) { frame in
                sizedDial.environment(\.dialSkyFrame, frame)
            }
            .environment(\.departingDial, departure)
            .environment(\.focusFireworkStart, reduceMotion ? nil : dots.startedAt)
            .onChange(of: current, initial: true, updateDial)
            .onChange(of: reduceMotion) { dots.startedAt = nil }
            .sensoryFeedback(.success, trigger: model.completionAlertTimerID) { _, id in id != nil }
            .task(id: dots.startedAt) {
                guard dots.startedAt != nil else { return }
                do { try await Task.sleep(for: .seconds(FocusFirework.duration)) }
                catch { return } // Replaced by a later award or the dial left the screen.
                dots.startedAt = nil
            }
            if let suggestion = BreakSuggestion.current(for: model.activeTimer) {
                BreakSuggestionText(suggestion: suggestion)
            }
        }
        .contentShape(.rect)
        .gesture(
            TapGesture().onEnded { onTap?() },
            isEnabled: onTap != nil
        )
    }

    @ViewBuilder
    private var sizedDial: some View {
        if usesCompactDial, let compactHeight {
            dialContent
                .frame(height: compactHeight)
        } else if usesCompactDial {
            dialContent
                .aspectRatio(TimerMachineCard.compactDialAspectRatio, contentMode: .fit)
        } else {
            dialContent
        }
    }

    private func updateDial(from old: SkySource, to new: SkySource) {
        if old.phase != new.phase {
            let progress = old.timer.flatMap { timer -> Double? in
                guard timer.plannedDuration > 0 else { return nil }
                return min(1, max(0, model.elapsedForDisplay(timer) / timer.plannedDuration))
            }
            departure = DialDeparture(minutes: old.minutes, progress: progress)
        }
        guard dots.completedToday != new.completedToday else { return }
        dots.update(
            completedToday: new.completedToday,
            departing: old.timer?.id != new.timer?.id ? old.timer : nil,
            history: model.history,
            reduceMotion: reduceMotion
        )
    }

    private var dialContent: some View {
        // Present the new count and its charge together while keeping one DialFace
        // identity across idle, running, and paused so sky transitions animate smoothly.
        let count = dots.completedToday ?? model.completedFocusCountToday
        return TimerDial(
            timer: model.activeTimer,
            model: model,
            layout: usesCompactDial ? .landscape : layout,
            completedFocusCount: count
        )
    }
}

private struct TimerMachineMacOSCard: View {
    let model: AppModel
    let layout: TimerLayout
    var usesCompactDial = false

    var body: some View {
        VStack(spacing: layout == .landscape ? 8 : 18) {
            if layout == .landscape {
                GeometryReader { geometry in
                    let diameter = TimerMachineCard.macDialDiameter(for: geometry.size)
                    let compactHeight = TimerMachineCard.compactDialHeight(for: geometry.size)
                    HStack(spacing: 28) {
                        TimerMachineDialSection(
                            model: model,
                            layout: .portrait,
                            usesCompactDial: usesCompactDial,
                            compactHeight: compactHeight
                        )
                        .frame(width: diameter)
                        TimerMachineMacOSAside(model: model, layout: layout)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                TimerMachineDialSection(model: model, layout: layout, usesCompactDial: usesCompactDial)
                TimerTaskPicker(model: model, layout: layout)
                TimerControls(model: model, layout: layout)
            }
        }
        .padding(24)
    }
}

/// Landscape aside beside the dial. The panel spans the card height so the
/// picker and controls read as one anchored unit instead of floating in the
/// empty right half at wide window sizes.
private struct TimerMachineMacOSAside: View {
    let model: AppModel
    let layout: TimerLayout

    var body: some View {
        VStack(spacing: 14) {
            TimerTaskPicker(model: model, layout: layout)
            TimerControls(model: model, layout: layout)
        }
        .padding(18)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(PomodoroughTheme.panelInset.opacity(0.42), in: .rect(cornerRadius: 18))
        .overlay {
            RoundedRectangle(cornerRadius: 18)
                .stroke(.white.opacity(0.14), lineWidth: 1)
        }
    }
}

private struct TimerMachineIOSLandscapeCard: View {
    let model: AppModel
    let layout: TimerLayout
    var usesCompactDial = false
    var landscapeHeight: CGFloat? = nil
    var landscapeWidth: CGFloat? = nil
    var hinge = TimerHingeLayout(containerSize: .zero, divisions: [])
    var onShowTabs: (() -> Void)? = nil
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    #endif

    #if os(iOS)
    private var stacksLandscape: Bool {
        TimerScreen.usesStackedLandscape(horizontal: horizontalSizeClass, vertical: verticalSizeClass)
    }
    #else
    private var stacksLandscape: Bool { false }
    #endif

    private var placesAside: Bool {
        TimerHingeLayout.shouldPlaceDialAsideControls(
            containerSize: hinge.containerSize,
            divisions: hinge.divisions
        )
    }

    private var compactDialHeight: CGFloat? {
        guard let landscapeHeight else { return nil }
        let width = landscapeWidth ?? landscapeHeight * TimerMachineCard.compactDialAspectRatio
        return TimerMachineCard.compactDialHeight(for: CGSize(width: width, height: landscapeHeight))
    }

    var body: some View {
        // Phone landscape: dial on the left, picker and controls stacked
        // in a side column on the right. Regular x regular stacks instead.
        // Book vertical fold places dial aside controls so the countdown
        // and Finish sit on opposite panels with the fold in the gap.
        if placesAside {
            bookAsideContent
        } else if stacksLandscape {
            VStack {
                TimerMachineDialSection(model: model, layout: .landscape)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                TimerTaskPicker(model: model, layout: layout)
                TimerControls(model: model, layout: layout, hinge: hinge)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding()
        } else {
            HStack(spacing: 14) {
                // Keep the measured control column free for the picker and touch targets.
                VStack {
                    TimerMachineDialSection(
                        model: model,
                        layout: .landscape,
                        usesCompactDial: usesCompactDial,
                        compactHeight: compactDialHeight
                    )
                    TimerRunningHint(model: model)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                TimerLandscapeControlColumn(
                    model: model,
                    layout: layout,
                    availableHeight: landscapeHeight,
                    hinge: hinge,
                    onShowTabs: onShowTabs
                )
                // Proportional share of the measured card width; nil falls
                // back to content sizing. Narrow landscape (SE/12 mini)
                // takes a larger share so the picker and controls never
                // squeeze into a fixed third, while the height-bound dial
                // keeps the remainder.
                .frame(width: landscapeWidth.flatMap(TimerScreen.landscapeColumnWidth))
            }
            .frame(height: landscapeHeight)
            .padding(TimerScreen.landscapeCardPadding)
        }
    }

    @ViewBuilder
    private var bookAsideContent: some View {
        #if os(iOS) && compiler(>=6.4)
        if #available(iOS 27.1, *) {
            // System split arrangement places the dial and the controls
            // in the regions the measured division defines, so neither
            // panel straddles the fold. Axes stay horizontal: this aside
            // only serves wide landscape cards.
            ArrangementView {
                TimerMachineDialSection(model: model, layout: .landscape)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } secondary: {
                // R52-U02 scroll recovery: the intrinsic multiline title
                // plus controls exceed the Book panel at XXXL, and a fixed
                // stack overlaps Start. The scroll sizes content to its
                // intrinsic height and scrolls only when needed.
                ScrollView {
                    VStack(spacing: TimerHingeLayout.bookAsideLandscapeSpacing) {
                        TimerTaskPicker(model: model, layout: layout)
                        TimerControls(model: model, layout: layout, hinge: hinge)
                    }
                    .frame(maxWidth: .infinity)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .arrangementViewStyle(.split.axes(.horizontal))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding()
        } else {
            fallbackAsideContent
        }
        #else
        fallbackAsideContent
        #endif
    }

    private var fallbackAsideContent: some View {
        HStack(spacing: 14) {
            TimerMachineDialSection(model: model, layout: .landscape)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            VStack(spacing: 12) {
                TimerTaskPicker(model: model, layout: layout)
                TimerControls(model: model, layout: layout, hinge: hinge)
            }
            .frame(maxWidth: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
    }
}

/// Control forms for a height-bound side column, roomiest first.
enum TimerControlColumnForm: Hashable, Sendable {
    /// Large rows; Finish and Cancel share a row only when both fit.
    case regular
    /// Compact rows; Finish and Cancel share a row only when both fit.
    case compact
    /// Compact rows; Finish and Cancel always share one row.
    case compactPairRow
    /// The compact pair-row column in a scroll view: nothing else fits.
    case scrolling

    /// Forms the column measures, in the order it tries them.
    static let measured: [Self] = [.regular, .compact, .compactPairRow]

    var usesCompactControls: Bool { self != .regular }

    var finishCancelArrangement: TimerControls.FinishCancelArrangement {
        switch self {
        case .regular, .compact: .fitted
        case .compactPairRow, .scrolling: .oneRow
        }
    }
}

/// R55-AU01: the phone-landscape column picks its form from the height it
/// gets, not from the size class. Large rows overflowed the card on the
/// smallest phones, so Finish and Cancel overlapped and the tab bar
/// covered them.
enum TimerControlColumnFit {
    /// Gap between the task picker and the controls in the column.
    static let pickerSpacing: CGFloat = 12

    /// First measured form whose picker, gap and controls fit the available
    /// height; `.scrolling` when none does. Unmeasured inputs keep
    /// `.regular`, the form the column had before it measured anything.
    ///
    /// Overflow below one point counts as a fit: the stack absorbs it in its
    /// spacing without overlap. The 16 Pro Max at XXXL overflows its 319 pt
    /// card by one 3x pixel and has always kept the large rows that way.
    static func form(
        availableHeight: CGFloat?,
        pickerHeight: CGFloat?,
        controlHeights: [TimerControlColumnForm: CGFloat]
    ) -> TimerControlColumnForm {
        guard let availableHeight, let pickerHeight else { return .regular }
        for form in TimerControlColumnForm.measured {
            guard let controlsHeight = controlHeights[form] else { return .regular }
            let neededHeight = pickerHeight + pickerSpacing + controlsHeight
            if neededHeight.rounded(.down) <= availableHeight { return form }
        }
        return .scrolling
    }
}

/// Phone-landscape side column: the task picker over the timer controls in
/// the roomiest form that fits the card height. Hidden probes measure the
/// picker and every form at the column width. They never depend on the
/// chosen form, so a switch cannot feed back into the decision.
private struct TimerLandscapeControlColumn: View {
    let model: AppModel
    let layout: TimerLayout
    let availableHeight: CGFloat?
    let hinge: TimerHingeLayout
    var onShowTabs: (() -> Void)? = nil
    @State private var pickerHeight: CGFloat?
    @State private var controlHeights: [TimerControlColumnForm: CGFloat] = [:]

    private var form: TimerControlColumnForm {
        TimerControlColumnFit.form(
            availableHeight: availableHeight,
            pickerHeight: pickerHeight,
            controlHeights: controlHeights
        )
    }

    var body: some View {
        Group {
            if form == .scrolling {
                ScrollView { column(form) }
            } else {
                column(form)
            }
        }
        .background(alignment: .top) { probes }
    }

    private func column(_ form: TimerControlColumnForm) -> some View {
        VStack(spacing: TimerControlColumnFit.pickerSpacing) {
            TimerTaskPicker(model: model, layout: layout, showsRunningHint: false)
            controls(form)
        }
    }

    private func controls(_ form: TimerControlColumnForm) -> some View {
        TimerControls(
            model: model,
            layout: layout,
            compact: form.usesCompactControls,
            group: .buttonsOnly,
            finishCancelArrangement: form.finishCancelArrangement,
            hinge: hinge,
            onShowTabs: onShowTabs
        )
    }

    private var probes: some View {
        ZStack(alignment: .top) {
            TimerTaskPicker(model: model, layout: layout, showsRunningHint: false)
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { pickerHeight = $0 }
            ForEach(TimerControlColumnForm.measured, id: \.self) { form in
                controls(form)
                    .fixedSize(horizontal: false, vertical: true)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { controlHeights[form] = $0 }
            }
        }
        .hidden()
        .accessibilityHidden(true)
    }
}

private struct TimerMachineIOSPortraitCard: View {
    let model: AppModel
    let layout: TimerLayout
    var usesCompactDial = false
    var portraitContainerSize: CGSize? = nil
    var hinge = TimerHingeLayout(containerSize: .zero, divisions: [])
    var docksPrimaryControl = false
    var isPortraitFocused = false
    var onDialTap: (() -> Void)? = nil
    @State private var asidePanelHeight: CGFloat = 0

    private var placesAside: Bool {
        TimerHingeLayout.shouldPlaceDialAsideControls(
            containerSize: hinge.containerSize,
            divisions: hinge.divisions
        )
    }

    private var compactDialMaxWidth: CGFloat? {
        guard usesCompactDial, let portraitContainerSize else { return nil }
        return TimerMachineCard.compactPortraitDialMaxWidth(for: portraitContainerSize)
    }

    var body: some View {
        if placesAside {
            bookAsideContent
        } else {
            VStack(spacing: 0) {
                TimerMachineDialSection(model: model, layout: layout, onTap: onDialTap)
                    .frame(maxWidth: compactDialMaxWidth)
                Spacer(minLength: usesCompactDial ? 8 : 14)
                VStack(spacing: usesCompactDial ? 8 : 14) {
                    TimerTaskPicker(model: model, layout: layout, isPortraitFocused: isPortraitFocused)
                    TimerControls(
                        model: model,
                        layout: layout,
                        compact: usesCompactDial,
                        group: docksPrimaryControl ? .secondaryOnly : .all,
                        hinge: hinge
                    )
                }
                .geometryGroup()
            }
            .padding(usesCompactDial ? TimerPortraitSpacing.compactControlInset : TimerPortraitSpacing.controlInset)
        }
    }

    @ViewBuilder
    private var bookAsideContent: some View {
        #if os(iOS) && compiler(>=6.4)
        if #available(iOS 27.1, *) {
            // System split uses measured usable panels so picker,
            // Start, and Skip stay outside active division + margins.
            // Order, labels, accessibility, behavior unchanged.
            ArrangementView {
                TimerMachineDialSection(model: model, layout: layout, onTap: onDialTap)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } secondary: {
                // R55-AU02: no nested scroll view. This card sits in the
                // Timer screen's vertical scroll view. A second vertical
                // scroll view here gave the panel no height of its own:
                // below a conflict banner, where no minimum applies, the
                // split collapsed to a few points and hid the picker and
                // Start. Elsewhere the inner scroll view clipped Cancel and
                // Finish at its edge with no sign that more lay below. The
                // panel keeps its ideal height instead, and the split grows
                // to it, so the Timer scroll view brings the picker and
                // every control into reach.
                VStack(spacing: TimerHingeLayout.bookAsidePortraitSpacing) {
                    TimerTaskPicker(model: model, layout: layout)
                    TimerControls(model: model, layout: layout, compact: usesCompactDial, hinge: hinge)
                }
                .frame(maxWidth: .infinity)
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self, of: \.size.height) { asidePanelHeight = $0 }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
            .arrangementViewStyle(.split.axes(.horizontal))
            .frame(maxWidth: .infinity, minHeight: asidePanelHeight, maxHeight: .infinity)
            .padding(16)
        } else {
            fallbackAsideContent
        }
        #else
        fallbackAsideContent
        #endif
    }

    private var fallbackAsideContent: some View {
        HStack(spacing: 14) {
            TimerMachineDialSection(model: model, layout: layout, onTap: onDialTap)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            VStack(spacing: 14) {
                TimerTaskPicker(model: model, layout: layout)
                TimerControls(model: model, layout: layout, compact: usesCompactDial, hinge: hinge)
            }
            .frame(maxWidth: .infinity)
        }
        .padding(16)
    }
}

#if DEBUG
#Preview {
    TimerMachineCard(model: AppModel.preview(.running), layout: .portrait)
        .padding()
        .background(TimerBackdrop())
}
#endif
