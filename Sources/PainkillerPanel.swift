import AppKit

/// Borderless, non-activating floating panel.
///
/// `.nonactivatingPanel` is the load-bearing part: clicking the mic button must not
/// pull focus away from Zoom/Meet. A normal window would deactivate the call app on
/// every click.
final class PainkillerPanel: NSPanel {

    init(contentViewController controller: NSViewController) {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 300, height: 160),
                   styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered,
                   defer: false)

        isFloatingPanel = true
        level = .statusBar
        // Ride along across Spaces and above other apps' fullscreen windows.
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        hidesOnDeactivate = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isMovableByWindowBackground = true
        // Only take key status if a control actually demands it. Nothing in this UI
        // does — the timer uses a slider precisely so there is no text field.
        becomesKeyOnlyIfNeeded = true
        animationBehavior = .none

        contentViewController = controller
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    // MARK: - Position

    /// True while we are moving the window ourselves, so a forced relocation is not
    /// written to preferences. The user's chosen spot survives a monitor being
    /// unplugged and comes back when it does.
    private var isProgrammaticMove = false

    /// Restores the saved origin, falling back to the top-right of the main screen,
    /// then forces it fully on-screen.
    func restorePosition() {
        let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let origin = Prefs.origin ?? CGPoint(x: screen.maxX - frame.width - 24,
                                             y: screen.maxY - frame.height - 24)
        isProgrammaticMove = true
        setFrameOrigin(origin)
        isProgrammaticMove = false
        applyScreenConstraints()

        // Displays coming and going, and the pill growing when expanded, can both put
        // it out of reach. Re-check on each.
        NotificationCenter.default.addObserver(
            self, selector: #selector(constrainToScreens),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(constrainToScreens),
            name: NSWindow.didResizeNotification, object: self)
    }

    @objc private func constrainToScreens() { applyScreenConstraints() }

    /// Moves the window — never resizes it — until it sits entirely within one screen.
    func applyScreenConstraints() {
        let visible = NSScreen.screens.map(\.visibleFrame)
        let target = Self.clamped(frame, to: visible)
        guard target.origin != frame.origin else { return }
        isProgrammaticMove = true
        setFrameOrigin(target.origin)
        isProgrammaticMove = false
    }

    func savePosition() {
        guard !isProgrammaticMove else { return }
        Prefs.origin = frame.origin
    }

    /// Returns `frame` moved so it lies completely inside one of `screens`.
    ///
    /// Pure and screen-agnostic so multi-monitor behaviour can be tested without
    /// physically unplugging anything.
    ///
    /// Testing mere intersection is not enough: a window overlapping a display by one
    /// pixel passes that check while being effectively invisible.
    static func clamped(_ frame: NSRect, to screens: [NSRect]) -> NSRect {
        guard !screens.isEmpty else { return frame }

        func overlap(_ screen: NSRect) -> CGFloat {
            let hit = screen.intersection(frame)
            return hit.isNull ? 0 : hit.width * hit.height
        }

        let best = screens.max(by: { overlap($0) < overlap($1) })!
        // Already fully visible somewhere — leave it exactly where the user put it.
        if overlap(best) >= frame.width * frame.height - 0.5 { return frame }

        let target: NSRect
        if overlap(best) > 0 {
            target = best   // partly visible: finish the job on that screen
        } else {
            // Stranded on a display that no longer exists: nearest screen by centre.
            let centre = CGPoint(x: frame.midX, y: frame.midY)
            target = screens.min(by: {
                hypot($0.midX - centre.x, $0.midY - centre.y)
                    < hypot($1.midX - centre.x, $1.midY - centre.y)
            })!
        }

        var result = frame
        result.origin.x = frame.width >= target.width
            ? target.minX
            : min(max(frame.minX, target.minX), target.maxX - frame.width)
        result.origin.y = frame.height >= target.height
            ? target.minY
            : min(max(frame.minY, target.minY), target.maxY - frame.height)
        return result
    }
}
