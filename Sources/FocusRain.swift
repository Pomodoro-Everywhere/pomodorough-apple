import AVFoundation
import OSLog

/// Low-pass filtered noise, generated once per player. The loop is local and
/// uses the existing audio session so it never requests background playback.
@MainActor
final class FocusRain {
    static let storageKey = "timer.focus.rain"
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private lazy var loop = Self.render()

    static func shouldPlay(enabled: Bool, foreground: Bool, timer: CanonicalTimer?) -> Bool {
        enabled && foreground && timer?.phase == .focus && timer?.status == .running
    }

    func setPlaying(_ playing: Bool) {
        guard playing, !TestAudioSuppression.isEnabled else {
            if player.isPlaying { player.stop() }
            if engine.isRunning { engine.stop() }
            return
        }
        guard !player.isPlaying, let loop else { return }
        if player.engine == nil {
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: loop.format)
        }
        do {
            try engine.start()
            player.scheduleBuffer(loop, at: nil, options: .loops)
            player.play()
        } catch {
            Logger().error("Focus rain unavailable: \(error.localizedDescription, privacy: .private)")
        }
    }

    private static func render() -> AVAudioPCMBuffer? {
        let rate = 24_000.0
        let frames = AVAudioFrameCount(rate * 4)
        guard let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames),
              let samples = buffer.floatChannelData?[0] else { return nil }
        buffer.frameLength = frames
        var filtered: Float = 0
        for index in 0..<Int(frames) {
            filtered += 0.22 * (Float.random(in: -1...1) - filtered)
            let edge = min(index, Int(frames) - index - 1)
            samples[index] = filtered * 0.1 * min(1, Float(edge) / 128)
        }
        return buffer
    }
}
