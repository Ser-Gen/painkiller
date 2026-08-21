import Foundation

private var failures = 0
private var total = 0

func check(_ label: String, _ ok: Bool, _ detail: String = "") {
    total += 1
    if !ok { failures += 1 }
    let mark = ok ? "  ok  " : "  FAIL"
    let suffix = detail.isEmpty ? "" : "  — \(detail)"
    print("\(mark)  \(label)\(suffix)")
}

/// Prints the tally and exits non-zero if anything failed, so `test.sh` can react.
func summarize() -> Never {
    if failures == 0 {
        print("        \(total) checks passed")
        exit(0)
    }
    print("        \(failures) of \(total) checks FAILED")
    exit(1)
}
