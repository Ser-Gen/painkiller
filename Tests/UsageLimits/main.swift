// Covers the Claude usage readout, whose whole difficulty is that the numbers come from
// a cache the app does not control and cannot refresh.
//
// The case that motivated most of these checks was live in the real file while this was
// written: `seven_day` read 98% with a `resets_at` eight minutes in the past and a fetch
// 20 hours old. That figure described a week that had already ended, so it must be
// withdrawn rather than shown — the same rule DiskMonitor applies to a stale disk.
//
// Fixtures are written to a temp file and read back through PAINKILLER_USAGE_FILE. The
// suite must never read the real ~/.claude.json, whose contents change underneath it, and
// never writes UserDefaults: the monitor's storage is injected.
import AppKit
import Foundation

typealias Monitor = UsageMonitor
typealias Severity = UsageMonitor.Severity

let dir = URL(fileURLWithPath: NSTemporaryDirectory())
    .appendingPathComponent("painkiller-usage-\(getpid())")
try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
let fixture = dir.appendingPathComponent("claude.json")
defer { try? FileManager.default.removeItem(at: dir) }

func writeFixture(_ json: String) {
    try? json.write(to: fixture, atomically: true, encoding: .utf8)
    setenv("PAINKILLER_USAGE_FILE", fixture.path, 1)
}

/// The shape of the real file, with the interesting parts parameterised.
func document(fivePercent: String = "0", fiveResets: String = "null",
              sevenPercent: String = "98", sevenResets: String = "\"2026-09-20T13:59:59.747740+00:00\"",
              limits: String = """
              [{"kind":"session","percent":0,"severity":"normal","resets_at":null},
               {"kind":"weekly_all","percent":98,"severity":"critical","resets_at":null}]
              """,
              fetchedAtMs: Double = 1789494768888) -> String {
    """
    {"cachedUsageUtilization":{"fetchedAtMs":\(fetchedAtMs),"utilization":{
      "five_hour":{"utilization":\(fivePercent),"resets_at":\(fiveResets)},
      "seven_day":{"utilization":\(sevenPercent),"resets_at":\(sevenResets)},
      "seven_day_opus":null,
      "limits":\(limits)}}}
    """
}

func parsed(_ json: String) -> Monitor.Snapshot? {
    guard let data = json.data(using: .utf8),
          let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    else { return nil }
    return Monitor.parse(root)
}

// MARK: - Parsing the real shape

let real = parsed(document())
check("parses the real document", real != nil)
check("five-hour percentage", real?.fiveHour?.percent == 0)
check("seven-day percentage", real?.sevenDay?.percent == 98)
check("fetchedAtMs becomes a date",
      abs((real?.fetchedAt ?? Date()).timeIntervalSince1970 - 1789494768.888) < 0.01,
      "\(real?.fetchedAt as Any)")

// `resets_at: null` is the normal state of a window that has not started. Reading it as
// missing data would light a permanent warning.
check("a null reset time is not an error",
      real?.fiveHour != nil && real?.fiveHour?.resetsAt == nil)
check("a real reset time parses",
      real?.sevenDay?.resetsAt != nil, "\(real?.sevenDay?.resetsAt as Any)")

// Six fractional digits, which one ISO8601 formatter parses and the other rejects.
check("six-digit fractional seconds",
      Monitor.parseDate("2026-09-16T13:59:59.747740+00:00") != nil)
check("no fractional seconds", Monitor.parseDate("2026-09-16T13:59:59+00:00") != nil)
check("Z instead of an offset", Monitor.parseDate("2026-09-16T13:59:59Z") != nil)
check("both forms agree",
      Monitor.parseDate("2026-09-16T13:59:59.000000+00:00")
          == Monitor.parseDate("2026-09-16T13:59:59+00:00"))
check("junk is rejected", Monitor.parseDate("last Tuesday") == nil)

// MARK: - Severity comes from the file, never from the number

check("normal", Monitor.severity("normal") == .normal)
check("critical", Monitor.severity("critical") == .critical)
check("absent is unknown, not normal", Monitor.severity(nil) == .unknown,
      "unknown and fine are different claims")

