import AppKit
import Combine
import Foundation

/// Reads the Claude usage figures that Claude Code caches in `~/.claude.json` and shows
/// how much of the five-hour and seven-day allowance is spent.
///
/// This is a *follower*, not a client: the app never talks to any API. The numbers only
/// move when Claude Code itself refreshes its cache, which is why so much of this file is
/// about saying honestly how old a figure is.
///
/// Three facts about the file drive the design, and all three contradict the obvious
/// implementation:
///
/// - **The file's mtime is not the data's freshness.** Claude Code rewrites
///   `~/.claude.json` constantly for unrelated reasons — project history, feature caches
///   — while leaving `cachedUsageUtilization` untouched for a day at a time. Gating on
///   mtime would report a 20-hour-old figure as current. (It would also be slower: see
///   `pollInterval`.)
/// - **`resets_at: null` is normal.** A window that has not started has no reset time.
///   Treating null as missing would light a permanent warning on an idle five-hour window.
/// - **A window whose `resets_at` has passed is expired, not merely old.** Its percentage
///   describes a period that has ended, so it is withdrawn rather than shown — the same
///   rule `DiskMonitor` applies to a stale disk reading, for the same reason.
///
/// **Privacy.** `~/.claude.json` also holds the account, machine id and project history.
/// Only `cachedUsageUtilization` is read; nothing from the file is logged or transmitted.
final class UsageMonitor: ObservableObject {

    /// Status as the *file* reports it. We never classify a percentage ourselves: two
    /// status systems that can disagree is one too many.
    ///
    /// `unknown` sorts below `normal` deliberately, so that a status which merely went
    /// missing can never read as a worsening and set off the chime.
    enum Severity: Int, Comparable, Codable {
        case unknown = 0, normal = 1, middle = 2, critical = 3
        static func < (a: Severity, b: Severity) -> Bool { a.rawValue < b.rawValue }
    }

    enum Kind: String, CaseIterable {
        case fiveHour, sevenDay

        /// Short label for the row.
        var label: String { self == .fiveHour ? "5h" : "7d" }

        /// How `limits[]` names this window. If these ever stop matching, severity goes
        /// `unknown` (grey) rather than silently reading as `normal`.
        var limitKind: String { self == .fiveHour ? "session" : "weekly_all" }
    }

    struct Window: Equatable, Codable {
        let percent: Double
        /// Nil is the normal state of a window that has not started.
        let resetsAt: Date?
        let severity: Severity
        /// The token exactly as written. Surfaced in the tooltip so that the first time
        /// an unrecognised status appears, its real name is visible rather than guessed.
        let rawSeverity: String?
    }

    struct Snapshot: Equatable, Codable {
        let fiveHour: Window?
        let sevenDay: Window?
        /// From `fetchedAtMs` — when Claude Code last talked to the server, which is the
        /// only meaningful age for this data.
        let fetchedAt: Date

        func window(_ kind: Kind) -> Window? { kind == .fiveHour ? fiveHour : sevenDay }
    }

    /// How much a figure can still be trusted to say.
    enum Reading: Equatable {
        /// Fresh enough to act on — the only state that may chime.
        case live(Window)
        /// Old, but its window is still open. Usage only rises within a window, so this
        /// is a true *lower bound* rather than a lie: shown faded, its age in the tooltip.
        case floor(Window, age: TimeInterval)
        /// The window closed before this was read. The number describes a period that has
        /// ended, so it is withdrawn.
        case expired(Window, age: TimeInterval)
        /// No such window in the file.
        case missing
    }

    /// What the chime policy remembers per window. A value type, so the whole policy can
    /// be exercised without a file, a clock or a speaker.
    struct ChimeState: Equatable {
        /// Nil until the first observation is adopted, which is what makes launching into
        /// an already-critical week silent.
        var announced: Severity?
        /// Which window the announcement belongs to, identified by its reset time.
        var windowKey: Date?
    }

