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

summarize()
