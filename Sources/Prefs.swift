import AppKit

/// Thin UserDefaults wrapper. Everything here is cosmetic state that should
/// survive a relaunch but is never worth failing over.
enum Prefs {
    private static let d = UserDefaults.standard

    private enum Key {
        static let originX = "overlay.origin.x"
        static let originY = "overlay.origin.y"
        static let collapsed = "overlay.collapsed"
        static let duration = "overlay.duration.minutes"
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
}
