# CLAUDE.md

Painkiller — a compact always-on-top macOS overlay: mic mute, clock, countdown
timer, keep-awake toggle, free-disk watch, Cloudflare trace lookup. Native
Swift/AppKit, no dependencies. See PLAN.md for design rationale.

The app is named Painkiller; the project directory is still `overlay-app`.

## Commands

```sh
./build.sh                # swiftc → Painkiller.app → ad-hoc sign  (~3 s)
./build.sh --install      # ...then ditto to /Applications, restart the LaunchAgent
./test.sh                 # 5 suites, exits non-zero on failure
./login-item.sh install   # LaunchAgent → the /Applications copy (also: uninstall|status)
```

## Structure

```
Sources/
  main.swift           NSApplication bootstrap, .accessory policy, wiring
  PainkillerPanel.swift   NSPanel: floating, non-activating, screen clamping
  ContentView.swift    SwiftUI: expanded + collapsed layouts, MicState
  MicController.swift  CoreAudio mute of every input device + in-use detection
  AlarmSound.swift     synthesized repeating alarm tone
  TimerModel.swift     countdown, clock tick, blink phase, end time, urgency
  TraceService.swift   cdn-cgi/trace fetch + parse
  Wakefulness.swift    IOKit power assertions (keep-awake / no screen lock)
  DiskMonitor.swift    free-space sampling, drain projection, chime policy
  HotKey.swift         Carbon global hotkey (⌥⌘M, hardcoded)
  Prefs.swift          UserDefaults
Tests/{AlarmWaveform,BlinkPhase,ScreenGeometry,PowerAssertions,DiskLevels,
       MicDevices}/main.swift
```

## Non-obvious constraints

**Toolchain.** Command Line Tools only — no Xcode, no SwiftPM manifest, no packages.
Disk is tight; don't add dependencies or asset catalogs (`actool` needs Xcode).

**Zero permissions is an invariant, not an accident.** Never open a capture session
(triggers mic TCC), never use `CGEventTap` or global `NSEvent` monitors (Accessibility),
never use `UNUserNotification`. Muting writes `kAudioDevicePropertyMute` on the default
input device; the hotkey uses Carbon `RegisterEventHotKey`. Breaking any of these adds a
permission dialog.

**Mic mute is HAL-level**, so Zoom/Meet won't sync their own buttons. Strategy chain is
mute → per-channel volume → `.unsupported` (must show as unsupported, never fail
silently). "In use" comes from `kAudioDevicePropertyDeviceIsRunningSomewhere` — free, but
it can false-positive on dictation.

**Every input device is muted, never just the default one.**
`kAudioHardwarePropertyDefaultInputDevice` is a *system* preference, and a call app is
free to ignore it: Zoom/Meet/Teams remember a device by UID and keep using it after macOS
switches the default, which connecting a Bluetooth headset does automatically. Binding to
the default alone therefore mutes a mic nobody is recording from while the call still
hears you — and names that same wrong device on the pill. There is no API for "the device
*that* process is capturing from", so muting all of them is the only correct answer.
Three consequences worth keeping: `isMuted` is true only when **every** controllable
device is muted (anything weaker prints a lie); a device arriving while muted is muted on
arrival via `desiredMuted`, or connecting a headset mid-call silently reopens your mic
under a pill that still says "Muted"; and `summaryName` prefers the device that is
*capturing* over the default, because that is the one the call can hear. Uncontrollable
devices are excluded from the muted tally — one of them would otherwise pin the pill open
forever — but still count for "in use". Rebinding listens on
`kAudioHardwarePropertyDevices`, not just the default-device property. The aggregation
rules are pure statics over `MicController.DeviceState`, so `Tests/MicDevices` measures
them without touching a real microphone.

**The panel must not steal focus** (`.nonactivatingPanel`) — clicking mute during a call
cannot deactivate the call app. This is why the timer is a slider: no text field means
the panel never needs key status.

**Never drive animation with `withAnimation(.repeatForever)`.** It stays attached to the
properties it touched and keeps interpolating after the driving state is gone — that
caused a bug where the border flashed red while idle. Blink phase is computed from
elapsed time in `TimerModel` instead.

**Window size is driven by SwiftUI** (`sizingOptions = .preferredContentSize`). Resizing
keeps the top-left fixed, so expanding near a right edge overflows — hence clamping on
resize *and* on `didChangeScreenParameters`. Programmatic moves must not be saved to
Prefs, or a monitor unplug erases the user's chosen position.

