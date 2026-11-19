# Painkiller

A compact always-on-top macOS pill: mic mute, clock, countdown timer, keep-awake toggle,
free-disk watch, Claude usage limits, a spendable balance readout, and a Cloudflare trace
lookup. See [PLAN.md](PLAN.md) for the design and the reasoning behind it.

## Build

```sh
./build.sh && open Painkiller.app
```

Needs only the Xcode **Command Line Tools** — no Xcode.app, no package manager, no
dependencies. A full rebuild takes about a minute cold and the bundle is ~1 MB.

## Test

```sh
./test.sh
```

Eight suites, same toolchain, nothing to install. Most exist because they caught a real
bug:

| Suite | Guards |
|---|---|
| `AlarmWaveform` | The alarm tone, measured — beep count, no clipping, a loop seam that doesn't click |
| `BlinkPhase` | That the alert blink cannot run while the timer is idle |
| `ScreenGeometry` | That the pill lands fully on-screen across monitor changes, plus 4000 fuzzed frames |
| `PowerAssertions` | That keep-awake really holds a power assertion, read off `pmset -g assertions` |
| `DiskLevels` | The disk tiers, the drain projection and the chime policy, driven through a fake drain |
| `MicDevices` | The mute aggregation rules across several devices, without touching a microphone |
| `UsageLimits` | The usage cache — withdrawn windows, severity mapping, the chime policy |
| `BalanceReport` | The balance contract — optional fields, exact money, staleness, refusing an unsafe script |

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
| Keep awake | Click **Keep awake** — holds off display and system sleep until clicked again |
| Quit | Right-click → **Quit Painkiller** |

Position, collapsed state, and timer duration persist across launches. Keep-awake
deliberately does not: a restored assertion would be a laptop that never sleeps in a bag.

## Balance and spend

Off by default. The overlay never holds a provider token and never knows which provider
you use: it runs **a command you name** and reads one JSON object off its stdout. Changing
providers means writing a new script, not rebuilding the app.

Create `~/.config/painkiller/balance.json`:

```json
{
  "command": "~/.config/painkiller/balance.sh",
  "refreshMinutes": 10
}
```

The command must print:

```json
{"balance":369.42,"currency":"RUB","spentToday":12.98,
 "spentMonth":229.49,"requestsToday":171,"asOf":"2026-11-19T10:00:00Z"}
```

Every money field is optional — report only what your provider actually tells you. `asOf`
may be omitted and defaults to "now". No config file means the feature stays off and draws
no row at all.

The row shows the balance, coloured orange below ₽50, with today's spend beside it. The
tooltip carries the month-to-date figure, the request count, how old the reading is, and
which command produced it. **A figure older than three refresh intervals is withdrawn**
rather than shown faded: a balance moves in both directions as you spend, so an old one is
not even a bound.

Two rules the app enforces, because the config names an arbitrary command:

- The target must not be group- or world-writable, and it is executed directly — never
  through a shell.
- A hung command is killed after 15 seconds. Give the script its own `curl --max-time`
  anyway; the app's watchdog is a backstop, not a substitute.

`~/Library/Logs/Painkiller.log` never receives the token, because the token never reaches
the app. Keep it in the Keychain and read it from the script:

```sh
/usr/bin/security find-generic-password -s balance-api -w
```

A working adapter is about 30 lines — read the token from the Keychain, call the
provider's endpoint, and rename its fields to the contract above. Use it as the template
for any other provider.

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
- **Every controllable input device is muted, not just the default one.** A call app is
  free to ignore the system default — Zoom/Meet/Teams remember a device by UID — so
  muting only the default would mute a mic nobody is recording from. "Muted" is claimed
  only when *every* controllable device is muted.
- **Displays can come and go.** The pill is forced back on-screen when the display
  arrangement changes or when it expands past an edge. Its saved position is left alone,
  so unplugging a monitor relocates it for now but does not forget where you put it.
- **⌥⌘M is hardcoded.** Change it in `Sources/HotKey.swift` and rebuild.
- **The alarm stops itself after 2 minutes** if nobody dismisses it. The pill keeps
  pulsing so you still see that it fired.

## Autostart

```sh
./login-item.sh install    # also: uninstall | status
```

Installs a per-user LaunchAgent pointing at `/Applications/Painkiller.app`, so it starts
at login and restarts after a crash — though not after a deliberate quit.

## Uninstall

```sh
./login-item.sh uninstall
rm -rf /Applications/Painkiller.app Painkiller.app
defaults delete com.svasilev.painkiller
rm -rf ~/.config/painkiller            # balance config and adapter script
security delete-generic-password -s balance-api
```
