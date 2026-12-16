#if os(iOS)
import SwiftUI
import Testing
import UIKit
@testable import Pomodorough

/// In-process UIHostingController + sRGB pixel replacements for pure layout,
/// Dynamic Type growth, and rendered contrast checks from
/// PomodoroughAccessibilityUITests.
@MainActor
@Suite("In-process accessibility layout and contrast", .serialized)
struct InProcessAccessibilityLayoutTests {
    @Test func portraitSkyFollowsPhaseAcrossThemesAndSessionProgress() throws {
        for theme in DialTheme.allCases {
            for phase in TimerPhase.allCases {
                for progress in [0.0, 0.5, 1.0] {
                    let sky = try InProcessUIHost.render(
                        AlpineSky(theme: theme, phase: phase, progress: progress).ignoresSafeArea(),
                        size: CGSize(width: 300, height: 300),
                        style: phase.isBreak ? .light : .dark
                    )
                    let center = sky.bounds.insetBy(dx: sky.bounds.width * 0.42, dy: sky.bounds.height * 0.45)
                    let matching = try RenderedImagePixels.count(in: center, of: sky) { red, green, blue in
                        phase.isBreak ? max(red, green, blue) < 125 : min(red, green, blue) > 125
                    }
                    #expect(Double(matching) > center.width * center.height * 0.95,
                            "Unexpected sky for \(theme), \(phase) at \(progress)")
                }
            }
        }
    }

    @Test func accessibleReadoutKeepsDaytimeFocusAndVividBreakAccents() throws {
        let focus = try InProcessUIHost.render(
            AccessibleDialFace(progress: 0.5, phase: .focus, status: "Running", timeText: "25:00")
                .padding(16)
                .background(PomodoroughTheme.platformDeep),
            size: CGSize(width: 360, height: 300),
            dynamicType: .accessibility5,
            style: .dark
        )
        let skyPixels = try RenderedImagePixels.count(in: focus.bounds, of: focus) { red, green, blue in
            green > 155 && blue > 220 && red < 240
        }
        #expect(skyPixels > 1_000, "Bright sky behind focus digits: \(skyPixels) px")

        let shortBreak = try InProcessUIHost.render(
            AccessibleDialFace(progress: 0.5, phase: .shortBreak, status: "Running", timeText: "05:00")
                .padding(16)
                .background(PomodoroughTheme.platformDeep),
            size: CGSize(width: 360, height: 300),
            dynamicType: .accessibility5,
            style: .dark
        )
        let mintPixels = try RenderedImagePixels.count(in: shortBreak.bounds, of: shortBreak) { r, g, b in
            abs(r - 0xA8) <= 20 && abs(g - 0xD9) <= 20 && abs(b - 0xCB) <= 20
        }
        #expect(mintPixels > 30, "Vivid short-break mint accent drawn: \(mintPixels) px")

        let longBreak = try InProcessUIHost.render(
            AccessibleDialFace(progress: 0.5, phase: .longBreak, status: "Running", timeText: "15:00")
                .padding(16)
                .background(PomodoroughTheme.platformDeep),
            size: CGSize(width: 360, height: 300),
            dynamicType: .accessibility5,
            style: .dark
        )
        let goldPixels = try RenderedImagePixels.count(in: longBreak.bounds, of: longBreak) { r, g, b in
            abs(r - 0xF5) <= 20 && abs(g - 0xD0) <= 20 && abs(b - 0x5B) <= 24
        }
        #expect(goldPixels > 30, "Vivid long-break gold accent drawn: \(goldPixels) px")
    }

    @Test func dialFaceCountdownGrowsWithDynamicTypeAndStaysContained() throws {
        let small = InProcessUIHost.fittingSize(
            IdleTimerDial(phase: .focus, minutes: 25, layout: .portrait),
            width: 345,
            dynamicType: .large
        )
        let large = InProcessUIHost.fittingSize(
            IdleTimerDial(phase: .focus, minutes: 25, layout: .portrait),
            width: 345,
            dynamicType: .accessibility5
        )
        #expect(large.height >= small.height)
        #expect(large.width <= 346)
    }

    @Test func taskPickerGrowsForWrappingLongTitleAtAX5() throws {
        let shortTitle = "AP09 short"
        let longTitle = "AP09 long task title that wraps past two lines at XXXL"
        let emptyModel = try InProcessUIHost.makeModel()
        let shortModel = try InProcessUIHost.makeModel(tasks: [shortTitle], selectedTaskIndex: 0)
        let longModel = try InProcessUIHost.makeModel(tasks: [longTitle], selectedTaskIndex: 0)
        let unassigned = InProcessUIHost.fittingSize(
            TimerTaskPicker(model: emptyModel, layout: .portrait),
            width: 345,
            dynamicType: .accessibility5
        )
        let short = InProcessUIHost.fittingSize(
            TimerTaskPicker(model: shortModel, layout: .portrait),
            width: 345,
            dynamicType: .accessibility5
        )
        let long = InProcessUIHost.fittingSize(
            TimerTaskPicker(model: longModel, layout: .portrait),
            width: 345,
            dynamicType: .accessibility5
        )
        #expect(abs(short.height - unassigned.height) <= 2)
        #expect(long.height > unassigned.height + 10)
        #expect(long.width <= 346)
    }

    @Test(arguments: [DynamicTypeSize.accessibility4, .accessibility5])
    func taskPickerRendersSingleHeaderAndTitleAtAccessibilitySizes(size: DynamicTypeSize) throws {
        let title = "Write release notes"
        let model = try InProcessUIHost.makeModel(tasks: [title], selectedTaskIndex: 0)
        let fitting = InProcessUIHost.fittingSize(
            TimerTaskPicker(model: model, layout: .portrait),
            width: 345,
            dynamicType: size
        )
        #expect(fitting.width <= 346)
        #expect(fitting.height >= TimerTaskPicker.minimumTouchTarget)

        let snapshot = try InProcessUIHost.render(
            TimerTaskPicker(model: model, layout: .portrait),
            size: CGSize(width: 345, height: max(220, fitting.height + 24)),
            dynamicType: size
        )
        let headerToken = "len:\("Focus task".count)"
        let titleToken = "len:\(title.count)"
        let headerCount = snapshot.drawnTexts.filter { $0 == headerToken }.count
        let titleCount = snapshot.drawnTexts.filter { $0 == titleToken }.count
        // UIWindow.drawHierarchy(afterScreenUpdates: true) may invoke TextRenderer
        // on both the live update pass and the snapshot pass (e.g. iOS 26.5), so
        // assert exact 1:1 per-pass parity rather than raw single-pass count.
        #expect(headerCount >= 1, "\(size): expected FOCUS TASK header, got \(snapshot.drawnTexts)")
        #expect(headerCount == titleCount, "\(size): expected 1:1 header/title parity, got \(snapshot.drawnTexts)")
        #expect(
            snapshot.drawnTexts.count == headerCount + titleCount,
            "\(size): unexpected extra text in \(snapshot.drawnTexts)"
        )
        let expectedPass: Set<String> = [headerToken, titleToken]
        for index in stride(from: 0, to: snapshot.drawnTexts.count, by: 2) {
            let pass = Set(snapshot.drawnTexts[index..<min(index + 2, snapshot.drawnTexts.count)])
            #expect(pass == expectedPass, "\(size): expected one header and one title per pass, got \(snapshot.drawnTexts)")
        }
    }

    @Test func padLandscapeTimerRendersInsideRegularBounds() throws {
        #expect(TimerScreen.usesStackedLandscape(horizontal: .regular, vertical: .regular))
        #expect(!TimerScreen.usesStackedLandscape(horizontal: .compact, vertical: .compact))
        let model = try InProcessUIHost.makeModel()
        let snapshot = try InProcessUIHost.render(
            TimerMachineCard(model: model, layout: .landscape)
                .padding()
                .environment(\.horizontalSizeClass, .regular)
                .environment(\.verticalSizeClass, .regular),
            size: CGSize(width: 760, height: 560),
            dynamicType: .large
        )
        #expect(!snapshot.drawnTexts.isEmpty)
        let card = try #require(RenderedImagePixels.bounds(in: snapshot.bounds, of: snapshot) { r, g, b in
            r <= 45 && g <= 65 && b >= 45 && b <= 125
        })
        #expect(card.width > 300 && card.height > 300)
        #expect(snapshot.bounds.contains(card.insetBy(dx: 1, dy: 1)))
        let control = try #require(RenderedImagePixels.bounds(in: snapshot.bounds, of: snapshot) { r, g, b in
            (abs(r - 245) <= 20 && abs(g - 208) <= 20 && abs(b - 91) <= 24)
                || (r >= 200 && g <= 125 && b <= 105)
        })
        #expect(control.midY > snapshot.bounds.midY, "Bottom controls sit in lower half: \(control)")
        #expect(snapshot.bounds.contains(control.insetBy(dx: 1, dy: 1)))
    }

    @Test func compactTaskRowGivesTitleSpaceAboveMetricsAndNetworkSectionRendersCopy() throws {
        let task = try #require(FocusTask(title: "Quarterly release verification and accessibility review"))
        let summary = TaskDailySummary(task: task, finishedPomodoros: 3, timeSpentMs: 75 * 60_000)
        let compact = InProcessUIHost.fittingSize(
            TaskSummaryRow(summary: summary, delete: {}),
            width: 345,
            dynamicType: .large,
            horizontalSizeClass: .compact
        )
        #expect(compact.width <= 346)
        #expect(compact.height >= 44)

        let model = try InProcessUIHost.makeModel()
        let netSnap = try InProcessUIHost.render(
            NetworkSectionView(model: model, join: {}),
            size: CGSize(width: 393, height: 1000)
        )
        #expect(netSnap.drawnTexts.count >= 5)
    }
}
#endif
