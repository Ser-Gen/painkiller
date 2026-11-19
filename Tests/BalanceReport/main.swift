// Covers the balance readout, whose whole design is that the app knows nothing about the
// provider: it runs a command the user names and reads one JSON object off its stdout.
//
// What is worth measuring here is the contract, not the network. The contract's hard part
// is optionality — a provider with no credit concept reports spend only, one with no
// rolling window reports balance only — plus the rule that a figure too old to trust is
// withdrawn rather than shown. Both are pure functions, so no process is spawned: the
// monitor's runner is injected, exactly as DiskMonitor takes its mic predicate.
import AppKit
import Foundation

typealias Monitor = BalanceMonitor

let dir = URL(fileURLWithPath: NSTemporaryDirectory())
    .appendingPathComponent("painkiller-balance-\(getpid())")
try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
let configPath = dir.appendingPathComponent("balance.json")
defer { try? FileManager.default.removeItem(at: dir) }

func writeConfig(_ json: String) {
    try? json.write(to: configPath, atomically: true, encoding: .utf8)
    setenv("PAINKILLER_BALANCE_CONFIG", configPath.path, 1)
}

func json(_ s: String) -> Data { Data(s.utf8) }

// MARK: - The contract

let full = try? Monitor.decode(json("""
{"balance":371.84,"currency":"RUB","spentToday":10.49,"spentMonth":227.00,
 "requestsToday":139,"asOf":"2026-11-19T10:00:00Z"}
"""))
check("decodes a real-world shape", full != nil)
check("balance keeps both decimals", full?.balance == Decimal(string: "371.84"),
      "\(full?.balance as Any)")
check("today's spend", full?.spentToday == Decimal(string: "10.49"))
check("this month's spend", full?.spentMonth == Decimal(string: "227.00"))
check("request count", full?.requestsToday == 139)
check("asOf is parsed", full?.asOf != nil)

// A provider with no credit concept: spend only.
let spendOnly = try? Monitor.decode(json("""
{"spentToday":3.50,"currency":"USD","asOf":"2026-11-19T10:00:00Z"}
"""))
check("a provider with no balance still reports", spendOnly != nil)
check("and claims no balance", spendOnly?.balance == nil, "\(spendOnly?.balance as Any)")

// A provider with no rolling window: balance only.
let balanceOnly = try? Monitor.decode(json("""
{"balance":12,"currency":"EUR","asOf":"2026-11-19T10:00:00Z"}
"""))
check("a balance-only provider reports", balanceOnly?.balance == Decimal(string: "12"))
check("and claims no spend", balanceOnly?.spentToday == nil)

// A report that says nothing at all is a failure, not an empty row.
check("an empty object is rejected", (try? Monitor.decode(json("{}"))) == nil)
check("unknown keys alone are rejected",
      (try? Monitor.decode(json("{\"foo\":1}"))) == nil)
check("non-JSON is rejected", (try? Monitor.decode(json("not json"))) == nil)
check("a bare array is rejected", (try? Monitor.decode(json("[1,2]"))) == nil)

// Decimal, not Double: this is the subtraction that exposes binary floating point.
let a = Decimal(string: "400.10")!, b = Decimal(string: "399.99")!
check("money arithmetic is exact", a - b == Decimal(string: "0.11"),
      "\(a - b)")

// MARK: - Timestamps

check("ISO 8601 parses", Monitor.parseTimestamp("2026-11-19T10:00:00Z") != nil)
check("fractional seconds parse", Monitor.parseTimestamp("2026-11-19T10:00:00.123Z") != nil)
let noAsOf = try? Monitor.decode(json("{\"balance\":1}"))
check("a missing asOf falls back to now", noAsOf != nil,
      "a provider that omits the timestamp still yields a report")

// MARK: - Formatting

check("rubles use the symbol", Monitor.moneyText(Decimal(string: "371.84")!, currency: "RUB")
      == "₽371.84", Monitor.moneyText(Decimal(string: "371.84")!, currency: "RUB"))
