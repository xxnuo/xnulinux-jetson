#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-only
# In the hosted macOS, bind the hosted display (IOMFBUUID 44726F69-6456-4D00-0000-000000000001)
# to the system's sRGB profile via defaults (no clang / Command Line Tools required). Takes effect on next login/restart.
#
#   sh display-srgb.sh [srgb|reset|status]
#
# macOS synthesizes a custom ICC profile ("xnulinux Display-<UUID>.icc") for AppleParavirtDisplay that fails
# CGColorSpaceEqualToColorSpace(..., kCGColorSpaceSRGB), forcing WindowServer to run a per-pixel color-conversion shader
# on sRGB surfaces on the CPU. Binding sRGB Profile.icc halves Chrome's WindowServer CPU (~332% -> ~175% at 60 fps) and
# nudges a transparent/blurred browser window from ~11.5 to ~12.0 fps.
#
# When invoked as root (e.g. via sudo or the root serial console), automatically targets the desktop user
# ($TARGET_USER -> $SUDO_USER -> /dev/console owner -> loginwindow autoLoginUser) so that the logged-in GUI user's
# ~/Library/Preferences/ByHost/.GlobalPreferences.<UUID>.plist is updated instead of /var/root's.
set -e

DEV="${XNU_DISPLAY_DEV:-Device.mntr.44726F69-6456-4D00-0000-000000000001}"
PROFILE="/System/Library/ColorSync/Profiles/sRGB Profile.icc"
TARGET_USER="${TARGET_USER:-}"

resolve_target_user() {
  if [ -n "$TARGET_USER" ] && [ "$TARGET_USER" != "root" ]; then
    printf '%s\n' "$TARGET_USER"
    return 0
  fi
  if [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != "root" ]; then
    printf '%s\n' "$SUDO_USER"
    return 0
  fi
  if [ -e /dev/console ]; then
    cu=$(stat -f %Su /dev/console 2>/dev/null || true)
    case "$cu" in
      ""|root|loginwindow|_windowserver) ;;
      *) printf '%s\n' "$cu"; return 0 ;;
    esac
  fi
  alu=$(defaults read /Library/Preferences/com.apple.loginwindow autoLoginUser 2>/dev/null || true)
  case "$alu" in
    ""|root|loginwindow|_windowserver) ;;
    *) printf '%s\n' "$alu"; return 0 ;;
  esac
  return 1
}

AS_USER=""
USER_NOTE=""
if [ "$(id -u)" = 0 ]; then
  AS_USER=$(resolve_target_user || true)
  if [ -n "$AS_USER" ]; then
    USER_NOTE=" (user: $AS_USER)"
  else
    echo "warning: running as root with no desktop user found; operating on root ByHost preferences" >&2
  fi
fi

run_defaults() {
  if [ -n "$AS_USER" ]; then
    uid=$(id -u "$AS_USER" 2>/dev/null || true)
    if [ -n "$uid" ] && command -v launchctl >/dev/null 2>&1 && launchctl print "gui/$uid" >/dev/null 2>&1; then
      launchctl asuser "$uid" sudo -u "$AS_USER" -H defaults "$@"
    else
      sudo -u "$AS_USER" -H defaults "$@"
    fi
  else
    defaults "$@"
  fi
}

case "${1:-srgb}" in
  srgb)
    run_defaults -currentHost write -g com.apple.ColorSync.Devices -dict-add "$DEV" \
      "<dict><key>CustomProfiles</key><dict><key>1</key><string>${PROFILE}</string></dict></dict>"
    echo "set sRGB profile for ${DEV}${USER_NOTE} (takes effect on next login/restart)"
    ;;
  reset)
    run_defaults -currentHost delete -g com.apple.ColorSync.Devices 2>/dev/null || true
    echo "cleared custom ColorSync device profiles${USER_NOTE} (takes effect on next login/restart)"
    ;;
  status)
    out=$(run_defaults -currentHost read -g com.apple.ColorSync.Devices 2>/dev/null || true)
    block=$(printf '%s\n' "$out" | awk -v dev="$DEV" '
      !in_dev && index($0, dev) { in_dev=1; print; next }
      in_dev && /Device\./ { exit }
      in_dev { print }
    ')
    if [ -z "$block" ]; then
      echo "default (unset for ${DEV})${USER_NOTE}"
    else
      case "$block" in
        *"$PROFILE"*)
          echo "srgb (${DEV} -> ${PROFILE})${USER_NOTE}"
          ;;
        *)
          echo "custom (${DEV})${USER_NOTE}"
          ;;
      esac
    fi
    ;;
  *)
    echo "usage: $0 [srgb|reset|status]" >&2
    exit 2
    ;;
esac
