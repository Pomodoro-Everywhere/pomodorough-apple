import Foundation
import SwiftUI
import Testing
#if os(iOS)
import UIKit
#endif
@testable import Pomodorough

// Pins other-agent dial-face/compact work: progress derivation,
// indicator color defaults, backwards-compatible defaults, toolbar
// preference max.
@Suite("Dial face pinning")
struct DialFacePinningTests {
    @Test func activeStatusSymbolsKeepSpokenLabels() {
        let running: CanonicalTimerStatus? = .running
        let paused: CanonicalTimerStatus? = .paused
        #expect(running.dialText == "▶︎")
        #expect(paused.dialText == "⏸︎")
        #expect(running.dialTitle(.focus) == "\(TimerPhase.focus.title) ▶︎")
        #expect(paused.dialTitle(.shortBreak) == "\(TimerPhase.shortBreak.title) ⏸︎")
        #expect(running.spokenText == String(localized: "Running"))
        #expect(paused.spokenText == String(localized: "Paused"))
    }

    @Test func smallSignalTextFollowsFillInsteadOfAppearance() {
        #expect(PomodoroughTheme.signalTextSRGB(onFill: PomodoroughTheme.skySRGB)
                == PomodoroughTheme.signalTextLightRGB)
        #expect(PomodoroughTheme.signalTextSRGB(onFill: PomodoroughTheme.platformDeepSRGB)
                == PomodoroughTheme.signalSRGB)
        let middleGray = (red: 0.5, green: 0.5, blue: 0.5)
        #expect(PomodoroughTheme.signalTextSRGB(onFill: middleGray) == (red: 0, green: 0, blue: 0))
    }

    @Test func longBreakIndicatorDerivesProgressFromCompletedToday() {
        let cases: [(completed: Int, progress: Int)] = [
            (0, 0), (1, 1), (2, 2), (3, 3), (4, 4),
            (5, 1), (6, 2), (7, 3), (8, 4), (9, 1), (12, 4),
        ]
        for item in cases {
            let indicator = LongBreakProgressIndicator(completedToday: item.completed)
            #expect(indicator.progress == item.progress)
            #expect(indicator.progressDots == ["○○○○", "●○○○", "●●○○", "●●●○", "●●●●"][item.progress])
            #expect(indicator.completedToday == item.completed)
        }
    }

    @Test func longBreakIndicatorExplicitInitPreservesBothValues() {
        let indicator = LongBreakProgressIndicator(progress: 3, completedToday: 7)
        #expect(indicator.progress == 3)
        #expect(indicator.completedToday == 7)
    }

    // R55-AU13: the reset UI-test profile only shows 0 of 0, so the order
    // of the two counts is pinned here.
    @MainActor
    @Test func longBreakIndicatorReadsItsPositionBeforeTheDayCount() {
        #expect(LongBreakProgressIndicator(completedToday: 7).spokenValue
                == "One session until a long break, 7 completed today")
        #expect(LongBreakProgressIndicator(progress: 2, completedToday: 6).spokenValue
                == "2 sessions until a long break, 6 completed today")
    }

    @Test func longBreakIndicatorMatchesAppModelProgressFormula() {
        for completed in 0 ... 12 {
            let expected = completed == 0 ? 0 : ((completed - 1) % 4) + 1
            #expect(LongBreakProgressIndicator(completedToday: completed).progress == expected)
        }
    }

    @Test func dialFacesDefaultToZeroCompletedFocus() {
        #expect(PortraitDialFace(progress: 0.5, phase: .focus, status: .running, timeText: "17:00").completedFocusCount == 0)
        #expect(LandscapeDialFace(progress: 0.5, phase: .focus, status: .running, timeText: "17:00").completedFocusCount == 0)
        #expect(AccessibleDialFace(progress: 0.5, phase: .focus, status: .running, timeText: "17:00").completedFocusCount == 0)
        #expect(IdleTimerDial(phase: .focus, minutes: 25, layout: .portrait).completedFocusCount == 0)
        #expect(DialFace(progress: 0.5, phase: .focus, status: .running, timeText: "17:00", layout: .portrait).completedFocusCount == 0)
    }

    @Test func longBreakIndicatorDefaultsToTicketAndAcceptsCustomColor() {
        #expect(LongBreakProgressIndicator(completedToday: 5).color == PomodoroughTheme.ticket)
        #expect(LongBreakProgressIndicator(completedToday: 5, color: PomodoroughTheme.platform).color == PomodoroughTheme.platform)
        #expect(LongBreakProgressIndicator(progress: 2, completedToday: 6, color: PomodoroughTheme.platform).color == PomodoroughTheme.platform)
    }

    #if os(iOS)
    @Test @MainActor func portraitCardAreaExpandsToSymmetricFullScreenGapWhenTabsHide() {
        let visible = CGSize(width: 402, height: 685)
        let hidden = CGSize(width: 402, height: 734)
        // Both states produce the exact same full-screen card area (685 + 83 + 7 == 734 + 34 + 7 == 775),
        // so the card animates in one curve without a second jump when the safe area updates.
        let hiddenBeforeSafeArea = TimerScreen.portraitCardAreaHeight(
            size: visible, safeAreaBottom: 83, withTabs: visible, tabsHidden: true
        )
        let hiddenAfterSafeArea = TimerScreen.portraitCardAreaHeight(
            size: hidden, safeAreaBottom: 34, withTabs: visible, tabsHidden: true
        )
        #expect(hiddenBeforeSafeArea == 775)
        #expect(hiddenAfterSafeArea == 775)
        #expect(TimerScreen.portraitCardAreaHeight(size: hidden, safeAreaBottom: 34, withTabs: visible, tabsHidden: false) == 685)
        #expect(TimerScreen.portraitCardAreaHeight(size: visible, safeAreaBottom: 83, withTabs: visible, tabsHidden: false) == 685)
        #expect(TimerScreen.portraitBottomPadding(fullHeight: 768, cardAreaHeight: 775, spansBottomEdge: true, tabsHidden: true) == 16)
        #expect(TimerScreen.portraitBottomPadding(fullHeight: 768, cardAreaHeight: 685, spansBottomEdge: true, tabsHidden: false) == 106)
        #expect(TimerScreen.portraitBottomPadding(fullHeight: 768, cardAreaHeight: 685, spansBottomEdge: false, tabsHidden: false) == 23)
    }
    #endif

    @Test func pauseKeepsOneTimelineAndPrimaryControl() throws {
        let views = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appending(path: "Sources/Views")
        let dial = try String(contentsOf: views.appending(path: "TimerDial.swift"), encoding: .utf8)
        #expect(dial.contains("paused: timer?.status != .running"))
        #expect(dial.components(separatedBy: "TimelineView(").count == 2)
        let controls = try String(contentsOf: views.appending(path: "TimerControls.swift"), encoding: .utf8)
        #expect(controls.components(separatedBy: "glassID: .primary,").count == 2)
    }

    @Test func syncToolbarPreferenceTakesMax() {
        var value: CGFloat = 3
        SyncToolbarBottomPreferenceKey.reduce(value: &value) { 7 }
        #expect(value == 7)
        SyncToolbarBottomPreferenceKey.reduce(value: &value) { 2 }
        #expect(value == 7)
        #expect(SyncToolbarBottomPreferenceKey.defaultValue == 0)
    }

    @Test func dialShadowPresetIsZeroAtDayAndNightAndPeaksAtTwilight() {
        #expect(DialSkyFrame(phase: .focus).shadowOpacity == 0)
        #expect(DialSkyFrame(phase: .shortBreak).shadowOpacity == 0)
        #expect(DialSkyFrame(phase: .longBreak).shadowOpacity == 0)
        let mid = DialSkyFrame(weights: AnimatablePair(0.5, 0), destination: .shortBreak)
        #expect(abs(mid.shadowOpacity - 0.59) < 0.001)
        #expect(mid.dark)
        let beforeSwitch = DialSkyFrame(weights: AnimatablePair(0.49, 0), destination: .shortBreak)
        #expect(!beforeSwitch.dark)
    }
}

