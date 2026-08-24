import AppKit
import Combine
import IOKit.pwr_mgt

/// Holds macOS power assertions so the machine stays awake — and therefore does not
/// lock the screen.
///
/// There is no "prevent the lock screen" API. The idle lock is a *consequence*: macOS
/// locks when the display sleeps or the screensaver starts, subject to "Require password
/// after…". Hold off idle display sleep and the screensaver never starts, so the lock
/// never fires. That is exactly what `caffeinate -d` does, and this uses the same
/// mechanism it does — `IOPMAssertionCreateWithName`.
///
/// Power assertions are not gated by TCC, so this adds no permission prompt and no
/// dependency, keeping the zero-permissions invariant in CLAUDE.md intact.
///
/// **What this cannot do:** it does not override a manual lock (⌃⌘Q), Sleep from the
///  menu, closing the lid, or a screen-lock policy pushed by MDM. Those are not idle
/// timeouts, and no assertion outranks them.
final class Wakefulness: ObservableObject {

    @Published private(set) var isActive = false

    /// Two assertions rather than one. `PreventUserIdleDisplaySleep` keeps the screen
    /// lit — which is what actually blocks the lock — and in practice implies the system
    /// stays up too, since powerd holds its own "prevent sleep while display is on".
    /// Relying on that implication would be relying on someone else's assertion, so the
    /// system one is taken explicitly as well.
    private var displayAssertion = IOPMAssertionID(0)
    private var systemAssertion = IOPMAssertionID(0)

    /// Shown by `pmset -g assertions`, which is how this gets verified — there is no
    /// way to observe "the screen didn't lock" other than waiting out the timeout.
    private static let reason = "Painkiller — keep awake" as CFString

    init() {
        // Belt and braces. The kernel already drops a process's assertions when it dies,
        // so a crash cannot strand one; this covers the orderly path and makes the
        // release explicit rather than incidental.
        NotificationCenter.default.addObserver(
            self, selector: #selector(release),
            name: NSApplication.willTerminateNotification, object: nil)
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        releaseAssertions()
    }

    // MARK: - Control

    func toggle() { setActive(!isActive) }

    func setActive(_ active: Bool) {
        guard active != isActive else { return }
        if active {
            // Partial success is still worth having: if only one assertion takes, the
            // display one is the one that matters for the lock. Report active if either
            // landed, and stay off only if both failed.
            let display = acquire(kIOPMAssertionTypePreventUserIdleDisplaySleep,
                                  into: &displayAssertion)
            let system = acquire(kIOPMAssertionTypePreventUserIdleSystemSleep,
                                 into: &systemAssertion)
            isActive = display || system
            if !isActive { releaseAssertions() }
        } else {
            releaseAssertions()
            isActive = false
        }
    }

    @objc private func release() { setActive(false) }

    // MARK: - Assertions

    private func acquire(_ type: String, into id: inout IOPMAssertionID) -> Bool {
        var new = IOPMAssertionID(0)
        let status = IOPMAssertionCreateWithName(
            type as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn), Self.reason, &new)
        guard status == kIOReturnSuccess else { return false }
        id = new
        return true
    }

    /// Idempotent, so it is safe from `deinit`, from `willTerminate`, and from a toggle
    /// that never managed to acquire anything.
    private func releaseAssertions() {
        for id in [displayAssertion, systemAssertion] where id != 0 {
            IOPMAssertionRelease(id)
        }
        displayAssertion = 0
        systemAssertion = 0
    }
}
