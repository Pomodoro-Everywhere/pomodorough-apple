import SwiftUI

struct TimerScreen: View {
    @Environment(\.portraitTimerFocus) private var focusedTimer
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    #endif
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @State private var syncStatusBottom: CGFloat = 0
    /// Measured height of the docked primary control; zero until measured.
    @State private var primaryControlDockHeight: CGFloat = 0
    /// Measured height of the sync conflict banner; zero until measured.
    @State private var conflictBannerHeight: CGFloat = 0
    @State private var portraitTabs = PortraitTimerTabsState()
    @State private var portraitTabsEligible = false

    @Bindable var model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Regular x regular (iPad full-screen, unfolded Duo) stacks the
    /// landscape card; compact width (phones, split-view, half-folded Duo)
    /// or compact height (landscape phones) uses the measured side-column
    /// card with scroll recovery.
    static func usesStackedLandscape(
        horizontal: UserInterfaceSizeClass?,
        vertical: UserInterfaceSizeClass?
    ) -> Bool {
        horizontal == .regular && vertical == .regular
    }

    /// Width below which the side column takes a larger share: a fixed
    /// third of SE/12-mini landscape (~667-740pt) squeezes the picker
    /// and controls, so narrow cards give the column 42% and the dial
    /// keeps the rest.
    static let narrowLandscapeWidth: CGFloat = 700
    static let narrowColumnFraction: CGFloat = 0.42

    /// Vertical padding of the phone-landscape scroll content and of the
    /// card around its dial row. Named so the card height below leaves out
    /// the same insets the views draw.
    static let landscapeScrollPadding: CGFloat = 12
    static let landscapeCardPadding: CGFloat = 14

    /// Bounded phone-landscape card height from available geometry.
    /// GeometryReader dials need a bounded height; inside the vertical
    /// ScrollView they collapse to zero without it. Leaves out the scroll
    /// and card vertical paddings so the card fills the visible area without
    /// extending past the window or under a shown tab bar (R55-AU01).
    static func landscapeCardHeight(for size: CGSize) -> CGFloat {
        max(0, size.height - 2 * (landscapeScrollPadding + landscapeCardPadding))
    }

    /// Available width for phone landscape once the trailing safe area is
    /// reclaimed, keeping the leading inset clear of the Dynamic Island / notch.
    static func landscapeContentWidth(for size: CGSize, safeAreaInsets: EdgeInsets) -> CGFloat {
        size.width + safeAreaInsets.trailing
    }

    /// Proportional side-column share of the measured card width. Nil
    /// falls back to content sizing so the height-bound dial keeps the
    /// remainder on every phone size with no device constants.
    static func landscapeColumnWidth(for totalWidth: CGFloat) -> CGFloat? {
        guard totalWidth > 0 else { return nil }
        return totalWidth < narrowLandscapeWidth
            ? totalWidth * narrowColumnFraction
            : totalWidth / 3
    }

    /// Size that decides portrait versus landscape. The phone landscape
    /// card hides the navigation and tab bars. Bars live in the safe area,
    /// so hiding them grows the content height. A decision made from the
    /// content height then flips back to portrait, which shows the bars
    /// again, without end, in any container whose width falls between the
    /// two heights (IOS18-01: iOS 18 animates a newly selected tab's stale
    /// frame through such sizes after a rotation). The container with its
    /// safe area added back does not move with bar visibility. Regular x
    /// regular never hides chrome and keeps the content size.
    static func layoutDecisionSize(
        contentSize: CGSize,
        safeAreaInsets: EdgeInsets,
        horizontal: UserInterfaceSizeClass?,
        vertical: UserInterfaceSizeClass?
    ) -> CGSize {
        if usesStackedLandscape(horizontal: horizontal, vertical: vertical) { return contentSize }
        return CGSize(
            width: contentSize.width + safeAreaInsets.leading + safeAreaInsets.trailing,
            height: contentSize.height + safeAreaInsets.top + safeAreaInsets.bottom
        )
    }

