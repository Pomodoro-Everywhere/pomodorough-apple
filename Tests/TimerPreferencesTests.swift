import SwiftUI
import Testing
@testable import Pomodorough

@MainActor
struct TimerPreferencesTests {
    @Test func phaseDeterminesDaylightAndSymbolInEveryTheme() {
        func luminance(_ color: Color) -> Double {
            let rgb = color.resolve(in: EnvironmentValues())
            return PomodoroughTheme.relativeLuminance(red: Double(rgb.red), green: Double(rgb.green), blue: Double(rgb.blue))
        }
        #expect(TimerPhase.focus.dialSymbol == "sun.max.fill")
        #expect(TimerPhase.shortBreak.dialSymbol == "moon.fill")
        #expect(TimerPhase.longBreak.dialSymbol == "moon.fill")
        for theme in DialTheme.allCases {
            #expect(theme.colors(for: .shortBreak) != theme.colors(for: .longBreak))
            for phase in TimerPhase.allCases {
                let ink = luminance(phase.isBreak ? PomodoroughTheme.ticket : PomodoroughTheme.platformDeep)
                for color in theme.colors(for: phase) {
                    let sky = luminance(color)
                    #expect(phase.isBreak ? sky < 0.10 : sky > 0.30)
                    #expect(PomodoroughTheme.contrastRatio(lighter: max(sky, ink), darker: min(sky, ink)) >= 4.5)
                }
            }
        }
        #expect(DialTheme.alpine.colors(for: .focus) != DialTheme.dusk.colors(for: .focus))
    }

    @Test(arguments: [TimerPhase.shortBreak, .longBreak], [true, false])
    func lightsOrbitClockwiseAcrossTwilight(phase: TimerPhase, sunset: Bool) {
        let destination: TimerPhase = sunset ? phase : .focus
        let frames = (0...100).map { step in
            var weights = DialSkyFrame.weights(for: phase)
            weights.scale(by: Double(sunset ? step : 100 - step) / 100)
            return DialSkyFrame(weights: weights, destination: destination)
        }
        #expect(frames.last == DialSkyFrame(phase: destination))
        #expect(frames[50].twilight == 1)
        #expect(frames.filter { $0.night > 0 }.allSatisfy { $0.breakPhase == phase })
        #expect(zip(frames, frames.dropFirst()).filter { $0.dark != $1.dark }.count == 1)
        let outgoing = frames.map { sunset ? $0.sun : $0.moon }
        let incoming = frames.map { sunset ? $0.moon : $0.sun }
        #expect(outgoing[0].visibility == 1 && outgoing[100].visibility == 0)
        #expect(incoming[0].visibility == 0 && incoming[100].visibility == 1)
        #expect(incoming[50].visibility > 0 && outgoing[50].visibility > 0)
        let size = CGSize(width: 18, height: 16)
        #expect(outgoing[30].symbolOffset(in: size).width > 0)
        #expect(incoming[70].symbolOffset(in: size).width < 0)
        #expect(incoming[100].symbolOffset(in: size) == .zero)
        for progress in [0.0, 0.5, 1.0] {
            let departing = outgoing.map { $0.point(progress: 0.5, departingProgress: progress) }
            let arriving = incoming.map { $0.point(progress: progress, departingProgress: 0.5) }
            let rest = departing[0]
            #expect(rest == arriving[100])
            #expect(abs(rest.x - (34 + progress * 32)) < 0.0001)
            #expect(departing[50].x > 70 && arriving[50].x < 30)
            let radius = hypot(rest.x - 50, rest.y - 50)
            for arc in [departing, arriving] {
                #expect(arc.allSatisfy { abs(hypot($0.x - 50, $0.y - 50) - radius) < 0.0001 })
                #expect(zip(arc, arc.dropFirst()).allSatisfy { $0.x <= $1.x })
            }
        }
    }

    @Test(arguments: [TimerPhase.shortBreak, .longBreak], [true, false])
    func reversingAnIdleTransitionRetracesBothArcs(phase: TimerPhase, sunset: Bool) {
        for step in 1..<20 {
            var weights = DialSkyFrame.weights(for: phase)
            weights.scale(by: Double(step) / 20)
            let forward = DialSkyFrame(weights: weights, destination: sunset ? phase : .focus)
            let reverse = DialSkyFrame(weights: weights, destination: sunset ? .focus : phase, sunset: sunset)
            for (before, after) in [(forward.sun, reverse.sun), (forward.moon, reverse.moon)] {
                let size = CGSize(width: 18, height: 16)
                #expect(before.visibility == after.visibility)
                #expect(before.symbolOffset(in: size) == after.symbolOffset(in: size))
                #expect(before.point(progress: 0.5, departingProgress: 0.5)
                    == after.point(progress: 0.5, departingProgress: 0.5))
            }
        }
    }

    @Test func focusRainNeedsAnActiveForegroundFocusAndExplicitOptIn() {
        let focus = TestFixtures.timer(status: .running, elapsed: 0)
        #expect(FocusRain.shouldPlay(enabled: true, foreground: true, timer: focus))
        #expect(!FocusRain.shouldPlay(enabled: false, foreground: true, timer: focus))
        #expect(!FocusRain.shouldPlay(enabled: true, foreground: false, timer: focus))
        #expect(!FocusRain.shouldPlay(enabled: true, foreground: true, timer: nil))
        for timer in [
            TestFixtures.timer(status: .running, elapsed: 0, phase: .shortBreak),
            TestFixtures.timer(status: .running, elapsed: 0, phase: .longBreak),
            TestFixtures.timer(status: .paused, elapsed: 0),
            TestFixtures.timer(status: .completed, elapsed: 60_000)
        ] {
            #expect(!FocusRain.shouldPlay(enabled: true, foreground: true, timer: timer))
        }
    }

    @Test func presetRoundTripAndValidationPreserveRunningTimer() throws {
        let suite = "PomodoroughTests.Presets.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = AppModel(defaults: defaults, alarmScheduler: RecordingAlarmScheduler())
        let preset = DurationValues(focus: 600_000, shortBreak: 180_000, longBreak: 720_000)
        let saved = try JSONEncoder().encode([preset])
        #expect(try DurationPresetList.decode(saved) == [preset])
        #expect(try DurationPresetList.decode(Data()).isEmpty)
        #expect(model.start())
        let active = try #require(model.activeTimer)
        #expect(model.applyDurationPreset(preset))
        #expect(model.currentDurations == preset)
        #expect(model.activeTimer == active)
        var invalid = DurationValues.defaults
        invalid.longBreak = 1
        #expect(!model.applyDurationPreset(invalid))
        #expect(model.currentDurations == preset)
        let corrupt = try JSONEncoder().encode([invalid])
        #expect(throws: CocoaError.self) { try DurationPresetList.decode(corrupt) }
    }
}
