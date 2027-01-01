import SwiftUI

extension EnvironmentValues {
    @Entry var portraitTimerFocus: Binding<Bool> = .constant(false)
    @Entry var isPortraitTimerFocused = false
}

struct TimerControls: View {
    @Environment(\.portraitTimerFocus) private var portraitTimerFocus
    @Environment(\.backToItOffer) private var backToItOffer

    enum GlassControlID: Hashable {
        case primary
        case finish
        case stopSound
        case cancel
        case skip
        case switchTask
        case stopForNow
    }

    private struct SecondaryRowState: Equatable {
        let isTimerActive: Bool
        let hasActiveCompletionAlert: Bool
        let showsBackToIt: Bool
    }
    /// The controls one instance shows. The primary control is Start, Pause
    /// or Resume. While the screen docks the primary control (R54-AU05), the
    /// dock shows `primaryOnly` and the card shows `secondaryOnly`.
    enum ControlGroup: Sendable {
        case all
        /// Buttons plus optional show-tabs action for landscape control column.
        case buttonsOnly
        case primaryOnly
        case secondaryOnly
    }

    /// How Finish and Cancel share the rows under the primary control.
    enum FinishCancelArrangement: Sendable {
        /// One row while both labels fit at full size, else one row each.
        case fitted
        /// Always one row; the labels shrink within their existing scale
        /// floor. A height-bound column uses it when one row each does not
        /// fit (R55-AU01).
        case oneRow
    }

    let model: AppModel
    let layout: TimerLayout
    var compact = false
    var preferVerticalStack = false
    var group = ControlGroup.all
    var finishCancelArrangement = FinishCancelArrangement.fitted
    var hinge = TimerHingeLayout(containerSize: .zero, divisions: [])
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    #if os(macOS)
    @Environment(\.controlActiveState) private var controlActiveState
    #endif
    @Environment(\.scenePhase) private var scenePhase
    @Namespace private var glassNamespace

    var body: some View {
        let _ = scenePhase
        ZStack {
            if preferVerticalStack { oneWordTitleRuler }
            TimelineView(.animation(minimumInterval: 0.5, paused: !needsFlowZeroTick)) { _ in
                controlStack
            }
        }
    }

    /// Keeps a column beside the dial wide enough for every one-word title
    /// and its icon. It holds the titles of all timer states, so the dial
    /// keeps its size when the timer starts, pauses or stops.
    private var oneWordTitleRuler: some View {
        let titles = [
            String(localized: "Pause"), String(localized: "Resume"),
            String(localized: "Finish"), String(localized: "Cancel")
        ]
        return ZStack {
            ForEach(titles, id: \.self) { title in
                styledButton(
                    Button(action: {}) { Label(title, systemImage: "flag.fill").lineLimit(1) },
                    prominent: true, glass: usesGlass, glassID: .primary
                )
            }
        }
        .font(.headline)
        .fixedSize()
        .hidden()
        .accessibilityHidden(true)
    }