// The middle token has not appeared in a real file yet, so anything unrecognised must
// land on yellow — the one answer that must never be given is "normal".
for token in ["warning", "elevated", "high", "", "SEVERE_ISH"] {
    check("unrecognised token '\(token)' is yellow, not green",
          Monitor.severity(token) == .middle, Monitor.severity(token) == .middle ? "" : token)
}
check("known tokens are case-insensitive", Monitor.severity("CRITICAL") == .critical)

// The percentage never gets a vote.
let calmButHigh = parsed(document(limits: """
    [{"kind":"weekly_all","percent":98,"severity":"normal","resets_at":null}]
    """))
check("98% with severity normal stays green",
      calmButHigh?.sevenDay?.severity == .normal,
      "the file classifies, not us")

let noLimits = parsed(document(limits: "[]"))
check("no matching limits entry is grey", noLimits?.sevenDay?.severity == .unknown)
check("and the percentage still renders", noLimits?.sevenDay?.percent == 98)

let renamedKind = parsed(document(limits: """
    [{"kind":"weekly_total","percent":98,"severity":"critical","resets_at":null}]
    """))
check("a renamed limit kind degrades to grey, it does not guess",
      renamedKind?.sevenDay?.severity == .unknown)

check("the raw token is kept for the tooltip",
      real?.sevenDay?.rawSeverity == "critical", "\(real?.sevenDay?.rawSeverity as Any)")

// Severity ordering: a status that merely went missing must not read as a worsening.
check("unknown sorts below normal", Severity.unknown < Severity.normal)
check("normal below middle", Severity.normal < Severity.middle)
check("middle below critical", Severity.middle < Severity.critical)

// MARK: - Malformed input

check("truncated JSON", parsed("{\"cachedUsageUtilization\":{") == nil)
check("empty object", parsed("{}") == nil)
check("no cachedUsageUtilization", parsed("{\"projects\":{}}") == nil)
check("no utilization", parsed("{\"cachedUsageUtilization\":{\"fetchedAtMs\":1}}") == nil)
check("no fetchedAtMs",
      parsed("{\"cachedUsageUtilization\":{\"utilization\":{\"five_hour\":{\"utilization\":1}}}}") == nil)
check("both windows renamed",
      parsed("""
      {"cachedUsageUtilization":{"fetchedAtMs":1,"utilization":{"5h":{"utilization":1}}}}
      """) == nil)

// One window renamed is not a total failure: the other still renders, and the missing one
// says so. Losing a readout we can still produce would be the worse outcome.
let halfRenamed = parsed("""
    {"cachedUsageUtilization":{"fetchedAtMs":1789494768888,"utilization":{
      "5_hour":{"utilization":10,"resets_at":null},
      "seven_day":{"utilization":98,"resets_at":null},
      "limits":[]}}}
    """)
check("one renamed window still yields the other", halfRenamed?.sevenDay?.percent == 98)
check("and reports the renamed one as missing", halfRenamed?.fiveHour == nil)

let stringPercent = parsed(document(sevenPercent: "\"98\""))
check("a string where a number was is not a number", stringPercent?.sevenDay == nil)
check("but the sibling window survives", stringPercent?.fiveHour?.percent == 0)

let nullWindow = parsed(document(sevenPercent: "0", sevenResets: "null",
                                 limits: "[]"))
check("a null sibling window is skipped, not fatal", nullWindow != nil)

// MARK: - Live / floor / expired

let now = Date()
func window(_ resetsIn: TimeInterval?, percent: Double = 50) -> Monitor.Window {
    Monitor.Window(percent: percent,
                   resetsAt: resetsIn.map { now.addingTimeInterval($0) },
                   severity: .normal, rawSeverity: "normal")
}

func reading(_ w: Monitor.Window?, fetchedAgo: TimeInterval) -> Monitor.Reading {
    Monitor.reading(for: w, fetchedAt: now.addingTimeInterval(-fetchedAgo), now: now)
}

