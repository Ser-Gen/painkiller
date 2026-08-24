import AppKit
import Combine
import Foundation

/// Watches free space on the boot volume and says something when it gets tight — or
/// when it starts disappearing fast, which is the case worth catching early.
///
/// Thresholds are absolute, not proportional. On a disk that already sits at 1.6% free,
/// a percentage rule would latch on permanently and be trained away within a day.
///
/// Reads `volumeAvailableCapacityForImportantUsage` — the figure Finder reports, which
/// counts purgeable space the system would evict for you. It is more optimistic than
/// raw `volumeAvailableCapacity`, and it is the number that matches what the user sees
/// when they go looking. Sampling costs about 3 µs, so the polling here is free.
final class DiskMonitor: ObservableObject {

    enum Tier: Int, Comparable {
        case ok = 0, amber = 1, red = 2
        static func < (a: Tier, b: Tier) -> Bool { a.rawValue < b.rawValue }
    }

    /// Why a chime fired. Carried out of the pure policy so a test can assert on the
    /// reason rather than merely on "something made a noise".
    enum ChimeReason: Equatable { case enteredTier(Tier), draining, reminder }

    /// Everything the sound policy remembers between samples. A value type, so the whole
    /// policy can be exercised without a disk, a clock, or a speaker.
    struct ChimeState: Equatable {
        /// The worst tier already announced. Nil until the first sample is adopted,
        /// which is what makes launching into a low disk silent.
        var announcedTier: Tier?
        var lastRateChime: Date?
        var lastReminder: Date?
    }

    // MARK: - Policy constants

    /// Decimal GB, to match the units Finder and `df -h` report.
    static let amberThreshold: Int64 = 8_000_000_000
    static let redThreshold: Int64 = 2_000_000_000
    /// Recovery required before a tier can announce itself again. Without it, free
    /// space hovering either side of a threshold would chime every few seconds.
    static let hysteresis: Int64 = 1_000_000_000

    static let sampleInterval: TimeInterval = 10
    /// Trailing window the drain rate is fitted over. Long enough to ignore a single
    /// large file appearing, short enough to notice a runaway log within a minute.
    static let window: TimeInterval = 300
    /// A projected time-to-empty under this is "draining fast".
    static let tripTimeToEmpty: TimeInterval = 20 * 60
    static let rateRearm: TimeInterval = 15 * 60
    static let reminderInterval: TimeInterval = 60 * 60
    /// About two cycles of the alarm pattern — long enough to register, short enough
    /// not to be an alarm.
    static let chimeDuration: TimeInterval = 2.5
    /// Above this, a projection is technically true but useless; don't show it.
    static let projectionDisplayLimit: TimeInterval = 2 * 60 * 60
    /// A reading older than three sampling intervals is not presented as fact.
    static let defaultStaleAfter: TimeInterval = sampleInterval * 3
    /// Drains slower than this are treated as flat. Ordinary background churn — caches,
    /// logs, Spotlight — leaves a small persistent negative slope; dividing a nearly-full
    /// disk by it produces a confident-looking deadline that never arrives.
    static let minimumDrainRate: Double = 200_000   // 200 KB/s
    /// A slope fitted over fewer samples than this is noise. At the real interval this
    /// is 40 s of history, which is also what stops a projection appearing straight
    /// after a wake, when the sample history has just been discarded.
    static let minimumSamples = 5

    // MARK: - Published state

    @Published private(set) var free: Int64 = 0
    @Published private(set) var tier = Tier.ok
    /// Non-nil only while free space is actually trending down.
    @Published private(set) var timeToEmpty: TimeInterval?
    /// How many chimes have been triggered. Exists so a test can prove the sampling
    /// loop actually reaches the speaker, which the pure policy checks cannot show.
    private(set) var chimeCount = 0

    // MARK: - Wiring

    /// Mic state arrives as a closure rather than a reference to `MicController`, so the
    /// policy stays dependency-free and testable.
    private let isMicLive: () -> Bool
    /// The timer alarm and the disk chime share one synthesis path; never run both.
    private let isAlarmRinging: () -> Bool

