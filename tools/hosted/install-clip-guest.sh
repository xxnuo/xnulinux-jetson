#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Inside hosted macOS (as root or with sudo): install/remove/check xnulinux.clip-sync LaunchAgent.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
SRC="${XNU_CLIP_GUEST_SRC:-$HERE/xnu-clip-guest.pl}"
DST="/usr/local/bin/xnu-clip-guest.pl"
PLIST="/Library/LaunchAgents/xnulinux.clip-sync.plist"
LABEL="xnulinux.clip-sync"
HOST="${XNU_CLIP_HOST:-192.168.77.1}"
PORT="${XNU_CLIP_PORT:-5989}"
TOKEN="${XNU_CLIP_TOKEN:-}"
ACTION="${1:-install}"

usage() {
  cat <<EOF
Usage: $(basename "$0") [install|remove|status]
  install   Install $DST and $PLIST, then start inside Aqua GUI session
  remove    Unload and remove $PLIST and $DST
  status    Show launchctl status and /tmp/xnu-clip-guest.log tail
EOF
}

resolve_desktop_user() {
  if [ -n "${TARGET_USER:-}" ] && [ "$TARGET_USER" != "root" ]; then
    printf '%s\n' "$TARGET_USER"
    return 0
  fi
  if [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != "root" ]; then
    printf '%s\n' "$SUDO_USER"
    return 0
  fi
  if [ -e /dev/console ]; then
    local cu
    cu=$(stat -f %Su /dev/console 2>/dev/null || true)
    case "$cu" in
      ""|root|loginwindow|_windowserver) ;;
      *) printf '%s\n' "$cu"; return 0 ;;
    esac
  fi
  local alu
  alu=$(defaults read /Library/Preferences/com.apple.loginwindow autoLoginUser 2>/dev/null || true)
  case "$alu" in
    ""|root|loginwindow|_windowserver) ;;
    *) printf '%s\n' "$alu"; return 0 ;;
  esac
  local u
  u=$(id -un)
  [ "$u" != "root" ] && printf '%s\n' "$u" && return 0
  return 1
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
  local user uid
  user=$(resolve_desktop_user) || { echo "error: unable to resolve macOS desktop user" >&2; exit 1; }
  uid=$(id -u "$user")

  run_root mkdir -p /usr/local/bin /Library/LaunchAgents
  run_root cp -f "$SRC" "$DST"
  run_root chown root:wheel "$DST"
  run_root chmod 0755 "$DST"

  local token_xml=""
  if [ -n "$TOKEN" ]; then
    token_xml=$(printf '\t\t<string>--token</string>\n\t\t<string>%s</string>\n' "$TOKEN")
  fi

  local tmp_plist
  tmp_plist=$(mktemp /tmp/xnu-clip-plist.XXXXXX)
  cat > "$tmp_plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>$LABEL</string>
	<key>LimitLoadToSessionType</key>
	<string>Aqua</string>
	<key>ProgramArguments</key>
	<array>
		<string>/usr/bin/perl</string>
		<string>$DST</string>
		<string>--connect</string>
		<string>$HOST</string>
		<string>--port</string>
		<string>$PORT</string>
${token_xml}	</array>
	<key>RunAtLoad</key>
	<true/>
	<key>KeepAlive</key>
	<true/>
	<key>ThrottleInterval</key>
	<integer>2</integer>
	<key>StandardErrorPath</key>
	<string>/tmp/xnu-clip-guest.log</string>
</dict>
</plist>
EOF
  run_root cp -f "$tmp_plist" "$PLIST"
  rm -f "$tmp_plist"
  run_root chown root:wheel "$PLIST"
  run_root chmod 0644 "$PLIST"

  run_root launchctl bootout "gui/$uid/$LABEL" >/dev/null 2>&1 || true
  if run_root launchctl print "gui/$uid" >/dev/null 2>&1; then
    run_root launchctl bootstrap "gui/$uid" "$PLIST"
    run_root launchctl kickstart -k "gui/$uid/$LABEL"
  else
    echo "note: gui/$uid session not active yet; LaunchAgent will start on GUI login"
  fi
  echo "installed $DST and started $LABEL for $user (uid=$uid -> $HOST:$PORT)"
}

cmd_remove() {
  local user uid
  user=$(resolve_desktop_user 2>/dev/null || true)
  if [ -n "$user" ]; then
    uid=$(id -u "$user" 2>/dev/null || true)
    [ -n "$uid" ] && run_root launchctl bootout "gui/$uid/$LABEL" >/dev/null 2>&1 || true
  fi
  run_root rm -f "$PLIST" "$DST"
  echo "removed $LABEL"
}

cmd_status() {
  local user uid
  user=$(resolve_desktop_user 2>/dev/null || true)
  if [ -n "$user" ]; then
    uid=$(id -u "$user")
    echo "user=$user uid=$uid"
    run_root launchctl print "gui/$uid/$LABEL" 2>&1 | head -n 25 || true
  fi
  [ -f /tmp/xnu-clip-guest.log ] && tail -n 15 /tmp/xnu-clip-guest.log || true
}

case "$ACTION" in
  install) cmd_install ;;
  remove)  cmd_remove ;;
  status)  cmd_status ;;
  -h|--help) usage ;;
  *) echo "unknown subcommand: $ACTION" >&2; usage >&2; exit 2 ;;
esac