check("fresh and open is live",
      reading(window(3600), fetchedAgo: 60) == .live(window(3600)))
check("a null reset time is never expired",
      reading(window(nil), fetchedAgo: 60) == .live(window(nil)),
      "an idle five-hour window is normal, not broken")
check("no window at all is missing", reading(nil, fetchedAgo: 60) == .missing)

if case .floor(_, let age) = reading(window(3600), fetchedAgo: 20 * 3600) {
    check("old but open is a floor, not a withdrawal", abs(age - 20 * 3600) < 1,
          "usage only rises within a window, so this is a true lower bound")
} else {
    check("old but open is a floor, not a withdrawal", false, "\(reading(window(3600), fetchedAgo: 20 * 3600))")
}

// The reported bug, stated as a rule.
if case .expired(_, let age) = reading(window(-8 * 60), fetchedAgo: 20 * 3600) {
    check("a rolled-over window is withdrawn", abs(age - 20 * 3600) < 1,
          "this is exactly the state the real file was in")
} else {
    check("a rolled-over window is withdrawn", false)
}
check("expiry beats freshness",
      { if case .expired = reading(window(-1), fetchedAgo: 1) { return true }; return false }(),
      "a figure for a closed window is wrong however recently it was read")

check("the floor boundary is the hour",
      { if case .live = reading(window(3600), fetchedAgo: Monitor.floorAfter - 1) { return true }
        return false }())
check("just past the hour is a floor",
      { if case .floor = reading(window(3600), fetchedAgo: Monitor.floorAfter + 1) { return true }
        return false }())

// MARK: - What the row says

func row(_ r: Monitor.Reading) -> Monitor.Row { Monitor.row(kind: .sevenDay, reading: r, now: now) }

let liveRow = row(reading(window(3600, percent: 41), fetchedAgo: 60))
check("a live row shows the number", liveRow.value == "41%", liveRow.value)
check("and when it resets", liveRow.detail?.hasPrefix("resets ") == true, "\(liveRow.detail as Any)")
check("and is not dimmed", liveRow.dimmed == false)

let floorRow = row(reading(window(3600, percent: 41), fetchedAgo: 20 * 3600))
check("a floor row keeps the number", floorRow.value == "41%")
// Reported: after an hour the reset time was replaced by "20h old". The age belongs in
// the tooltip; the row keeps saying when the window resets, and only fades.
check("a floor row keeps its reset time", floorRow.detail?.hasPrefix("resets ") == true,
      "\(floorRow.detail as Any)")
check("and never swaps it for an age", floorRow.detail?.contains("old") == false,
      "\(floorRow.detail as Any)")
check("a floor row reads the same as a live one, only faded",
      floorRow.value == liveRow.value && floorRow.detail == liveRow.detail
          && !liveRow.dimmed && floorRow.dimmed)
check("and dimmed", floorRow.dimmed)
check("a floor keeps its severity", floorRow.severity == .normal)

let expiredRow = row(reading(window(-60, percent: 98), fetchedAgo: 20 * 3600))
check("an expired row shows no number", expiredRow.value == "—",
      "never print a figure known to be wrong")
check("an expired row has no severity", expiredRow.severity == .unknown,
      "a colour must not outlive the data that justified it")
check("and carries no detail — its reset is already past", expiredRow.detail == nil,
      "\(expiredRow.detail as Any)")

let missingRow = row(.missing)
check("a missing row is a dash", missingRow.value == "—" && missingRow.severity == .unknown)

// MARK: - Formatting

check("whole percentages have no decimal", Monitor.percentText(98) == "98%")
check("zero", Monitor.percentText(0) == "0%")
check("a fraction survives", Monitor.percentText(98.5) == "98.5%", Monitor.percentText(98.5))

check("seconds", Monitor.ageText(30) == "30s")
check("minutes", Monitor.ageText(20 * 60) == "20m")
check("hours", Monitor.ageText(20 * 3600) == "20h")
check("days", Monitor.ageText(5 * 86_400) == "5d")
check("never negative", Monitor.ageText(-5) == "0s")

