#!/usr/bin/env bash
# Runs the test suite. Same toolchain as build.sh — nothing to install.
#
# PAINKILLER_SILENT keeps the alarm state machine running without playing the tone, so the
# suite does not blare 1 kHz beeps at whoever runs it.
set -uo pipefail
cd "$(dirname "$0")"

ARCH="$(uname -m)"
TARGET="${ARCH}-apple-macos14.0"
SDK="$(xcrun --show-sdk-path)"
OUT="build/tests"
mkdir -p "$OUT"
export PAINKILLER_SILENT=1

FAILED=0

run() {
    local name="$1"; shift
    printf '\n\033[1m%s\033[0m\n' "$name"
    if ! swiftc -O -target "$TARGET" -sdk "$SDK" \
            "$@" Tests/Support/Check.swift "Tests/${name}/main.swift" \
            -o "${OUT}/${name}" 2>&1 | sed 's/^/        /'; then
        :
    fi
    if [ ! -x "${OUT}/${name}" ]; then
        echo "        BUILD FAILED"
        FAILED=$((FAILED + 1))
        return
    fi
    "${OUT}/${name}" || FAILED=$((FAILED + 1))
}

run AlarmWaveform  Sources/AlarmSound.swift
run BlinkPhase     Sources/TimerModel.swift Sources/AlarmSound.swift Sources/Prefs.swift
run ScreenGeometry Sources/PainkillerPanel.swift Sources/Prefs.swift
run PowerAssertions Sources/Wakefulness.swift
run DiskLevels     Sources/DiskMonitor.swift Sources/AlarmSound.swift
run MicDevices     Sources/MicController.swift
run UsageLimits    Sources/UsageMonitor.swift Sources/DiskMonitor.swift \
                   Sources/AlarmSound.swift Sources/Prefs.swift
run BalanceReport  Sources/BalanceMonitor.swift Sources/Prefs.swift

echo
if [ "$FAILED" -eq 0 ]; then
    printf '\033[32mall suites passed\033[0m\n'
else
    printf '\033[31m%d suite(s) failed\033[0m\n' "$FAILED"
fi
exit "$FAILED"
