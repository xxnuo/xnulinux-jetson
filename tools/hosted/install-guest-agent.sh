#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Inside hosted macOS (as root or with sudo): install/remove/check xnulinux.guest-agent LaunchDaemon.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
SRC="${XNU_GUEST_AGENT_SRC:-$HERE/xnu-guest-agent.pl}"
DST="/usr/local/bin/xnu-guest-agent.pl"
PLIST="/Library/LaunchDaemons/xnulinux.guest-agent.plist"
LABEL="xnulinux.guest-agent"
URL="${XNU_GUEST_UPDATE_URL:-http://192.168.77.1:5990}"
INTERVAL="${XNU_GUEST_UPDATE_INTERVAL:-30}"
ACTION="${1:-install}"

usage() {
  cat <<EOF
Usage: $(basename "$0") [install|remove|status]
  install   Install $DST and $PLIST, then load system LaunchDaemon
  remove    Unload and remove $PLIST and $DST
  status    Show launchctl status and /tmp/xnu-guest-agent.log tail
EOF
}

run_root() {
  if [ "$(id -u)" = 0 ]; then
    "$@"
  else
    sudo "$@"
  fi
}

cmd_install() {
  [ -f "$SRC" ] || { echo "error: missing $SRC" >&2; exit 1; }
  run_root mkdir -p /usr/local/bin /Library/LaunchDaemons
  run_root cp -f "$SRC" "$DST"
  run_root chown root:wheel "$DST"
  run_root chmod 0755 "$DST"

  local tmp_plist
  tmp_plist=$(mktemp /tmp/xnu-guest-agent-plist.XXXXXX)
  cat > "$tmp_plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>$LABEL</string>
	<key>ProgramArguments</key>
	<array>
		<string>/usr/bin/perl</string>
		<string>$DST</string>
		<string>--url</string>
		<string>$URL</string>
		<string>--interval</string>
		<string>$INTERVAL</string>
	</array>
	<key>RunAtLoad</key>
	<true/>
	<key>KeepAlive</key>
	<true/>
	<key>ThrottleInterval</key>
	<integer>10</integer>
	<key>StandardErrorPath</key>
	<string>/tmp/xnu-guest-agent.log</string>
</dict>
</plist>
EOF
  run_root cp -f "$tmp_plist" "$PLIST"
  rm -f "$tmp_plist"
  run_root chown root:wheel "$PLIST"
  run_root chmod 0644 "$PLIST"

  run_root launchctl bootout "system/$LABEL" >/dev/null 2>&1 || true
  run_root launchctl bootstrap system "$PLIST"
  run_root launchctl kickstart -k "system/$LABEL" >/dev/null 2>&1 || true
  echo "installed $DST and started $LABEL (-> $URL)"
}

cmd_remove() {
  run_root launchctl bootout "system/$LABEL" >/dev/null 2>&1 || true
  run_root rm -f "$PLIST" "$DST"
  echo "removed $LABEL"
}

cmd_status() {
  run_root launchctl print "system/$LABEL" 2>&1 | head -n 25 || true
  [ -f /tmp/xnu-guest-agent.log ] && tail -n 15 /tmp/xnu-guest-agent.log || true
}

case "$ACTION" in
  install) cmd_install ;;
  remove)  cmd_remove ;;
  status)  cmd_status ;;
  -h|--help) usage ;;
  *) echo "unknown subcommand: $ACTION" >&2; usage >&2; exit 2 ;;
esac