    /// One rendered row, decided entirely by the pure formatter below.
    struct Row: Equatable {
        let label: String
        let value: String
        let detail: String?
        let severity: Severity
        let dimmed: Bool
    }

    // MARK: - Policy constants

    /// 30 s. A poll costs ~0.5 ms (read + full JSON parse of ~60 KB), so this is a
    /// 0.002% duty cycle. Notably, `stat`-ing the file for its mtime measured *slower*
    /// than reading it outright — 20 µs against 14 µs — so there is nothing to gain by
    /// checking before reading, on top of mtime being the wrong signal anyway.
    static let pollInterval: TimeInterval = 30

    /// Beyond this a still-open window is shown faded, as a floor rather
    /// than as a current figure.
    static let floorAfter: TimeInterval = 60 * 60

    /// How long a remembered figure may stand in for a file we can no longer parse. Past
    /// this the number is dropped entirely: a days-old figure presented as "last good" is
    /// its own kind of lie.
    static let lastGoodMaxAge: TimeInterval = 48 * 60 * 60

    // MARK: - Published state

    /// The most recent successfully parsed snapshot — from the file, or restored from
    /// Prefs at launch so a format change does not start with a blank row.
    @Published private(set) var snapshot: Snapshot?
    /// When `snapshot` was read off disk (not `fetchedAt`, which is the server's clock).
    @Published private(set) var lastGoodAt: Date?
    /// True when the file is present but its shape is not recognised.
    @Published private(set) var formatUnrecognised = false
    /// True when there is no file at all. Distinct from `formatUnrecognised`: it is not a
    /// fault, so it produces no banner.
    @Published private(set) var fileAbsent = false

    /// Test seam, as in `DiskMonitor`.
    private(set) var chimeCount = 0

    private let isAlarmRinging: () -> Bool
    private let interval: TimeInterval
    private let loadLastGood: () -> Data?
    private let saveLastGood: (Data?) -> Void
    private let chimeSound = AlarmSound()
    private var chimeStop: Timer?
    private var poller: Timer?
    private var chimeStates: [Kind: ChimeState] = [:]

