import Combine
import SwiftUI

final class UIState: ObservableObject {
    @Published var collapsed: Bool = Prefs.collapsed {
        didSet { Prefs.collapsed = collapsed }
    }
}

/// The four mic states the pill distinguishes. Derived from mute state crossed with
/// whether any process currently holds a capture stream on the device.
enum MicState {
    case unsupported
    case live          // unmuted, something is capturing — you are being heard
    case armed         // unmuted, nothing capturing
    case mutedInCall   // muted, something is capturing — safely muted
    case muted         // muted, nothing capturing

    init(supported: Bool, muted: Bool, inUse: Bool) {
        guard supported else { self = .unsupported; return }
        switch (muted, inUse) {
        case (false, true):  self = .live
        case (false, false): self = .armed
        case (true, true):   self = .mutedInCall
        case (true, false):  self = .muted
        }
    }

    var color: Color {
        switch self {
        case .live: return .red
        case .armed: return .yellow
        case .mutedInCall: return .blue
        case .muted: return .secondary
        case .unsupported: return .orange
        }
    }

    var label: String {
        switch self {
        case .live: return "Live"
        case .armed: return "Armed"
        case .mutedInCall: return "Muted · in call"
        case .muted: return "Muted"
        case .unsupported: return "Unsupported"
        }
    }

    var symbol: String {
        switch self {
        case .live, .armed: return "mic.fill"
        case .muted, .mutedInCall: return "mic.slash.fill"
        case .unsupported: return "exclamationmark.triangle.fill"
        }
    }
}

struct ContentView: View {
    @ObservedObject var mic: MicController
    @ObservedObject var timer: TimerModel
    @ObservedObject var trace: TraceService
    @ObservedObject var wake: Wakefulness
    @ObservedObject var disk: DiskMonitor
    @ObservedObject var usage: UsageMonitor
    @ObservedObject var balance: BalanceMonitor
    @ObservedObject var ui: UIState

    private var micState: MicState {
        MicState(supported: mic.isSupported, muted: mic.isMuted, inUse: mic.isInUse)
    }