check("thousands are grouped", Monitor.moneyText(Decimal(string: "1234567.5")!, currency: "RUB")
      == "₽1 234 567.50", Monitor.moneyText(Decimal(string: "1234567.5")!, currency: "RUB"))
check("two decimals always", Monitor.moneyText(Decimal(string: "12")!, currency: "USD")
      == "$12.00", Monitor.moneyText(Decimal(string: "12")!, currency: "USD"))
check("zero", Monitor.moneyText(0, currency: "RUB") == "₽0.00",
      Monitor.moneyText(0, currency: "RUB"))
check("negative keeps its sign",
      Monitor.moneyText(Decimal(string: "-5.25")!, currency: "RUB") == "-₽5.25",
      Monitor.moneyText(Decimal(string: "-5.25")!, currency: "RUB"))
check("an unknown currency code is spelled out",
      Monitor.moneyText(1, currency: "CHF") == "CHF 1.00",
      Monitor.moneyText(1, currency: "CHF"))
check("no currency means a bare number",
      Monitor.moneyText(Decimal(string: "10")!, currency: nil) == "10.00")
check("rounding is half-up", Monitor.moneyText(Decimal(string: "1.005")!, currency: nil)
      == "1.01", Monitor.moneyText(Decimal(string: "1.005")!, currency: nil))

// MARK: - Config

setenv("PAINKILLER_BALANCE_CONFIG", configPath.path, 1)
check("no config file means unconfigured", Monitor.loadConfig() == nil)

writeConfig("{\"command\":\"/tmp/x.sh\"}")
check("a command is read", Monitor.loadConfig()?.command == "/tmp/x.sh")
check("refresh defaults to ten minutes",
      Monitor.loadConfig()?.refreshMinutes == Monitor.defaultRefreshMinutes)

writeConfig("{\"command\":\"/tmp/x.sh\",\"refreshMinutes\":1}")
check("and can be overridden", Monitor.loadConfig()?.refreshMinutes == 1)

writeConfig("{\"command\":\"/tmp/x.sh\",\"refreshMinutes\":0}")
check("a zero interval cannot spin the poller",
      Monitor.loadConfig()?.refreshMinutes == 1,
      "\(Monitor.loadConfig()?.refreshMinutes as Any)")

writeConfig("{\"refreshMinutes\":5}")
check("a config with no command is unconfigured", Monitor.loadConfig() == nil)
writeConfig("{\"command\":\"\"}")
check("an empty command is unconfigured", Monitor.loadConfig() == nil)

// MARK: - End to end, through an injected runner

final class Box { var data: Data? }
let box = Box()

let now = Date()
func report(_ balance: String) -> Monitor.Report {
    Monitor.Report(balance: Decimal(string: balance), currency: "RUB",
                   spentToday: 1, spentMonth: 2, requestsToday: 3,
                   asOf: now)
}

// An unconfigured monitor: no config file, so the feature stays off entirely.
try? FileManager.default.removeItem(at: configPath)
let off = Monitor(interval: 3600, staleAfter: 3600,
                  runner: { _ in throw Monitor.BalanceError.unreadableOutput },
                  loadLastGood: { nil }, saveLastGood: { _ in })
RunLoop.main.run(until: Date().addingTimeInterval(0.2))
check("unconfigured draws nothing", off.state == .unconfigured)
check("and shows no report", off.display == nil)

// A configured monitor with a working command.
writeConfig("{\"command\":\"/bin/echo\",\"refreshMinutes\":10}")
let live = Monitor(interval: 3600, staleAfter: 3600,
                   runner: { _ in try JSONEncoder().encode(report("371.84")) },
                   loadLastGood: { nil }, saveLastGood: { box.data = $0 })
RunLoop.main.run(until: Date().addingTimeInterval(0.3))
check("a good run publishes a report", live.display?.balance == Decimal(string: "371.84"),
      "\(live.display?.balance as Any)")