    private func layoutDecisionSize(in geometry: GeometryProxy) -> CGSize {
        #if os(iOS)
        Self.layoutDecisionSize(
            contentSize: geometry.size,
            safeAreaInsets: geometry.safeAreaInsets,
            horizontal: horizontalSizeClass,
            vertical: verticalSizeClass
        )
        #else
        geometry.size
        #endif
    }

    var body: some View {
        GeometryReader { geometry in
            let layout = TimerLayout(
                size: layoutDecisionSize(in: geometry),
                usesAccessibleLayout: dynamicTypeSize.isAccessibilitySize
            )
            let hinge = TimerHingeLayout.measured(in: geometry)
            timerStack(layout: layout, hinge: hinge, geometry: geometry)
                .animation(reduceMotion ? nil : .default, value: layout)
                .animateChange(of: model.conflictMessage)
            #if DEBUG && os(iOS)
                .overlay(alignment: .topLeading) {
                    layoutTestProbe(size: geometry.size)
                    hingeTestProbe(hinge, origin: geometry.frame(in: .global).origin)
                }
            #endif
        }
        .background {
            DialSkyTransition(phase: model.activeTimer?.phase ?? model.selectedPhase) { sky in
                TimerBackdrop(sky: sky)
            }
        }
        .navigationTitle("Timer")
        .inlineNavigationTitleIfSupported()
        .refreshable { await model.refreshForPull() }
        .primaryRouteAccountToolbar(model: model)
        .environment(\.primaryRouteShowTabsAction, portraitShowTabsAction)
        .onChange(of: model.activeTimer?.status) {
            if model.activeTimer?.status != .running { focusedTimer.wrappedValue = false }
        }
        .onDisappear { focusedTimer.wrappedValue = false }
        .onPreferenceChange(SyncToolbarBottomPreferenceKey.self) { syncStatusBottom = $0 }
    }

    @ViewBuilder
    private func timerStack(layout: TimerLayout, hinge: TimerHingeLayout, geometry: GeometryProxy) -> some View {
        ZStack {
#if os(macOS)
            TimerScreenMacOSContent(model: model, layout: layout)
                .contentShape(.rect)
                .gesture(
                    TapGesture().onEnded { focusedTimer.wrappedValue = false },
                    isEnabled: focusedTimer.wrappedValue
                )
#else
            if layout == .landscape {
#if os(iOS)
                Group {
                    if Self.usesStackedLandscape(horizontal: horizontalSizeClass, vertical: verticalSizeClass),
                       hinge.divisions.isEmpty {
                        HStack(spacing: 0) {
                            ScrollView { TimerScreenIPadLandscapeContent(model: model, layout: .portrait) }
                                .frame(maxWidth: .infinity)
                            Divider()
                            TasksScreen(model: model, embedded: true)
                                .frame(maxWidth: .infinity)
                        }
                        .timerChromeHidden(false)
                    } else if Self.usesStackedLandscape(horizontal: horizontalSizeClass, vertical: verticalSizeClass) {
                        TimerScreenIPadLandscapeContent(model: model, hinge: hinge)
                    } else {
                        TimerScreenIOSLandscapeContent(
                            model: model,
                            layout: layout,
                            landscapeHeight: Self.landscapeCardHeight(for: geometry.size),
                            landscapeWidth: Self.landscapeContentWidth(
                                for: geometry.size,
                                safeAreaInsets: geometry.safeAreaInsets
                            ),
                            trailingSafeArea: geometry.safeAreaInsets.trailing,
                            hinge: hinge
                        )
                    }
                }
                .environment(\.portraitTimerFocus, .constant(false))
                .onAppear { focusedTimer.wrappedValue = false }
#endif
            } else {
                portraitScroll(hinge: hinge, geometry: geometry)
            }
#endif
        }
    }

