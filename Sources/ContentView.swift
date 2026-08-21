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

    var body: some View {
        Group {
            if ui.collapsed { collapsed } else { expanded }
        }
        .background(
            ZStack {
                VisualEffect()
                // Washes the whole pill red on the bright half of the blink.
                Color.red.opacity(firing ? (blink ? 0.45 : 0.05) : 0)
            }
        )
        .clipShape(shape)
        .overlay(
            shape.strokeBorder(
                firing ? Color.red.opacity(blink ? 1 : 0.25) : Color.primary.opacity(0.12),
                lineWidth: firing ? 3 : 1)
        )
        // A plain, non-repeating animation on a value that only changes while firing:
        // nothing is left running once the alarm is dismissed.
        .animation(.easeInOut(duration: 0.18), value: blink)
        .contextMenu {
            Button(ui.collapsed ? "Expand" : "Collapse") { ui.collapsed.toggle() }
            Button("Test alarm") { timer.previewAlarm() }
            Divider()
            Button("Quit Overlay") { NSApp.terminate(nil) }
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
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .contentShape(Rectangle())
        .onTapGesture { ui.collapsed = false }
        .help("Click to expand")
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
            .help(mic.isSupported ? "Toggle mic — ⌥⌘M  (\(mic.deviceName))"
                                  : "\(mic.deviceName) exposes no mute or volume control")

            Spacer(minLength: 4)

            Text(timer.clockText)
                .font(.system(size: 15, weight: .medium, design: .rounded))
                .monospacedDigit()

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
                Text("\(Int(timer.durationMinutes)) min")
                    .font(.system(size: 11, weight: .medium, design: .rounded))
                    .monospacedDigit()
                    .frame(width: 46, alignment: .trailing)
                    .foregroundStyle(.secondary)
                Button("Start") { timer.start() }
                    .controlSize(.small)
            } else {
                Text(timer.remainingText)
                    .font(.system(size: 20, weight: .medium, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(Color.primary)
                Spacer()
                Button(timer.state == .fired ? "Dismiss" : "Stop") { timer.toggle() }
                    .controlSize(.small)
            }
        }
        .frame(height: 24)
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