let today = Calendar.current.startOfDay(for: now).addingTimeInterval(17 * 3600)
check("a reset today is just the time", Monitor.resetText(today, now: today) == "17:00",
      Monitor.resetText(today, now: today))
let laterWeek = today.addingTimeInterval(4 * 86_400)
check("a reset further out carries the weekday",
      Monitor.resetText(laterWeek, now: today).count == 9,
      Monitor.resetText(laterWeek, now: today))
check("reset times stay English on a ru_RU system",
      Monitor.resetText(laterWeek, now: today).first?.isLetter == true,
      "system locale is \(Locale.current.identifier)")

// MARK: - Chime policy

var state = Monitor.ChimeState()
let key = now

check("the first observation is silent",
      Monitor.nextChime(severity: .critical, windowKey: key, state: &state) == nil,
      "launching into an already-critical week must say nothing")
check("it is remembered", state.announced == .critical)
check("no chatter at the same level",
      Monitor.nextChime(severity: .critical, windowKey: key, state: &state) == nil)

var climb = Monitor.ChimeState()
_ = Monitor.nextChime(severity: .normal, windowKey: key, state: &climb)   // adopt
check("normal to middle chimes",
      Monitor.nextChime(severity: .middle, windowKey: key, state: &climb) == .middle)
check("middle to critical chimes",
      Monitor.nextChime(severity: .critical, windowKey: key, state: &climb) == .critical)
check("critical back to normal is silent",
      Monitor.nextChime(severity: .normal, windowKey: key, state: &climb) == nil,
      "a window resetting at 03:00 must not beep at you")
check("and re-climbing chimes again",
      Monitor.nextChime(severity: .critical, windowKey: key, state: &climb) == .critical)

var vanishing = Monitor.ChimeState()
_ = Monitor.nextChime(severity: .normal, windowKey: key, state: &vanishing)
check("severity going missing is silent",
      Monitor.nextChime(severity: .unknown, windowKey: key, state: &vanishing) == nil,
      "unknown is not a worsening")

// A window that rolls over while the machine is asleep and comes back already critical
// still has to announce itself — which is why the baseline resets to normal rather than
// to whatever the new window currently reads.
var rollover = Monitor.ChimeState()
_ = Monitor.nextChime(severity: .critical, windowKey: key, state: &rollover)
let newKey = now.addingTimeInterval(7 * 86_400)
check("a fresh window at normal is silent",
      Monitor.nextChime(severity: .normal, windowKey: newKey, state: &rollover) == nil)

var asleep = Monitor.ChimeState()
_ = Monitor.nextChime(severity: .critical, windowKey: key, state: &asleep)
check("a new window that is already critical chimes",
      Monitor.nextChime(severity: .critical, windowKey: newKey, state: &asleep) == .critical,
      "the window changed, so this is news even though the level did not")

// MARK: - Last good, round-tripped

let snapshot = Monitor.Snapshot(fiveHour: window(nil, percent: 12),
                                sevenDay: window(3600, percent: 77),
                                fetchedAt: now)
let encoded = Monitor.encodeLastGood(snapshot, readAt: now)
check("last good encodes", encoded != nil)
let decoded = Monitor.decodeLastGood(encoded)
check("and round-trips", decoded?.snapshot == snapshot, "\(decoded?.snapshot as Any)")
check("with its read time", abs((decoded?.readAt ?? Date()).timeIntervalSince(now)) < 0.001)
check("garbage decodes to nothing", Monitor.decodeLastGood(Data([0x00, 0x01])) == nil)
check("absent decodes to nothing", Monitor.decodeLastGood(nil) == nil)

// MARK: - End to end, through the file

// Storage is injected, so the suite never touches the real preferences.
final class Box { var data: Data? }
let box = Box()

writeFixture(document(sevenPercent: "41",
                      sevenResets: "\"\(ISO8601DateFormatter().string(from: now.addingTimeInterval(3600)))\"",
                      limits: """
                      [{"kind":"weekly_all","percent":41,"severity":"normal","resets_at":null}]
                      """,
                      fetchedAtMs: now.timeIntervalSince1970 * 1000))

