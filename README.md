# Painkiller

A compact always-on-top macOS pill: mic mute, clock, countdown timer, and a Cloudflare
trace lookup. See [PLAN.md](PLAN.md) for the design and the reasoning behind it.

## Build

```sh
./build.sh && open Painkiller.app
```

Needs only the Xcode **Command Line Tools** — no Xcode.app, no package manager, no
dependencies. A full rebuild takes a few seconds and the bundle is ~440 KB.

## Test

```sh
./test.sh
```

Three suites, same toolchain, nothing to install. Each exists because it caught a real
bug:

| Suite | Guards |
|---|---|
| `AlarmWaveform` | The alarm tone, measured — beep count, no clipping, a loop seam that doesn't click |
| `BlinkPhase` | That the alert blink cannot run while the timer is idle |
| `ScreenGeometry` | That the pill lands fully on-screen across monitor changes, plus 4000 fuzzed frames |

`test.sh` sets `PAINKILLER_SILENT=1`, which runs the alarm's state machine without playing
the tone. Exits non-zero if anything fails.

## Permissions

**None.** No microphone permission, no Accessibility permission, no notification
authorization. Muting is done by writing CoreAudio device properties (not gated by TCC)
and the global hotkey uses Carbon `RegisterEventHotKey` (unlike an event tap, it needs
no Accessibility grant). The app never opens a capture session.

Because the bundle is ad-hoc signed, Gatekeeper may want a right-click → **Open** the
first time.

## Use

| Action | How |
|---|---|
| Toggle mic | Click the mic pill, or press **⌥⌘M** from anywhere |
| Set a timer | Drag the slider (1–60 min), click **Start** |
| Silence the alarm | Click **Dismiss** |
| Audition the alarm | Right-click → **Test alarm** |
| Collapse / expand | Click the chevron, or click the collapsed pill |
| Move it | Drag the background |
| Cloudflare trace | Click **Trace**; **Copy** puts the full raw response on the clipboard |
| Quit | Right-click → **Quit Painkiller** |

Position, collapsed state, and timer duration persist across launches.

## The alarm

A synthesized clock-radio pattern rather than a single system chime: four ~110 ms beeps,
a gap, repeating until dismissed. Volume starts at 40% and escalates to full over 12
seconds, so it is noticeable first and insistent second. It gives up after 2 minutes.

Visually the **whole pill blinks red** — background wash and a thickened red border,
twice a second — in both the expanded and collapsed layouts. **Test alarm** previews the
sound and the blink together.

Tuning lives in `Sources/AlarmSound.swift` — `startVolume`, `rampDuration`, `maxDuration`,
and the beep/gap lengths in `makePattern`. Blink colour and rate are in the `body` of
`Sources/ContentView.swift`.

## Mic states

The dot crosses mute state with whether any process is actually capturing:

| Color | Meaning |
|---|---|
| 🔴 red | **Live** — unmuted and something is capturing you |
| 🟡 yellow | Armed — unmuted, nothing capturing |
| 🔵 blue | Muted, in a call — safely muted |
| ⚪️ grey | Muted, idle |

## Known limits

- **Conferencing apps won't sync.** Mute happens at the device level, so Zoom/Meet still
  show *their* button as unmuted while capturing silence.
- **The system orange indicator stays lit** while an app holds a capture session — it
  reports capture, not audio content.
- **Default input device only.** An app capturing from a different device won't register
  as "live".
- **Displays can come and go.** The pill is forced back on-screen when the display
  arrangement changes or when it expands past an edge. Its saved position is left alone,
  so unplugging a monitor relocates it for now but does not forget where you put it.
- **⌥⌘M is hardcoded.** Change it in `Sources/HotKey.swift` and rebuild.
- **The alarm stops itself after 2 minutes** if nobody dismisses it. The pill keeps
  pulsing so you still see that it fired.

## Uninstall

```sh
rm -rf Painkiller.app
defaults delete com.svasilev.painkiller
```
