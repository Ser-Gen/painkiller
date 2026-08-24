// The disk monitor's decisions, exercised without a disk, a clock, or a speaker.
//
// The two behaviours most likely to regress into something obnoxious are checked
// explicitly: a machine that launches with an already-low disk must be *silent*, and a
// level hovering on a threshold must not chime over and over.
import AppKit
import Foundation

typealias Monitor = DiskMonitor
typealias Tier = DiskMonitor.Tier

let GB: Int64 = 1_000_000_000
func gb(_ n: Double) -> Int64 { Int64(n * Double(GB)) }

// MARK: - Tiers

check("plenty of space is ok", Monitor.tier(free: gb(200)) == .ok)
check("just above amber is ok", Monitor.tier(free: gb(8.1)) == .ok)
// The tiers are "under 8 GB" and "under 2 GB", so the boundary itself is still clear.
check("exactly at 8 GB is still ok", Monitor.tier(free: gb(8)) == .ok, "the rule is *under* 8")
check("one byte under 8 GB is amber", Monitor.tier(free: gb(8) - 1) == .amber)
check("today's 4 GB is amber", Monitor.tier(free: gb(4)) == .amber, "not red — by design")
check("just above red is amber", Monitor.tier(free: gb(2.1)) == .amber)
check("exactly at 2 GB is still amber", Monitor.tier(free: gb(2)) == .amber)
check("one byte under 2 GB is red", Monitor.tier(free: gb(2) - 1) == .red)
check("empty is red", Monitor.tier(free: 0) == .red)

// MARK: - Hysteresis

check("worsening registers at once",
      Monitor.settledTier(free: gb(7.9), announced: .ok) == .amber)
check("recovering a hair over the line does not clear it",
      Monitor.settledTier(free: gb(8.1), announced: .amber) == .amber)
check("recovering past the hysteresis clears it",
      Monitor.settledTier(free: gb(9.1), announced: .amber) == .ok)
check("red holds until a full GB of recovery",
      Monitor.settledTier(free: gb(2.5), announced: .red) == .red)
check("red steps down to amber, not to ok",
      Monitor.settledTier(free: gb(3.5), announced: .red) == .amber)
check("a big recovery can clear red entirely",
      Monitor.settledTier(free: gb(20), announced: .red) == .ok)

// MARK: - Drain rate

/// A synthetic window: `count` samples, `interval` apart, losing `perSample` bytes each.
func window(from start: Int64, count: Int, perSample: Int64,
            interval: TimeInterval = 10) -> [(date: Date, free: Int64)] {
    let base = Date(timeIntervalSince1970: 1_700_000_000)
    return (0..<count).map {
        (base.addingTimeInterval(Double($0) * interval), start - perSample * Int64($0))
    }
}

check("a single sample has no slope", Monitor.slopeBytesPerSecond(window(from: gb(4), count: 1, perSample: 0)) == 0)
check("a flat disk has no slope", Monitor.slopeBytesPerSecond(window(from: gb(4), count: 30, perSample: 0)) == 0)

// 100 MB per 10 s sample = 10 MB/s.
let draining = Monitor.slopeBytesPerSecond(window(from: gb(4), count: 30, perSample: 100_000_000))
check("drain rate is negative", draining < 0, String(format: "%.0f B/s", draining))
check("drain rate is 10 MB/s", abs(draining + 10_000_000) < 1000, String(format: "%.0f B/s", draining))

let filling = Monitor.slopeBytesPerSecond(window(from: gb(4), count: 30, perSample: -50_000_000))
check("freeing space reads positive", filling > 0)

// A short or thinly-populated window is not evidence of a trend.
check("too few samples is no trend",
      Monitor.slopeBytesPerSecond(window(from: gb(4), count: 3, perSample: 100_000_000)) == 0)
// A genuinely fast drain is reported however tightly the samples are spaced — the
// floor is on the *rate*, not on how long we have been watching.
check("a fast drain over a short span still counts",
      Monitor.slopeBytesPerSecond(window(from: gb(4), count: 10, perSample: 100_000_000,
                                         interval: 1)) < 0)

