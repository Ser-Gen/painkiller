import AppKit
import Combine

/// Countdown driven by an absolute fire date.
///
/// Remaining time is always recomputed as `fireDate - now`, never decremented — a
/// decrementing counter drifts and loses time across display sleep.
final class TimerModel: ObservableObject {

    enum State: Equatable { case idle, running, fired }

    /// How close the countdown is to firing, as a share of the whole duration.
    /// Drives a steady colour change on the pill — deliberately *not* a blink, which
    /// stays exclusive to `.fired` so the alarm keeps its own signal.
    enum Urgency: Equatable { case none, near, imminent }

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
    /// Never anything but `.none` unless the countdown is actually running.
    @Published private(set) var urgency = Urgency.none
    /// Drives the clock display off the same tick.
    @Published private(set) var now = Date()

    /// Two flashes per second.
    static let blinkHalfPeriod: TimeInterval = 0.25

    /// Fractions of the total duration at which the warning steps up. Proportional
    /// rather than absolute, so a long timer warns proportionally early — at the cost
    /// of a very short timer warning only briefly (15% of a minute is 9 seconds).
    static let nearFraction = 0.15
    static let imminentFraction = 0.05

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
        defer { updateBlink(); updateUrgency() }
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

    /// Gated on `.running` in one place, so "warning colour while idle" is as
    /// unrepresentable as "blinking while idle" — the bug this codebase already had once.
    private func updateUrgency() {
        let next = state == .running
            ? Self.urgencyLevel(remaining: remaining, total: durationMinutes * 60)
            : Urgency.none
        if next != urgency { urgency = next }
    }

    /// Pure so the thresholds can be tested without running a countdown.
    static func urgencyLevel(remaining: TimeInterval, total: TimeInterval) -> Urgency {
        guard total > 0, remaining > 0 else { return .none }
        let fraction = remaining / total
        if fraction <= imminentFraction { return .imminent }
        if fraction <= nearFraction { return .near }
        return .none
    }

    // MARK: - Formatting

    /// mm:ss, rounding up so a fresh 25-minute timer reads "25:00" rather than "24:59".
    var remainingText: String {
        let total = Int(remaining.rounded(.up))
        return String(format: "%02d:%02d", total / 60, total % 60)
    }

    /// Built once: `clockText` is read on every 4 Hz tick, and DateFormatter is
    /// expensive enough to be worth not rebuilding 240 times a minute.
    private static let hhmm: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm"
        return f
    }()

    var clockText: String { Self.hhmm.string(from: now) }

    /// Pinned to English, like `clockText`, rather than following the system locale.
    /// The panel's own labels ("Muted · in call", "Keep awake", "Start") are hardcoded
    /// English, so a localised date would be the only translated string on screen.
    /// Deliberate consequence: this stays "Sun 23 Aug" on a Russian system.
    ///
    /// Day-month order to sit with the 24-hour clock above it, and abbreviated so the
    /// width is bounded — every English weekday and month abbreviates to three letters,
    /// so this is never wider than "Sun 23 Aug".
    private static let dayAndDate: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "EEE d MMM"
        return f
    }()

    /// The full date, for the tooltip — it is the only place the year appears.
    private static let longDate: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateStyle = .full
        f.timeStyle = .none
        return f
    }()

    /// Pure, so the format can be checked against known dates rather than whatever
    /// today happens to be.
    static func dayAndDateText(for date: Date) -> String { dayAndDate.string(from: date) }

    var dateText: String { Self.dayAndDateText(for: now) }
    var longDateText: String { Self.longDate.string(from: now) }

    /// When the alarm will go off.
    ///
    /// While running this is the real `fireDate`. While idle it is projected from
    /// `durationMinutes`, which is `@Published`, so dragging the slider moves the
    /// answer immediately rather than waiting for the next tick.
    var endsAt: Date {
        fireDate ?? now.addingTimeInterval(durationMinutes * 60)
    }

    /// Truncated to the minute, like `clockText` — so a 25-minute timer started at
    /// 14:31 reads "14:31 → 14:56" and the difference on screen is the duration the
    /// user asked for. Rounding would show 14:57 and look off by one.
    var endsAtText: String { Self.hhmm.string(from: endsAt) }
}
