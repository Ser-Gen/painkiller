#!/usr/bin/env bash
# Install/remove a per-user LaunchAgent that starts Painkiller at login.
#
# Points at /Applications/Painkiller.app by default so the agent does not depend on
# this source tree; override with PAINKILLER_APP=/path/to/Painkiller.app to test a build
# in place. Populate /Applications with ./build.sh --install
set -euo pipefail
cd "$(dirname "$0")"

LABEL="com.svasilev.painkiller"
PLIST="${HOME}/Library/LaunchAgents/${LABEL}.plist"
APP="${PAINKILLER_APP:-/Applications/Painkiller.app}"
EXEC="${APP}/Contents/MacOS/Painkiller"
LOG="${HOME}/Library/Logs/Painkiller.log"

usage() { echo "usage: $0 {install|uninstall|status}"; exit 64; }
[ $# -eq 1 ] || usage

case "$1" in
install)
  if [ ! -x "$EXEC" ]; then
    echo "no app at ${APP}" >&2
    echo "  run ./build.sh --install, or set PAINKILLER_APP to an existing bundle" >&2
    exit 1
  fi
  mkdir -p "${HOME}/Library/LaunchAgents"
  cat > "$PLIST" <<PLIST_EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>${LABEL}</string>
	<key>ProgramArguments</key>
	<array>
		<string>${EXEC}</string>
	</array>
	<key>RunAtLoad</key>
	<true/>
	<key>KeepAlive</key>
	<dict>
		<key>SuccessfulExit</key>
		<false/>
	</dict>
	<key>StandardErrorPath</key>
	<string>${LOG}</string>
	<key>ProcessType</key>
	<string>Interactive</string>
</dict>
</plist>
PLIST_EOF
  plutil -lint "$PLIST" >/dev/null
  launchctl bootout "gui/$(id -u)/${LABEL}" 2>/dev/null || true
  launchctl bootstrap "gui/$(id -u)" "$PLIST"
  echo "installed ${PLIST}"
  echo "  exec: ${EXEC}"
  echo "  log:  ${LOG}"
  ;;
uninstall)
  launchctl bootout "gui/$(id -u)/${LABEL}" 2>/dev/null || true
  rm -f "$PLIST"
  echo "removed ${PLIST}"
  ;;
status)
  if launchctl print "gui/$(id -u)/${LABEL}" >/dev/null 2>&1; then
    launchctl print "gui/$(id -u)/${LABEL}" | grep -E '^[[:space:]]+(state|pid|program) ' || true
    echo "plist points at: $(plutil -extract ProgramArguments.0 raw -o - "$PLIST" 2>/dev/null || echo '?')"
  else
    echo "not loaded"
  fi
  ;;
*) usage ;;
esac
