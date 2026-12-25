#if os(iOS)
import SwiftUI
import Testing
import UIKit
@testable import Pomodorough

@MainActor
@Suite("In-process timer and polish layout", .serialized)
struct InProcessTimerAndPolishLayoutTests {
    private static let longTitle = "R2 long focus task title that wraps over many lines at the largest text size"
    private static let minimumTouchTarget: CGFloat = 44

    @Test(arguments: [DynamicTypeSize.large, .xxxLarge, .accessibility1, .accessibility3])
    func primaryControlStaysVisibleOnTodayScreen(size: DynamicTypeSize) throws {
        let model = try InProcessUIHost.makeModel(tasks: [Self.longTitle], selectedTaskIndex: 0)
        let snapshot = try InProcessUIHost.render(
            TodayScreen(model: model, openMountains: {}, openSettings: {})
                .environment(PendingTaskDeletion()),
            size: InProcessUIHost.portraitPhone,
            dynamicType: size
        )
        let control = try #require(RenderedImagePixels.bounds(in: snapshot.bounds, of: snapshot) { r, g, b in
            (abs(r - 245) <= 20 && abs(g - 208) <= 20 && abs(b - 91) <= 24)
                || (r >= 200 && g <= 90 && b <= 80)
        }, "\(size): Start focus control must be visible without scrolling")
        #expect(control.height >= Self.minimumTouchTarget - 1, "\(size): control \(control)")
        #expect(snapshot.bounds.contains(control.insetBy(dx: 1, dy: 1)), "\(size): control \(control)")
    }

    @Test(arguments: [
        (false, DynamicTypeSize.large, false),
        (false, DynamicTypeSize.accessibility5, false),
        (true, DynamicTypeSize.large, false),
        (false, DynamicTypeSize.large, true),
    ])
    func todayScreenRendersCleanlyAcrossOrientationsAndSizes(
        landscape: Bool, size: DynamicTypeSize, running: Bool
    ) throws {
        let bounds = landscape ? InProcessUIHost.landscapePhone : InProcessUIHost.portraitPhone
        let model = try InProcessUIHost.makeModel(runningFocus: running)
        let snapshot = try InProcessUIHost.render(
            TodayScreen(model: model, openMountains: {}, openSettings: {})
                .environment(PendingTaskDeletion()),
            size: bounds,
            dynamicType: size
        )
        #expect(!snapshot.drawnTexts.isEmpty)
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

    @Test func polishChecksStepperGrowth() throws {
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