    private var isTimerRunning: Bool {
        model.activeTimer?.status == .running
    }

    private var portraitShowTabsAction: PrimaryRouteShowTabsAction? {
        #if os(iOS)
        guard portraitTabs.isTabBarHidden(running: isTimerRunning, eligible: portraitTabsEligible) else {
            return nil
        }
        return PrimaryRouteShowTabsAction { portraitTabs.revealTabs() }
        #else
        nil
        #endif
    }

    #if !os(macOS)
    /// Portrait card in its scroll view. While the primary control is
    /// docked (R54-AU05) it sits in a safe-area inset, so the card scrolls
    /// beside it. A bottom dock also lowers the height the card must fill.
    /// VoiceOver reads the docked control before the card, in the same
    /// order as the card reads it when undocked: primary control first.
    private func portraitScroll(hinge: TimerHingeLayout, geometry: GeometryProxy) -> some View {
        let topGap = Self.portraitTopGap(syncStatusBottom: syncStatusBottom, globalMinY: geometry.frame(in: .global).minY)
        let dock = portraitDockPlacement(hinge: hinge, geometry: geometry, topGap: topGap)
        let eligible = isPortraitTabsEligible(for: geometry.size)
        let tabsHidden = portraitTabs.isTabBarHidden(running: isTimerRunning, eligible: eligible)
        return ScrollView {
            portraitContent(
                compactDial: usesCompactDial(for: geometry.size),
                containerSize: CGSize(
                    width: geometry.size.width,
                    height: geometry.size.height - (dock == .bottom ? primaryControlDockHeight : 0)
                ),
                topGap: topGap,
                hinge: hinge,
                docksPrimaryControl: dock != nil,
                onDialTap: tabsHidden ? { portraitTabs.revealTabs() } : nil
            )
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if dock == .bottom {
                TimerPrimaryControlDock(model: model, placement: .bottom)
                    .onGeometryChange(for: CGFloat.self, of: \.size.height) { primaryControlDockHeight = $0 }
                    .accessibilitySortPriority(1)
            }
        }
        .safeAreaInset(edge: .trailing, spacing: 0) {
            if dock == .trailing {
                TimerPrimaryControlDock(model: model, placement: .trailing)
                    .frame(width: geometry.size.width * TimerPrimaryControlDock.trailingWidthShare)
                    .accessibilitySortPriority(1)
            }
        }
        // One container, so the dock's sort priority orders it against the card.
        .accessibilityElement(children: .contain)
        .modifier(PortraitTimerTabs(
            focused: focusedTimer,
            running: isTimerRunning,
            eligible: eligible,
            state: $portraitTabs,
            currentEligible: $portraitTabsEligible
        ))
    }

    private func portraitDockPlacement(
        hinge: TimerHingeLayout,
        geometry: GeometryProxy,
        topGap: CGFloat
    ) -> TimerPrimaryControlDock.Placement? {
        TimerPrimaryControlDock.placement(
            TimerPrimaryControlDock.placement(
                usesAccessibleLayout: dynamicTypeSize.isAccessibilitySize,
                hinge: hinge,
                isVerticallyCompact: verticalSizeClass == .compact
            ),
            clearingBannerOfHeight: model.conflictMessage == nil ? nil : conflictBannerHeight,
            dockHeight: primaryControlDockHeight,
            visibleHeight: geometry.size.height,
            topGap: topGap
        )
    }

    private func isPortraitTabsEligible(for size: CGSize) -> Bool {
        PortraitTimerTabsState.isEligible(
            horizontal: horizontalSizeClass,
            vertical: verticalSizeClass,
            usesCompactDial: usesCompactDial(for: size),
            voiceOverEnabled: voiceOver,
            usesAccessibleType: dynamicTypeSize.isAccessibilitySize,
            hasSyncAlert: model.conflictMessage != nil || model.isHistoryResolutionBlocking
        )
    }
    #endif

