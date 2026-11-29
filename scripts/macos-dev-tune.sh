#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Opt-in daily-driver & developer QoL tuning script to run inside hosted macOS.
# Safe, idempotent, reversible, and supports --dry-run / --status for inspection.
set -euo pipefail

DRY_RUN=0
ACTION=""
DO_UI=0
DO_SRGB=0
DO_SPOTLIGHT=0
DO_TELEMETRY=0
DO_AUDIO_FIX=0
DO_SSH=0
DO_DEV=0
AI_ENDPOINT="${AI_ENDPOINT:-http://192.168.77.1:11434}"
SHARE_URL="${SHARE_URL:-http://192.168.77.1:8088}"
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SRGB_SCRIPT="${SRGB_SCRIPT:-$SCRIPT_DIR/../tools/hosted/display-srgb.sh}"
SRGB_DEV="${XNU_DISPLAY_DEV:-Device.mntr.44726F69-6456-4D00-0000-000000000001}"
SRGB_PROFILE="/System/Library/ColorSync/Profiles/sRGB Profile.icc"

usage() {
  cat <<'EOF'
Usage: macos-dev-tune.sh <MODE> [OPTIONS]

Modes:
  --status       Inspect current macOS UI, display sRGB, Spotlight, SSH, audio/BT, and dev QoL settings
  --apply        Apply selected tuning categories (defaults to --all if none specified)
  --revert       Revert UI, display sRGB, Spotlight, and key-repeat tuning back to macOS defaults
  -h, --help     Show this help

Categories (for --apply / --revert):
  --all          Enable --ui, --srgb, --spotlight, --telemetry, --audio-fix, and --dev
  --ui           Reduce Transparency/Motion, disable window animations, improve Finder UX
  --srgb         Bind hosted XnuDisplay to sRGB Profile.icc (cuts WindowServer CPU on sRGB surfaces)
  --spotlight    Disable Spotlight indexing on virtual disks to prevent mds_stores I/O storms
  --telemetry    Disable crash reporter dialogs and noisy telemetry/unsupported LaunchDaemons
  --audio-fix    Re-enable com.apple.bluetoothd (with bt-transport-override=10) so coreaudiod's
                 BTAudioHALPlugin does not spin launchd+coreaudiod at ~120% guest CPU
  --ssh          Enable Remote Login (sshd) for direct SSH / VS Code Remote over 192.168.77.2
  --dev          Fast key repeat (VS Code/Vim), Homebrew PATH in ~/.zprofile, AI/share env helpers

Modifiers:
  --dry-run      Print commands without executing them
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --status) ACTION=status ;;
    --apply) ACTION=apply ;;
    --revert) ACTION=revert ;;
    --all) DO_UI=1; DO_SRGB=1; DO_SPOTLIGHT=1; DO_TELEMETRY=1; DO_AUDIO_FIX=1; DO_DEV=1 ;;
    --ui) DO_UI=1 ;;
    --srgb) DO_SRGB=1 ;;
    --spotlight) DO_SPOTLIGHT=1 ;;
    --telemetry) DO_TELEMETRY=1 ;;
    --audio-fix) DO_AUDIO_FIX=1 ;;
    --ssh) DO_SSH=1 ;;
    --dev) DO_DEV=1 ;;
    --dry-run) DRY_RUN=1 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done

[ -n "$ACTION" ] || { usage >&2; exit 2; }
if [ "$ACTION" != status ] && [ $((DO_UI + DO_SRGB + DO_SPOTLIGHT + DO_TELEMETRY + DO_AUDIO_FIX + DO_SSH + DO_DEV)) -eq 0 ]; then
  DO_UI=1; DO_SRGB=1; DO_SPOTLIGHT=1; DO_TELEMETRY=1; DO_AUDIO_FIX=1; DO_DEV=1
fi

run_cmd() {
  if [ "$DRY_RUN" = 1 ]; then
    printf '[dry-run]'
    printf ' %q' "$@"
    printf '\n'
  else
    "$@"
  fi
}

run_root() {
  if [ "$(id -u)" = 0 ]; then
    run_cmd "$@"
  elif command -v sudo >/dev/null 2>&1; then
    run_cmd sudo "$@"
  else
    run_cmd "$@"
  fi
}

read_default() {
  defaults read "$1" "$2" 2>/dev/null || echo "unset"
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
  return 1
}