// Background churn must not be dressed up as a deadline. This is what produced a
// permanent "↓ 18m" on a disk that was not meaningfully draining.
let churn = Monitor.slopeBytesPerSecond(window(from: gb(4), count: 30, perSample: 1_000_000))
check("background churn reads as flat", churn == 0, String(format: "%.0f B/s", churn))
check("and so yields no deadline", Monitor.timeToEmpty(free: gb(4), slope: churn) == nil)

check("no deadline while flat", Monitor.timeToEmpty(free: gb(4), slope: 0) == nil)
check("no deadline while recovering", Monitor.timeToEmpty(free: gb(4), slope: 5_000_000) == nil)
if let tte = Monitor.timeToEmpty(free: gb(4), slope: -10_000_000) {
    check("4 GB at 10 MB/s is 400 s", abs(tte - 400) < 1, "\(Int(tte))s")
} else {
    check("4 GB at 10 MB/s is 400 s", false, "got nil")
}

// One anomalous sample must not manufacture a drain. Regression over the window, not
// first-versus-last, is what buys this.
var spiky = window(from: gb(50), count: 30, perSample: 0)
spiky[15].free -= gb(5)
let spikeSlope = Monitor.slopeBytesPerSecond(spiky)
check("a single dip barely moves the fit", abs(spikeSlope) < 2_000_000,
      String(format: "%.0f B/s", spikeSlope))

// MARK: - Chime policy

let t0 = Date(timeIntervalSince1970: 1_700_000_000)
func at(_ minutes: Double) -> Date { t0.addingTimeInterval(minutes * 60) }

// Launching into an already-bad disk must say nothing at all.
var state = Monitor.ChimeState()
check("launching into red is silent",
      Monitor.nextChime(free: gb(1), timeToEmpty: nil, micLive: false, now: t0, state: &state) == nil,
      "the user has not just learned anything")
check("but the tier is adopted", state.announcedTier == .red)
check("and the hourly clock starts now", state.lastReminder == t0)

state = Monitor.ChimeState()
check("launching into amber is silent",
      Monitor.nextChime(free: gb(4), timeToEmpty: nil, micLive: false, now: t0, state: &state) == nil)
check("amber does not start a reminder clock", state.lastReminder == nil)

// Crossing down into a tier announces itself, once.
state = Monitor.ChimeState()
_ = Monitor.nextChime(free: gb(50), timeToEmpty: nil, micLive: false, now: t0, state: &state)
check("healthy launch is silent",
      Monitor.nextChime(free: gb(50), timeToEmpty: nil, micLive: false, now: at(1), state: &state) == nil)
check("entering amber chimes",
      Monitor.nextChime(free: gb(7), timeToEmpty: nil, micLive: false, now: at(2), state: &state)
          == .enteredTier(.amber))
check("staying in amber is quiet",
      Monitor.nextChime(free: gb(6), timeToEmpty: nil, micLive: false, now: at(3), state: &state) == nil)
check("entering red chimes",
      Monitor.nextChime(free: gb(1.5), timeToEmpty: nil, micLive: false, now: at(4), state: &state)
          == .enteredTier(.red))

// Hovering on a boundary is the nagging failure mode. It must stay quiet.
state = Monitor.ChimeState()
_ = Monitor.nextChime(free: gb(50), timeToEmpty: nil, micLive: false, now: t0, state: &state)
check("first crossing chimes",
      Monitor.nextChime(free: gb(7.9), timeToEmpty: nil, micLive: false, now: at(1), state: &state) != nil)
var chatter = 0
for i in 2...20 {
    // Oscillating a hair either side of 8 GB.
    let free = i.isMultiple(of: 2) ? gb(8.1) : gb(7.9)
    if Monitor.nextChime(free: free, timeToEmpty: nil, micLive: false,
                         now: at(Double(i)), state: &state) != nil { chatter += 1 }
}
check("hovering on the threshold never chimes again", chatter == 0, "\(chatter) extra chimes")