    #if DEBUG && os(iOS)
    // XCTest cannot read the app's SwiftUI size classes. Report raw inputs,
    // never chrome visibility, so eligibility cannot mask a chrome regression.
    @ViewBuilder
    private func layoutTestProbe(size: CGSize) -> some View {
        if ProcessInfo.processInfo.environment["POMODOROUGH_UI_TEST_LAYOUT"] == "1" {
            Text(verbatim: "AP01")
                .font(.caption2)
                .accessibilityIdentifier("AP01-layout")
                .accessibilityValue(Text(verbatim: [
                    String(Double(size.width)), String(Double(size.height)),
                    sizeClassName(horizontalSizeClass), sizeClassName(verticalSizeClass),
                    String(dynamicTypeSize.isAccessibilitySize)
                ].joined(separator: "|")))
                .allowsHitTesting(false)
        }
    }

    private func sizeClassName(_ sizeClass: UserInterfaceSizeClass?) -> String {
        switch sizeClass {
        case .compact: "compact"
        case .regular: "regular"
        case nil: "unspecified"
        @unknown default: "unknown"
        }
    }

    @ViewBuilder
    private func hingeTestProbe(_ hinge: TimerHingeLayout, origin: CGPoint) -> some View {
        if ProcessInfo.processInfo.environment["POMODOROUGH_UI_TEST_HINGE"] == "1" {
            Text(verbatim: "AP07")
                .font(.caption2)
                .accessibilityIdentifier("AP07-divisions")
                .accessibilityValue(Text(verbatim: hinge.divisions.map {
                    let frame = $0.offsetBy(dx: origin.x, dy: origin.y)
                    return [frame.minX, frame.minY, frame.width, frame.height]
                        .map { String(Double($0)) }.joined(separator: ",")
                }.joined(separator: "|")))
                .allowsHitTesting(false)
        }
    }
    #endif

    /// Top gap keeps the portrait card clear of the sync-status toolbar row.
    /// Both inputs share global space: syncStatusBottom is the toolbar row's
    /// bottom edge via SyncToolbarBottomPreferenceKey, globalMinY is this
    /// GeometryReader's origin. GeometryReader re-evaluates on
    /// rotation/multitask/toolbar changes, so the gap tracks layout; zero
    /// means no toolbar row reported and the resting 16pt gap applies.
    static func portraitTopGap(syncStatusBottom: CGFloat, globalMinY: CGFloat) -> CGFloat {
        syncStatusBottom > 0 ? max(0, syncStatusBottom + 16 - globalMinY) : 16
    }

    /// Minimum portrait card height fills the visible content area below
    /// the toolbar gap, minus the 23pt bottom shadow allowance that
    /// portraitContent reserves. Floors at zero on short screens. The
    /// caller passes nil while a conflict banner is shown so the card
    /// sizes to content instead of stretching past the banner.
    static func portraitMinimumHeight(availableHeight: CGFloat, topGap: CGFloat) -> CGFloat {
        max(0, availableHeight - topGap - 23)
    }

    private func portraitContent(
        compactDial: Bool,
        containerSize: CGSize,
        topGap: CGFloat,
        hinge: TimerHingeLayout,
        docksPrimaryControl: Bool,
        onDialTap: (() -> Void)? = nil
    ) -> some View {
        VStack(spacing: 20) {
            if let conflict = model.conflictMessage {
                ConflictBanner(message: conflict, dismiss: model.dismissConflict)
                    .onGeometryChange(for: CGFloat.self, of: \.size.height) { conflictBannerHeight = $0 }
            }
            TimerMachineCard(
                model: model,
                layout: .portrait,
                usesCompactDial: compactDial,
                minimumHeight: model.conflictMessage == nil ? Self.portraitMinimumHeight(availableHeight: containerSize.height, topGap: topGap) : nil,
                portraitContainerSize: containerSize,
                hinge: hinge,
                docksPrimaryControl: docksPrimaryControl,
                onDialTap: onDialTap
            )
        }
        .padding(.horizontal, TimerPortraitSpacing.screenMargin)
        .padding(.top, topGap)
        // The offset card shadow extends seven points below its layout bounds.
        .padding(.bottom, 23)
        .frame(maxWidth: .infinity)
    }