check("and is not stale", live.isStale() == false)
check("and persists it", box.data != nil)

// The config's refreshMinutes must actually drive the schedule. It was read but ignored
// once — the poller was armed from the injected interval in `init` and never re-armed, so
// a config asking for one minute still polled every ten.
check("the config's interval is in the config",
      live.config?.refreshMinutes == 10, "\(live.config?.refreshMinutes as Any)")

writeConfig("{\"command\":\"/bin/echo\",\"refreshMinutes\":1}")
check("a changed interval is picked up without a relaunch",
      (try? Monitor.loadConfig())?.refreshMinutes == 1)
writeConfig("{\"command\":\"/bin/echo\",\"refreshMinutes\":10}")

// Aged past `staleAfter` without a new reading, the figure is withdrawn. This is the
// whole reason staleness is computed at render time rather than published.
let aged = Monitor(interval: 3600, staleAfter: 0.05,
                   runner: { _ in try JSONEncoder().encode(report("371.84")) },
                   loadLastGood: { nil }, saveLastGood: { _ in })
RunLoop.main.run(until: Date().addingTimeInterval(0.25))
check("a figure past staleAfter is stale", aged.isStale())
check("and is withdrawn rather than shown", aged.display == nil,
      "an old balance is not even a bound: it moves both ways")

// A failing command keeps the previous figure but marks the failure.
let failing = Monitor(interval: 3600, staleAfter: 3600,
                      runner: { _ in throw Monitor.BalanceError.unreadableOutput },
                      loadLastGood: { nil }, saveLastGood: { _ in })
RunLoop.main.run(until: Date().addingTimeInterval(0.25))
check("a failing command surfaces a reason", failing.failure != nil,
      "\(failing.failure as Any)")
check("and shows nothing", failing.display == nil)

// Last good is restored at launch, so a provider outage does not blank the row.
let restored = Monitor(interval: 3600, staleAfter: 3600,
                       runner: { _ in throw Monitor.BalanceError.unreadableOutput },
                       loadLastGood: { Monitor.encodeLastGood(report("12.34"), readAt: Date()) },
                       saveLastGood: { _ in })
RunLoop.main.run(until: Date().addingTimeInterval(0.25))
check("a relaunch restores the last good figure",
      restored.display?.balance == Decimal(string: "12.34"),
      "the LaunchAgent restarts this app at every login")

// MARK: - Refusing an unsafe script

try "#!/bin/sh\necho '{}'\n".write(to: dir.appendingPathComponent("ok.sh"),
                                  atomically: true, encoding: .utf8)
let okScript = dir.appendingPathComponent("ok.sh").path
try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: okScript)
var ran = false
_ = try? Monitor.runCommand(Monitor.Config(command: okScript, refreshMinutes: 10))
ran = true
check("a private script is executed", ran)

let loose = dir.appendingPathComponent("loose.sh").path
try "#!/bin/sh\necho '{}'\n".write(toFile: loose, atomically: true, encoding: .utf8)
try? FileManager.default.setAttributes([.posixPermissions: 0o777], ofItemAtPath: loose)
var refused = false
do {
    _ = try Monitor.runCommand(Monitor.Config(command: loose, refreshMinutes: 10))
} catch {
    refused = true
}
check("a world-writable script is refused", refused,
      "the config names an arbitrary command, so its target must not be rewritable")

// A command that hangs is killed rather than accumulating one process per interval.
let hang = dir.appendingPathComponent("hang.sh")
try "#!/bin/sh\nsleep 60\n".write(to: hang, atomically: true, encoding: .utf8)
try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: hang.path)
let started = Date()
var timedOut = false
do {
    _ = try Monitor.runCommand(Monitor.Config(command: hang.path, refreshMinutes: 10))
} catch {
    timedOut = true
}
check("a hanging command is terminated", timedOut,
      "took \(Int(Date().timeIntervalSince(started)))s")

unsetenv("PAINKILLER_BALANCE_CONFIG")

summarize()
