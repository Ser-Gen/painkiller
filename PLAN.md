# Painkiller — implementation plan

A compact always-on-top macOS overlay: mic mute toggle, clock, countdown timer, and a
Cloudflare trace button. Built with the toolchain already on this machine.

## Locked decisions

| Question | Decision |
|---|---|
| Mic semantics | Mute the **default input device** via CoreAudio. All apps hear silence. |
| Mic feedback | **Four-state pill** from mute + live capture detection. No level meter. |
| Timer | **Slider**, 1–60 min, 1-min steps; live value shown while dragging. |
| Timer alert | **Repeating synthesized alarm + red blinking pill.** No Notification Center, no permissions. |
| Hotkey | **Hardcoded ⌥⌘M**, toggle only. |
| Overlay form | **Floating pill that collapses** to a small state dot. |
| Trace display | **Parsed key fields** (ip, loc, colo, warp, tls) + copy-raw button. |

## Tech choice: Swift + AppKit, no package manager

Verified on this machine, not assumed:

- Command Line Tools 2.9 GB already installed; `swiftc` 5.10, SDK at
  `/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk`.
- A probe importing AppKit, SwiftUI, CoreAudio and Carbon.HIToolbox **compiled and ran**
  against that SDK. Output binary: 53 KB. (`AVFoundation` is deliberately absent from the
  design — see *Mic feedback* below.)
- `codesign`, `plutil`, `iconutil`, `actool` all present at `/usr/bin`.

**Disk is the binding constraint: 4.6 GB free.** This approach installs nothing —
no Xcode.app, no crates, no npm. Expected footprint of the finished project is
under 5 MB including the built `.app`.

Rust was considered and rejected: it would still link against the same CLT SDK, still
need Objective-C bridging for NSPanel/CoreAudio/Carbon, and would add hundreds of MB of
crates plus a `target/` directory — cost with no capability gain. Electron/Tauri are
out for the same reason, an order of magnitude worse.

## Architecture

Single non-sandboxed `LSUIElement` app (no Dock icon, no menu bar clutter).
SwiftUI views hosted in an AppKit `NSPanel` — AppKit is required for the window
behavior SwiftUI can't express; SwiftUI keeps the view code small.

```
overlay-app/
  build.sh              # swiftc → assemble .app → ad-hoc codesign
  Info.plist            # LSUIElement=true, bundle id, version
  Sources/
    main.swift          # NSApplication bootstrap, .accessory policy
    PainkillerPanel.swift  # NSPanel subclass: floating, non-activating, all-Spaces
    MicController.swift # CoreAudio mute, in-use detection, device-change observation
    HotKey.swift        # Carbon RegisterEventHotKey wrapper
    TimerModel.swift    # fire-date countdown + alert
    TraceService.swift  # URLSession fetch + k=v parse
    ContentView.swift   # SwiftUI: expanded + collapsed layouts
    Prefs.swift         # UserDefaults: position, collapsed state, last duration
```

### Window behavior (`PainkillerPanel.swift`)

- `NSPanel`, styleMask `[.borderless, .nonactivatingPanel]`, `isFloatingPanel = true`.
- `level = .statusBar` (25). `.screenSaver` (1000) is held in reserve — it sits above
  the menu bar, which is more aggressive than this needs to be.
- `collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]` so it
  survives Space switches and rides above other apps' fullscreen windows.
- `hidesOnDeactivate = false`, clear background, `NSVisualEffectView` blur behind.
- `isMovableByWindowBackground = true` for dragging; frame persisted to `UserDefaults`.
- Re-clamped fully on-screen on `didChangeScreenParameters` *and* on window resize.
  `PainkillerPanel.clamped(_:to:)` is pure, so multi-monitor behaviour is tested without
  unplugging anything. Programmatic relocations are not saved, so the user's chosen spot
  returns when a display does.

**Why non-activating matters:** clicking the mic button must not pull focus away from
Zoom/Meet. A normal window would deactivate the call app on every click.

The slider choice pays off here: a non-activating panel can take mouse events without
becoming key, but *text editing* needs key status. With no text field anywhere in the
UI, the panel never needs to steal key focus.

### Mic control (`MicController.swift`)

1. Read `kAudioHardwarePropertyDefaultInputDevice`.
2. Set `kAudioDevicePropertyMute` on `kAudioObjectPropertyScopeInput`.
   Probe confirmed on the current device: `hasMute: true, muteSettable: true`.