    private var controlStack: some View {
        VStack(spacing: 14) {
            if model.hasActiveFlowZeroAlert, group != .primaryOnly {
                flowZeroAlertBanner
            }
            if backToIt != nil, group != .primaryOnly {
                Text("Back to it?")
                    .font(.title3.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("back-to-it")
            }
            controls(glass: usesGlass)
        }
            .animation(reduceMotion ? nil : .spring(duration: 0.40, bounce: 0.0), value: secondaryRowState)
            .animateChange(of: model.selectedPhase)
    }

    private var needsFlowZeroTick: Bool {
        Self.needsFlowZeroTick(for: model.activeTimer, isFlowOvertime: isFlowOvertime)
    }

    static func needsFlowZeroTick(for timer: CanonicalTimer?, isFlowOvertime: Bool) -> Bool {
        guard let timer, timer.isOpenEnded, timer.status == .running else { return false }
        return !isFlowOvertime
    }

    static func accessibilityTitle(
        for glassID: GlassControlID,
        title: String,
        primaryTitle: String,
        isFlowOvertime: Bool,
        timerStatus: CanonicalTimer.Status?
    ) -> String {
        switch glassID {
        case .primary:
            return primaryTitle
        case .finish:
            if isFlowOvertime {
                return timerStatus == .running
                    ? String(localized: "Pause timer")
                    : String(localized: "Resume timer")
            }
            return String(localized: "Finish timer")
        case .cancel:
            return String(localized: "Cancel timer")
        default:
            return title
        }
    }

    private var flowZeroAlertBanner: some View {
        HStack {
            Text(FlowModePreference.softZeroAlertMessage)
                .font(.subheadline.weight(.medium))
            Spacer(minLength: 8)
            Button {
                model.dismissFlowZeroAlert()
            } label: {
                Image(systemName: "xmark")
                    .frame(minWidth: 44, minHeight: 44)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss")
        }
        .padding(.horizontal, 12)
        .background(.thinMaterial, in: .rect(cornerRadius: 12))
        .accessibilityIdentifier("flow-zero-alert")
    }

    private var isFlowOvertime: Bool {
        model.activeTimer.map(model.isInFlowOvertime) == true
    }

    private var usesGlass: Bool {
        if #available(iOS 26, macOS 26, *) { return true }
        return false
    }

    /// The finished break's question, while no timer runs.
    private var backToIt: BackToItOffer? {
        let set = TimerControlSet.resolve(offerPresent: backToItOffer != nil, isTimerActive: model.isTimerActive)
        return set == .backToIt ? backToItOffer : nil
    }

    private var primaryAccessibilityTitle: String {
        if backToIt != nil {
            return BackToItOffer.continueTitle(task: BackToItOffer.selectedTaskTitle(in: model))
        }
        if isFlowOvertime { return String(localized: "Finish") }
        if model.canonicalTimer?.status == .running { return String(localized: "Pause") }
        if model.canonicalTimer?.status == .paused { return String(localized: "Resume") }
        return String(localized: "Start \(model.selectedPhase.title.lowercased())")
    }

    /// One button row where it fits (mac, iPad, regular-width phones);
    /// compact phones always stack the primary control full-width on its own
    /// first row across idle and active states so toggling never tears down
    /// the primary button's structural container or squeezes Finish/Cancel.
    private var singleRow: Bool {
        if preferVerticalStack { return false }
#if os(macOS)
        return true
#else
        return Self.shouldUseSingleRow(
            horizontal: horizontalSizeClass,
            vertical: verticalSizeClass,
            hinge: hinge
        )
#endif
    }

    /// Size-class gate for the single-row control layout. Regular width
    /// attempts one row (ViewThatFits still falls back to stacked rows
    /// when large text overflows); compact width stacks because split-view,
    /// half-folded Duo, and portrait phones lack the horizontal room. A
    /// hinge spanning the control row forces stacked rows so buttons never
    /// straddle the gap on unfolded Duo; unfolded Duo without a spanning
    /// hinge keeps the single row. Vertical compact (landscape phones)
    /// keeps the single row to save scarce vertical space.
    static func shouldUseSingleRow(
        horizontal: UserInterfaceSizeClass?,
        vertical: UserInterfaceSizeClass?,
        spansHinge: Bool = false
    ) -> Bool {
        guard !spansHinge else { return false }
        guard horizontal == .regular else { return false }
        switch vertical {
        case .regular, .compact:
            return true
        case nil:
            return true
        @unknown default:
            return true
        }
    }

    /// Production single-row gate from measured division regions.
    /// Book vertical divisions force stacked rows so Finish never
    /// straddles the fold; flat keeps the size-class decision.
    static func shouldUseSingleRow(
        horizontal: UserInterfaceSizeClass?,
        vertical: UserInterfaceSizeClass?,
        hinge: TimerHingeLayout
    ) -> Bool {
        TimerHingeLayout.shouldUseSingleRow(
            horizontal: horizontal,
            vertical: vertical,
            containerSize: hinge.containerSize,
            divisions: hinge.divisions
        )
    }

    @ViewBuilder
    private func controls(glass: Bool) -> some View {
        switch group {
        case .all, .buttonsOnly:
            allControls(glass: glass)
        case .primaryOnly:
            primaryButton(glass: glass)
        case .secondaryOnly:
            VStack(spacing: 14) {
                secondaryStackedButtons(glass: glass)
            }
        }
    }

    @ViewBuilder
    private func allControls(glass: Bool) -> some View {
        if singleRow {
            // One row when the buttons fit side by side, stacked rows
            // when they don't (large text, narrow multitasking width).
            // The macOS aside column can be too narrow even for the
            // Finish/Cancel pair, so it falls through to one button per
            // row instead of truncating the labels to "Fi…" and "C…".
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 14) {
                    primaryButton(glass: glass)
                    secondaryInlineButtons(glass: glass)
                }
                VStack(spacing: 14) {
                    primaryButton(glass: glass)
                    secondaryStackedButtons(glass: glass)
                }
                #if os(macOS)
                VStack(spacing: 14) {
                    primaryButton(glass: glass)
                    secondaryStackedButtons(glass: glass, pairInline: false)
                }
                #endif
            }
        } else {
            VStack(spacing: 14) {
                primaryButton(glass: glass)
                secondaryStackedButtons(glass: glass)
            }
            .geometryGroup()
        }
    }

