#!/usr/bin/env bash
# Build Painkiller.app using only the Command Line Tools. No package manager, no Xcode.
set -euo pipefail
cd "$(dirname "$0")"

APP="Painkiller.app"
BIN="Painkiller"
LABEL="com.svasilev.painkiller"
DEST="/Applications/${APP}"
INSTALL=0

usage() { echo "usage: $0 [--install]"; exit 64; }
while [ $# -gt 0 ]; do
  case "$1" in
    --install) INSTALL=1 ;;
    -h|--help) usage ;;
    *) echo "unknown option: $1" >&2; usage ;;
  esac
  shift
done

ARCH="$(uname -m)"
TARGET="${ARCH}-apple-macos14.0"
SDK="$(xcrun --show-sdk-path)"

rm -rf "$APP" build
mkdir -p build

echo "compiling (${TARGET})..."
swiftc -O -target "$TARGET" -sdk "$SDK" Sources/*.swift -o "build/${BIN}"

echo "assembling bundle..."
mkdir -p "${APP}/Contents/MacOS" "${APP}/Contents/Resources"
cp "build/${BIN}" "${APP}/Contents/MacOS/${BIN}"
cp Info.plist "${APP}/Contents/Info.plist"
printf 'APPL????' > "${APP}/Contents/PkgInfo"

echo "ad-hoc signing..."
codesign --sign - --force "${APP}" 2>/dev/null

echo "built ${APP} ($(du -sh "${APP}" | cut -f1))"

[ "$INSTALL" -eq 1 ] || exit 0

# --- install to /Applications -------------------------------------------------
# rm before ditto: ditto merges into an existing bundle and would leave stale files.
# A running instance keeps its old inode, so it must be restarted to pick this up.
echo "installing to ${DEST}..."
[ -w /Applications ] || { echo "/Applications is not writable by $(id -un)" >&2; exit 1; }
rm -rf "$DEST"
ditto "$APP" "$DEST"
codesign --verify --deep --strict "$DEST" || { echo "signature broken after copy" >&2; exit 1; }

if launchctl print "gui/$(id -u)/${LABEL}" >/dev/null 2>&1; then
  launchctl kickstart -k "gui/$(id -u)/${LABEL}"
  echo "installed; LaunchAgent restarted"
elif pgrep -f "${DEST}/Contents/MacOS/${BIN}" >/dev/null; then
  echo "installed; a copy is still running from the old bundle — quit and reopen it"
else
  echo "installed (not currently running)"
fi
