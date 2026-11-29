#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Inside the hosted macOS guest (as root): install XnuAudio.driver and re-enable coreaudiod.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
SRC=${1:-$HERE/XnuAudio.driver}
DST="/Library/Audio/Plug-Ins/HAL/XnuAudio.driver"
HOST=${XNU_AUDIO_HOST:-}
PORT=${XNU_AUDIO_PORT:-}

[ -d "$SRC" ] || { echo "missing driver bundle: $SRC" >&2; exit 1; }

mkdir -p /Library/Audio/Plug-Ins/HAL
rm -rf "$DST"
ditto "$SRC" "$DST"

if [ -n "$HOST" ]; then
  /usr/libexec/PlistBuddy -c "Set :XnuAudioHost $HOST" "$DST/Contents/Info.plist"
fi
if [ -n "$PORT" ]; then
  /usr/libexec/PlistBuddy -c "Set :XnuAudioPort $PORT" "$DST/Contents/Info.plist"
fi
if [ -n "$HOST$PORT" ]; then
  codesign -s - --force "$DST"
fi

chown -R root:wheel "$DST"
chmod -R a+rX "$DST"

DISABLED_PLIST="/private/var/db/com.apple.xpc.launchd/disabled.plist"
if [ -f "$DISABLED_PLIST" ]; then
  /usr/libexec/PlistBuddy -c "Delete :com.apple.audio.coreaudiod" "$DISABLED_PLIST" >/dev/null 2>&1 || true
fi

# coreaudiod loads Apple's built-in BTAudioHALPlugin.driver, which connects to
# com.apple.BTAudioHALPlugin.xpc (owned by com.apple.bluetoothd). If bluetoothd is
# disabled in launchd, BTAudioHALPlugin retries bootstrap_look_up in a zero-delay
# loop (~5,000/s), spinning launchd (~78% CPU) and coreaudiod (~44% CPU + ~900 MB RSS).
# With bt-transport-override=10 (default in scripts/xnulinux-boot.sh), bluetoothd runs
# on the virtual transport at ~0% CPU and keeps BTAudioHALPlugin completely idle.
BOOTARGS_CUR=$(sysctl -n kern.bootargs 2>/dev/null || true)
if [[ " $BOOTARGS_CUR " == *" bt-transport-override="* ]]; then
  if [ -f "$DISABLED_PLIST" ]; then
    /usr/libexec/PlistBuddy -c "Delete :com.apple.bluetoothd" "$DISABLED_PLIST" >/dev/null 2>&1 || true
  fi
  launchctl enable system/com.apple.bluetoothd >/dev/null 2>&1 || true
  launchctl kickstart -k system/com.apple.bluetoothd >/dev/null 2>&1 || \
    launchctl bootstrap system /System/Library/LaunchDaemons/com.apple.bluetoothd.plist >/dev/null 2>&1 || true
else
  echo "warning: bt-transport-override=10 not in kern.bootargs; if com.apple.bluetoothd is disabled, BTAudioHALPlugin may spin coreaudiod/launchd" >&2
fi

launchctl enable system/com.apple.audio.coreaudiod || true
launchctl kickstart -kp system/com.apple.audio.coreaudiod >/dev/null 2>&1 || \
  launchctl bootstrap system /System/Library/LaunchDaemons/com.apple.audio.coreaudiod.plist

echo "installed $DST and started com.apple.audio.coreaudiod"