    @ViewBuilder
    private func finishCancelButtons(glass: Bool) -> some View {
        if isFlowOvertime {
            let isRunning = model.canonicalTimer?.status == .running
            controlButton(
                isRunning ? String(localized: "Pause") : String(localized: "Resume"),
                symbol: isRunning ? "pause.fill" : "play.fill",
                glassID: .finish,
                prominent: false,
                glass: glass
            ) {
                withAnimation(reduceMotion ? nil : .spring(duration: 0.40, bounce: 0.0)) {
                    if isRunning {
                        if model.pause() { portraitTimerFocus.wrappedValue = false }
                    } else if model.resume() {
                        portraitTimerFocus.wrappedValue = true
                    }
                }
            }
        } else {
            controlButton(String(localized: "Finish"), symbol: "flag.fill", glassID: .finish, prominent: false, glass: glass) {
                withAnimation(reduceMotion ? nil : .spring(duration: 0.40, bounce: 0.0)) {
                    if model.finish() { portraitTimerFocus.wrappedValue = false }
                }
            }
        }
        controlButton(String(localized: "Cancel"), symbol: "xmark", glassID: .cancel, prominent: false, glass: glass) {
            withAnimation(reduceMotion ? nil : .spring(duration: 0.40, bounce: 0.0)) {
                model.cancel()
                if model.activeTimer?.status != .running { portraitTimerFocus.wrappedValue = false }
            }
        }
    }

    @ViewBuilder
    private func secondaryInlineButtons(glass: Bool) -> some View {
        secondaryContainer {
            HStack(spacing: 14) {
                if let backToIt {
                    backToItChoices(backToIt, glass: glass)
                    if model.hasActiveCompletionAlert {
                        controlButton(stopSoundTitle, symbol: "speaker.slash", glassID: .stopSound, prominent: false, glass: glass, action: model.stopSound)
                    }
                } else if model.isTimerActive {
                    finishCancelButtons(glass: glass)
                    if model.hasActiveCompletionAlert {
                        controlButton(stopSoundTitle, symbol: "speaker.slash", glassID: .stopSound, prominent: false, glass: glass, action: model.stopSound)
                    }
                } else if model.hasActiveCompletionAlert {
                    controlButton(stopSoundTitle, symbol: "speaker.slash", glassID: .stopSound, prominent: false, glass: glass, action: model.stopSound)
                } else {
                    controlButton(skipTitle, symbol: "forward.fill", glassID: .skip, prominent: false, glass: glass) {
                        model.skipSelectedPhase()
                    }
                }
            }
        }
    }