    /// `interval` is injectable purely so a test can drive the loop in a second, and the
    /// two storage closures so a test can exercise the last-good path without writing the
    /// user's real preferences. Nothing in the app passes any of them. Closures rather
    /// than a protocol, matching how `DiskMonitor` takes its mic and alarm predicates.
    init(isAlarmRinging: @escaping () -> Bool = { false },
         interval: TimeInterval = UsageMonitor.pollInterval,
         loadLastGood: @escaping () -> Data? = { Prefs.usageLastGood },
         saveLastGood: @escaping (Data?) -> Void = { Prefs.usageLastGood = $0 }) {
        self.isAlarmRinging = isAlarmRinging
        self.interval = interval
        self.loadLastGood = loadLastGood
        self.saveLastGood = saveLastGood

        restoreLastGood()
        poll()
        armPoller()

        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(didWake),
            name: NSWorkspace.didWakeNotification, object: nil)
    }

    deinit {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        poller?.invalidate()
        chimeStop?.invalidate()
    }

    @objc private func didWake() { poll(); armPoller() }

    private func armPoller() {
        poller?.invalidate()
        // .common so polling continues while the duration slider is being dragged,
        // matching TimerModel's ticker.
        let t = Timer(timeInterval: interval, repeats: true) { [weak self] _ in self?.poll() }
        RunLoop.main.add(t, forMode: .common)
        poller = t
    }

    // MARK: - Polling

    func poll() {
        switch Self.read() {
        case .absent:
            // Say nothing. Keep whatever we last parsed — if Claude Code is reinstalled or
            // the file is being rewritten, the reading comes back on the next poll — but
            // do not dress an absent file up as a fault.
            fileAbsent = true
            formatUnrecognised = false
        case .unreadable:
            // Keep whatever we last parsed; it is now the "last good" figure, and the row
            // says plainly that the format was not recognised rather than pretending the
            // old number is current.
            fileAbsent = false
            formatUnrecognised = true
        case .parsed(let parsed):
            fileAbsent = false
            formatUnrecognised = false
            let now = Date()
            snapshot = parsed
            lastGoodAt = now
            saveLastGood(Self.encodeLastGood(parsed, readAt: now))
            announce(parsed, now: now)
        }
    }

    /// Chimes when a window's severity gets worse. Only `live` readings can chime: a
    /// figure that is hours old is not an event, and severity cannot change without a
    /// refresh, which makes the reading live again anyway.
    private func announce(_ snapshot: Snapshot, now: Date) {
        var worst: Severity?
        for kind in Kind.allCases {
            var state = chimeStates[kind] ?? ChimeState()
            let window = snapshot.window(kind)
            guard case .live(let live) = Self.reading(for: window,
                                                      fetchedAt: snapshot.fetchedAt,
                                                      now: now) else {
                // Not actionable: leave this window's memory untouched, so that when a
                // fresh reading does arrive it is compared against the last thing we
                // actually announced rather than against a gap.
                continue
            }
            if let raised = Self.nextChime(severity: live.severity,
                                           windowKey: live.resetsAt, state: &state) {
                worst = max(worst ?? raised, raised)
            }
            chimeStates[kind] = state
        }
        if worst != nil { chime() }
    }

    /// Auditions the chime, so it can be judged without waiting for a limit to move.
    /// Mirrors `DiskMonitor.previewChime`.
    func previewChime() { chime() }

    /// Reuses the alarm's synthesis rather than adding a third waveform, bounded to a
    /// couple of pattern cycles so it reads as a chime rather than an alarm.
    private func chime() {
        guard !isAlarmRinging() else { return }
        chimeCount += 1
        chimeStop?.invalidate()
        chimeSound.start()
        let stop = Timer(timeInterval: DiskMonitor.chimeDuration, repeats: false) { [weak self] _ in
            self?.chimeSound.stop()
        }
        RunLoop.main.add(stop, forMode: .common)
        chimeStop = stop
    }

    // MARK: - Source

    /// `PAINKILLER_USAGE_FILE` overrides the source file. This is the `PAINKILLER_DISK_FAKE`
    /// of this feature and the only practical way to exercise any of it: tests must never
    /// read the real `~/.claude.json`, whose contents change under them.
    static func sourceURL() -> URL {
        if let override = ProcessInfo.processInfo.environment["PAINKILLER_USAGE_FILE"] {
            return URL(fileURLWithPath: (override as NSString).expandingTildeInPath)
        }
        return URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".claude.json")
    }

    /// What one read of the source file found.
    enum ReadResult: Equatable {
        /// Parsed into a usable snapshot.
        case parsed(Snapshot)
        /// Nothing at the path. Not an error: Claude Code may never have run here, and a
        /// sentence about a file the user was never told about is noise, not information.
        case absent
        /// Present but unreadable or not shaped the way we expect — a real regression,
        /// worth naming.
        case unreadable
    }

    /// Distinguishes an absent file from a broken one. Collapsing the two once made a
    /// machine that had simply never run Claude Code announce "file format not
    /// recognised", which names a fault that does not exist and hides the real one when
    /// it does.
    static func read() -> ReadResult {
        let url = sourceURL()
        guard FileManager.default.fileExists(atPath: url.path) else { return .absent }
        guard let data = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let snapshot = parse(root)
        else { return .unreadable }
        return .parsed(snapshot)
    }

    // MARK: - Pure parsing
    //
    // Everything below is a static function over its arguments, following the
    // `blinkPhase` / `DiskMonitor` convention: the interesting decisions are testable
    // without a file, a clock or a speaker.

    /// Nil when the shape is unrecognisable. A *single* missing window is not a failure —
    /// if one key is renamed the other still renders, and the missing one says so.
    static func parse(_ root: [String: Any]) -> Snapshot? {
        guard let cached = root["cachedUsageUtilization"] as? [String: Any],
              let utilization = cached["utilization"] as? [String: Any],
              let fetchedMs = cached["fetchedAtMs"] as? Double
        else { return nil }

        let severities = severityByKind(utilization["limits"])
        let five = window(utilization["five_hour"], severity: severities[Kind.fiveHour.limitKind])
        let seven = window(utilization["seven_day"], severity: severities[Kind.sevenDay.limitKind])
        guard five != nil || seven != nil else { return nil }

        return Snapshot(fiveHour: five, sevenDay: seven,
                        fetchedAt: Date(timeIntervalSince1970: fetchedMs / 1000))
    }

    private static func window(_ raw: Any?, severity raw2: String?) -> Window? {
        // A null entry is how the file says "this window does not apply to you" — common
        // for the per-model windows — so it is missing, not malformed.
        guard let dict = raw as? [String: Any],
              let percent = dict["utilization"] as? Double else { return nil }
        return Window(percent: percent,
                      resetsAt: (dict["resets_at"] as? String).flatMap(parseDate),
                      severity: severity(raw2),
                      rawSeverity: raw2)
    }

    private static func severityByKind(_ raw: Any?) -> [String: String] {
        guard let limits = raw as? [[String: Any]] else { return [:] }
        return limits.reduce(into: [:]) { out, limit in
            if let kind = limit["kind"] as? String, let severity = limit["severity"] as? String {
                out[kind] = severity
            }
        }
    }

    /// The file's own classification. An unrecognised token maps to `middle` — yellow —
    /// because the one answer that must never be given for an unknown status is "normal".
    /// The middle token has not yet appeared in a real file, so it is handled generically
    /// and its raw name is shown in the tooltip when it does.
    static func severity(_ raw: String?) -> Severity {
        guard let raw else { return .unknown }
        switch raw.lowercased() {
        case "normal", "ok", "none": return .normal
        case "critical", "severe", "exceeded": return .critical
        default: return .middle
        }
    }

    /// Both formatters are needed: `.withFractionalSeconds` parses the six-digit form the
    /// file actually uses and *rejects* a timestamp without a fraction, while the plain
    /// one does the reverse. Measured against both forms, not assumed.
    private static let isoFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let isoPlain: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    static func parseDate(_ text: String) -> Date? {
        isoFractional.date(from: text) ?? isoPlain.date(from: text)
    }

    // MARK: - Pure policy

    static func reading(for window: Window?, fetchedAt: Date, now: Date) -> Reading {
        guard let window else { return .missing }
        let age = now.timeIntervalSince(fetchedAt)
        // A closed window first: an expired figure is wrong regardless of how fresh the
        // read was.
        if let resetsAt = window.resetsAt, resetsAt <= now { return .expired(window, age: age) }
        return age > floorAfter ? .floor(window, age: age) : .live(window)
    }

    /// Returns the severity to announce, or nil for silence.
    ///
    /// Two silences are deliberate. The first observation of all is adopted without a
    /// sound, so launching into an already-critical week says nothing — only a *change*
    /// is news. And a new window resets the baseline to `normal` rather than to whatever
    /// it currently reads, so a window that rolls over while the machine is asleep and
    /// comes back already critical still announces itself.
    ///
    /// Chatter is structurally impossible rather than damped: within a window a
    /// percentage only rises, and at a rollover it drops to zero — a downgrade, which is
    /// silent.
    static func nextChime(severity: Severity, windowKey: Date?,
                          state: inout ChimeState) -> Severity? {
        defer { state.announced = severity; state.windowKey = windowKey }
        guard let announced = state.announced else { return nil }
        let baseline = state.windowKey == windowKey ? announced : .normal
        return severity > baseline ? severity : nil
    }

    // MARK: - Last good

    static func encodeLastGood(_ snapshot: Snapshot, readAt: Date) -> Data? {
        try? JSONEncoder().encode(Stored(snapshot: snapshot, readAt: readAt))
    }

    static func decodeLastGood(_ data: Data?) -> (snapshot: Snapshot, readAt: Date)? {
        guard let data, let stored = try? JSONDecoder().decode(Stored.self, from: data)
        else { return nil }
        return (stored.snapshot, stored.readAt)
    }

    private struct Stored: Codable {
        let snapshot: Snapshot
        let readAt: Date
    }

    private func restoreLastGood() {
        guard let (stored, readAt) = Self.decodeLastGood(loadLastGood()) else { return }
        snapshot = stored
        lastGoodAt = readAt
    }

    // MARK: - Display
    //
    // Computed against the clock at render time rather than published from the poller, so
    // that a poller which has stopped firing — for any reason, including one not yet
    // understood — cannot leave a confident number on screen. The view re-renders several
    // times a second off TimerModel's tick, so these re-evaluate continuously.

    func reading(_ kind: Kind) -> Reading {
        guard let snapshot else { return .missing }
        return Self.reading(for: snapshot.window(kind),
                            fetchedAt: snapshot.fetchedAt, now: Date())
    }

    func row(_ kind: Kind) -> Row {
        Self.row(kind: kind, reading: reading(kind), now: Date())
    }

    /// True when the remembered figure has outlived its usefulness as a stand-in.
    var lastGoodExpired: Bool {
        guard let lastGoodAt else { return true }
        return Date().timeIntervalSince(lastGoodAt) > Self.lastGoodMaxAge
    }

    /// Nil when there is nothing wrong worth a banner.
    var unavailableText: String? {
        guard formatUnrecognised else { return nil }
        guard !lastGoodExpired, let lastGoodAt else {
            return "Usage unavailable — file format not recognised"
        }
        return "Usage unavailable — file format not recognised; showing the last reading, "
            + "taken \(Self.ageText(Date().timeIntervalSince(lastGoodAt))) ago"
    }

    static func row(kind: Kind, reading: Reading, now: Date) -> Row {
        switch reading {
        case .live(let w):
            return Row(label: kind.label, value: percentText(w.percent),
                       detail: resetDetail(w, now: now), severity: w.severity, dimmed: false)
        case .floor(let w, _):
            // Same row as a live one, only faded. The reset time is what the row is for;
            // how old the figure is belongs in the tooltip, where hovering answers "can I
            // trust this?" without evicting the one thing the row exists to say.
            return Row(label: kind.label, value: percentText(w.percent),
                       detail: resetDetail(w, now: now), severity: w.severity, dimmed: true)
        case .expired:
            // Withdrawn: the percentage described a window that has since closed, and its
            // reset time is in the past, so there is nothing left worth printing. The
            // tooltip says why.
            return Row(label: kind.label, value: "—", detail: nil,
                       severity: .unknown, dimmed: true)
        case .missing:
            return Row(label: kind.label, value: "—", detail: nil,
                       severity: .unknown, dimmed: true)
        }
    }

    private static func resetDetail(_ w: Window, now: Date) -> String? {
        w.resetsAt.map { "resets \(resetText($0, now: now))" }
    }

    // MARK: - Formatting

    static func percentText(_ percent: Double) -> String {
        percent == percent.rounded()
            ? String(format: "%.0f%%", percent)
            : String(format: "%.1f%%", percent)
    }

    /// Coarse on purpose: the point is the order of magnitude, not the precision.
    static func ageText(_ age: TimeInterval) -> String {
        let seconds = max(0, Int(age.rounded()))
        if seconds < 90 { return "\(seconds)s" }
        if seconds < 90 * 60 { return "\(Int((age / 60).rounded()))m" }
        if seconds < 48 * 3600 { return "\(Int((age / 3600).rounded()))h" }
        return "\(Int((age / 86_400).rounded()))d"
    }

    /// `HH:mm` when the reset falls today, `EEE HH:mm` when it is further out. Pinned to
    /// English like the header date, so the row's width stays predictable.
    static func resetText(_ date: Date, now: Date) -> String {
        Calendar.current.isDate(date, inSameDayAs: now)
            ? timeOnly.string(from: date)
            : dayAndTime.string(from: date)
    }

    private static let timeOnly: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm"
        return f
    }()

    private static let dayAndTime: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "EEE HH:mm"
        return f
    }()
}