3. **Fallback** if a device lacks mute: enumerate real channels from the stream
   configuration and set `kAudioDevicePropertyVolumeScalar` per channel. Note the probe
   found **no** volume scalar on channel 1 of the current device — so this path is
   genuinely secondary, and if neither property exists the toggle must render as
   *unsupported* rather than silently failing.
4. `AudioObjectAddPropertyListenerBlock` on the mute property → UI reflects mutes made
   from elsewhere (menu bar, another tool).
5. Listener on the default-input-device property → rebind when AirPods connect/drop.

Requires **no** microphone TCC permission: writing device properties is not gated by
TCC, and the app never opens a capture session. No permission dialog on first launch.

### Mic feedback: is the mic actually live?

`kAudioDevicePropertyDeviceIsRunningSomewhere` reports whether *any* process currently
holds a capture stream on the device. Verified on the current device: readable, and
`AudioObjectAddPropertyListenerBlock` installs cleanly (status 0) for live updates.
Free — no TCC permission, no orange indicator of our own.

Crossed with mute state it gives four distinct states, which is the whole feature:

| In use | Muted | Pill shows |
|---|---|---|
| no  | no  | idle, armed |
| no  | yes | idle, muted |
| **yes** | **no** | **live — you are being heard** |
| yes | yes | in a call, safely muted |

Two caveats to carry into M1:

- **Default input device only.** An app capturing from a *different* device won't
  register. Self-consistent, since that's also the device we mute — but the dot
  describes the device we control, not the whole system.
- **Possible false positives.** Voice Control, dictation, or a browser tab holding a
  stream open will also flip the flag. Observe for a day before trusting it; if noisy,
  surface only the "live" state and stay quiet otherwise.

**Rejected: a real level meter (RMS/VU).** No CoreAudio property exposes signal level —
the only level-ish properties in the headers are `ChannelNominalLineLevel` (an input
gain *setting*) and `PhantomPower`. Real metering needs an `AVAudioEngine` tap or
`AVAudioRecorder`, which costs a microphone permission prompt, our own orange indicator,
and a continuously running IOProc. Worse, because we mute at the HAL level our own tap
reads **silence while muted** — so a meter sits at zero exactly when muted and cannot
deliver the one thing meters are wanted for, "you're talking while muted." That would
need a virtual audio driver (BlackHole-style, DriverKit + installer), which is out of
scope on this disk budget.

> Untested assumption: that HAL mute zeroes the signal for *our own* capture client is
> reasoned from HAL semantics, not measured — verifying it would fire a mic permission
> prompt. It only matters if the meter is ever revisited; a ten-minute experiment settles it.

### Hotkey (`HotKey.swift`)

Carbon `RegisterEventHotKey` with `cmdKey | optionKey` + `kVK_ANSI_M`. Deprecated but
functional, and unlike `NSEvent.addGlobalMonitorForEvents` or a `CGEventTap` it needs
**no Accessibility permission** — no prompt, no System Settings trip. This is the single
reason the answer is "toggle only": push-to-talk needs key-up events, which would force
the event-tap path and its permission grant.

### Timer (`TimerModel.swift`)

Slider sets 1–60 min. On start, store an absolute `fireDate`; a 0.5 s tick computes
remaining as `fireDate - Date()`. Never decrement a counter — that drifts and breaks
across sleep. At zero: a repeating alarm plus a pulse animation that continues until dismissed.
Clock reuses the same tick, aligned to the second boundary.

A single `NSSound` chime was tried first and rejected in use — one-shot system sounds are
short and easy to miss. `AlarmSound.swift` synthesizes the clock-radio pattern instead:
four ~110 ms beeps at 1046 Hz with a 1568 Hz overtone for edge, 87 ms apart, a 709 ms
tail, looped. Volume escalates 40% → 100% over 12 s and the noise stops after 2 minutes
even if undismissed. Output-only audio needs no TCC permission. Falls back to a repeating
system sound if the audio engine cannot start.

*Measured, not trusted by ear:* 4 beeps per 1.420 s loop, peak 0.900 (no clipping),
first and last sample both 0.0000 so the loop seam does not click.

The blink phase is computed from elapsed time in `TimerModel`, not driven by a SwiftUI
`repeatForever` animation. The first attempt used one, and it left the border flashing
red while idle: a `repeatForever` animation stays attached to the properties it touched
and keeps interpolating between the last two values it saw, so setting the driving state
back to `false` does not stop it. A phase derived from `state == .fired` cannot get
stuck, and is testable without a screen.

### Trace (`TraceService.swift`)

`URLSession` GET `https://cloudflare.com/cdn-cgi/trace`, split on newlines, `k=v` into a
dictionary, surface `ip`, `loc`, `colo`, `warp`, `tls`. Copy button puts the raw body on
`NSPasteboard`. Offline/timeout renders inline in the panel. Non-sandboxed, so no network
entitlement needed.

