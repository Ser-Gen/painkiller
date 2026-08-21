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

summarize()
