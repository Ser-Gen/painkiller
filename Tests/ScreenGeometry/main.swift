// Multi-monitor placement. `PainkillerPanel.clamped(_:to:)` is pure precisely so this can
// run without physically unplugging a display.
//
// The layout below mirrors a real four-display arrangement: a built-in screen at the
// origin with three externals extending to its left.
import AppKit
import Foundation

let builtIn  = NSRect(x: 0, y: 0, width: 1440, height: 875)
let left     = NSRect(x: -1920, y: -101, width: 1920, height: 1080)
let farLeft  = NSRect(x: -3840, y: -221, width: 1920, height: 1200)
let farthest = NSRect(x: -5760, y: -101, width: 1920, height: 1080)
let allScreens = [builtIn, left, farLeft, farthest]
let laptopOnly = [builtIn]

func fullyVisible(_ rect: NSRect, _ screens: [NSRect]) -> Bool {
    screens.contains { $0.contains(rect) }
}

// A window already fully visible must never be nudged.
let settled = NSRect(x: -1569, y: 727, width: 300, height: 120)
check("leaves a visible window alone", PainkillerPanel.clamped(settled, to: allScreens) == settled)

// Every external unplugged while the pill was on one of them.
let rescued = PainkillerPanel.clamped(settled, to: laptopOnly)
check("rescues a stranded window", fullyVisible(rescued, laptopOnly), "\(rescued)")

// A mere intersection test would accept this; the window is 99% off-screen.
let sliver = NSRect(x: -299, y: 400, width: 300, height: 120)
check("a one-pixel overlap is not good enough", builtIn.intersects(sliver))
check("pulls a sliver fully on", fullyVisible(PainkillerPanel.clamped(sliver, to: laptopOnly), laptopOnly))

// Not a monitor problem at all: expanding near the right edge grows past it, because
// resizing keeps the top-left corner fixed.
let expanded = NSRect(x: 1440 - 96 - 24, y: 800, width: 300, height: 120)
check("expanding at the edge overflows", !fullyVisible(expanded, laptopOnly),
      "maxX \(expanded.maxX)")
check("expansion is pulled back", fullyVisible(PainkillerPanel.clamped(expanded, to: laptopOnly), laptopOnly))

// Degenerate inputs must not crash or invent nonsense.
check("no screens: unchanged", PainkillerPanel.clamped(settled, to: []) == settled)
let oversized = NSRect(x: -9000, y: -9000, width: 4000, height: 3000)
check("window bigger than screen pins to its origin",
      PainkillerPanel.clamped(oversized, to: laptopOnly).origin == builtIn.origin)

// Fuzz across plausible arrangements.
let arrangements: [[NSRect]] = [
    allScreens, laptopOnly, [left], [builtIn, left], [farLeft, farthest], [builtIn, farthest],
]
var seed: UInt64 = 12345
func random(_ low: Int, _ high: Int) -> CGFloat {
    seed = seed &* 6364136223846793005 &+ 1442695040888963407
    return CGFloat(low + Int((seed >> 33) % UInt64(high - low)))
}
var bad = 0
var example = ""
for _ in 0..<4000 {
    let screens = arrangements[Int(random(0, arrangements.count))]
    let frame = NSRect(x: random(-7000, 3000), y: random(-2000, 2000),
                       width: random(60, 400), height: random(30, 200))
    let result = PainkillerPanel.clamped(frame, to: screens)
    if !fullyVisible(result, screens) {
        bad += 1
        if example.isEmpty { example = "\(frame) with \(screens.count) screens -> \(result)" }
    }
}
check("4000 random frames all end up fully visible", bad == 0,
      bad == 0 ? "" : "\(bad) failures, e.g. \(example)")

summarize()
