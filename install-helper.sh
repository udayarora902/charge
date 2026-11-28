#!/bin/bash
# Installs the root helper (needed for limits below 80%, discharge, heat protection, calibration, MagSafe light).
# Run: sudo ./install-helper.sh (or the app's "Enable extra features…")    Remove: sudo ./install-helper.sh --uninstall
set -euo pipefail
cd "$(dirname "$0")"
# Must be root: it writes into /Library and loads a job into the system launchd domain.
[ "$(id -u)" = 0 ] || { echo "Run with sudo"; exit 1; }
# The helper binary goes to /Library/PrivilegedHelperTools, its launchd job to /Library/LaunchDaemons.
LABEL=local.charge.helper
BIN=/Library/PrivilegedHelperTools/$LABEL
PLIST=/Library/LaunchDaemons/$LABEL.plist

# Unload any running copy first (the helper restores the charger when stopped), so installing again updates it.
launchctl bootout system/$LABEL 2>/dev/null || true
if [ "${1:-}" = "--uninstall" ]; then
  rm -f "$BIN" "$PLIST" /var/run/$LABEL.sock
  echo "Helper removed."; exit 0
fi

OWNER_UID="${1:-${SUDO_UID:-}}"  # the app passes the uid; plain sudo sets SUDO_UID
[ -n "$OWNER_UID" ] && [ "$OWNER_UID" != 0 ] || { echo "Run via sudo from your user account"; exit 1; }
SRC=local.charge.helper  # next to this script inside Charge.app, or in build/ in the source folder
[ -f "$SRC" ] || SRC=build/local.charge.helper
# Copy the helper as root:wheel, mode 755, since launchd runs it as root.
mkdir -p /Library/PrivilegedHelperTools
install -o root -g wheel -m 755 "$SRC" "$BIN"
# launchd job with socket activation on /var/run/local.charge.helper.sock. Mode 438 (0666) lets the app
# connect; the helper itself checks the caller's uid against OWNER_UID, which is passed as its argument.
cat > "$PLIST" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key><array><string>$BIN</string><string>$OWNER_UID</string></array>
  <key>Sockets</key><dict><key>Listener</key><dict>
    <key>SockPathName</key><string>/var/run/$LABEL.sock</string>
    <key>SockPathMode</key><integer>438</integer>
  </dict></dict>
  <key>ProcessType</key><string>Background</string>
</dict></plist>
PL
# Daemon plists must be root-owned and not writable by others; then load the job.
chown root:wheel "$PLIST"; chmod 644 "$PLIST"
launchctl bootstrap system "$PLIST"
echo "Helper installed (starts on demand, accepts commands only from uid $OWNER_UID)."