**Two install locations, no single-instance guard.** The LaunchAgent runs the
/Applications copy at login; `open Painkiller.app` in the project dir starts a *second*
one. Both panels restore the same saved origin so they stack invisibly, and both
register ⌥⌘M without error, so a press likely toggles twice and looks dead. Use
`./build.sh --install` (which restarts the agent) rather than opening the dev copy.

**There is no "prevent screen lock" API.** The idle lock is a consequence of display
sleep and the screensaver, so `Wakefulness` holds `PreventUserIdleDisplaySleep` (plus
the system-sleep one explicitly, rather than leaning on powerd's own "prevent sleep
while display is on"). Assertions are not TCC-gated, so this keeps zero permissions. It
cannot beat a manual lock, a lid close, or an MDM policy — those aren't idle timeouts.
**Keep-awake is deliberately not persisted to Prefs**: the LaunchAgent starts this app
at login, and a silently restored assertion is a laptop that never sleeps in a bag.
Release is idempotent and runs from `toggle`, `deinit` *and* `willTerminate`; the kernel
also drops assertions when the process dies, so a crash was never the risk.

**Disk thresholds are absolute (8 GB / 2 GB), not proportional**, because this machine
sits near 1.6% free — a percentage rule would latch on permanently and get trained away.
Two behaviours in `DiskMonitor.nextChime` look like bugs and are not: the **first sample
is adopted silently**, so launching into an already-red disk says nothing (only a
*change* is news), and `settledTier` is a Schmitt trigger, so leaving a tier needs 1 GB
of real recovery and a level hovering on a threshold cannot chatter. The rate trip is
gated below amber, so a big download with headroom is ignored. The hourly red reminder
is **deferred, not skipped, while the mic is in use** — `lastReminder` is left untouched
so it lands right after the call instead of being lost for another hour.

**A stale disk reading must never be shown as fact.** `readFreeBytes` returns `Int64?`:
nil is a *failed read*, `0` is a genuine empty disk — the loudest emergency there is.
Collapsing the two behind `guard bytes > 0 else { return }` once froze every published
value for 34 hours while the clock kept ticking, leaving a confident number and a live
"↓ 18m" on screen. `isStale` is therefore computed **against the clock at render time**,
not published from the poller — a watchdog driven by the thing it watches is no watchdog
at all. It works because the view re-renders several times a second off `TimerModel`'s
tick. `freeText`/`trendText`/`displayTier` all withdraw themselves when stale, so no
mechanism — dead timer, failing reads, a cause still unknown — can leave a lie on
screen. `restartPolling` on `NSWorkspace.didWakeNotification` re-arms the timer and
*discards the sample history*: a sample from before a ten-hour sleep paired with one
from after describes a drain that never happened.

**Projections need evidence.** The slope needs `minimumSamples` (5, so 40 s of history,
which is also what stops a projection reappearing straight after a wake) and must exceed
`minimumDrainRate` (200 KB/s). Ordinary background churn on this machine runs at roughly
100 KB/s; without that floor, dividing a nearly-full disk by it yields a confident
deadline that never arrives.

**`PAINKILLER_DISK_FAKE` is the only practical way to exercise any of this.**
`=1200000000` pins free space; `=20000000000@10000000000` simulates a drain (20 GB
falling 10 GB/s) and is what drives the tiers, the projection and the chime in tests and
by hand. The drain is anchored to when the spec is switched on, not to process launch.

**Colour ownership is split on purpose.** The pill border and wash belong to the timer
(steady yellow/orange in the last 15%/5%, red blink only while firing); the disk gets its
own readout and its own collapsed dot. A disk that stays red for weeks would otherwise
mask every countdown warning.

**Countdown uses an absolute `fireDate`**, never a decrementing counter, so it survives
sleep.

**Testability seams:** `AlarmSound.makePattern`, `PainkillerPanel.clamped`,
`TimerModel.blinkPhase`/`urgencyLevel` and all of `DiskMonitor`'s statics are internal
(not private) so waveform, geometry and the chime policy can be measured without a
speaker, a second monitor or a full disk. `PAINKILLER_SILENT=1` runs the alarm without
audio; `DiskMonitor.init(interval:)` compresses the 5-minute window so the sampling loop
can be driven end-to-end in a second. `PowerAssertions` shells out to `pmset -g
assertions` — the only real authority on whether keep-awake worked. Only a file named
`main.swift` may hold top-level code, so each test suite is its own binary.
