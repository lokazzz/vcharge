#!/bin/zsh
# Runs vchargd as a temporary per-user launchd agent for development (no root, no signing).
# The real backend stays READ-ONLY unless --enable-writes is given (macOS native limit only; never SMC writes).
# Pass --simulated to avoid hardware entirely.
#
#   scripts/dev/dev-agent.sh start [--simulated | --enable-writes]
#   VCHARGE_XPC_USER=1 VCHARGE_MACH_SERVICE=vibecharge.dev.daemon .build/debug/vcharge status
#   scripts/dev/dev-agent.sh stop
set -euo pipefail
LABEL=vibecharge.dev.agent
SERVICE=vibecharge.dev.daemon
DIR="${TMPDIR:-/tmp}/vibecharge-dev-agent"
DOMAIN="gui/$(id -u)"
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"

case "${1:-}" in
  start)
    swift build --package-path "$ROOT" --product vchargd >/dev/null
    mkdir -p "$DIR"
    EXTRA=""
    [[ "${2:-}" == "--simulated" ]] && EXTRA="<string>--simulated</string>"
    [[ "${2:-}" == "--enable-writes" ]] && EXTRA="<string>--enable-writes</string>"
    cat > "$DIR/agent.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key><array>
    <string>$ROOT/.build/debug/vchargd</string>
    <string>--data-dir</string><string>$DIR</string>
    $EXTRA
  </array>
  <key>EnvironmentVariables</key><dict><key>VCHARGE_MACH_SERVICE</key><string>$SERVICE</string></dict>
  <key>MachServices</key><dict><key>$SERVICE</key><true/></dict>
  <key>StandardErrorPath</key><string>$DIR/daemon.log</string>
</dict></plist>
PLIST
    launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true
    launchctl bootstrap "$DOMAIN" "$DIR/agent.plist"
    echo "started; use: VCHARGE_XPC_USER=1 VCHARGE_MACH_SERVICE=$SERVICE $ROOT/.build/debug/vcharge status"
    ;;
  stop)
    launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null && echo "stopped" || echo "not running"
    rm -rf "$DIR"
    ;;
  *) echo "usage: $0 start [--simulated | --enable-writes] | stop"; exit 2 ;;
esac
