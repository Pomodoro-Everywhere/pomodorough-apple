import SwiftUI
import Testing
@testable import Pomodorough

@MainActor
struct TimerPreferencesTests {
    @Test func phaseDeterminesDaylightAndSymbol() {
        func luminance(_ color: Color) -> Double {
            let rgb = color.resolve(in: EnvironmentValues())
            return PomodoroughTheme.relativeLuminance(red: Double(rgb.red), green: Double(rgb.green), blue: Double(rgb.blue))
        }
        #expect(TimerPhase.focus.dialSymbol == "sun.max.fill")
        #expect(TimerPhase.shortBreak.dialSymbol == "moon.fill")
        #expect(TimerPhase.longBreak.dialSymbol == "moon.fill")
        #expect(TimerPhase.shortBreak.dialSkyColors != TimerPhase.longBreak.dialSkyColors)
        // DIAL.md: text over the sky keeps 4.5:1 between 35 and 62 units from the top.
        for phase in TimerPhase.allCases {
            let theme = phase.dialTheme
            for ink in [theme.digits, theme.label].map({ luminance($0.color) }) {
                for row in stride(from: 35.0, through: 62.0, by: 0.5) {
                    let sky = luminance(Self.sky(theme.sky, at: row / 100))
                    #expect(phase.isBreak ? sky < 0.10 : sky > 0.30)
                    #expect(PomodoroughTheme.contrastRatio(lighter: max(sky, ink), darker: min(sky, ink)) >= 4.5)
                }
            }
        }
    }

