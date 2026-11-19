import AppKit
import Combine
import Foundation

/// Reads prepaid balance and spend from a **command the user supplies**, and nothing else.
///
/// The app never holds an API token, never knows which provider is behind the numbers, and
/// never learns a URL. That is the whole point: switching providers is editing a script,
/// not rebuilding this binary, and a credential that never enters this process cannot leak
/// from it — not into a log, not into an error string, not into a crash report.
///
/// The command must print one JSON object on stdout:
///
///     {"balance":371.84,"currency":"RUB","spentToday":10.49,
///      "spentMonth":227.00,"requestsToday":139,"asOf":"2026-11-19T10:00:00Z"}
///
/// Every field but nothing at all is optional. `balance` is absent for providers with no
/// credit concept, `spentMonth` for ones that only report a rolling window — a row that
/// demanded all of them would only ever fit one provider, which is the opposite of the
/// requirement. A report carrying neither balance nor spend is treated as a failure: it
/// says nothing, and a row of dashes is noise.
///
/// Money is `Decimal`, not `Double`. Two decimals of a currency are exact in base 10 and
/// approximation in base 2; the moment anyone sums events, `400.10 - 399.99` comes out as
/// `0.10999999999999999`.
final class BalanceMonitor: ObservableObject {

    /// What one successful run of the command said.
    struct Report: Equatable, Codable {
        var balance: Decimal?
        var currency: String?
        var spentToday: Decimal?
        var spentMonth: Decimal?
        var requestsToday: Int?
        /// When the *provider* says these figures were true. Distinct from when we read
        /// them: a cached rollup can be hours old while our fetch is seconds old.
        var asOf: Date
    }

    /// Where the command lives and how often to run it. Read from disk, never from Prefs:
    /// this is configuration a user edits by hand, and a plist deep in
    /// `~/Library/Preferences` is not a thing anyone edits by hand.
    struct Config: Equatable {
        var command: String
        var refreshMinutes: Double
    }

    enum State: Equatable {
        /// No config file. Not an error — the feature is simply unused, and gets no row.
        case unconfigured
        case loaded(Report)
        case failed(String)
    }

    // MARK: - Policy constants

    /// Billing endpoints rate-limit, and some count the request. Ten minutes is far below
    /// any provider's limit while still being close to live for a spend readout.
    static let defaultRefreshMinutes: Double = 10
    /// A hung command is a process leak every interval. `curl --max-time` is the script's
    /// job too, but the app cannot assume the script is well written.
    static let commandTimeout: TimeInterval = 15
    /// A value is presented as fact only while it is this close to now. Three refresh
    /// intervals means a single failed run is invisible but a stopped poller is not.
    static let staleFactor: Double = 3
    /// Past this a remembered value is dropped rather than shown as "last good" — the same
    /// reasoning as `UsageMonitor.lastGoodMaxAge`.
    static let lastGoodMaxAge: TimeInterval = 48 * 60 * 60

    // MARK: - Published state

    @Published private(set) var state = State.unconfigured
    /// The running config, so the view can say how often it refreshes.
    @Published private(set) var config: Config?

    /// When the last successful run landed. Nil until the first one.
    private(set) var lastGoodAt: Date?
    /// Why the last run failed, for the tooltip. Nil when it did not.
    private(set) var failure: String?

    // MARK: - Wiring

    /// Runs the command and returns its stdout. Injected so a test can exercise the whole
    /// monitor — parsing, staleness, publication — without spawning a process or owning a
    /// token. Nothing in the app passes this.
    typealias Runner = (Config) throws -> Data
    private let runner: Runner
    private let fixedInterval: TimeInterval?
    private let staleAfter: TimeInterval
    private let loadLastGood: () -> Data?
    private let saveLastGood: (Data?) -> Void

    private var poller: Timer?
    private var armedInterval: TimeInterval?
    private var inFlight = false

