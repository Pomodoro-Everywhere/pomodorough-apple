import Foundation
import SwiftUI
import Testing
@testable import Pomodorough

/// The dial drawing reads the generated spec; these pin which spec it reads
/// and the rules DIAL.md gives for turning it into geometry.
@Suite("Dial spec")
struct DialSpecTests {
    @Test func generatedSpecIsDialV1() {
        #expect(DialSpec.sha256 == "d8531d1a94c98151551bc08762143c4c942cc338a0a711f4a4066c3bc39b1b36")
    }

    @Test func themeMintIsTheSpecMint() {
        let mint = PomodoroughTheme.mintSRGB
        #expect(abs(mint.red - DialSpec.brandMint.red) < 0.0001)
        #expect(abs(mint.green - DialSpec.brandMint.green) < 0.0001)
        #expect(abs(mint.blue - DialSpec.brandMint.blue) < 0.0001)
    }

    @Test func phasesUseTheirSpecThemes() {
        #expect(TimerPhase.focus.dialSkyColors.count == DialSpec.focus.sky.count)
        #expect(TimerPhase.shortBreak.dialTheme.ring == DialSpec.shortBreak.ring)
        #expect(TimerPhase.longBreak.dialTheme.ring == DialSpec.longBreak.ring)
        for (phase, theme) in [(TimerPhase.focus, DialSpec.focus), (.shortBreak, DialSpec.shortBreak), (.longBreak, DialSpec.longBreak)] {
            let rim = DialSkyFrame(phase: phase).rim.resolve(in: EnvironmentValues())
            #expect(abs(Double(rim.red) - theme.rim.red) < 0.002)
            #expect(abs(Double(rim.green) - theme.rim.green) < 0.002)
            #expect(abs(Double(rim.blue) - theme.rim.blue) < 0.002)
        }
    }

    @Test func ticksFollowTheSpecGeometry() {
        let ticks = TickMarks.ticks(count: 60)
        #expect(ticks.count == 60)
        let center = CGPoint(x: 50, y: 50)
        for (index, tick) in ticks.enumerated() {
            let length = index.isMultiple(of: 5) ? DialSpec.ticksMajorLength : DialSpec.ticksMinorLength
            #expect(abs(hypot(tick.outer.x - center.x, tick.outer.y - center.y) - DialSpec.ticksOuterRadius) < 0.0001)
            #expect(abs(hypot(tick.inner.x - center.x, tick.inner.y - center.y) - (DialSpec.ticksOuterRadius - length)) < 0.0001)
        }
        #expect(abs(ticks[0].outer.x - 50) < 0.0001)
        #expect(ticks[0].outer.y < ticks[0].inner.y)
    }

    /// DIAL.md: a tick is on land from y 65, or from y 62 east of the centre.
    @Test func ticksOverLandFollowTheSpecLine() {
        let ticks = TickMarks.ticks(count: 60)
        for tick in ticks {
            let middle = CGPoint(x: (tick.inner.x + tick.outer.x) / 2, y: (tick.inner.y + tick.outer.y) / 2)
            let expected = middle.y >= 65 || (middle.x > 50 && middle.y >= 62)
            #expect(tick.overLand == expected)
        }
        #expect(!ticks[0].overLand)
        #expect(ticks[30].overLand)
        #expect(!ticks[15].overLand)
        let land = TickMarks(count: 60, overLand: true).path(in: CGRect(x: 0, y: 0, width: 100, height: 100))
        let sky = TickMarks(count: 60, overLand: false).path(in: CGRect(x: 0, y: 0, width: 100, height: 100))
        #expect(land.boundingRect.minY >= 61)
        #expect(sky.boundingRect.minY < 10)
    }

    @Test func tickMarksScaleToTheRect() {
        let path = TickMarks(count: 4).path(in: CGRect(x: 0, y: 0, width: 200, height: 200))
        #expect(abs(path.boundingRect.minY - (100 - 2 * DialSpec.ticksOuterRadius)) < 0.001)
        #expect(abs(path.boundingRect.maxX - (100 + 2 * DialSpec.ticksOuterRadius)) < 0.001)
    }

    @Test func specPathsCoverTheirPoints() {
        #expect(abs(DialShapes.peaks.boundingRect.maxY - 100) < 0.0001)
        #expect(DialShapes.cloudsWest.boundingRect.minX >= 7 - 0.0001)
        #expect(DialShapes.cloudsEast.boundingRect.maxX <= 97 + 0.0001)
        #expect(DialShapes.moon.boundingRect.width > 0)
        #expect(abs(DialShapes.disk(radius: DialSpec.lightSunRadius).boundingRect.width - 2 * DialSpec.lightSunRadius) < 0.0001)
    }
}

@Suite("Dial light")
struct DialLightTests {
    @Test func radianceFollowsTheSpecFormula() {
        #expect(abs(AlpineSky.radianceOpacity(focus: true, progress: 0) - DialSpec.lightFocusGlowStart) < 0.0001)
        #expect(abs(AlpineSky.radianceOpacity(focus: true, progress: 1)
            - (DialSpec.lightFocusGlowStart + DialSpec.lightFocusGlowGain)) < 0.0001)
        #expect(abs(AlpineSky.radianceOpacity(focus: false, progress: 0.5)
            - (DialSpec.lightBreakGlowStart + DialSpec.lightBreakGlowGain)) < 0.0001)
        let edge = DialSpec.lightBreakGlowStart + DialSpec.lightBreakGlowGain * (1 - DialSpec.lightNightFade)
        #expect(abs(AlpineSky.radianceOpacity(focus: false, progress: 0) - edge) < 0.0001)
    }
}