    /// The sky gradient's colour at an offset, interpolated between its stops in sRGB.
    private static func sky(_ stops: [DialStop], at offset: Double) -> Color {
        guard let next = stops.firstIndex(where: { $0.offset >= offset }), next > 0 else {
            return (offset <= stops[0].offset ? stops[0] : stops[stops.count - 1]).color.color
        }
        let (from, to) = (stops[next - 1], stops[next])
        let amount = (offset - from.offset) / (to.offset - from.offset)
        func mix(_ a: Double, _ b: Double) -> Double { a + (b - a) * amount }
        return Color(red: mix(from.color.red, to.color.red),
                     green: mix(from.color.green, to.color.green),
                     blue: mix(from.color.blue, to.color.blue))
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

    @Test(arguments: TimerPhase.allCases, TimerPhase.allCases)
    func dialColorsAndRimTravelTogether(from: TimerPhase, to: TimerPhase) {
        guard from != to else { return }
        let start = DialSkyFrame.weights(for: from)
        let end = DialSkyFrame.weights(for: to)
        var previous = DialSkyFrame(phase: from)
        for step in 0...100 {
            let amount = Double(step) / 100
            var delta = end - start
            delta.scale(by: amount)
            let frame = DialSkyFrame(weights: start + delta, destination: to)
            #expect(abs(frame.arrival - amount) < 0.0001)
            for color in [\DialSkyFrame.halo, \.track, \.ringAccent] {
                let a = previous[keyPath: color].resolve(in: EnvironmentValues())
                let b = frame[keyPath: color].resolve(in: EnvironmentValues())
                #expect(max(abs(a.red - b.red), abs(a.green - b.green), abs(a.blue - b.blue)) < 0.10)
            }
            previous = frame
        }
        #expect(previous == DialSkyFrame(phase: to))
        let accent = previous.ringAccent.resolve(in: EnvironmentValues())
        let expected = PomodoroughTheme.accent(for: to).resolve(in: EnvironmentValues())
        #expect(abs(accent.red - expected.red) < 0.001)
        #expect(abs(accent.green - expected.green) < 0.001)
        #expect(abs(accent.blue - expected.blue) < 0.001)
    }

    @Test func alpineSkyJourneyBlendsBetweenNoonAndActiveProgress() {
        #expect(AlpineSky.journey(activeBlend: 0, progress: 0) == 0.5)
        #expect(AlpineSky.journey(activeBlend: 0, progress: 0.85) == 0.5)
        #expect(AlpineSky.journey(activeBlend: 0.5, progress: 0) == 0.25)
        #expect(AlpineSky.journey(activeBlend: 1, progress: 0) == 0)
        #expect(abs(AlpineSky.journey(activeBlend: 0.5, progress: 0.8) - 0.65) < 0.0001)
        #expect(AlpineSky.journey(activeBlend: 1, progress: 0.85) == 0.85)
        // Clamps out-of-range spring overshoot or progress inputs.
        #expect(AlpineSky.journey(activeBlend: 1.2, progress: -0.5) == 0)
        #expect(AlpineSky.journey(activeBlend: -0.2, progress: 1.5) == 0.5)
        #expect(AlpineSky.journey(activeBlend: 1, progress: 1.5) == 1)
    }

    @Test(arguments: Array(1...9))
    func onlyTheNewFocusDotChargesAndEveryFourthBloomIsLarger(count: Int) {
        var dots = FocusDotProgress()
        let timer = TestFixtures.timer(status: .running, elapsed: 60_000)
        let row = TestFixtures.history(id: timer.id, durationMs: 60_000, date: .now)
        dots.update(completedToday: count - 1, departing: nil, history: [], reduceMotion: false)
        #expect(dots.startedAt == nil)
        dots.update(completedToday: count, departing: timer, history: [row], reduceMotion: false)
        #expect(dots.startedAt != nil)
        let slot = LongBreakProgressIndicator(completedToday: count).progress
        let charging = FocusFirework(progress: slot, elapsed: 0.2)
        let release = FocusFirework(progress: slot, elapsed: 0.53)
        let settled = FocusFirework(progress: slot, elapsed: FocusFirework.duration)
        #expect(charging.fill(slot: slot) > 0 && charging.fill(slot: slot) < 1)
        #expect(release.pulse > 0.99 && release.fill(slot: slot) == 1)
        #expect(settled.pulse < 0.001 && settled.fill(slot: slot) == 1)
        for other in 1...4 where other != slot {
            #expect(charging.fill(slot: other) == (other < slot ? 1 : 0))
        }
        if count.isMultiple(of: 4) {
            #expect(release.bursts.count == 2)
            #expect(release.bursts[0].spread > 1.5 && release.bursts[1].delay > 0)
        } else {
            #expect(release.bursts.count == 1 && release.bursts[0].spread == 1)
        }
        dots.update(completedToday: count - 1, departing: nil, history: [], reduceMotion: false)
        dots.update(completedToday: count, departing: timer, history: [row], reduceMotion: false)
        #expect(dots.startedAt == nil)
    }

    @Test func fireworkSkipsRestoresSyncBreaksCancellationsAndReducedMotion() {
        let focus = TestFixtures.timer(status: .running, elapsed: 0)
        let rest = TestFixtures.timer(status: .running, elapsed: 0, phase: .shortBreak)
        let row = TestFixtures.history(id: focus.id, durationMs: 60_000, date: .now)
        let cancel = TestFixtures.history(id: focus.id, status: "canceled", durationMs: 60_000, date: .now)
        let sync = TestFixtures.history(id: "remote", durationMs: 60_000, date: .now)
        let cases: [(Int, CanonicalTimer?, HistoryItem, Bool)] = [
            (4, nil, row, false), (4, rest, row, false), (4, focus, cancel, false),
            (4, focus, sync, false), (5, focus, row, false), (4, focus, row, true)
        ]
        for (count, timer, completion, reduceMotion) in cases {
            var dots = FocusDotProgress()
            dots.update(completedToday: 3, departing: timer, history: [completion], reduceMotion: reduceMotion)
            #expect(dots.startedAt == nil)
            dots.update(completedToday: count, departing: timer, history: [completion], reduceMotion: reduceMotion)
            #expect(dots.startedAt == nil)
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
