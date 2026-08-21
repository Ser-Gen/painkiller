# CLAUDE.md

Compact always-on-top macOS overlay: mic mute, clock, countdown timer, Cloudflare trace
lookup. Native Swift/AppKit, no dependencies. See PLAN.md for design rationale.

## Commands

```sh
./build.sh                # swiftc → Overlay.app → ad-hoc sign  (~3 s)
./build.sh --install      # ...then ditto to /Applications, restart the LaunchAgent
./test.sh                 # 3 suites, exits non-zero on failure
./login-item.sh install   # LaunchAgent → the /Applications copy (also: uninstall|status)
```

## Structure

```
Sources/
  main.swift           NSApplication bootstrap, .accessory policy, wiring
  OverlayPanel.swift   NSPanel: floating, non-activating, screen clamping
  ContentView.swift    SwiftUI: expanded + collapsed layouts, MicState
  MicController.swift  CoreAudio mute + in-use detection
  AlarmSound.swift     synthesized repeating alarm tone
  TimerModel.swift     countdown, clock tick, blink phase
  TraceService.swift   cdn-cgi/trace fetch + parse
  HotKey.swift         Carbon global hotkey (⌥⌘M, hardcoded)
  Prefs.swift          UserDefaults
Tests/{AlarmWaveform,BlinkPhase,ScreenGeometry}/main.swift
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
silently). "In use" comes from `kAudioDevicePropertyDeviceIsRunningSomewhere` — free,
but default-device-only and can false-positive on dictation.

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
/Applications copy at login; `open Overlay.app` in the project dir starts a *second*
one. Both panels restore the same saved origin so they stack invisibly, and both
register ⌥⌘M without error, so a press likely toggles twice and looks dead. Use
`./build.sh --install` (which restarts the agent) rather than opening the dev copy.

**Countdown uses an absolute `fireDate`**, never a decrementing counter, so it survives
sleep.

**Testability seams:** `AlarmSound.makePattern` and `OverlayPanel.clamped` are internal
(not private) so the waveform and geometry can be measured without a speaker or a second
monitor. `OVERLAY_SILENT=1` runs the alarm without audio. Only a file named `main.swift`
may hold top-level code, so each test suite is its own binary.
