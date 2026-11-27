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

launchctl enable system/com.apple.audio.coreaudiod || true
launchctl kickstart -kp system/com.apple.audio.coreaudiod >/dev/null 2>&1 || \
  launchctl bootstrap system /System/Library/LaunchDaemons/com.apple.audio.coreaudiod.plist

echo "installed $DST and started com.apple.audio.coreaudiod"