run_user_defaults() {
  local mode="$1"; shift
  local runner=run_cmd
  [ "$mode" = direct ] && runner=
  if [ "$(id -u)" = 0 ]; then
    local u uid
    u=$(resolve_desktop_user || true)
    if [ -n "$u" ]; then
      uid=$(id -u "$u" 2>/dev/null || true)
      if [ -n "$uid" ] && command -v launchctl >/dev/null 2>&1 && launchctl print "gui/$uid" >/dev/null 2>&1; then
        $runner launchctl asuser "$uid" sudo -u "$u" -H defaults "$@"
      else
        $runner sudo -u "$u" -H defaults "$@"
      fi
      return $?
    fi
  fi
  $runner defaults "$@"
}

read_srgb_status() {
  if [ -f "$SRGB_SCRIPT" ]; then
    sh "$SRGB_SCRIPT" status 2>/dev/null || echo "unset"
    return 0
  fi
  local out block
  out=$(run_user_defaults direct -currentHost read -g com.apple.ColorSync.Devices 2>/dev/null || true)
  block=$(printf '%s\n' "$out" | awk -v dev="$SRGB_DEV" '
    !in_dev && index($0, dev) { in_dev=1; print; next }
    in_dev && /Device\./ { exit }
    in_dev { print }
  ')
  if [ -z "$block" ]; then
    echo "default (unset for $SRGB_DEV)"
  else
    case "$block" in
      *"$SRGB_PROFILE"*) echo "srgb ($SRGB_DEV -> $SRGB_PROFILE)" ;;
      *) echo "custom ($SRGB_DEV)" ;;
    esac
  fi
}

cmd_status() {
  echo "=== macos-dev-tune status ==="
  echo "ui:"
  echo "  reduceTransparency:     $(read_default com.apple.universalaccess reduceTransparency)"
  echo "  reduceMotion:           $(read_default com.apple.universalaccess reduceMotion)"
  echo "  NSAutomaticWindowAnims: $(read_default NSGlobalDomain NSAutomaticWindowAnimationsEnabled)"
  echo "  ApplePressAndHold:      $(read_default NSGlobalDomain ApplePressAndHoldEnabled)"
  echo "  KeyRepeat:              $(read_default NSGlobalDomain KeyRepeat)"
  echo "display:"
  echo "  colorSyncSRGB:          $(read_srgb_status)"
  echo "spotlight:"
  if command -v mdutil >/dev/null 2>&1; then
    mdutil -s / 2>/dev/null | sed 's/^/  /' || echo "  (unavailable)"
  else
    echo "  (mdutil not found)"
  fi
  echo "ssh:"
  if command -v launchctl >/dev/null 2>&1; then
    if launchctl print system/com.openssh.sshd >/dev/null 2>&1; then
      echo "  sshd: loaded"
    else
      echo "  sshd: stopped"
    fi
    echo "audio/bt:"
    local ca_st="stopped" bt_st="stopped"
    launchctl print system/com.apple.audio.coreaudiod >/dev/null 2>&1 && ca_st="loaded"
    launchctl print system/com.apple.bluetoothd >/dev/null 2>&1 && bt_st="loaded"
    echo "  coreaudiod: $ca_st"
    echo "  bluetoothd: $bt_st"
    if [ "$ca_st" = loaded ] && [ "$bt_st" != loaded ]; then
      echo "  WARNING: coreaudiod loaded while bluetoothd stopped (run --apply --audio-fix to stop BTAudioHALPlugin spin)"
    fi
  else
    echo "  sshd: unknown"
  fi
  echo "dev:"
  if [ -x /opt/homebrew/bin/brew ]; then
    echo "  homebrew: /opt/homebrew/bin/brew"
  else
    echo "  homebrew: not installed"
  fi
  echo "  ai_endpoint: ${AI_ENDPOINT}"
  echo "  share_url:   ${SHARE_URL}"
}

apply_ui() {
  run_cmd defaults write com.apple.universalaccess reduceTransparency -bool true
  run_cmd defaults write com.apple.universalaccess reduceMotion -bool true
  run_cmd defaults write NSGlobalDomain NSAutomaticWindowAnimationsEnabled -bool false
  run_cmd defaults write NSGlobalDomain NSWindowResizeTime -float 0.001
  run_cmd defaults write com.apple.dock autohide-delay -float 0
  run_cmd defaults write com.apple.dock autohide-time-modifier -float 0.15
  run_cmd defaults write com.apple.dock launchanim -bool false
  run_cmd defaults write com.apple.finder DisableAllAnimations -bool true
  run_cmd defaults write com.apple.finder ShowPathbar -bool true
  run_cmd defaults write com.apple.finder ShowStatusBar -bool true
  run_cmd defaults write NSGlobalDomain AppleShowAllExtensions -bool true
  echo "ui: applied (relaunch Finder/Dock or re-login to take full effect)"
}