### Build (`build.sh`)

`swiftc -O Sources/*.swift -o Painkiller`, assemble `Painkiller.app/Contents/{MacOS,Resources}`,
write `Info.plist`, then `codesign -s - --force` (ad-hoc). A stable bundle id plus a
stable ad-hoc signature keeps any future permission grants from resetting on rebuild.
Full rebuild should take a few seconds.

## Milestones

Each milestone ends at something runnable. **M0–M4 are implemented and building clean**; see the status notes below for what is verified versus what still needs a human at the keyboard.

- **M0 — Skeleton.** `build.sh` produces a launchable `.app`; empty pill floats above all
  windows, drags, survives a Space switch. *Accept:* stays visible over a fullscreen app.
- **M1 — Mic.** Toggle + ⌥⌘M, external-change and device-switch listeners, four-state
  in-use indicator. *Accept:* toggle from an unfocused app; verify silence in QuickTime;
  unplug/replug a device and confirm state re-syncs; open Photo Booth and confirm the
  pill flips to "live", then close it and confirm it clears.
- **M2 — Clock + timer.** Slider, countdown, sound + pulse.
  *Accept:* set 2 min, sleep the lid for 1 min, confirm it fires on time.
- **M3 — Trace.** Fetch, parse, display, copy; offline path renders an error.
- **M4 — Polish.** Collapse/expand, persisted frame/collapsed/duration.
  Launch-at-login was **not** implemented: `SMAppService` registration is unreliable for
  an ad-hoc-signed bundle living outside `/Applications`, so it would fail in exactly the
  configuration this project ships. Add it if the app ever gets a real signing identity.

### Verified

- Bundle builds warning-free at 436 KB; on-screen window confirmed at layer 25
  (`.statusBar`), 300x120, auto-sized by SwiftUI.
- Mute round-trip on the real device: set/read 1 and 0, `OSStatus 0` both ways.
- Hotkey registers with no error, so nothing else on this system claims ⌥⌘M.
- Endpoint returns all five parsed fields (`ip`, `colo`, `loc`, `tls`, `warp`).
- Process survives external mute churn from another process; ~33 MB RSS.

### Still needs manual confirmation

- The "live" dot flipping when a real capture starts — needs an app like Photo Booth to
  open a stream; automating it would fire a microphone permission prompt.
- Behaviour over another app's fullscreen Space, and the ⌥⌘M hotkey while unfocused.
- Visual layout: rendering could not be screenshotted without granting Screen Recording.

## Tests

`./test.sh` builds and runs three suites from `Tests/`, using only the CLT toolchain.
Each was written to pin down a bug that actually occurred, not for coverage:
`AlarmWaveform` measures the synthesized tone, `BlinkPhase` is the regression test for
the blink running while idle, and `ScreenGeometry` fuzzes window placement across
display arrangements.

The suite is verified to fail when the code is broken — deliberately regressing each of
the three areas produces a non-zero exit and names the broken behaviour.

Two seams exist purely for testability, both narrow: `PAINKILLER_SILENT=1` runs the alarm
state machine without audio, and `AlarmSound.makePattern` / `PainkillerPanel.clamped` are
internal rather than private so the waveform and the geometry can be measured without a
speaker or a second monitor.

## Risks and honest caveats

- **Conferencing UI won't sync.** Device-level mute means Zoom/Meet/Slack still show
  *their* button as unmuted while capturing silence. This was the accepted trade; the
  alternative needed Accessibility permission and a per-app shortcut table.
- **The orange mic indicator stays lit** while an app holds a capture session — it
  reports capture, not audio content. Expected, not a bug.
- **⌥⌘M may collide.** It's hardcoded per your choice. `RegisterEventHotKey` fails
  loudly when the combo is taken; the app should log it rather than appear dead. Moving
  it later is a one-line change plus rebuild.
- **Carbon hotkeys are deprecated.** Still supported in macOS 14 with no announced
  removal; the event-tap replacement costs a permission prompt.
- **Ad-hoc signature** means Gatekeeper will need a right-click-Open on first launch.

## Decided by default (say the word to change)

- On input-device switch, adopt the **new device's actual mute state** rather than
  forcing the previous one — forcing surprises you when a device was already muted.
- Collapse is **click-to-toggle** on the dot and remembered across launches — not
  hover-based, which fires accidentally when the cursor crosses the overlay.
- Collapsed pill shows the **mic dot and remaining time**, nothing else.
