// Verifies the keep-awake toggle against the only authority that matters: what the
// power manager thinks is asserted.
//
// There is no way to observe "the screen didn't lock" without sitting idle past the
// display-sleep timeout, so this asks `pmset -g assertions` instead — the same thing a
// human would check. The assertions are held for well under a second and released
// before the suite exits; the failure mode being guarded against is precisely one that
// *isn't* released.
import AppKit
import Foundation

/// Assertions owned by this process, by type, as power management reports them.
func assertedTypes() -> Set<String> {
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
    task.arguments = ["-g", "assertions"]
    let pipe = Pipe()
    task.standardOutput = pipe
    task.standardError = FileHandle.nullDevice
    guard (try? task.run()) != nil else { return [] }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    task.waitUntilExit()
    let output = String(decoding: data, as: UTF8.self)

    // Lines look like:
    //   pid 123(Tests): [0x...] 00:00:01 PreventUserIdleDisplaySleep named: "Painkiller — keep awake"
    let mine = "pid \(ProcessInfo.processInfo.processIdentifier)("
    var types: Set<String> = []
    for line in output.split(separator: "\n") where line.contains(mine) {
        for type in ["PreventUserIdleDisplaySleep", "PreventUserIdleSystemSleep"]
        where line.contains(type) {
            types.insert(type)
        }
    }
    return types
}

let baseline = assertedTypes()
check("nothing asserted before we start", baseline.isEmpty, "\(baseline)")

let wake = Wakefulness()
check("starts inactive", wake.isActive == false, "must not be a saved preference")

wake.setActive(true)
check("reports active", wake.isActive)

let held = assertedTypes()
check("display sleep is held off", held.contains("PreventUserIdleDisplaySleep"),
      "this is the one that blocks the lock screen")
check("system sleep is held off", held.contains("PreventUserIdleSystemSleep"), "\(held)")

// Re-asserting must not leak a second pair of assertion IDs — those would be
// unreleasable and would keep the machine awake until the process died.
wake.setActive(true)
check("re-arming is a no-op", assertedTypes().count == 2, "\(assertedTypes())")

wake.setActive(false)
check("reports inactive", wake.isActive == false)
check("both assertions released", assertedTypes().isEmpty, "\(assertedTypes())")

// Idempotent release: called from toggle, deinit and willTerminate, so it happens twice
// on a normal quit.
wake.setActive(false)
check("double release is safe", wake.isActive == false && assertedTypes().isEmpty)

// A full cycle must leave nothing behind — the stranded-assertion failure mode.
for _ in 0..<3 {
    wake.setActive(true)
    wake.setActive(false)
}
check("three cycles strand nothing", assertedTypes().isEmpty, "\(assertedTypes())")

summarize()