revert_ui() {
  run_cmd defaults delete com.apple.universalaccess reduceTransparency 2>/dev/null || true
  run_cmd defaults delete com.apple.universalaccess reduceMotion 2>/dev/null || true
  run_cmd defaults delete NSGlobalDomain NSAutomaticWindowAnimationsEnabled 2>/dev/null || true
  run_cmd defaults delete NSGlobalDomain NSWindowResizeTime 2>/dev/null || true
  run_cmd defaults delete com.apple.dock autohide-delay 2>/dev/null || true
  run_cmd defaults delete com.apple.dock autohide-time-modifier 2>/dev/null || true
  run_cmd defaults delete com.apple.dock launchanim 2>/dev/null || true
  run_cmd defaults delete com.apple.finder DisableAllAnimations 2>/dev/null || true
  echo "ui: reverted to macOS defaults"
}

apply_srgb() {
  if [ -f "$SRGB_SCRIPT" ]; then
    run_cmd sh "$SRGB_SCRIPT" srgb
  else
    run_user_defaults cmd -currentHost write -g com.apple.ColorSync.Devices -dict-add "$SRGB_DEV" \
      "<dict><key>CustomProfiles</key><dict><key>1</key><string>${SRGB_PROFILE}</string></dict></dict>"
    echo "srgb: bound $SRGB_DEV to $SRGB_PROFILE (takes effect on next login/restart)"
  fi
}

revert_srgb() {
  if [ -f "$SRGB_SCRIPT" ]; then
    run_cmd sh "$SRGB_SCRIPT" reset
  else
    run_user_defaults cmd -currentHost delete -g com.apple.ColorSync.Devices 2>/dev/null || true
    echo "srgb: cleared custom ColorSync device profiles (takes effect on next login/restart)"
  fi
}

apply_spotlight() {
  if command -v mdutil >/dev/null 2>&1; then
    run_root mdutil -a -i off
  else
    echo "spotlight: mdutil not found (skipped)"
  fi
}

revert_spotlight() {
  if command -v mdutil >/dev/null 2>&1; then
    run_root mdutil -a -i on
  fi
}

apply_telemetry() {
  run_cmd defaults write com.apple.CrashReporter DialogType -string none
  run_cmd defaults write com.apple.AdLib allowApplePersonalizedAdvertising -bool false
  run_cmd defaults write com.apple.assistant.support "Assistant Enabled" -bool false
  if command -v launchctl >/dev/null 2>&1; then
    # Disable daemons that lack virtual hardware or crash-loop in hosted macOS.
    # NOTE: Never disable com.apple.bluetoothd when coreaudiod is active — coreaudiod's
    # BTAudioHALPlugin spins launchd+coreaudiod at ~5,000 RPCs/s if com.apple.BTAudioHALPlugin.xpc is missing.
    for svc in \
      com.apple.SubmitDiagInfo \
      com.apple.analyticsd \
      com.apple.PerfPowerServices \
      com.apple.PerfPowerServicesExtended \
      com.apple.endpointsecurity.endpointsecurityd; do
      run_root launchctl disable "system/$svc" 2>/dev/null || true
      run_root launchctl bootout "system/$svc" 2>/dev/null || true
    done
  fi
  echo "telemetry: quieted crash dialogs and unsupported background daemons"
}

apply_audio_fix() {
  local bootargs disabled_plist="/private/var/db/com.apple.xpc.launchd/disabled.plist"
  bootargs=$(sysctl -n kern.bootargs 2>/dev/null || true)
  if [[ " $bootargs " != *" bt-transport-override="* ]]; then
    echo "audio-fix: skipped (kern.bootargs lacks bt-transport-override=10)" >&2
    return 0
  fi
  if [ -f "$disabled_plist" ] && [ -x /usr/libexec/PlistBuddy ]; then
    run_root /usr/libexec/PlistBuddy -c "Delete :com.apple.bluetoothd" "$disabled_plist" >/dev/null 2>&1 || true
  fi
  if command -v launchctl >/dev/null 2>&1; then
    run_root launchctl enable system/com.apple.bluetoothd 2>/dev/null || true
    run_root launchctl kickstart -k system/com.apple.bluetoothd 2>/dev/null || \
      run_root launchctl bootstrap system /System/Library/LaunchDaemons/com.apple.bluetoothd.plist 2>/dev/null || true
    # Restart coreaudiod if running so it drops any leaked XPC state and connects cleanly once.
    if launchctl print system/com.apple.audio.coreaudiod >/dev/null 2>&1; then
      run_root launchctl kickstart -kp system/com.apple.audio.coreaudiod 2>/dev/null || true
    fi
  fi
  echo "audio-fix: enabled com.apple.bluetoothd (virtual transport) to stop BTAudioHALPlugin/launchd spin"
}

