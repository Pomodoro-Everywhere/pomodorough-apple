#if os(iOS)
import SwiftUI
import Testing
import UIKit
@testable import Pomodorough

@MainActor
@Suite("In-process large text and arrivals layout", .serialized)
struct InProcessLargeTextAndArrivalsTests {
    private static let conflictMessage = "A synchronized change was rejected."

    @Test func finishAndCancelStackAtAX5AndShareRowAtDefault() throws {
        let model = try InProcessUIHost.makeModel(runningFocus: true)
        let width: CGFloat = 345
        func measure(_ size: DynamicTypeSize, _ arrangement: TimerControls.FinishCancelArrangement) -> CGSize {
            InProcessUIHost.fittingSize(
                TimerControls(model: model, layout: .portrait, group: .secondaryOnly,
                              finishCancelArrangement: arrangement),
                width: width,
                dynamicType: size
            )
        }
        let standard = measure(.large, .fitted)
        let accessible = measure(.accessibility5, .fitted)
        #expect(standard.width <= width + 1)
        #expect(accessible.width <= width + 1)
        #expect(abs(standard.height - measure(.large, .oneRow).height) <= 1)
        #expect(accessible.height > measure(.accessibility5, .oneRow).height + 1)
        #expect(accessible.height >= standard.height * 1.8)
    }

    @Test(arguments: [DynamicTypeSize.large, .xxxLarge, .accessibility5])
    func networkModeIconClearsTitleAtAllSizes(size: DynamicTypeSize) throws {
        let row = ReplicationModeRowLabel(
            symbol: "cloud", title: ReplicationMode.centralized.title,
            detail: "Sign in with Google to use cloud synchronization.",
            isSelected: false, iconColumnWidth: 0
        )
        .foregroundStyle(PomodoroughTheme.panelInk)
        .padding(12)
        .background(PomodoroughTheme.panel)
        .environment(\.colorScheme, .dark)
        .ignoresSafeArea()
        let fitted = InProcessUIHost.fittingSize(row, width: 321, dynamicType: size)
        let snapshot = try InProcessUIHost.render(row, size: fitted, dynamicType: size, style: .dark)
        let iconBox = try #require(RenderedImagePixels.bounds(in: snapshot.bounds, of: snapshot) { r, g, b in
            abs(r - 245) <= 16 && abs(g - 208) <= 16 && abs(b - 91) <= 24
        }, "\(size): unselected Cloud icon drawn")
        let title = try #require(RenderedImagePixels.bounds(in: snapshot.bounds, of: snapshot) { r, g, b in
            r >= 236 && g >= 236 && b >= 228
        }, "\(size): porcelain title drawn")
        #expect(!iconBox.intersects(title), "\(size): icon \(iconBox) overlaps title \(title)")
        if iconBox.minY < title.maxY && title.minY < iconBox.maxY {
            #expect(title.minX - iconBox.maxX >= 10, "\(size): icon \(iconBox) too close to title \(title)")
        } else {
            #expect(iconBox.minX >= title.minX - 2, "\(size): icon \(iconBox) left of title \(title)")
        }
    }

    @Test(arguments: [DynamicTypeSize.large, .xxxLarge, .accessibility5])
    func conflictBannerDrawsClearOfWindowMarginsAndExposesOnePeriodDismiss(size: DynamicTypeSize) throws {
        let banner = ConflictBanner(message: Self.conflictMessage, dismiss: {})
            .padding(.horizontal, 16)
        let fitted = InProcessUIHost.fittingSize(banner, width: 393, dynamicType: size)
        #expect(fitted.width <= 394)
        #expect(fitted.height >= 44)
        #expect(ConflictBanner.accessibilityLabel(message: Self.conflictMessage)
                == "Sync needs attention. A synchronized change was rejected. Dismiss")
    }
}
#endif