    /// The full circular dial stays on every phone tall enough to fit it
    /// with room to spare (base 17 / Pro / Pro Max in portrait, idle and
    /// running). Only short phones (SE class) fall back to the compact
    /// readout; there the scroll view is the overflow escape hatch. Size is
    /// the visible content area (below the navigation bar, above the tab
    /// bar), not the device height.
    static func usesCompactDial(for size: CGSize, usesAccessibleLayout: Bool = false) -> Bool {
        if usesAccessibleLayout { return false }
        return size.height < 600
    }

    private func usesCompactDial(for size: CGSize) -> Bool {
        Self.usesCompactDial(for: size, usesAccessibleLayout: dynamicTypeSize.isAccessibilitySize)
    }
}

private struct TimerScreenMacOSContent: View {
    let model: AppModel
    let layout: TimerLayout

    var body: some View {
        VStack(spacing: 16) {
            if let conflict = model.conflictMessage {
                ConflictBanner(message: conflict, dismiss: { model.dismissConflict() })
            }
            TimerMachineCard(model: model, layout: layout)
        }
        .padding(24)
    }
}

private struct TimerScreenIPadLandscapeContent: View {
    let model: AppModel
    var layout: TimerLayout = .landscape
    var hinge = TimerHingeLayout(containerSize: .zero, divisions: [])

    var body: some View {
        VStack {
            if let conflict = model.conflictMessage {
                ConflictBanner(message: conflict, dismiss: model.dismissConflict)
            }
            TimerMachineCard(model: model, layout: layout, hinge: hinge)
        }
        .padding()
        // Regular-size landscape keeps the native adaptive tabs and Account
        // toolbar reachable when unfolding; only the phone card hides chrome.
        .timerChromeHidden(false)
    }
}

private struct TimerScreenIOSLandscapeContent: View {
    static let hideTabsIdentifier = "timer.hide-tabs"
    let model: AppModel
    let layout: TimerLayout
    var landscapeHeight: CGFloat
    var landscapeWidth: CGFloat
    var trailingSafeArea: CGFloat = 0
    var hinge = TimerHingeLayout(containerSize: .zero, divisions: [])
    /// IOS27-19: the card hides the tab bar and toolbar until the person
    /// asks for them. A choice, not a measurement, so showing the bars
    /// cannot feed back into the layout decision (IOS18-01).
    @State private var showsChrome = false

    var body: some View {
        // Scroll recovery: landscape height on small phones can
        // be shorter than the card, so content scrolls instead
        // of extending past the visible area.
        ScrollView {
            VStack(spacing: 10) {
                if let conflict = model.conflictMessage {
                    ConflictBanner(message: conflict, dismiss: { model.dismissConflict() })
                }
                TimerMachineCard(
                    model: model,
                    layout: layout,
                    landscapeHeight: landscapeHeight,
                    landscapeWidth: landscapeWidth,
                    hinge: hinge,
                    onShowTabs: showsChrome ? nil : { showsChrome = true }
                )
            }
            .padding(.horizontal, 16)
            .padding(.vertical, TimerScreen.landscapeScrollPadding)
            .frame(maxWidth: .infinity)
            // Let the timer buttons consume their taps without also revealing the bars.
            .contentShape(.rect)
            .gesture(TapGesture().onEnded { showsChrome = true },
                     isEnabled: !showsChrome && model.activeTimer?.status == .running)
        }
        .padding(.trailing, -trailingSafeArea)
        .timerChromeHidden(!showsChrome)
        .toolbar {
            if showsChrome {
                ToolbarItem(placement: .primaryAction) {
                    hideTabsButton
                }
            }
        }
    }

