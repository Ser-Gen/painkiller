import AVFoundation
import AppKit

/// A synthesized alarm-clock tone that repeats until dismissed.
///
/// A single system sound was the wrong instrument: `NSSound` one-shots are short,
/// polite, and easy to miss. This generates the classic clock-radio pattern — a burst
/// of four beeps, a gap, forever — so it reads as an alarm rather than a notification.
/// Output-only audio needs no TCC permission.
final class AlarmSound {

    /// Stop making noise after this long even if nobody dismisses it, so an alarm that
    /// goes off in an empty room doesn't run until the battery dies. The visual pulse
    /// continues regardless.
    private static let maxDuration: TimeInterval = 120

    /// Alarms should start merely noticeable and become insistent.
    private static let startVolume: Float = 0.40
    private static let endVolume: Float = 1.0
    private static let rampDuration: TimeInterval = 12

    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private var buffer: AVAudioPCMBuffer?
    private var rampTimer: Timer?
    private var stopTimer: Timer?
    private var fallback: Timer?
    private(set) var isPlaying = false

    // MARK: - Control

    /// Tests set `PAINKILLER_SILENT=1` so the suite can exercise the alarm state machine
    /// without filling the room with 1 kHz beeps.
    private static var isSilenced: Bool {
        ProcessInfo.processInfo.environment["PAINKILLER_SILENT"] == "1"
    }

    func start() {
        guard !isPlaying else { return }
        isPlaying = true

        if Self.isSilenced {
            scheduleAutoStop()
            return
        }

        guard playSynthesized() else {
            startFallback()
            return
        }

        startVolumeRamp()
        scheduleAutoStop()
    }

    /// Escalate the volume, then hold.
    private func startVolumeRamp() {
        let began = Date()
        let t = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            guard let self else { return }
            let progress = min(1, Date().timeIntervalSince(began) / Self.rampDuration)
            self.player.volume = Self.startVolume
                + (Self.endVolume - Self.startVolume) * Float(progress)
        }
        RunLoop.main.add(t, forMode: .common)
        rampTimer = t
    }

    private func scheduleAutoStop() {
        let stop = Timer(timeInterval: Self.maxDuration, repeats: false) { [weak self] _ in
            self?.stop()
        }
        RunLoop.main.add(stop, forMode: .common)
        stopTimer = stop
    }

    func stop() {
        isPlaying = false
        rampTimer?.invalidate(); rampTimer = nil
        stopTimer?.invalidate(); stopTimer = nil
        fallback?.invalidate(); fallback = nil
        player.stop()
        if engine.isRunning { engine.stop() }
    }

    // MARK: - Synthesis

    private func playSynthesized() -> Bool {
        let format = engine.mainMixerNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0 else { return false }

        let mono = AVAudioFormat(standardFormatWithSampleRate: format.sampleRate, channels: 1)
        guard let mono, let pattern = Self.makePattern(format: mono) else { return false }
        buffer = pattern

        if engine.attachedNodes.contains(player) == false {
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: mono)
        }

        do {
            if !engine.isRunning { try engine.start() }
        } catch {
            return false
        }

        player.volume = Self.startVolume
        player.scheduleBuffer(pattern, at: nil, options: [.loops], completionHandler: nil)
        player.play()
        return true
    }

    /// One loop of the pattern: four beeps, then silence. Internal so the waveform can
    /// be measured in a test rather than trusted by ear.
    static func makePattern(format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let sr = format.sampleRate
        let beep = 0.11          // tone length
        let gapShort = 0.09      // between beeps within a burst
        let gapLong = 0.62       // silence before the burst repeats
        let burst = 4

        let total = Double(burst) * (beep + gapShort) + gapLong
        let frames = AVAudioFrameCount(total * sr)
        guard let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames),
              let channel = buf.floatChannelData?[0] else { return nil }
        buf.frameLength = frames
        for i in 0..<Int(frames) { channel[i] = 0 }

        // ~1 kHz sits where human hearing is most sensitive; the fifth above it adds the
        // hard edge that makes a cheap clock radio impossible to sleep through.
        let fundamental = 1046.5
        let overtone = 1568.0
        let ramp = 0.006         // attack/release, long enough to avoid a click

        var cursor = 0.0
        for _ in 0..<burst {
            let start = Int(cursor * sr)
            let count = Int(beep * sr)
            for n in 0..<count {
                let idx = start + n
                guard idx < Int(frames) else { break }
                let t = Double(n) / sr
                var envelope = 1.0
                if t < ramp { envelope = t / ramp }
                else if t > beep - ramp { envelope = max(0, (beep - t) / ramp) }
                let sample = sin(2 * .pi * fundamental * t) * 0.75
                           + sin(2 * .pi * overtone * t) * 0.25
                channel[idx] = Float(sample * envelope * 0.9)
            }
            cursor += beep + gapShort
        }
        return buf
    }

    // MARK: - Fallback

    /// If the audio engine won't start (no output device, exotic routing), fall back to
    /// repeating a system sound rather than failing silently.
    private func startFallback() {
        NSSound(named: "Sosumi")?.play()
        let t = Timer(timeInterval: 1.5, repeats: true) { _ in
            NSSound(named: "Sosumi")?.play()
        }
        RunLoop.main.add(t, forMode: .common)
        fallback = t
        scheduleAutoStop()
    }
}
