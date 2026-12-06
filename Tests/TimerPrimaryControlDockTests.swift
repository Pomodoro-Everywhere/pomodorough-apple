import CoreGraphics
import Testing
@testable import Pomodorough

/// R54-AU05: the primary Timer control is docked outside the scrolling card
/// at accessibility text sizes, except where a Book fold places it aside.
@Suite("Timer primary control dock")
struct TimerPrimaryControlDockTests {
    private static let phone = TimerHingeLayout(containerSize: CGSize(width: 375, height: 554), divisions: [])
    /// Inner display with an active vertical fold, as measured on iPhone Duo.
    private static let book = TimerHingeLayout(
        containerSize: CGSize(width: 951, height: 669),
        divisions: [CGRect(x: 455.5, y: 0, width: 40, height: 669)]
    )

    private static func placement(
        accessible: Bool, hinge: TimerHingeLayout, compact: Bool = false
    ) -> TimerPrimaryControlDock.Placement? {
        TimerPrimaryControlDock.placement(
            usesAccessibleLayout: accessible, hinge: hinge, isVerticallyCompact: compact
        )
    }

    @Test func standardTextSizesKeepThePrimaryControlInTheCard() {
        #expect(Self.placement(accessible: false, hinge: Self.phone) == nil)
        #expect(Self.placement(accessible: false, hinge: Self.phone, compact: true) == nil)
        #expect(Self.placement(accessible: false, hinge: Self.book) == nil)
    }

    @Test func accessibilityTextSizesDockThePrimaryControlAboveTheTabBar() {
        #expect(Self.placement(accessible: true, hinge: Self.phone) == .bottom)
        let unmeasured = TimerHingeLayout(containerSize: .zero, divisions: [])
        #expect(Self.placement(accessible: true, hinge: unmeasured) == .bottom)
    }

    @Test func shortScreensDockThePrimaryControlBesideTheCard() {
        let landscapePhone = TimerHingeLayout(containerSize: CGSize(width: 667, height: 291), divisions: [])
        #expect(Self.placement(accessible: true, hinge: landscapePhone, compact: true) == .trailing)
    }

    @Test func bookFoldKeepsThePrimaryControlInTheAsidePanel() {
        #expect(Self.placement(accessible: true, hinge: Self.book) == nil)
        #expect(Self.placement(accessible: true, hinge: Self.book, compact: true) == nil)
    }

    /// R55-AU11: heights near the AX5 runs. On iPhone 17 the banner ends
    /// above the dock. On the SE the band is 554 tall, the dock 188.5 and the
    /// banner 461, so the banner cannot fit. The 345.5 and 346 rows sit on
    /// either side of the exact fit, gap included.
    private static func placement(
        _ placement: TimerPrimaryControlDock.Placement?, banner: CGFloat?, dock: CGFloat, visible: CGFloat, gap: CGFloat
    ) -> TimerPrimaryControlDock.Placement? {
        TimerPrimaryControlDock.placement(
            placement, clearingBannerOfHeight: banner, dockHeight: dock, visibleHeight: visible, topGap: gap
        )
    }

    @Test func withoutTheConflictBannerTheDockStays() {
        #expect(Self.placement(.bottom, banner: nil, dock: 188.5, visible: 554, gap: 20) == .bottom)
    }

    @Test func aConflictBannerThatFitsAboveTheDockKeepsIt() {
        #expect(Self.placement(.bottom, banner: 405, dock: 120, visible: 700, gap: 20) == .bottom)
        #expect(Self.placement(.bottom, banner: 345.5, dock: 188.5, visible: 554, gap: 20) == .bottom)
    }

    @Test func aConflictBannerTallerThanTheRoomAboveTheDockUndocksIt() {
        #expect(Self.placement(.bottom, banner: 461, dock: 188.5, visible: 554, gap: 20) == nil)
        #expect(Self.placement(.bottom, banner: 346, dock: 188.5, visible: 554, gap: 20) == nil)
    }

    @Test func theBannerRuleLeavesOtherPlacementsAlone() {
        #expect(Self.placement(.trailing, banner: 461, dock: 188.5, visible: 291, gap: 20) == .trailing)
        #expect(Self.placement(nil, banner: 0, dock: 0, visible: 554, gap: 20) == nil)
    }
}