#if os(iOS)
// R55-AU13: the reset UI-test profile cannot show these. The dots must
// draw in the font they are given, and VoiceOver must meet them as one
// read-only element that carries their label and value, not as a group
// around the glyph text.
@Suite("Long break indicator rendering")
@MainActor
struct LongBreakIndicatorRenderingTests {
    private func fittingSize(_ view: some View) -> CGSize {
        let unbounded = CGFloat.greatestFiniteMagnitude
        return UIHostingController(rootView: view).sizeThatFits(in: CGSize(width: unbounded, height: unbounded))
    }

    @Test func longBreakIndicatorDrawsInTheFontItIsGiven() {
        let small = fittingSize(LongBreakProgressIndicator(completedToday: 0, font: .system(size: 10)))
        let large = fittingSize(LongBreakProgressIndicator(completedToday: 0, font: .system(size: 30)))
        #expect(large.height > small.height * 2, "dots at 10 pt \(small), at 30 pt \(large)")
        #expect(large.width > small.width * 2, "dots at 10 pt \(small), at 30 pt \(large)")
    }

    @Test func longBreakIndicatorDefaultFontFollowsDynamicType() {
        let regular = fittingSize(LongBreakProgressIndicator(completedToday: 0).environment(\.dynamicTypeSize, .large))
        let largest = fittingSize(
            LongBreakProgressIndicator(completedToday: 0).environment(\.dynamicTypeSize, .accessibility5)
        )
        #expect(largest.height > regular.height * 2, "dots at Large \(regular), at AX5 \(largest)")
    }

    @Test func longBreakIndicatorIsOneStaticTextElement() {
        let indicator = LongBreakProgressIndicator(completedToday: 6)
        let body: Any = indicator.body
        let behaviors = reflectedValues(of: AccessibilityChildBehavior.self, in: body).map { String(reflecting: $0) }
        #expect(behaviors == [String(reflecting: AccessibilityChildBehavior.ignore)], "child behaviors \(behaviors)")
        let expectedTraits = Set(accessibilityTraitDescriptions(in: Text("").accessibilityAddTraits(.isStaticText)))
        let actualTraits = Set(accessibilityTraitDescriptions(in: body))
        #expect(!expectedTraits.isEmpty && expectedTraits.isSubset(of: actualTraits), "traits \(actualTraits)")
    }

    private func reflectedValues<T>(of _: T.Type, in value: Any) -> [T] {
        var matches: [T] = []
        var visited = ViewMirrorVisited()
        var stack: [Any] = [value]
        while let current = stack.popLast() {
            if let match = current as? T { matches.append(match) }
            guard visited.shouldDescend(into: current) else { continue }
            for child in Mirror(reflecting: current).children {
                stack.append(child.value)
            }
        }
        return matches
    }

    private func accessibilityTraitDescriptions(in value: Any) -> [String] {
        var matches: [String] = []
        var visited = ViewMirrorVisited()
        var stack: [Any] = [value]
        while let current = stack.popLast() {
            if String(describing: type(of: current)).contains("AccessibilityTraitSet") {
                matches.append(String(describing: current))
            }
            guard visited.shouldDescend(into: current) else { continue }
            for child in Mirror(reflecting: current).children {
                stack.append(child.value)
            }
        }
        return matches
    }
}
#endif