    private var hideTabsButton: some View {
        Button {
            showsChrome = false
        } label: {
            Label(
                String(localized: "timer.hide-tabs", defaultValue: "Hide tabs"),
                systemImage: PrimaryRouteShowTabsAction.symbolName
            )
            .labelStyle(.titleAndIcon)
        }
        .accessibilityHint(String(localized: "Hides the tab bar and the toolbar"))
        .accessibilityIdentifier(Self.hideTabsIdentifier)
    }
}

/// Focus-mode tab-bar state for the iOS portrait Timer. Only starting a timer
/// in portrait hides the tab bar; rotating back from landscape or tapping the
/// dial or leading "Show tabs" button restores navigation cleanly without
/// competing with button or menu taps (R56-AP08).
struct PortraitTimerTabsState: Equatable, Sendable {
    var isFocused = false

    static func isEligible(
        horizontal: UserInterfaceSizeClass?,
        vertical: UserInterfaceSizeClass?,
        usesCompactDial: Bool,
        voiceOverEnabled: Bool,
        usesAccessibleType: Bool,
        hasSyncAlert: Bool
    ) -> Bool {
        horizontal == .compact
            && vertical == .regular
            && !usesCompactDial
            && !voiceOverEnabled
            && !usesAccessibleType
            && !hasSyncAlert
    }

    func isTabBarHidden(running: Bool, eligible: Bool) -> Bool {
        isFocused && running && eligible
    }

    mutating func handleRunningChange(running: Bool, eligible: Bool) {
        isFocused = running && eligible
    }

    mutating func revealTabs() {
        isFocused = false
    }

    mutating func resetForDisappear() {
        isFocused = false
    }
}

#if os(iOS)
private struct PortraitTimerTabs: ViewModifier {
    @Binding var focused: Bool
    let running: Bool
    let eligible: Bool
    @Binding var state: PortraitTimerTabsState
    @Binding var currentEligible: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var hidden: Bool {
        state.isTabBarHidden(running: running, eligible: eligible)
    }

    private var focusBinding: Binding<Bool> {
        Binding(
            get: { eligible && running && state.isFocused },
            set: { newValue in
                let next = eligible && newValue
                if state.isFocused != next { state.isFocused = next }
                if focused != next { focused = next }
            }
        )
    }

    func body(content: Content) -> some View {
        content
            .animation(reduceMotion ? nil : .smooth(duration: 0.25), value: hidden)
            .toolbar(.visible, for: .navigationBar)
            .toolbar(hidden ? .hidden : .visible, for: .tabBar)
            // A landscape start can finish updating the model during rotation.
            // Only the portrait controls may request focus.
            .environment(\.portraitTimerFocus, focusBinding)
            .onAppear {
                currentEligible = eligible
                syncFocusFromEnvironment()
            }
            .onChange(of: eligible) { _, newValue in
                currentEligible = newValue
                if !newValue {
                    state.revealTabs()
                    focused = false
                }
            }
            .onChange(of: focused) { _, _ in
                syncFocusFromEnvironment()
            }
            .onChange(of: state.isFocused) { _, isFocused in
                if focused != isFocused { focused = isFocused }
            }
            .onChange(of: running) { _, isRunning in
                if !isRunning {
                    state.revealTabs()
                    focused = false
                }
            }
            .onDisappear {
                state.resetForDisappear()
                currentEligible = false
                focused = false
            }
    }

    private func syncFocusFromEnvironment() {
        let next = focused && eligible
        if state.isFocused != next {
            state.isFocused = next
        }
        if !eligible && focused {
            focused = false
        }
    }
}

#endif

#if DEBUG
#Preview {
    NavigationStack {
        TimerScreen(model: AppModel.preview(.running))
    }
}
#endif
