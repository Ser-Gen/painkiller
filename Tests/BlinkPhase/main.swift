// Regression test for a reported bug: the border kept flashing red while the timer was
// idle. The original blink used a SwiftUI `repeatForever` animation, which stays
// attached to the properties it touched and keeps interpolating after the state that
// started it is gone. The phase is now derived from elapsed time, so "blinking while
// idle" is unrepresentable — these checks hold that line.
//
// Reads UserDefaults through Prefs but never writes it, so running the suite does not
// disturb real settings.
import AppKit
import Foundation

// The square wave itself.
let half = TimerModel.blinkHalfPeriod
check("phase starts on", TimerModel.blinkPhase(elapsed: 0))
check("flips after one half-period", TimerModel.blinkPhase(elapsed: half * 1.1) == false)
check("returns after two", TimerModel.blinkPhase(elapsed: half * 2.1) == true)

var transitions = 0
var previous = TimerModel.blinkPhase(elapsed: 0)
var t = 0.0
while t < 1.0 {
    t += 0.001
    let current = TimerModel.blinkPhase(elapsed: t)
    if current != previous { transitions += 1; previous = current }
}
check("two full blinks per second", transitions == 4, "\(transitions) transitions")

let model = TimerModel()

// The reported symptom.
var blinkedWhileIdle = false
var samples = 0
var deadline = Date().addingTimeInterval(2.5)
while Date() < deadline {
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    samples += 1
    if model.blinkOn { blinkedWhileIdle = true }
}
check("never blinks while idle", !blinkedWhileIdle, "\(samples) samples, state \(model.state)")

// Firing must actually blink.
model.previewAlarm()
check("preview enters the fired state", model.state == .fired)
var sawOn = false
var sawOff = false
deadline = Date().addingTimeInterval(1.4)
while Date() < deadline {
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    if model.blinkOn { sawOn = true } else { sawOff = true }
}
check("alternates while firing", sawOn && sawOff, "on \(sawOn), off \(sawOff)")

// Dismissing must stop it dead, and keep it stopped.
model.stop()
RunLoop.main.run(until: Date().addingTimeInterval(0.3))
check("stops on dismiss", model.blinkOn == false)
check("returns to idle", model.state == .idle)

var stuck = false
deadline = Date().addingTimeInterval(2.0)
while Date() < deadline {
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    if model.blinkOn { stuck = true }
}
check("still quiet 2 s later", !stuck, "the original bug")

// MARK: - Urgency
//
// The pre-fire warning colour. Same discipline as the blink: a pure function over
// elapsed proportion, gated on `.running`, so "warning colour while idle" cannot happen.

let near = TimerModel.nearFraction
let imminent = TimerModel.imminentFraction
func level(_ fraction: Double, of total: TimeInterval = 1500) -> TimerModel.Urgency {
    TimerModel.urgencyLevel(remaining: total * fraction, total: total)
}

check("quiet at full duration", level(1.0) == .none)
check("quiet at half", level(0.5) == .none)
check("quiet just above the near threshold", level(near + 0.01) == .none)
check("near at the threshold", level(near) == .near)
check("near below it", level(near - 0.01) == .near)
check("still near just above imminent", level(imminent + 0.01) == .near)
check("imminent at the threshold", level(imminent) == .imminent)
check("imminent below it", level(imminent - 0.01) == .imminent)

// Degenerate inputs must fall back to silence rather than to a stuck warning colour.
check("no urgency once spent", TimerModel.urgencyLevel(remaining: 0, total: 1500) == .none)
check("no urgency past zero", TimerModel.urgencyLevel(remaining: -5, total: 1500) == .none)
check("no urgency with no duration", TimerModel.urgencyLevel(remaining: 10, total: 0) == .none)

// Proportional, so the thresholds land where the duration says they should.
check("15% of 25 min is 3:45", level(near, of: 1500) == .near)
check("a fresh 60 min timer is quiet", level(1.0, of: 3600) == .none)

