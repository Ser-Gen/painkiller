# CLAUDE.md

Painkiller — a compact always-on-top macOS overlay: mic mute, clock, countdown
timer, keep-awake toggle, free-disk watch, Cloudflare trace lookup. Native
Swift/AppKit, no dependencies. See PLAN.md for design rationale.


## Commands

```sh
./build.sh                # swiftc → Painkiller.app → ad-hoc sign  (~3 s)
./build.sh --install      # ...then ditto to /Applications, restart the LaunchAgent
./test.sh                 # 8 suites, exits non-zero on failure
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
  UsageMonitor.swift   Claude usage limits read from ~/.claude.json
  BalanceMonitor.swift Balance + spend from a user-supplied command
  HotKey.swift         Carbon global hotkey (⌥⌘M, hardcoded)
  Prefs.swift          UserDefaults
Tests/{AlarmWaveform,BlinkPhase,ScreenGeometry,PowerAssertions,DiskLevels,
       MicDevices,UsageLimits,BalanceReport}/main.swift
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

**The usage readout follows a cache it cannot refresh.** `UsageMonitor` reads
`cachedUsageUtilization` from `~/.claude.json`; the app never calls an API, so the
numbers only move when Claude Code itself refreshes them. Three facts about that file
each look like a bug and are not. **File mtime is not the data's freshness** — Claude
Code rewrites the file constantly for unrelated reasons while leaving the usage block
untouched for a day at a time, so mtime-gating would report a 20-hour-old figure as
current (and would be slower: `stat` measured 20 µs against 14 µs to just read the file,
and 493 µs to read and parse all 60 KB — hence a plain 30 s poll and no gating).
**`resets_at: null` is normal**, not missing: it is how a window that has not started is
represented. And **a window whose `resets_at` has passed is withdrawn, not shown** — its
percentage describes a period that has ended. That last case was live in the file while
this was written: 98% against a reset eight minutes in the past. An old reading whose
window is still *open* is different — usage only rises within a window, so it is a true
floor, and is shown faded rather than withdrawn. The row keeps its reset time either
way; **how old a figure is lives only in the tooltip** — swapping the reset time for
"20h old" after an hour evicted the one thing the row exists to say.

**Severity comes from the file, never from a threshold of ours.** `limits[].severity`,
matched to a window by `kind` (`session`, `weekly_all`), is the only status source; the
percentage is displayed but never classified, so two systems can never disagree. Only
`normal` and `critical` have been observed — **any unrecognised token maps to yellow**,
because the one answer that must never be given for an unknown status is "normal", and
the raw token is shown in the tooltip so the middle state can be named by ear when it
first appears. Severity that is *absent* is grey, and `Severity.unknown` deliberately
sorts below `normal` so a status that merely went missing cannot read as a worsening and
chime. The chime fires only on `live` readings and only on a rise; a new window resets
the baseline to `normal` rather than to what it currently reads, so a window that rolls
over during sleep and returns already critical still announces itself. Chatter needs no
hysteresis here: within a window a percentage only rises, and a rollover drops it to
zero, which is a downgrade and therefore silent. `PAINKILLER_USAGE_FILE` overrides the
source path — `Tests/UsageLimits` must never read the real file, whose contents change
under it, and the monitor's last-good storage is injected so the suite never writes
UserDefaults. The last good snapshot is kept in Prefs for
`UsageMonitor.lastGoodMaxAge` (48 h) so a format change still shows something, after
which the number is dropped rather than presented as current.

**An absent file is not a broken one.** `UsageMonitor.read()` returns `.absent`,
`.unreadable` or `.parsed`, because collapsing the first two claimed "file format not
recognised" on any machine that had simply never run Claude Code — naming a fault that
does not exist, and hiding the real one when it does. `.absent` raises no banner and, if
nothing was ever read, draws no row at all; the reason lives in the tooltip. `.unreadable`
keeps the banner, which is the case it was written for.

**The balance row knows nothing about providers, on purpose.** A token never enters this
process: `BalanceMonitor` runs **a command the user names** and reads one JSON object off
its stdout, so switching providers is editing a script rather than rebuilding the app, and
a credential that never arrives here cannot leak from here — not into
`~/Library/Logs/Painkiller.log`, not into an error string, not into a tooltip. The contract
is `{balance, currency, spentToday, spentMonth, requestsToday, asOf}` with **every money
field optional**: providers disagree about what they even report (one reports a prepaid
balance and a month-to-date spend; many have one or the other but not both), and a contract
that demanded all of them would fit exactly one provider. A report with neither balance nor
spend is a *failure*, not an empty row — dashes are noise.

Four decisions worth keeping. **Money is `Decimal`, never `Double`** — currency has two
decimals, base 2 cannot represent them, and `400.10 - 399.99` in Double is not `0.11`.
The JSON number is routed through `NSNumber.stringValue` into `Decimal(string:)` precisely
so `371.84` survives. **Formatting ignores the locale** (`₽371.84`, `-₽5.25`, spaces
grouping thousands, sign outside the symbol): the app renders English on a Russian machine
everywhere else, and a balance whose decimal separator followed the system language would
read as a different number. **Staleness is computed at render time**, as in `DiskMonitor`,
but the stale figure is **withdrawn rather than faded** — a usage window only rises within
its window, so an old reading is a true floor; a balance moves both ways as you spend, so
an old one is not even a bound. And **the command is executed directly, never through a
shell**, with a check that its target is not group/world-writable: the config names an
arbitrary command, so a rewritable target turns a stolen file into stolen execution.

`.config/painkiller/balance.json` — `{"command": "...", "refreshMinutes": 10}` — is reread
on every poll, so an edit takes effect without restart; a missing file means the feature is
off and draws no row at all. `refreshMinutes` genuinely re-arms the poller (it was read and
ignored once, which a config asking for 1 m would have exposed). `PAINKILLER_BALANCE_CONFIG`
overrides the path, because the suite must never touch a config the user is editing by hand.
`BalanceMonitor.runCommand` adds a watchdog on top of the script's own `curl --max-time`: a
hung child holds its pipe open, and `readDataToEndOfFile` would block forever, leaking one
process per interval.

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