apply_ssh() {
  if command -v launchctl >/dev/null 2>&1; then
    run_root launchctl enable system/com.openssh.sshd 2>/dev/null || true
    run_root launchctl load -w /System/Library/LaunchDaemons/ssh.plist 2>/dev/null || \
      run_root launchctl kickstart -k system/com.openssh.sshd 2>/dev/null || true
  fi
  if [ "$DRY_RUN" = 0 ]; then
    mkdir -p "$HOME/.ssh"
    chmod 700 "$HOME/.ssh"
  else
    echo "[dry-run] mkdir -p $HOME/.ssh && chmod 700 $HOME/.ssh"
  fi
  echo "ssh: Remote Login enabled (connect via ssh <user>@192.168.77.2 or host forwarded port)"
}

apply_dev() {
  run_cmd defaults write NSGlobalDomain ApplePressAndHoldEnabled -bool false
  run_cmd defaults write NSGlobalDomain KeyRepeat -int 2
  run_cmd defaults write NSGlobalDomain InitialKeyRepeat -int 15

  local zprofile="$HOME/.zprofile"
  local marker="# >>> xnulinux-dev-env >>>"
  local end_marker="# <<< xnulinux-dev-env <<<"
  if [ "$DRY_RUN" = 1 ]; then
    echo "[dry-run] update $zprofile with Homebrew PATH, AI_ENDPOINT=$AI_ENDPOINT, xnu-mount-share()"
    return 0
  fi
  touch "$zprofile"
  if ! grep -Fq "$marker" "$zprofile"; then
    cat >> "$zprofile" <<EOF

$marker
if [ -x /opt/homebrew/bin/brew ]; then
  eval "\$(/opt/homebrew/bin/brew shellenv)"
fi
export AI_ENDPOINT="$AI_ENDPOINT"
export OPENAI_BASE_URL="${AI_ENDPOINT}/v1"
export XNU_SHARE_URL="$SHARE_URL"
xnu-mount-share() {
  local mp="\${1:-\$HOME/HostShare}"
  mkdir -p "\$mp"
  mount_webdav "\$XNU_SHARE_URL" "\$mp" && echo "mounted \$XNU_SHARE_URL at \$mp"
}
$end_marker
EOF
  fi
  echo "dev: configured key repeat and shell helpers in $zprofile"
}

revert_dev() {
  run_cmd defaults delete NSGlobalDomain ApplePressAndHoldEnabled 2>/dev/null || true
  run_cmd defaults delete NSGlobalDomain KeyRepeat 2>/dev/null || true
  run_cmd defaults delete NSGlobalDomain InitialKeyRepeat 2>/dev/null || true
  echo "dev: reverted key-repeat defaults"
}

case "$ACTION" in
  status)
    cmd_status
    ;;
  apply)
    if [ "$DO_UI" = 1 ]; then apply_ui; fi
    if [ "$DO_SRGB" = 1 ]; then apply_srgb; fi
    if [ "$DO_SPOTLIGHT" = 1 ]; then apply_spotlight; fi
    if [ "$DO_TELEMETRY" = 1 ]; then apply_telemetry; fi
    if [ "$DO_AUDIO_FIX" = 1 ]; then apply_audio_fix; fi
    if [ "$DO_SSH" = 1 ]; then apply_ssh; fi
    if [ "$DO_DEV" = 1 ]; then apply_dev; fi
    ;;
  revert)
    if [ "$DO_UI" = 1 ]; then revert_ui; fi
    if [ "$DO_SRGB" = 1 ]; then revert_srgb; fi
    if [ "$DO_SPOTLIGHT" = 1 ]; then revert_spotlight; fi
    if [ "$DO_DEV" = 1 ]; then revert_dev; fi
    ;;
esac