// A real recovery re-arms it.
check("a full recovery clears the tier",
      Monitor.nextChime(free: gb(30), timeToEmpty: nil, micLive: false, now: at(30), state: &state) == nil)
check("and the tier can then announce itself again",
      Monitor.nextChime(free: gb(7), timeToEmpty: nil, micLive: false, now: at(31), state: &state)
          == .enteredTier(.amber))

// MARK: - Rate trip

// Gated below amber: a fast drop with plenty of headroom is somebody downloading
// something, not an emergency.
state = Monitor.ChimeState()
_ = Monitor.nextChime(free: gb(100), timeToEmpty: nil, micLive: false, now: t0, state: &state)
check("draining fast with headroom is ignored",
      Monitor.nextChime(free: gb(100), timeToEmpty: 300, micLive: false, now: at(1), state: &state) == nil,
      "still ok, so no trip")

state = Monitor.ChimeState()
_ = Monitor.nextChime(free: gb(4), timeToEmpty: nil, micLive: false, now: t0, state: &state)
check("a slow drain below amber is ignored",
      Monitor.nextChime(free: gb(4), timeToEmpty: 3600, micLive: false, now: at(1), state: &state) == nil,
      "an hour away is not urgent")
check("a fast drain below amber trips",
      Monitor.nextChime(free: gb(4), timeToEmpty: 600, micLive: false, now: at(2), state: &state) == .draining)
check("and does not repeat immediately",
      Monitor.nextChime(free: gb(4), timeToEmpty: 600, micLive: false, now: at(3), state: &state) == nil)
check("still quiet just before re-arming",
      Monitor.nextChime(free: gb(4), timeToEmpty: 600, micLive: false, now: at(16), state: &state) == nil)
check("re-arms after 15 minutes",
      Monitor.nextChime(free: gb(4), timeToEmpty: 600, micLive: false, now: at(18), state: &state) == .draining)

// MARK: - Hourly reminder, and the mic

state = Monitor.ChimeState()
_ = Monitor.nextChime(free: gb(1), timeToEmpty: nil, micLive: false, now: t0, state: &state)
check("no reminder before the hour is up",
      Monitor.nextChime(free: gb(1), timeToEmpty: nil, micLive: false, now: at(59), state: &state) == nil)
check("reminder at the hour",
      Monitor.nextChime(free: gb(1), timeToEmpty: nil, micLive: false, now: at(61), state: &state) == .reminder)

// The mic gate: deferred, not skipped.
check("no second reminder yet",
      Monitor.nextChime(free: gb(1), timeToEmpty: nil, micLive: false, now: at(90), state: &state) == nil)
check("a due reminder is held back during a call",
      Monitor.nextChime(free: gb(1), timeToEmpty: nil, micLive: true, now: at(125), state: &state) == nil,
      "must never beep into a meeting")
check("and lands as soon as the call ends",
      Monitor.nextChime(free: gb(1), timeToEmpty: nil, micLive: false, now: at(126), state: &state) == .reminder,
      "deferred, not lost")
check("amber gets no reminders at all",
      Monitor.nextChime(free: gb(4), timeToEmpty: nil, micLive: false, now: at(300), state: &state) == nil)

// MARK: - Formatting

check("small readings keep a decimal", Monitor.freeText(gb(4.14)) == "4.1 GB", Monitor.freeText(gb(4.14)))
check("large readings drop it", Monitor.freeText(gb(127.4)) == "127 GB", Monitor.freeText(gb(127.4)))
check("zero reads cleanly", Monitor.freeText(0) == "0.0 GB", Monitor.freeText(0))

// MARK: - Live reading

// The real sampler, against the real disk. Only that it produces something sane.
let live = Monitor.readFreeBytes()
check("reads the real volume", (live ?? 0) > 0, live.map(Monitor.freeText) ?? "READ FAILED")

setenv("PAINKILLER_DISK_FAKE", "1500000000", 1)
check("the test override takes effect", Monitor.readFreeBytes() == 1_500_000_000)
check("and drives the tier", Monitor.tier(free: Monitor.readFreeBytes() ?? -1) == .red)