let monitor = Monitor(interval: 0.05,
                      loadLastGood: { box.data },
                      saveLastGood: { box.data = $0 })
RunLoop.main.run(until: Date().addingTimeInterval(0.2))

check("reads the fixture", monitor.snapshot?.sevenDay?.percent == 41,
      "\(monitor.snapshot?.sevenDay?.percent as Any)")
check("nothing is wrong", monitor.formatUnrecognised == false)
check("the row is live", monitor.row(.sevenDay).value == "41%")
check("launching into it is silent", monitor.chimeCount == 0)
check("it persisted the good reading", box.data != nil)

// Worsening, as the file would report it.
writeFixture(document(sevenPercent: "97",
                      sevenResets: "\"\(ISO8601DateFormatter().string(from: now.addingTimeInterval(3600)))\"",
                      limits: """
                      [{"kind":"weekly_all","percent":97,"severity":"critical","resets_at":null}]
                      """,
                      fetchedAtMs: now.timeIntervalSince1970 * 1000))
RunLoop.main.run(until: Date().addingTimeInterval(0.25))
check("a worsening severity chimes", monitor.chimeCount == 1, "\(monitor.chimeCount) chimes")
check("and holds there", monitor.row(.sevenDay).severity == .critical)

RunLoop.main.run(until: Date().addingTimeInterval(0.25))
check("an unchanged file does not chime again", monitor.chimeCount == 1,
      "\(monitor.chimeCount) chimes")

// The format changes under us.
writeFixture("{\"somethingElse\":true}")
RunLoop.main.run(until: Date().addingTimeInterval(0.25))
check("an unreadable format is reported", monitor.formatUnrecognised)
check("the last good reading is kept", monitor.snapshot?.sevenDay?.percent == 97)
check("and the banner says why",
      monitor.unavailableText?.contains("format not recognised") == true,
      "\(monitor.unavailableText as Any)")
check("the banner dates the reading",
      monitor.unavailableText?.contains("ago") == true, "\(monitor.unavailableText as Any)")
check("a format change never chimes", monitor.chimeCount == 1)

// Restored from storage on the next launch, without reading the real defaults.
let relaunched = Monitor(interval: 3600,
                         loadLastGood: { box.data },
                         saveLastGood: { box.data = $0 })
check("a relaunch restores the last good reading",
      relaunched.snapshot?.sevenDay?.percent == 97,
      "the LaunchAgent restarts this app at every login")
check("and still says the format is unrecognised", relaunched.formatUnrecognised)
check("an unreadable file is never called absent", relaunched.fileAbsent == false)

// A file that is gone entirely is NOT the same story: Claude Code may simply never have
// run here. No banner, and no claim that a format broke.
try? FileManager.default.removeItem(at: fixture)
RunLoop.main.run(until: Date().addingTimeInterval(0.25))
check("a missing file is not called a format problem", monitor.formatUnrecognised == false)
check("and is recorded as absent", monitor.fileAbsent)
check("it raises no banner at all", monitor.unavailableText == nil,
      "\(monitor.unavailableText as Any)")
check("the last good reading is still kept", monitor.snapshot?.sevenDay?.percent == 97)
check("and it never chimes", monitor.chimeCount == 1)

// A file that comes back is picked up again, and the absent flag clears.
writeFixture(document(sevenPercent: "41",
                      sevenResets: "\"\(ISO8601DateFormatter().string(from: now.addingTimeInterval(3600)))\"",
                      limits: """
                      [{"kind":"weekly_all","percent":41,"severity":"normal","resets_at":null}]
                      """,
                      fetchedAtMs: now.timeIntervalSince1970 * 1000))
RunLoop.main.run(until: Date().addingTimeInterval(0.25))
check("a returning file clears the absent flag", monitor.fileAbsent == false)
check("and the row reads it again", monitor.row(.sevenDay).value == "41%")

unsetenv("PAINKILLER_USAGE_FILE")

summarize()
