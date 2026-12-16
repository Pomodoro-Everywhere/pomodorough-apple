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

    @Test(arguments: [TimerPhase.shortBreak, .longBreak])
    func skyTransitionSetsOneLightBeforeRaisingTheOther(phase: TimerPhase) {
        let frames = (0...20).map { step in
            var weights = DialSkyFrame.weights(for: phase)
            weights.scale(by: Double(step) / 20)
            return DialSkyFrame(weights: weights)
        }
        #expect(frames.first == DialSkyFrame(phase: .focus))
        #expect(frames.last == DialSkyFrame(phase: phase))
        #expect(frames[0].sun == 1 && frames[20].moon == 1)
        #expect(frames[5].sun == 0.5 && frames[15].moon == 0.5)
        #expect(frames[10].twilight == 1)
        #expect(frames[10].sun == 0 && frames[10].moon == 0)
        #expect(frames.dropFirst().allSatisfy { $0.breakPhase == phase })
        #expect(frames.allSatisfy { $0.sun * $0.moon == 0 })
        #expect(zip(frames, frames.dropFirst()).allSatisfy { $0.night < $1.night })
        #expect(zip(frames, frames.dropFirst()).filter { $0.dark != $1.dark }.count == 1)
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
