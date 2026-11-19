import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let mic = MicController()
    private let timer = TimerModel()
    private let trace = TraceService()
    private let wake = Wakefulness()
    private let ui = UIState()
    private let balance = BalanceMonitor()
    private lazy var usage = UsageMonitor(
        isAlarmRinging: { [weak self] in self?.timer.state == .fired })
    private lazy var disk = DiskMonitor(
        // Closures rather than references, so DiskMonitor never has to know what a
        // MicController or a TimerModel is.
        isMicLive: { [weak self] in self?.mic.isInUse ?? false },
        isAlarmRinging: { [weak self] in self?.timer.state == .fired })

    private var panel: PainkillerPanel!
    private var hotKey: HotKey?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let root = ContentView(mic: mic, timer: timer, trace: trace,
                               wake: wake, disk: disk, usage: usage,
                               balance: balance, ui: ui)
        let controller = NSHostingController(rootView: root)
        // Let SwiftUI drive the window size, so collapsing and trace results resize
        // the pill without any hardcoded geometry.
        controller.sizingOptions = [.preferredContentSize]

        panel = PainkillerPanel(contentViewController: controller)
        panel.restorePosition()
        panel.orderFrontRegardless()

        NotificationCenter.default.addObserver(
            self, selector: #selector(panelMoved),
            name: NSWindow.didMoveNotification, object: panel)

        hotKey = HotKey.micToggle { [weak self] in self?.mic.toggle() }
    }

    @objc private func panelMoved() { panel.savePosition() }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }
}

let app = NSApplication.shared
// .accessory: no Dock icon, no menu bar. LSUIElement in Info.plist does the same for
// bundled launches; this covers running the binary directly during development.
app.setActivationPolicy(.accessory)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
