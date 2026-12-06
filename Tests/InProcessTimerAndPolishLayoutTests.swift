#if os(iOS)
import SwiftUI
import Testing
import UIKit
@testable import Pomodorough

/// In-process UIHostingController + sRGB pixel replacements for
/// PomodoroughTimerPrimaryControlUITests, PomodoroughTimerDialAccessibilityUITests,
/// PomodoroughTimerTaskPickerUITests, and PomodoroughPolishUITests.
@MainActor
@Suite("In-process timer and polish layout", .serialized)
struct InProcessTimerAndPolishLayoutTests {
    private static let longTitle = "R2 long focus task title that wraps over many lines at the largest text size"
    private static let minimumTouchTarget: CGFloat = 44

    @Test(arguments: [
        DynamicTypeSize.xxxLarge, .accessibility1, .accessibility3, .accessibility4, .accessibility5,
    ])
    func primaryControlStaysVisibleWithCountdownAcrossLargeSizes(size: DynamicTypeSize) throws {
        let model = try InProcessUIHost.makeModel(tasks: [Self.longTitle], selectedTaskIndex: 0)
        let snapshot = try InProcessUIHost.render(
            NavigationStack { TimerScreen(model: model) },
            size: InProcessUIHost.portraitPhone,
            dynamicType: size
        )
        // Primary Start focus button renders in ticket gold or signal fill inside the window.
        let control = try #require(RenderedImagePixels.bounds(in: snapshot.bounds, of: snapshot) { r, g, b in
            (abs(r - 245) <= 20 && abs(g - 208) <= 20 && abs(b - 91) <= 24)
                || (r >= 200 && g <= 90 && b <= 80)
        }, "\(size): Start focus control must be visible without scrolling")
        #expect(control.height >= Self.minimumTouchTarget - 1, "\(size): control \(control)")
        #expect(snapshot.bounds.contains(control.insetBy(dx: 1, dy: 1)), "\(size): control \(control)")
    }

    @Test func primaryControlStaysVisibleInLandscapeAtAX5() throws {
        let model = try InProcessUIHost.makeModel(tasks: [Self.longTitle], selectedTaskIndex: 0)
        let snapshot = try InProcessUIHost.render(
            NavigationStack { TimerScreen(model: model) },
            size: InProcessUIHost.landscapePhone,
            dynamicType: .accessibility5
        )
        let control = try #require(RenderedImagePixels.bounds(in: snapshot.bounds, of: snapshot) { r, g, b in
            (abs(r - 245) <= 20 && abs(g - 208) <= 20 && abs(b - 91) <= 24)
                || (r >= 200 && g <= 90 && b <= 80)
        })
        #expect(control.height >= Self.minimumTouchTarget - 1)
        #expect(snapshot.bounds.contains(control.insetBy(dx: 1, dy: 1)))
    }

    @Test(arguments: [
        (false, DynamicTypeSize.large, false),
        (false, DynamicTypeSize.accessibility5, false),
        (true, DynamicTypeSize.large, false),
        (true, DynamicTypeSize.accessibility5, false),
        (false, DynamicTypeSize.large, true),
        (false, DynamicTypeSize.accessibility5, true),
    ])
    func timerDialRendersInsideWindowAcrossOrientationsAndSizes(
        landscape: Bool, size: DynamicTypeSize, running: Bool
    ) throws {
        let bounds = landscape ? InProcessUIHost.landscapePhone : InProcessUIHost.portraitPhone
        let model = try InProcessUIHost.makeModel(runningFocus: running)
        let snapshot = try InProcessUIHost.render(
            NavigationStack { TimerScreen(model: model) },
            size: bounds,
            dynamicType: size
        )
        #expect(!snapshot.drawnTexts.isEmpty)
        let card = try #require(RenderedImagePixels.bounds(in: snapshot.bounds, of: snapshot) { r, g, b in
            r <= 45 && g <= 65 && b >= 45 && b <= 125
        })
        #expect(card.width > 100 && card.height > 100)
        #expect(card.minX >= snapshot.bounds.minX - 1)
        #expect(card.maxX <= snapshot.bounds.maxX + 1)
    }

    @Test func taskPickerMeetsPortraitAndLandscapeTouchTargets() throws {
        let model = try InProcessUIHost.makeModel()
        let portrait = InProcessUIHost.fittingSize(
            TimerTaskPicker(model: model, layout: .portrait),
            width: 345,
            dynamicType: .large
        )
        #expect(portrait.height >= 47.5, "Portrait picker keeps 48 pt floor: \(portrait)")

        for size in [DynamicTypeSize.large, .accessibility5] {
            let landscape = InProcessUIHost.fittingSize(
                TimerTaskPicker(model: model, layout: .landscape),
                width: 300,
                dynamicType: size
            )
            #expect(landscape.height >= Self.minimumTouchTarget - 0.5, "\(size) landscape picker: \(landscape)")
        }
    }

    @Test func polishChecksRenameHintAndStepperGrowth() throws {
        let hintSize = InProcessUIHost.fittingSize(TaskBoardRenameHint(), width: 350, dynamicType: .large)
        #expect(hintSize.height > 10)
        let plusAX5 = InProcessUIHost.fittingSize(
            StepButton(title: "Increase Short break duration", symbol: "plus", action: {}),
            dynamicType: .accessibility5
        )
        let minusAX5 = InProcessUIHost.fittingSize(
            StepButton(title: "Reduce Short break duration", symbol: "minus", action: {}),
            dynamicType: .accessibility5
        )
        #expect(minusAX5.width > Self.minimumTouchTarget)
        #expect(plusAX5.height > Self.minimumTouchTarget)
    }
}
#endif
