// Regression test for a reported bug: a Bluetooth headset connected mid-session, macOS
// made it the default input, and the pill both named that headset and muted it — while
// the call app kept capturing from the built-in mic it had remembered. Pressing mute
// silenced a microphone nobody was listening to.
//
// The fix mutes every input device, so these checks pin the two rules that make the
// claim on the pill honest: "Muted" means *all* controllable devices are muted, and the
// name shown is the device actually capturing rather than the system default.
//
// The aggregation rules are pure functions over DeviceState, so the real hardware is
// never touched — this suite mutes nothing and reads nothing.
import CoreAudio
import Foundation

typealias Device = MicController.DeviceState

func device(_ name: String, controllable: Bool = true, muted: Bool = false,
            running: Bool = false, isDefault: Bool = false) -> Device {
    Device(name: name, controllable: controllable, muted: muted,
           running: running, isDefault: isDefault)
}

// MARK: - Muted means all of them

check("no devices is not muted", MicController.aggregateMuted([]) == false,
      "nothing to mute is not the same as safely muted")
check("one muted device is muted",
      MicController.aggregateMuted([device("built-in", muted: true)]))
check("one open device is not muted",
      MicController.aggregateMuted([device("built-in")]) == false)

// The reported bug, stated as a rule.
check("the headset muted but the built-in open is NOT muted",
      MicController.aggregateMuted([
          device("headset", muted: true, isDefault: true),
          device("built-in", muted: false, running: true),
      ]) == false,
      "this is exactly the state the old code displayed as 'Muted'")

check("both muted is muted",
      MicController.aggregateMuted([
          device("headset", muted: true, isDefault: true),
          device("built-in", muted: true),
      ]))

// A device we cannot control must not be able to veto the muted state forever — it is
// reported through isSupported instead.
check("an uncontrollable device is not counted",
      MicController.aggregateMuted([
          device("built-in", muted: true),
          device("weird interface", controllable: false, muted: false),
      ]),
      "otherwise one uncontrollable device pins the pill to 'open' for good")
check("only uncontrollable devices is not muted",
      MicController.aggregateMuted([device("weird", controllable: false)]) == false)

// MARK: - In use means any of them

check("nothing capturing", MicController.aggregateInUse([device("a"), device("b")]) == false)
check("any device capturing counts",
      MicController.aggregateInUse([device("headset", isDefault: true),
                                    device("built-in", running: true)]),
      "the non-default device is the one the call is using")
check("a device we cannot mute still reports capture",
      MicController.aggregateInUse([device("weird", controllable: false, running: true)]),
      "being heard through a device we do not control is when you most need to know")

// MARK: - Support

check("no devices is unsupported", MicController.anyControllable([]) == false)
check("one controllable device is enough",
      MicController.anyControllable([device("weird", controllable: false), device("built-in")]))

// MARK: - Which name to show

check("no devices", MicController.summaryName([]) == "no input device")
check("a lone device needs no suffix",
      MicController.summaryName([device("built-in", isDefault: true)]) == "built-in")

// The other half of the reported bug: the wrong name on screen.
check("the capturing device wins over the default",
      MicController.summaryName([
          device("headset", isDefault: true),
          device("built-in", running: true),
      ]) == "built-in +1",
      MicController.summaryName([device("headset", isDefault: true),
                                 device("built-in", running: true)]))

check("falls back to the default when nothing is capturing",
      MicController.summaryName([
          device("headset", isDefault: true),
          device("built-in"),
      ]) == "headset +1")

check("falls back to the first when there is no default either",
      MicController.summaryName([device("a"), device("b")]) == "a +1")

check("the count covers every other device",
      MicController.summaryName([device("a", running: true), device("b"), device("c")])
          == "a +2")

// MARK: - The tooltip

check("empty report", MicController.report([]) == "No input device")

let report = MicController.report([
    device("● Commo Loom", muted: true, isDefault: true),
    device("Микрофон MacBook Air", muted: true, running: true),
])
check("names every device", report.split(separator: "\n").count == 2, report)
check("marks the default", report.contains("● Commo Loom — muted, default"), report)
check("marks the capturing one", report.contains("Микрофон MacBook Air — muted, capturing"),
      report)

let openReport = MicController.report([device("built-in", muted: false, isDefault: true)])
check("an open mic says so", openReport.contains("open"), openReport)

let deafReport = MicController.report([device("weird", controllable: false, running: true)])
check("an uncontrollable device says why, not 'open'",
      deafReport.contains("no mute or volume control") && !deafReport.contains("open"),
      deafReport)

// MARK: - Against the real hardware
//
// Read-only: enumerating devices touches no mute and no volume. The machine may have any
// number of inputs, so the only safe assertion is that enumeration agrees with itself.

let discovered = MicController.inputDevices()
check("enumeration is stable", discovered == MicController.inputDevices(),
      "\(discovered.count) input device(s)")
check("no unknown ids leak through",
      discovered.allSatisfy { $0 != AudioObjectID(kAudioObjectUnknown) })
check("no duplicates", Set(discovered).count == discovered.count)

summarize()