    private var samples: [(date: Date, free: Int64)] = []
    private var chimeState = ChimeState()
    private var poller: Timer?
    private let interval: TimeInterval
    private let staleAfter: TimeInterval
    /// When the last *successful* reading landed. Nil until the first one arrives.
    private var lastSampleAt: Date?
    private let chimeSound = AlarmSound()
    private var chimeStop: Timer?

    /// `interval` and `staleAfter` are injectable purely so a test can compress a
    /// five-minute window into a second and age a reading without waiting 30 s for it;
    /// nothing in the app passes either.
    init(isMicLive: @escaping () -> Bool = { false },
         isAlarmRinging: @escaping () -> Bool = { false },
         interval: TimeInterval = DiskMonitor.sampleInterval,
         staleAfter: TimeInterval = DiskMonitor.defaultStaleAfter) {
        self.isMicLive = isMicLive
        self.isAlarmRinging = isAlarmRinging
        self.interval = interval
        self.staleAfter = staleAfter
        sample()
        armPoller()

        // Sleep/wake is the likeliest thing to disturb a timer that has to survive for
        // weeks, and this app is started at login and never quit. Re-arming on wake
        // makes the monitor self-healing rather than trusting one Timer forever.
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(didWake),
            name: NSWorkspace.didWakeNotification, object: nil)
    }

    deinit {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        poller?.invalidate()
        chimeStop?.invalidate()
    }

    @objc private func didWake() { restartPolling() }

    private func armPoller() {
        poller?.invalidate()
        // .common so sampling continues while a slider is being dragged, matching
        // TimerModel's ticker.
        let t = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            self?.sample()
        }
        RunLoop.main.add(t, forMode: .common)
        poller = t
    }

    // MARK: - Sampling

    /// The spec currently being simulated, and when it was first seen. A simulated
    /// drain measures from the moment it is switched on rather than from process
    /// launch, so it behaves the same however long the app has been running.
    private static var fakeOrigin: (spec: String, at: Date)?

    /// `PAINKILLER_DISK_FAKE` forces a reading, so the tiers, the projection and the chime
    /// can be exercised without having to actually fill a disk:
    ///
    ///   - `PAINKILLER_DISK_FAKE=1200000000`         pins free space at 1.2 GB
    ///   - `PAINKILLER_DISK_FAKE=20000000000@500000000`  starts at 20 GB and drains 500 MB/s
    ///
    /// The draining form is the only way to see the rate trip and the "↓ 18m" readout
    /// without waiting for a real runaway process.
    ///
    /// Nil means *the reading failed* — which is emphatically not the same as zero bytes
    /// free. Zero is the loudest emergency this monitor exists to report, so the two
    /// must never collapse into the same value. They previously did, and the guard that
    /// discarded "0" silently froze every published value indefinitely.
    static func readFreeBytes() -> Int64? {
        if let fake = ProcessInfo.processInfo.environment["PAINKILLER_DISK_FAKE"] {
            let parts = fake.split(separator: "@")
            if let start = Int64(parts.first ?? "") {
                guard parts.count == 2, let rate = Double(parts[1]) else { return start }
                if fakeOrigin?.spec != fake { fakeOrigin = (fake, Date()) }
                let elapsed = Date().timeIntervalSince(fakeOrigin?.at ?? Date())
                return max(0, start - Int64(rate * elapsed))
            }
        }
        let url = URL(fileURLWithPath: "/")
        guard let values = try? url.resourceValues(
                forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
              let bytes = values.volumeAvailableCapacityForImportantUsage
        else { return nil }
        return bytes
    }

    private func sample() {
        let now = Date()
        // A failed read leaves every published value alone and, crucially, leaves
        // `lastSampleAt` alone too — so `isStale` starts reporting "unknown" by itself
        // once the last good reading ages out. Failing to read is information; silently
        // continuing to show an old number is not.
        guard let bytes = Self.readFreeBytes() else { return }
        lastSampleAt = now

        samples.append((now, bytes))
        samples.removeAll { now.timeIntervalSince($0.date) > Self.window }

        free = bytes
        let slope = Self.slopeBytesPerSecond(samples)
        timeToEmpty = Self.timeToEmpty(free: bytes, slope: slope)

        let reason = Self.nextChime(free: bytes, timeToEmpty: timeToEmpty,
                                    micLive: isMicLive(), now: now, state: &chimeState)
        tier = chimeState.announcedTier ?? Self.tier(free: bytes)
        if reason != nil { chime() }
    }

    /// Discards the sample history and takes a fresh reading. Used on wake: a sample
    /// from before a ten-hour sleep paired with one from after it describes a drain that
    /// never happened, and the regression would happily report a deadline from it.
    func restartPolling() {
        samples.removeAll()
        timeToEmpty = nil
        sample()
        armPoller()
    }

    // MARK: - Pure policy
    //
    // Everything below is a static function over its arguments, following the
    // `blinkPhase` / `clamped` convention: the interesting decisions are testable
    // without a disk, a clock, or a speaker.

    static func tier(free: Int64) -> Tier {
        if free < redThreshold { return .red }
        if free < amberThreshold { return .amber }
        return .ok
    }

    /// A Schmitt trigger over `tier`. Getting worse registers immediately; getting
    /// better takes `hysteresis` of genuine recovery, so a level sitting on a boundary
    /// cannot oscillate.
    static func settledTier(free: Int64, announced: Tier) -> Tier {
        let raw = tier(free: free)
        guard raw < announced else { return raw }
        switch announced {
        case .red:
            guard free >= redThreshold + hysteresis else { return .red }
            return free >= amberThreshold + hysteresis ? .ok : .amber
        case .amber:
            return free >= amberThreshold + hysteresis ? .ok : .amber
        case .ok:
            return .ok
        }
    }

    /// Least-squares fit over the window. Negative while space is being consumed.
    /// Regression rather than first-versus-last so one anomalous sample cannot
    /// manufacture a drain that isn't happening.
    ///
    /// Returns 0 — meaning "no trend worth reporting" — unless the window is populated
    /// enough and the drain is faster than ordinary background churn. A projection is a
    /// strong claim, and it should take real evidence to make one.
    static func slopeBytesPerSecond(_ samples: [(date: Date, free: Int64)]) -> Double {
        guard samples.count >= minimumSamples else { return 0 }
        let origin = samples[0].date.timeIntervalSince1970
        let xs = samples.map { $0.date.timeIntervalSince1970 - origin }
        let ys = samples.map { Double($0.free) }
        let n = Double(samples.count)
        let meanX = xs.reduce(0, +) / n
        let meanY = ys.reduce(0, +) / n
        var numerator = 0.0
        var denominator = 0.0
        for i in xs.indices {
            let dx = xs[i] - meanX
            numerator += dx * (ys[i] - meanY)
            denominator += dx * dx
        }
        guard denominator > 0 else { return 0 }
        let slope = numerator / denominator
        return abs(slope) < minimumDrainRate ? 0 : slope
    }

    /// Nil unless space is actually falling — a flat or rising disk has no deadline.
    static func timeToEmpty(free: Int64, slope: Double) -> TimeInterval? {
        guard slope < 0 else { return nil }
        let seconds = Double(free) / -slope
        return seconds.isFinite ? seconds : nil
    }

    /// The whole sound policy, as one decision over the current reading and what has
    /// been announced so far. Mutates `state` so the caller cannot forget to.
    ///
    /// Three ways to make noise, in priority order:
    ///   1. stepping down into a worse tier — once, with hysteresis before it re-arms;
    ///   2. draining fast enough to run out within `tripTimeToEmpty`, but only once
    ///      already below amber, so a big download with plenty of headroom is ignored;
    ///   3. an hourly nudge while red.
    ///
    /// The first sample is *adopted silently*: launching with an already-low disk says
    /// nothing, because the user has not just learned anything. Only a change does.
    static func nextChime(free: Int64, timeToEmpty: TimeInterval?, micLive: Bool,
                          now: Date, state: inout ChimeState) -> ChimeReason? {
        let current = tier(free: free)

        guard let announced = state.announcedTier else {
            state.announcedTier = current
            // Start the hourly clock without ringing it, so an app launched into a red
            // disk waits a full hour before its first nudge.
            if current == .red { state.lastReminder = now }
            return nil
        }

        let settled = settledTier(free: free, announced: announced)
        state.announcedTier = settled

        if settled > announced {
            if settled == .red { state.lastReminder = now }
            return .enteredTier(settled)
        }

        if settled >= .amber, let projected = timeToEmpty, projected < tripTimeToEmpty {
            let due = state.lastRateChime.map {
                now.timeIntervalSince($0) >= rateRearm
            } ?? true
            if due {
                state.lastRateChime = now
                return .draining
            }
        }

        if settled == .red {
            let due = state.lastReminder.map {
                now.timeIntervalSince($0) >= reminderInterval
            } ?? true
            // Deferred, not skipped: `lastReminder` is left alone while the mic is in
            // use, so the nudge lands on the first sample after the call ends rather
            // than being lost for another hour.
            if due && !micLive {
                state.lastReminder = now
                return .reminder
            }
        }

        return nil
    }

    // MARK: - Sound

    /// Auditions the disk chime, so it can be judged without waiting for the disk to
    /// actually get into trouble. Mirrors `TimerModel.previewAlarm`.
    func previewChime() { chime() }

    /// Reuses the alarm's synthesis rather than adding a second waveform, but bounded to
    /// a couple of pattern cycles so it reads as a chime, not as an alarm going off.
    private func chime() {
        guard !isAlarmRinging() else { return }
        chimeCount += 1
        chimeStop?.invalidate()
        chimeSound.start()
        let stop = Timer(timeInterval: Self.chimeDuration, repeats: false) { [weak self] _ in
            self?.chimeSound.stop()
        }
        RunLoop.main.add(stop, forMode: .common)
        chimeStop = stop
    }

    // MARK: - Formatting

    /// One decimal below 10 GB, none above — "4.1 GB" is worth the character, "127.4 GB"
    /// is not.
    static func freeText(_ bytes: Int64) -> String {
        let gb = Double(bytes) / 1_000_000_000
        return gb < 10 ? String(format: "%.1f GB", gb) : String(format: "%.0f GB", gb)
    }

    /// True when no successful reading has landed recently.
    ///
    /// Computed against the clock rather than published from the poller, so that a
    /// poller which has stopped firing — for *any* reason, including one not yet
    /// understood — still cannot leave a confident number on screen. The view re-renders
    /// several times a second off `TimerModel`'s tick, so this is re-evaluated
    /// continuously without needing a timer of its own. That is the point: a watchdog
    /// driven by the thing it watches is no watchdog at all.
    var isStale: Bool {
        guard let lastSampleAt else { return true }
        return Date().timeIntervalSince(lastSampleAt) > staleAfter
    }

    /// "—" rather than a number the app can no longer stand behind.
    var freeText: String { isStale ? "—" : Self.freeText(free) }

    /// "↓ 18m" while a meaningful deadline exists, otherwise nothing. A projection of
    /// three days is technically true and completely useless — and a projection from a
    /// stale reading is worse than useless.
    var trendText: String? {
        guard !isStale, let timeToEmpty,
              timeToEmpty < Self.projectionDisplayLimit else { return nil }
        let minutes = Int((timeToEmpty / 60).rounded())
        return minutes < 60 ? "↓ \(minutes)m" : "↓ \(minutes / 60)h"
    }

    /// The tier to *display*: a stale reading has no tier, so a red dot cannot outlive
    /// the data that justified it.
    var displayTier: Tier? { isStale ? nil : tier }
}