// Zero free bytes is the loudest emergency this monitor exists to report. It must be a
// real reading, never confused with a failed one — collapsing the two is what let a
// stale number sit on screen indefinitely.
setenv("PAINKILLER_DISK_FAKE", "0", 1)
check("zero free is a reading, not a failure", Monitor.readFreeBytes() == 0)
check("and it reads as red", Monitor.tier(free: 0) == .red)
unsetenv("PAINKILLER_DISK_FAKE")

// MARK: - Staleness
//
// The regression this guards: the readout kept displaying a confident number and a live
// "↓ 18m" for 34 hours after sampling had stopped. Whatever stops the poller, the
// display must not claim to know something it doesn't.

setenv("PAINKILLER_DISK_FAKE", "4000000000", 1)

// A poller that will never fire again, so the single initial reading just ages.
let frozen = Monitor(interval: 3600, staleAfter: 0.2)
check("a fresh reading is not stale", frozen.isStale == false)
check("and shows a number", frozen.freeText == "4.0 GB", frozen.freeText)
check("and has a tier to show", frozen.displayTier == .amber)

RunLoop.main.run(until: Date().addingTimeInterval(0.4))

// Nothing published changed — only the clock moved. That is the whole point: the
// display stops making claims on its own, without needing the dead poller's help.
check("the reading goes stale on its own", frozen.isStale, "no timer had to notice")
check("the number is withdrawn", frozen.freeText == "—", frozen.freeText)
check("the projection is withdrawn", frozen.trendText == nil)
check("and the tier stops being displayable", frozen.displayTier == nil,
      "a red dot must not outlive the data that justified it")
check("but the last raw reading is retained", frozen.free == 4_000_000_000,
      "withdrawn from display, not forgotten")

// Recovery: a fresh sample must clear staleness again.
frozen.restartPolling()
check("sampling again clears it", frozen.isStale == false)
check("and the number comes back", frozen.freeText == "4.0 GB", frozen.freeText)
unsetenv("PAINKILLER_DISK_FAKE")

// MARK: - The sampling loop, end to end
//
// The pure policy above is only half the feature; this drives the real object through a
// simulated drain to prove the ring buffer, the regression and the publication actually
// connect. The 5-minute window is compressed into a second via the injectable interval.
//
// The simulated drain is anchored to the moment the spec is switched on, so this does
// not depend on how long the rest of the suite took to get here.
setenv("PAINKILLER_DISK_FAKE", "20000000000@10000000000", 1)   // 20 GB, draining 10 GB/s

let monitor = Monitor(interval: 0.02)
check("first sample lands immediately", monitor.free > 0, Monitor.freeText(monitor.free))
check("starts healthy", monitor.tier == .ok, "\(monitor.tier) at \(Monitor.freeText(monitor.free))")

var sawAmber = false
var sawRed = false
var sawProjection = false
let deadline = Date().addingTimeInterval(3.0)
while Date() < deadline {
    RunLoop.main.run(until: Date().addingTimeInterval(0.02))
    if monitor.tier == .amber { sawAmber = true }
    if monitor.tier == .red { sawRed = true }
    if monitor.trendText != nil { sawProjection = true }
    if sawRed { break }
}

check("free space falls as it drains", monitor.free < 20_000_000_000, Monitor.freeText(monitor.free))
check("a drain produces a deadline", monitor.timeToEmpty != nil)
check("the projection is displayable", sawProjection, monitor.trendText ?? "nil")
check("it passes through amber", sawAmber)
check("and reaches red", sawRed, "tier \(monitor.tier)")

// The wiring from sample → policy → speaker. Two tier crossings happened, and the drain
// was fast enough to trip the rate rule too, so it must have made noise at least twice.
// (PAINKILLER_SILENT keeps the suite quiet; the state machine still runs.)
check("the drain actually triggered chimes", monitor.chimeCount >= 2,
      "\(monitor.chimeCount) chimes")

unsetenv("PAINKILLER_DISK_FAKE")

summarize()
