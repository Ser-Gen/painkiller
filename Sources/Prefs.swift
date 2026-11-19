import AppKit

/// Thin UserDefaults wrapper. Everything here is cosmetic state that should
/// survive a relaunch but is never worth failing over.
enum Prefs {
    private static let d = UserDefaults.standard

    private enum Key {
        static let originX = "painkiller.origin.x"
        static let originY = "painkiller.origin.y"
        static let collapsed = "painkiller.collapsed"
        static let duration = "painkiller.duration.minutes"
        static let usageLastGood = "painkiller.usage.lastGood"
        static let balanceLastGood = "painkiller.balance.lastGood"
    }

    static var origin: CGPoint? {
        get {
            guard d.object(forKey: Key.originX) != nil,
                  d.object(forKey: Key.originY) != nil else { return nil }
            return CGPoint(x: d.double(forKey: Key.originX), y: d.double(forKey: Key.originY))
        }
        set {
            guard let p = newValue else { return }
            d.set(p.x, forKey: Key.originX)
            d.set(p.y, forKey: Key.originY)
        }
    }

    static var collapsed: Bool {
        get { d.bool(forKey: Key.collapsed) }
        set { d.set(newValue, forKey: Key.collapsed) }
    }

    /// Timer duration in minutes. Defaults to 25 when unset.
    static var durationMinutes: Double {
        get {
            let v = d.double(forKey: Key.duration)
            return v >= 1 ? v : 25
        }
        set { d.set(newValue, forKey: Key.duration) }
    }

    /// The last usage snapshot that parsed cleanly, so a change to `~/.claude.json`'s
    /// format leaves something to show rather than a blank row. Kept across relaunches
    /// because the LaunchAgent restarts this app at every login and every
    /// `./build.sh --install`; `UsageMonitor.lastGoodMaxAge` decides when it goes stale.
    static var usageLastGood: Data? {
        get { d.data(forKey: Key.usageLastGood) }
        set { d.set(newValue, forKey: Key.usageLastGood) }
    }

    /// The last balance report the configured command produced, so a provider outage or a
    /// broken script leaves a dated figure rather than an empty row.
    /// `BalanceMonitor.lastGoodMaxAge` decides when it goes stale.
    static var balanceLastGood: Data? {
        get { d.data(forKey: Key.balanceLastGood) }
        set { d.set(newValue, forKey: Key.balanceLastGood) }
    }
}
