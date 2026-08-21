import AppKit
import Combine

/// Countdown driven by an absolute fire date.
///
/// Remaining time is always recomputed as `fireDate - now`, never decremented — a
/// decrementing counter drifts and loses time across display sleep.
final class TimerModel: ObservableObject {

    enum State: Equatable { case idle, running, fired }

    @Published var durationMinutes: Double = Prefs.durationMinutes {
        didSet { Prefs.durationMinutes = durationMinutes }
    }
    @Published private(set) var state = State.idle
    /// Hard on/off blink phase, true only while firing.
    ///
    /// Derived from the tick rather than driven by a SwiftUI `repeatForever` animation:
    /// such an animation stays attached to whatever properties it touched and keeps
    /// interpolating after the state that started it is gone, which left the border
    /// flashing red long after the alarm was over. A value computed from elapsed time
    /// cannot get stuck — when `state` is not `.fired` there is no phase to report.
    @Published private(set) var blinkOn = false
    @Published private(set) var remaining: TimeInterval = 0
    /// Drives the clock display off the same tick.
    @Published private(set) var now = Date()

    /// Two flashes per second.
    static let blinkHalfPeriod: TimeInterval = 0.25

    private var fireDate: Date?
    private var firedAt: Date?
    private var ticker: Timer?
    private let alarm = AlarmSound()

    init() {
        remaining = durationMinutes * 60
        // .common mode keeps the clock and countdown live while a slider is being dragged.
        let t = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)
        ticker = t
    }

    deinit { ticker?.invalidate() }

    // MARK: - Actions

    func start() {
        fireDate = Date().addingTimeInterval(durationMinutes * 60)
        state = .running
        tick()
    }

    func stop() {
        alarm.stop()
        fireDate = nil
        firedAt = nil
        blinkOn = false
        state = .idle
        remaining = durationMinutes * 60
    }

    /// Auditions the alarm — sound *and* blink — so both can be judged without waiting
    /// out a countdown. Enters the real `.fired` state so the preview is honest.
    /// Declines while a countdown is running rather than disturbing it.
    func previewAlarm() {
        if state == .fired { stop(); return }   // acts as Dismiss during a real alarm
        guard state == .idle else { return }
        remaining = 0
        state = .fired
        firedAt = Date()
        alarm.start()
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
            guard let self, self.state == .fired else { return }
            self.stop()
        }
    }

    /// Silences the post-fire pulse.
    func acknowledge() {
        guard state == .fired else { return }
        stop()
    }

    func toggle() {
        switch state {
        case .idle: start()
        case .running: stop()
        case .fired: acknowledge()
        }
    }

    // MARK: - Tick

    private func tick() {
        now = Date()
        defer { updateBlink() }
        guard state == .running, let fireDate else {
            if state == .idle { remaining = durationMinutes * 60 }
            return
        }
        let left = fireDate.timeIntervalSince(now)
        if left <= 0 {
            remaining = 0
            state = .fired
            firedAt = now
            self.fireDate = nil
            alarm.start()
        } else {
            remaining = left
        }
    }

    private func updateBlink() {
        guard state == .fired, let firedAt else {
            if blinkOn { blinkOn = false }
            return
        }
        let phase = Self.blinkPhase(elapsed: now.timeIntervalSince(firedAt))
        if phase != blinkOn { blinkOn = phase }
    }

    /// Square wave at `blinkHalfPeriod`. Pure so it can be tested without a clock.
    static func blinkPhase(elapsed: TimeInterval) -> Bool {
        Int(elapsed / blinkHalfPeriod) % 2 == 0
    }

    // MARK: - Formatting

    /// mm:ss, rounding up so a fresh 25-minute timer reads "25:00" rather than "24:59".
    var remainingText: String {
        let total = Int(remaining.rounded(.up))
        return String(format: "%02d:%02d", total / 60, total % 60)
    }

    var clockText: String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm"
        return f.string(from: now)
    }
}