    /// `interval`, `staleAfter` and the storage closures are injectable exactly as in
    /// `DiskMonitor` and `UsageMonitor`: so a suite can drive the loop in a second, age a
    /// reading without waiting, and never touch the user's real preferences.
    init(interval: TimeInterval? = nil,
         staleAfter: TimeInterval? = nil,
         runner: @escaping Runner = BalanceMonitor.runCommand,
         loadLastGood: @escaping () -> Data? = { Prefs.balanceLastGood },
         saveLastGood: @escaping (Data?) -> Void = { Prefs.balanceLastGood = $0 }) {
        self.runner = runner
        self.loadLastGood = loadLastGood
        self.saveLastGood = saveLastGood
        self.fixedInterval = interval
        self.staleAfter = staleAfter ?? (Self.defaultRefreshMinutes * 60 * Self.staleFactor)

        restoreLastGood()
        refresh()

        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(didWake),
            name: NSWorkspace.didWakeNotification, object: nil)
    }

    deinit {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        poller?.invalidate()
    }

    @objc private func didWake() { refresh() }

    private func armPoller(after seconds: TimeInterval) {
        if armedInterval == seconds, poller != nil { return }
        poller?.invalidate()
        armedInterval = seconds
        let t = Timer(timeInterval: seconds, repeats: true) { [weak self] _ in
            self?.refresh()
        }
        RunLoop.main.add(t, forMode: .common)
        poller = t
    }

    /// The config's interval, or the injected one when a suite is driving the loop. A
    /// test that passes `interval` must not be at the mercy of what the user's config
    /// happens to say.
    private func effectiveInterval(_ config: Config) -> TimeInterval {
        fixedInterval ?? (config.refreshMinutes * 60)
    }

    // MARK: - Polling

    /// Re-reads the config every time, so editing it takes effect without a relaunch.
    func refresh() {
        guard !inFlight else { return }
        guard let loaded = Self.loadConfig() else {
            config = nil
            state = .unconfigured
            poller?.invalidate()
            poller = nil
            return
        }
        config = loaded
        // Re-arm against the config's own interval: editing refreshMinutes takes effect
        // on the next tick without a relaunch, and a config that changes from 10m to 1m
        // must actually change the schedule rather than be ignored.
        armPoller(after: effectiveInterval(loaded))
        inFlight = true

        // Off the main thread: the command may take seconds, and the panel animates at
        // 60 Hz off the same run loop.
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let outcome = Self.perform(loaded, runner: self?.runner ?? Self.runCommand)
            DispatchQueue.main.async {
                guard let self else { return }
                self.inFlight = false
                switch outcome {
                case .success(let report):
                    self.state = .loaded(report)
                    self.lastGoodAt = Date()
                    self.failure = nil
                    if let data = Self.encodeLastGood(report, readAt: Date()) {
                        self.saveLastGood(data)
                    }
                case .failure(let message):
                    self.failure = message
                    // Keep whatever we last parsed, but the row withdraws itself unless
                    // the value is still within `staleAfter` — `display` decides.
                    if case .loaded = self.state {} else { self.state = .failed(message) }
                }
            }
        }
    }

    // MARK: - Config

    /// `PAINKILLER_BALANCE_CONFIG` overrides the path: the suite must never read or write
    /// the user's real config, which they are editing by hand while it runs.
    static func configURL() -> URL {
        if let override = ProcessInfo.processInfo.environment["PAINKILLER_BALANCE_CONFIG"] {
            return URL(fileURLWithPath: (override as NSString).expandingTildeInPath)
        }
        return URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent(".config/painkiller/balance.json")
    }

    /// Nil when there is no config file at all, which is how the feature stays off.
    static func loadConfig() -> Config? {
        guard let data = try? Data(contentsOf: configURL()),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let command = root["command"] as? String,
              !command.isEmpty
        else { return nil }
        let minutes = (root["refreshMinutes"] as? Double) ?? defaultRefreshMinutes
        // A zero or negative interval would spin the poller; a tiny one would hammer a
        // billing endpoint. One minute is already aggressive.
        return Config(command: command, refreshMinutes: max(1, minutes))
    }

    // MARK: - Execution

    private enum Outcome {
        case success(Report)
        case failure(String)
    }

    private static func perform(_ config: Config, runner: Runner) -> Outcome {
        do {
            return .success(try decode(runner(config)))
        } catch let error as BalanceError {
            return .failure(error.message)
        } catch {
            return .failure(error.localizedDescription)
        }
    }

    enum BalanceError: Error {
        case unreadableOutput
        case nothingToShow
        var message: String {
            switch self {
            case .unreadableOutput: return "the command did not print a JSON object"
            case .nothingToShow: return "the command reported neither a balance nor any spend"
            }
        }
    }

    /// Exposed so a suite can check the contract without a process.
    static func decode(_ data: Data) throws -> Report {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw BalanceError.unreadableOutput
        }
        // JSON numbers arrive as NSNumber; going through `Double` then `Decimal(string:)`
        // is what keeps 371.84 as 371.84 rather than 371.83999999999999.
        func money(_ key: String) -> Decimal? {
            guard let n = root[key] as? NSNumber else { return nil }
            return Decimal(string: n.stringValue, locale: Locale(identifier: "en_US_POSIX"))
        }
        let report = Report(
            balance: money("balance"),
            currency: root["currency"] as? String,
            spentToday: money("spentToday"),
            spentMonth: money("spentMonth"),
            requestsToday: (root["requestsToday"] as? NSNumber)?.intValue,
            asOf: (root["asOf"] as? String).flatMap(Self.parseTimestamp) ?? Date())
        guard report.balance != nil || report.spentToday != nil || report.spentMonth != nil
        else { throw BalanceError.nothingToShow }
        return report
    }

    /// ISO 8601 with and without fractional seconds; the two spellings providers mix.
    static func parseTimestamp(_ raw: String) -> Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: raw) { return d }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: raw)
    }

    /// Runs the configured path **directly**, never through a shell: a config file that
    /// could name a shell would be a config file that could name arbitrary arguments.
    /// Providers needing arguments get a wrapper script, which they need anyway for the
    /// token lookup.
    static func runCommand(_ config: Config) throws -> Data {
        let path = (config.command as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath: path)

        // Refuse a script anyone but the user can rewrite: the config is an arbitrary
        // command, so a world-writable target turns a stolen file into stolen execution.
        if let perms = try? FileManager.default
            .attributesOfItem(atPath: path)[.posixPermissions] as? NSNumber,
           perms.intValue & 0o022 != 0 {
            throw BalanceError.unreadableOutput
        }

        let task = Process()
        task.executableURL = url
        task.arguments = []
        // launchd's PATH is not the shell's; spell it out so the script finds its tools.
        task.environment = [
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "HOME": NSHomeDirectory(),
        ]
        let stdout = Pipe(), stderr = Pipe()
        task.standardOutput = stdout
        task.standardError = stderr

        try task.run()

        // A watchdog, because `readDataToEndOfFile` below blocks for as long as the child
        // holds the pipe open. Terminating closes it and unblocks the read.
        let timedOut = NSLock()
        var didTimeOut = false
        let watchdog = DispatchWorkItem {
            if task.isRunning { timedOut.lock(); didTimeOut = true; timedOut.unlock()
                task.terminate() }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + commandTimeout, execute: watchdog)

        let data = stdout.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        watchdog.cancel()

        timedOut.lock(); let wasKilled = didTimeOut; timedOut.unlock()
        if wasKilled { throw BalanceError.unreadableOutput }
        guard task.terminationStatus == 0 else {
            // stderr is deliberately not surfaced: a script that echoes its token in a
            // failure message would put it in a tooltip, and tooltips get screenshotted.
            throw BalanceError.unreadableOutput
        }
        return data
    }

    // MARK: - Last good

    private struct Stored: Codable {
        let report: Report
        let readAt: Date
    }

    static func encodeLastGood(_ report: Report, readAt: Date) -> Data? {
        try? JSONEncoder().encode(Stored(report: report, readAt: readAt))
    }

    static func decodeLastGood(_ data: Data?) -> (report: Report, readAt: Date)? {
        guard let data, let stored = try? JSONDecoder().decode(Stored.self, from: data)
        else { return nil }
        return (stored.report, stored.readAt)
    }

    private func restoreLastGood() {
        guard let (report, readAt) = Self.decodeLastGood(loadLastGood()) else { return }
        // Restored but not yet presented: `display` decides, and it treats this as stale
        // the moment the age exceeds `staleAfter`.
        state = .loaded(report)
        lastGoodAt = readAt
    }

    // MARK: - Display
    //
    // Computed against the clock at render time, never published from the poller, for the
    // reason spelled out in `AGENTS.md`: a watchdog driven by the thing it watches is no
    // watchdog. The view re-renders several times a second off `TimerModel`'s tick.

    /// True when the value is too old to present as current.
    func isStale(now: Date = Date()) -> Bool {
        guard let lastGoodAt else { return true }
        return now.timeIntervalSince(lastGoodAt) > staleAfter
    }

    /// The report worth showing, or nil when there is none that can still be trusted.
    /// A stale balance is withdrawn rather than faded: unlike a usage window, which only
    /// rises, a balance can move either way as the user spends, so an old figure is not
    /// even a bound.
    var display: Report? {
        guard case .loaded(let report) = state, !isStale() else { return nil }
        return report
    }

    // MARK: - Formatting

    /// Money formatting that never consults the locale: the app renders dates in English
    /// on a Russian machine on purpose, and a balance that switched its decimal separator
    /// with the system language would read as a different number.
    static func moneyText(_ value: Decimal, currency: String?) -> String {
        var scaled = value * 100
        var rounded = Decimal()
        NSDecimalRound(&rounded, &scaled, 0, .plain)
        let cents = NSDecimalNumber(decimal: rounded).int64Value
        let sign = cents < 0 ? "-" : ""
        let magnitude = cents.magnitude
        let whole = magnitude / 100
        let fraction = magnitude % 100

        var digits = String(whole)
        var grouped = ""
        while digits.count > 3 {
            let cut = digits.index(digits.endIndex, offsetBy: -3)
            grouped = " " + digits[cut...] + grouped
            digits = String(digits[..<cut])
        }
        grouped = digits + grouped

        let amount = String(format: "%@%@.%02llu", sign, grouped, fraction)
        guard let currency, !currency.isEmpty else { return amount }
        // The sign belongs outside the symbol: "−₽5.25", never "₽−5.25".
        return sign + symbol(for: currency) + String(format: "%@.%02llu", grouped, fraction)
    }

    private static func symbol(for code: String) -> String {
        switch code.uppercased() {
        case "RUB": return "₽"
        case "USD": return "$"
        case "EUR": return "€"
        case "GBP": return "£"
        default: return code.uppercased() + " "
        }
    }

    /// Coarse, matching `UsageMonitor.ageText`.
    static func ageText(_ age: TimeInterval) -> String {
        let seconds = max(0, Int(age.rounded()))
        if seconds < 90 { return "\(seconds)s" }
        if seconds < 90 * 60 { return "\(Int((age / 60).rounded()))m" }
        if seconds < 48 * 3600 { return "\(Int((age / 3600).rounded()))h" }
        return "\(Int((age / 86_400).rounded()))d"
    }
}