    /// Finish and Cancel share a row only while both labels fit on one
    /// line. At the largest text sizes a phone row split them into
    /// hyphenated "Fin-ish" and "Can-cel" buttons of different heights
    /// (IOS27-15), so each then takes its own full-width row.
    @ViewBuilder
    private func finishCancelPair(glass: Bool) -> some View {
        if finishCancelArrangement == .oneRow {
            HStack(spacing: 14) {
                finishCancelButtons(glass: glass)
            }
        } else {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 14) {
                    finishCancelButtons(glass: glass)
                }
                VStack(spacing: 14) {
                    finishCancelButtons(glass: glass)
                }
            }
        }
    }

    /// Second row(s) under the primary control. `pairInline` keeps
    /// Finish/Cancel side by side where both labels fit; false gives each
    /// its own row for columns too narrow to show both labels.
    private func secondaryContainer<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        Group {
            if #available(iOS 26, macOS 26, *) {
                GlassEffectContainer(spacing: 14) { content() }
            } else {
                content()
            }
        }
    }

    @ViewBuilder
    private func secondaryStackedButtons(glass: Bool, pairInline: Bool = true) -> some View {
        secondaryContainer {
            VStack(spacing: 14) {
                if let backToIt {
                    backToItChoicePair(backToIt, glass: glass)
                } else if model.isTimerActive, pairInline {
                    finishCancelPair(glass: glass)
                } else if model.isTimerActive {
                    finishCancelButtons(glass: glass)
                }
                if backToIt != nil {
                    if model.hasActiveCompletionAlert {
                        controlButton(stopSoundTitle, symbol: "speaker.slash", glassID: .stopSound, prominent: false, glass: glass, action: model.stopSound)
                    }
                } else if model.isTimerActive {
                    if model.hasActiveCompletionAlert {
                        controlButton(stopSoundTitle, symbol: "speaker.slash", glassID: .stopSound, prominent: false, glass: glass, action: model.stopSound)
                    }
                } else if model.hasActiveCompletionAlert {
                    controlButton(stopSoundTitle, symbol: "speaker.slash", glassID: .stopSound, prominent: false, glass: glass, action: model.stopSound)
                } else {
                    // Idle second row: keeps the button block two lines tall
                    // in every state so the card never jumps, and offers a
                    // way past the selected phase without starting it.
                    // Finished timers land here too: the next Start replaces
                    // them, so no Dismiss control is needed.
                    controlButton(skipTitle, symbol: "forward.fill", glassID: .skip, prominent: false, glass: glass) {
                        model.skipSelectedPhase()
                    }
                }
            }
        }
    }

    /// Switch task and Stop for now sit where Finish and Cancel do.
    @ViewBuilder
    private func backToItChoices(_ offer: BackToItOffer, glass: Bool) -> some View {
        controlButton(String(localized: "Switch task"), symbol: "list.bullet", glassID: .switchTask, prominent: false, glass: glass, action: offer.chooseTask)
            .disabled(model.isWorkspaceMutationBlocked)
        controlButton(String(localized: "Stop for now"), symbol: "moon.zzz", glassID: .stopForNow, prominent: false, glass: glass, action: offer.dismiss)
    }

    private func backToItChoicePair(_ offer: BackToItOffer, glass: Bool) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 14) { backToItChoices(offer, glass: glass) }
            VStack(spacing: 14) { backToItChoices(offer, glass: glass) }
        }
    }

    private var skipTitle: String {
        String(localized: "Skip to \(model.skipDestination.title)")
    }

    private var stopSoundTitle: String {
        TimerAlarmScheduler.stopSoundTitle
    }


    /// At accessibility sizes the icon is dropped and the title may take
    /// two lines: icon + headline text no longer fits side by side, and a
    /// clipped "…" label (Finish/Cancel) is worse than a taller button.
    @ViewBuilder
    private func controlLabel(title: String, symbol: String) -> some View {
        // Hidden from accessibility: the button carries the label. The
        // iOS 26 glass style otherwise exposes this inner text as a
        // second small element under the same title.
        let label: some View = Group {
            if dynamicTypeSize.isAccessibilitySize {
                wrappedTitle(title)
            } else if preferVerticalStack {
                // Long titles such as "Skip to Short break" do not fit on one
                // line beside the dial of an iPad.
                ViewThatFits(in: .horizontal) {
                    Label(title, systemImage: symbol).lineLimit(1)
                    wrappedTitle(title)
                }
            } else {
                Label(title, systemImage: symbol)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .allowsTightening(true)
            }
        }
        label
            .contentTransition(.identity)
            .transaction { $0.animation = nil }
            .accessibilityHidden(true)
    }

    private func wrappedTitle(_ title: String) -> some View {
        Text(title)
            .lineLimit(2)
            .multilineTextAlignment(.center)
            .minimumScaleFactor(0.5)
    }

    private var primarySymbol: String {
        if isFlowOvertime { return "flag.fill" }
        return model.canonicalTimer?.status == .running ? "pause.fill" : "play.fill"
    }

    private func performPrimaryAction() {
        withAnimation(reduceMotion ? nil : .spring(duration: 0.40, bounce: 0.0)) {
            if let backToIt {
                backToIt.accept(task: model.selectedTaskID, model: model)
                if model.isTimerActive { portraitTimerFocus.wrappedValue = true }
            } else if isFlowOvertime {
                if model.finish() { portraitTimerFocus.wrappedValue = false }
            } else if model.canonicalTimer?.status == .running {
                if model.pause() { portraitTimerFocus.wrappedValue = false }
            } else if model.canonicalTimer?.status == .paused {
                if model.resume() { portraitTimerFocus.wrappedValue = true }
            } else {
                if model.start() { portraitTimerFocus.wrappedValue = true }
            }
        }
    }

    /// Single structural button identity across Start, Pause, and Resume so
    /// toggling timer state updates the label in place instead of tearing down
    /// and re-materializing the glass control mid-layout.
    private func primaryButton(glass: Bool) -> some View {
        controlButton(
            primaryAccessibilityTitle,
            symbol: primarySymbol,
            glassID: .primary,
            prominent: true,
            glass: glass,
            action: performPrimaryAction
        )
    }

    private var secondaryRowState: SecondaryRowState {
        SecondaryRowState(
            isTimerActive: model.isTimerActive,
            hasActiveCompletionAlert: model.hasActiveCompletionAlert,
            showsBackToIt: backToIt != nil
        )
    }
    private func controlButton(
        _ title: String,
        symbol: String,
        glassID: GlassControlID,
        prominent: Bool,
        glass: Bool,
        action: @escaping () -> Void
    ) -> some View {
        let button = Button(action: action) {
            controlLabel(title: title, symbol: symbol)
                // AP117: this inner floor is what the glass style sizes from
                // (.regular padding contributes ~14pt: 28 + 14 measured 42 on
                // SE2, below the 44pt floor), so compact carries 32 to land
                // ~46 with raster margin. The post-style floor below still
                // guards the fallback path and the reported control frame.
                .frame(maxWidth: .infinity, minHeight: compact ? 32 : 44)
        }
            .font(.headline)
        let accessibilityTitle = Self.accessibilityTitle(
            for: glassID,
            title: title,
            primaryTitle: primaryAccessibilityTitle,
            isFlowOvertime: isFlowOvertime,
            timerStatus: model.canonicalTimer?.status
        )
        return sizedButton(
            styledButton(button, prominent: prominent, glass: glass, glassID: glassID),
            accessibilityTitle: accessibilityTitle
        )
    }

    #if os(macOS)
    static func usesInactiveStyle(for state: ControlActiveState) -> Bool {
        state == .inactive
    }
    #endif

    @ViewBuilder
    private func styledButton<Content: View>(
        _ button: Content,
        prominent: Bool,
        glass: Bool,
        glassID: GlassControlID
    ) -> some View {
#if os(macOS)
        if prominent {
            button
                .buttonStyle(MacOSPrimaryActionButtonStyle())
                .controlSize(compact ? .regular : .large)
        } else {
            styledSecondaryButton(button, glass: glass, glassID: glassID)
        }
#else
        if #available(iOS 26, *), glass {
            if prominent {
                // Keep the prominent button out of GlassEffectContainer's
                // matched-geometry pool: it stays mounted across every state
                // and otherwise lags behind Finish/Cancel during vertical slides.
                button
                    .buttonStyle(.glassProminent)
                    .tint(PrimaryActionStyle.fill)
                    .foregroundStyle(prominentText)
                    .controlSize(compact ? .regular : .large)
            } else {
                styledSecondaryButton(button, glass: glass, glassID: glassID)
            }
        } else if prominent {
            button
                .buttonStyle(.borderedProminent)
                .tint(PrimaryActionStyle.fill)
                .foregroundStyle(prominentText)
                .controlSize(compact ? .regular : .large)
        } else {
            styledSecondaryButton(button, glass: false, glassID: glassID)
        }