// The instance-level gate.
check("model starts unurgent", model.urgency == .none)
model.previewAlarm()
RunLoop.main.run(until: Date().addingTimeInterval(0.4))
check("firing is not 'urgent'", model.urgency == .none, "the blink owns that state")
model.stop()

// MARK: - End time

// `endsAt` must track the slider while idle, without waiting for a tick.
model.durationMinutes = 30
let projected = model.endsAt.timeIntervalSinceNow
check("idle end time follows the slider", abs(projected - 1800) < 2, "\(Int(projected))s")
model.durationMinutes = 10
let reprojected = model.endsAt.timeIntervalSinceNow
check("and updates immediately", abs(reprojected - 600) < 2, "\(Int(reprojected))s")

// Once running it is the real fire date, not a rolling projection.
model.start()
let atStart = model.endsAt
RunLoop.main.run(until: Date().addingTimeInterval(0.6))
check("running end time is fixed", abs(model.endsAt.timeIntervalSince(atStart)) < 0.001,
      "must not drift with `now`")
check("end time text is HH:mm", model.endsAtText.count == 5 && model.endsAtText.contains(":"),
      model.endsAtText)
model.stop()

// MARK: - Day and date
//
// Pinned to English, so these can assert exact strings. That pin is the point of the
// checks below: this machine runs a ru_RU locale, and the date must not follow it.

func on(_ year: Int, _ month: Int, _ day: Int) -> Date {
    var c = DateComponents()
    (c.year, c.month, c.day, c.hour) = (year, month, day, 12)
    return Calendar.current.date(from: c)!
}

check("formats as 'EEE d MMM'", TimerModel.dayAndDateText(for: on(2026, 8, 23)) == "Sun 23 Aug",
      TimerModel.dayAndDateText(for: on(2026, 8, 23)))
check("single-digit days are not padded",
      TimerModel.dayAndDateText(for: on(2026, 8, 3)) == "Mon 3 Aug",
      TimerModel.dayAndDateText(for: on(2026, 8, 3)))
check("stays English on a ru_RU system",
      TimerModel.dayAndDateText(for: on(2026, 1, 1)) == "Thu 1 Jan",
      "system locale is \(Locale.current.identifier)")
check("months abbreviate to three letters",
      TimerModel.dayAndDateText(for: on(2026, 12, 25)) == "Fri 25 Dec",
      TimerModel.dayAndDateText(for: on(2026, 12, 25)))

// The width has to be bounded, because the header has no room to grow.
var widest = 0
for day in 0..<366 {
    widest = max(widest, TimerModel.dayAndDateText(for: on(2026, 1, 1)
        .addingTimeInterval(Double(day) * 86_400)).count)
}
check("never wider than 'Sun 23 Aug'", widest == 10, "\(widest) chars")

// Midday local time, so adding an hour cannot cross midnight and confuse the checks.
let midday = Calendar.current.startOfDay(for: Date()).addingTimeInterval(12 * 3600)

check("it is stable within a day",
      TimerModel.dayAndDateText(for: midday)
          == TimerModel.dayAndDateText(for: midday.addingTimeInterval(3600)))

// Seven consecutive days must produce seven distinct weekday names — catches a format
// that dropped the weekday field entirely.
var weekdays = Set<String>()
for day in 0..<7 {
    let text = TimerModel.dayAndDateText(for: midday.addingTimeInterval(Double(day) * 86_400))
    weekdays.insert(String(text.prefix(3)))
}
check("a week has seven distinct weekday names", weekdays.count == 7,
      weekdays.sorted().joined(separator: " "))

check("the model reports today", model.dateText == TimerModel.dayAndDateText(for: Date()),
      model.dateText)
check("the tooltip carries the year",
      model.longDateText.contains("\(Calendar.current.component(.year, from: Date()))"),
      model.longDateText)

summarize()