    /// True from the moment the countdown hits zero until it is dismissed.
    private var firing: Bool { timer.state == .fired }
    /// The alternating half of the blink. Owned by the model, so it is impossible for
    /// this to be true while the timer is not firing.
    private var blink: Bool { firing && timer.blinkOn }

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: ui.collapsed ? 16 : 14, style: .continuous)
    }

    /// Warning colour for the run-up to the alarm, or nil when there is nothing to say.
    /// Yellow and orange stay clear of the red the alarm itself owns.
    private var urgencyTint: Color? {
        switch timer.urgency {
        case .none: return nil
        case .near: return .yellow
        case .imminent: return .orange
        }
    }

    private var borderColor: Color {
        if firing { return Color.red.opacity(blink ? 1 : 0.25) }
        if let urgencyTint { return urgencyTint.opacity(0.9) }
        return Color.primary.opacity(0.12)
    }

    private var borderWidth: CGFloat {
        if firing { return 3 }
        return timer.urgency == .none ? 1 : 2
    }

    var body: some View {
        Group {
            if ui.collapsed { collapsed } else { expanded }
        }
        .background(
            ZStack {
                VisualEffect()
                if firing {
                    // Washes the whole pill red on the bright half of the blink.
                    Color.red.opacity(blink ? 0.45 : 0.05)
                } else if let urgencyTint {
                    // Steady, and much fainter than the alarm: this is "soon", not "now".
                    urgencyTint.opacity(timer.urgency == .imminent ? 0.22 : 0.11)
                }
            }
        )
        .clipShape(shape)
        .overlay(shape.strokeBorder(borderColor, lineWidth: borderWidth))
        // Plain, non-repeating animations on values that settle: `blink` only changes
        // while firing, `urgency` at most twice per countdown. Nothing is left
        // interpolating once either is over.
        .animation(.easeInOut(duration: 0.18), value: blink)
        .animation(.easeInOut(duration: 0.35), value: timer.urgency)
        .contextMenu {
            Button(ui.collapsed ? "Expand" : "Collapse") { ui.collapsed.toggle() }
            Button("Test alarm") { timer.previewAlarm() }
            Button("Test disk alert") { disk.previewChime() }
            Divider()
            Button("Quit Painkiller") { NSApp.terminate(nil) }
        }
    }

    // MARK: - Collapsed

    private var collapsed: some View {
        HStack(spacing: 6) {
            dot
            Text(timer.state == .idle ? timer.clockText : timer.remainingText)
                .font(.system(size: 12, weight: .medium, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(Color.primary)
            // Only while held. A power assertion nobody can see is a laptop that never
            // sleeps in a bag, so it costs 10 pt to make it impossible to forget.
            if wake.isActive {
                Image(systemName: "cup.and.saucer.fill")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Color.green)
            }
            // Silent while there is nothing to say, so the collapsed pill stays the size
            // it has always been in the healthy case. A stale reading says nothing
            // either — `displayTier` is nil then, so the dot cannot outlive its data.
            if let shown = disk.displayTier, shown != .ok {
                Circle()
                    .fill(diskColor)
                    .frame(width: 7, height: 7)
                    .overlay(Circle().strokeBorder(Color.black.opacity(0.15), lineWidth: 0.5))
                    .help("Low disk space — \(disk.freeText) free")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .contentShape(Rectangle())
        .onTapGesture { ui.collapsed = false }
        // Collapsed, the icon is the only mic feedback there is — so the tooltip carries
        // which device is actually being captured, not just how to get the panel back.
        .help("\(micState.label) — \(mic.deviceName)\nClick to expand")
    }

    private var dot: some View {
        Circle()
            .fill(micState.color)
            .frame(width: 9, height: 9)
            .overlay(Circle().strokeBorder(Color.black.opacity(0.15), lineWidth: 0.5))
    }

    // MARK: - Expanded

    private var expanded: some View {
        VStack(alignment: .leading, spacing: 8) {
            header
            Divider().opacity(0.5)
            timerSection
            Divider().opacity(0.5)
            systemSection
            Divider().opacity(0.5)
            traceSection
        }
        .padding(10)
        .frame(width: 300)
    }

    private var header: some View {
        HStack(spacing: 8) {
            Button(action: mic.toggle) {
                HStack(spacing: 6) {
                    Image(systemName: micState.symbol)
                        .font(.system(size: 12, weight: .semibold))
                    Text(micState.label)
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(1)
                }
                .foregroundStyle(micState.color)
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(micState.color.opacity(0.15), in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(!mic.isSupported)
            // Every input device, not just the one being muted: when the pill says
            // "Muted" it is a claim about all of them, and the tooltip is where that
            // claim can be checked against the hardware.
            .help(mic.isSupported
                  ? "Toggle every mic — ⌥⌘M\n\(mic.deviceReport)"
                  : "No input device exposes a mute or volume control\n\(mic.deviceReport)")

            Spacer(minLength: 4)

            // Date above the time rather than beside it: the header already carries the
            // mic label, which can run to "Muted · in call", and stacking costs no
            // horizontal room the longest label might need.
            VStack(alignment: .trailing, spacing: -1) {
                Text(timer.dateText)
                    .font(.system(size: 10, weight: .medium, design: .rounded))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Text(timer.clockText)
                    .font(.system(size: 15, weight: .medium, design: .rounded))
                    .monospacedDigit()
            }
            .fixedSize()
            .help(timer.longDateText)

            Button { ui.collapsed = true } label: {
                Image(systemName: "chevron.up")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.secondary)
                    .padding(3)
            }
            .buttonStyle(.plain)
            .help("Collapse")
        }
    }

    private var timerSection: some View {
        HStack(spacing: 8) {
            if timer.state == .idle {
                Slider(value: $timer.durationMinutes, in: 1...60, step: 1)
                    .controlSize(.small)
                // Duration and the resulting wall-clock time, both live while dragging.
                VStack(alignment: .trailing, spacing: 0) {
                    Text("\(Int(timer.durationMinutes)) min")
                        .foregroundStyle(.secondary)
                    endsAtLabel
                }
                .font(.system(size: 10, weight: .medium, design: .rounded))
                .monospacedDigit()
                .frame(width: 52, alignment: .trailing)
                Button("Start") { timer.start() }
                    .controlSize(.small)
            } else {
                Text(timer.remainingText)
                    .font(.system(size: 20, weight: .medium, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(Color.primary)
                if timer.state == .running {
                    endsAtLabel
                        .font(.system(size: 10, weight: .medium, design: .rounded))
                        .monospacedDigit()
                }
                Spacer()
                Button(timer.state == .fired ? "Dismiss" : "Stop") { timer.toggle() }
                    .controlSize(.small)
            }
        }
        .frame(height: 24)
    }

    // MARK: - System

    private var systemSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                keepAwakeButton
                Spacer(minLength: 4)
                diskReadout
            }
            .frame(height: 22)
            // Nothing to say and nothing to show: a machine that has never run Claude Code
            // gets no empty scaffold. If a previous reading survives, it is still drawn.
            if !(usage.fileAbsent && usage.snapshot == nil) {
                usageRow
            }
            // Same rule as the usage row: no config means the feature is unused, so it
            // gets no scaffold. A stale or failed reading still draws, because it says why.
            if balance.state != .unconfigured {
                balanceRow
            }
        }
    }

    // MARK: - Usage

    /// Green / yellow / red exactly as `~/.claude.json` classifies it, and grey when the
    /// file says nothing — grey rather than green, because "unknown" and "fine" are not
    /// the same claim. The percentage never decides the colour: one status source, not
    /// two that can disagree.
    private func usageColor(_ severity: UsageMonitor.Severity) -> Color {
        switch severity {
        case .unknown: return .secondary
        case .normal: return .green
        case .middle: return .yellow
        case .critical: return .red
        }
    }

    /// "◷ 5h 0%   7d 98% resets 17:00", or a plain sentence when the file stopped making
    /// sense. Kept off the pill border for the same reason as the disk readout.
    private var usageRow: some View {
        HStack(spacing: 8) {
            Image(systemName: "speedometer")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.secondary)

            if let unavailable = usage.unavailableText {
                Text(unavailable)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ForEach(UsageMonitor.Kind.allCases, id: \.self) { kind in
                    usageCell(usage.row(kind))
                    if kind == .fiveHour { Spacer(minLength: 4) }
                }
            }
        }
        .help(usageHelp)
    }

    private func usageCell(_ row: UsageMonitor.Row) -> some View {
        HStack(spacing: 3) {
            Text(row.label)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.secondary)
            Text(row.value)
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(usageColor(row.severity))
            if let detail = row.detail {
                Text(detail)
                    .font(.system(size: 10, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }
        .opacity(row.dimmed ? 0.55 : 1)
    }

    /// The tooltip carries what the row cannot: why a figure was withdrawn, that an old
    /// one is a floor rather than a reading, and the raw severity token — so the first
    /// time an unrecognised status appears, its real name is visible rather than guessed.
    private var usageHelp: String {
        var lines: [String] = []
        if usage.fileAbsent {
            // Named in the tooltip rather than the row: it is worth knowing *why* the
            // figures are blank, but an absent file is not a fault to announce.
            lines.append("No ~/.claude.json — Claude Code has not recorded usage here.")
        }
        for kind in UsageMonitor.Kind.allCases {
            let name = kind == .fiveHour ? "Five-hour" : "Seven-day"
            switch usage.reading(kind) {
            case .live(let w):
                lines.append("\(name): \(UsageMonitor.percentText(w.percent))"
                    + " — \(w.rawSeverity ?? "no status reported")")
            case .floor(let w, let age):
                lines.append("\(name): at least \(UsageMonitor.percentText(w.percent))"
                    + " as of \(UsageMonitor.ageText(age)) ago — usage only rises within a"
                    + " window, so this is a floor, not a current reading")
            case .expired(let w, _):
                lines.append("\(name): withdrawn — the window reset"
                    + (w.resetsAt.map { " at \(UsageMonitor.resetText($0, now: Date()))" } ?? "")
                    + ", so the cached \(UsageMonitor.percentText(w.percent)) describes a"
                    + " period that has ended")
            case .missing:
                lines.append("\(name): not present in the file")
            }
        }
        if let fetchedAt = usage.snapshot?.fetchedAt {
            lines.append("Claude Code last refreshed this "
                + "\(UsageMonitor.ageText(Date().timeIntervalSince(fetchedAt))) ago; "
                + "the overlay only reads the cache, it never fetches.")
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Balance

    /// "₽371.84   today ₽10.50", from whatever the configured command printed. Every
    /// figure is optional, so the row is assembled rather than templated — a provider with
    /// no credit concept simply has no balance segment, and the row stays honest instead
    /// of printing a zero it never saw.
    private var balanceRow: some View {
        HStack(spacing: 8) {
            Image(systemName: "creditcard")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.secondary)

            if let report = balance.display {
                if let money = report.balance {
                    Text(BalanceMonitor.moneyText(money, currency: report.currency))
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(balanceColor)
                }
                Spacer(minLength: 4)
                if let spent = report.spentToday {
                    Text("today "
                        + BalanceMonitor.moneyText(spent, currency: report.currency))
                        .font(.system(size: 10, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                } else if let spent = report.spentMonth {
                    Text("month "
                        + BalanceMonitor.moneyText(spent, currency: report.currency))
                        .font(.system(size: 10, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            } else {
                // Stale or failing. Withdrawn to a dash rather than shown faded: a balance
                // moves in both directions as the user spends, so an old one is not even a
                // bound — unlike a usage window.
                Text("—")
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 4)
                if let failure = balance.failure {
                    Text(failure)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
        }
        .help(balanceHelp)
    }

    /// A low balance is worth noticing, so it gets a colour; everything else stays neutral
    /// rather than green. "Enough" is not a claim this app can make — only "low" is.
    private var balanceColor: Color {
        guard let report = balance.display, let money = report.balance else { return .primary }
        return money < Self.lowBalanceThreshold ? .orange : .primary
    }

    /// Deliberately absolute and conservative: it flags a balance that will not survive
    /// many more working days, not one that has merely stopped being large.
    private static let lowBalanceThreshold: Decimal = 50

    private var balanceHelp: String {
        var lines: [String] = []
        if let report = balance.display {
            if let money = report.balance {
                lines.append("Balance: \(BalanceMonitor.moneyText(money, currency: report.currency))")
            }
            if let spent = report.spentToday {
                lines.append("Spent today: "
                    + BalanceMonitor.moneyText(spent, currency: report.currency))
            }
            if let spent = report.spentMonth {
                lines.append("Spent this month: "
                    + BalanceMonitor.moneyText(spent, currency: report.currency))
            }
            if let requests = report.requestsToday {
                lines.append("Requests today: \(requests)")
            }
            lines.append("Reported as of "
                + "\(BalanceMonitor.ageText(Date().timeIntervalSince(report.asOf))) ago.")
        } else if let failure = balance.failure {
            lines.append("Balance unavailable — \(failure).")
        } else {
            lines.append("Balance is out of date; the command has not succeeded recently.")
        }
        if let config = balance.config {
            lines.append("Read by \(config.command), every "
                + "\(Int(config.refreshMinutes))m.")
        }
        return lines.joined(separator: "\n")
    }

    /// Colour for the disk tier. Kept off the pill border on purpose: the border belongs
    /// to the timer, and a disk that stays red for weeks would otherwise mask every
    /// countdown warning.
    private var diskColor: Color {
        switch disk.displayTier {
        case .none: return .secondary      // stale — no colour to claim
        case .ok: return .secondary
        case .amber: return .yellow
        case .red: return .red
        }
    }

    private var diskReadout: some View {
        HStack(spacing: 4) {
            Image(systemName: "internaldrive")
                .font(.system(size: 10, weight: .semibold))
            Text(disk.freeText)
                .font(.system(size: 11, weight: .medium, design: .rounded))
                .monospacedDigit()
            if let trend = disk.trendText {
                Text(trend)
                    .font(.system(size: 10, weight: .semibold, design: .rounded))
                    .monospacedDigit()
            }
        }
        .foregroundStyle(diskColor)
        .opacity(disk.isStale ? 0.5 : 1)
        .help(diskHelp)
    }

    /// A plain Button, not a SwiftUI `Toggle`. Toggles want key status to draw their
    /// focus ring, and this panel is `.nonactivatingPanel` precisely so it never takes
    /// focus away from a call app.
    private var keepAwakeButton: some View {
        Button(action: wake.toggle) {
            HStack(spacing: 5) {
                Image(systemName: wake.isActive ? "cup.and.saucer.fill" : "cup.and.saucer")
                    .font(.system(size: 11, weight: .semibold))
                Text(wake.isActive ? "Awake" : "Keep awake")
                    .font(.system(size: 11, weight: .medium))
            }
            .foregroundStyle(wake.isActive ? Color.green : Color.secondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                (wake.isActive ? Color.green : Color.secondary)
                    .opacity(wake.isActive ? 0.18 : 0.08),
                in: Capsule())
        }
        .buttonStyle(.plain)
        .help(wake.isActive
              ? "Display and system sleep are held off — the screen will not lock. Click to release."
              : "Hold off display and system sleep, so the screen does not lock")
    }

    private var diskHelp: String {
        if disk.isStale { return "Disk reading is stale — no successful sample recently" }
        guard let trend = disk.trendText else { return "Free space on the boot volume" }
        return "Free space on the boot volume — at the current rate it runs out in \(trend.dropFirst(2))"
    }

    /// "→ 14:56", in the same colour as the countdown itself.
    ///
    /// This was tertiary at first, on the theory that it annotates the duration. At 25%
    /// contrast over a blurred HUD background it was simply hard to read, and it is not
    /// an annotation — when the alarm goes off is the thing being asked. The arrow stays
    /// secondary so the glyph does not compete with the digits.
    private var endsAtLabel: some View {
        HStack(spacing: 2) {
            Text("→").foregroundStyle(.secondary)
            Text(timer.endsAtText).foregroundStyle(Color.primary)
        }
        .help("When the alarm will go off")
    }

    private var traceSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Button {
                    trace.fetch()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "network").font(.system(size: 10, weight: .semibold))
                        Text("Trace").font(.system(size: 11, weight: .medium))
                    }
                }
                .controlSize(.small)

                if case .loading = trace.state {
                    ProgressView().controlSize(.small).scaleEffect(0.6).frame(height: 14)
                }

                Spacer()

                if case .loaded(_, let raw) = trace.state {
                    Button("Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(raw, forType: .string)
                    }
                    .controlSize(.small)
                    .help("Copy the full raw response")
                }
            }

            switch trace.state {
            case .idle, .loading:
                EmptyView()
            case .failed(let message):
                Text(message)
                    .font(.system(size: 11))
                    .foregroundStyle(.red)
            case .loaded(let fields, _):
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(fields, id: \.0) { key, value in
                        HStack(spacing: 6) {
                            Text(key)
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(.secondary)
                                .frame(width: 32, alignment: .leading)
                            Text(value)
                                .font(.system(size: 11, design: .monospaced))
                                .textSelection(.enabled)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                }
            }
        }
    }
}

/// HUD blur behind the pill.
private struct VisualEffect: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .hudWindow
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }
    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}