#endif
    }

    @ViewBuilder
    private func styledSecondaryButton<Content: View>(
        _ button: Content,
        glass: Bool,
        glassID: GlassControlID
    ) -> some View {
        #if os(macOS)
        if Self.usesInactiveStyle(for: controlActiveState) {
            button.buttonStyle(MacOSInactiveSecondaryButtonStyle(labelColor: secondaryFallbackText))
        } else {
            activeSecondaryButton(button, glass: glass, glassID: glassID)
        }
        #else
        activeSecondaryButton(button, glass: glass, glassID: glassID)
        #endif
    }

    @ViewBuilder
    private func activeSecondaryButton<Content: View>(
        _ button: Content,
        glass: Bool,
        glassID: GlassControlID
    ) -> some View {
        if #available(iOS 26, macOS 26, *), glass {
            let morphID = Self.morphID(for: glassID)
            button
                .buttonStyle(.glass)
                .tint(PomodoroughTheme.porcelain.opacity(0.16))
                .foregroundStyle(glassSecondaryText)
                .controlSize(compact ? .regular : .large)
                .glassEffectID(morphID, in: glassNamespace)
                .glassEffectTransition(reduceMotion ? .identity : .matchedGeometry)
        } else {
            button
                .buttonStyle(.borderedProminent)
                .tint(PomodoroughTheme.sky)
                .foregroundStyle(secondaryFallbackText)
                .controlSize(compact ? .regular : .large)
        }
    }

    /// Skip and the Back to it? choices morph from the Finish and Cancel slots.
    private static func morphID(for glassID: GlassControlID) -> GlassControlID {
        switch glassID {
        case .skip, .switchTask: .finish
        case .stopForNow: .cancel
        default: glassID
        }
    }

    /// Fallback secondary label from the actual sky fill (R48-AP08):
    /// black in both appearances. White on sky is 1.23:1 in dark mode.
    private var secondaryFallbackText: Color {
        let label = PomodoroughTheme.secondaryFallbackLabelSRGB(for: appearance)
        return Color(red: label.red, green: label.green, blue: label.blue)
    }

    /// Glass secondary label from the actual composite fill per
    /// appearance: white in dark, black in light.
    private var glassSecondaryText: Color {
        let label = PomodoroughTheme.glassSecondaryLabelSRGB(for: appearance)
        return Color(red: label.red, green: label.green, blue: label.blue)
    }

    private var appearance: PomodoroughTheme.Appearance {
        colorScheme == .dark ? .dark : .light
    }

    /// Primary label (DESIGN.md §3): platformDeep on ticket in both
    /// appearances; the pair is pinned at WCAG AA by PrimaryActionStyleTests.
    private var prominentText: Color { PrimaryActionStyle.label }

    /// Floor after the style: the iOS 26 glass style imposes its own
    /// content sizing on the label it exposes, so the inner floor above is
    /// what survives the morph on glass; this outer floor keeps the
    /// fallback control and every reported frame at the 44pt touch target.
    private var rowMinHeight: CGFloat {
        compact ? 44 : layout == .landscape ? 54 : 58
    }

    private func sizedButton<Styled: View>(_ styled: Styled, accessibilityTitle: String) -> some View {
        styled
            .frame(maxWidth: .infinity, minHeight: rowMinHeight)
            .buttonBorderShape(.capsule)
            // Combine so the glass style's inner label is not exposed as
            // a second small element under the same title.
            .accessibilityElement(children: .combine)
            .accessibilityLabel(accessibilityTitle)
    }
}

#if os(macOS)
/// macOS 26 glass and bordered styles dim both the capsule tint and the label
/// ink when the window loses focus. This keeps Finish and Cancel readable. The
/// fill belongs to the style's label, so the whole drawn capsule takes clicks.
struct MacOSInactiveSecondaryButtonStyle: ButtonStyle {
    let labelColor: Color
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(.horizontal)
            .foregroundStyle(labelColor)
            .background(PomodoroughTheme.sky, in: .capsule)
            .contentShape(.capsule)
            .opacity(isEnabled ? (configuration.isPressed ? 0.85 : 1) : 0.55)
    }
}
#endif

#if DEBUG
#Preview {
    TimerControls(model: AppModel.preview(.running), layout: .portrait)
        .padding()
        .foregroundStyle(PomodoroughTheme.porcelain)
        .background(PomodoroughTheme.platform)
}
#endif
