#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Opt-in daily-driver & developer QoL tuning script to run inside hosted macOS.
# Safe, idempotent, reversible, and supports --dry-run / --status for inspection.
set -euo pipefail

DRY_RUN=0
ACTION=""
DO_UI=0
DO_SPOTLIGHT=0
DO_TELEMETRY=0
DO_SSH=0
DO_DEV=0
AI_ENDPOINT="${AI_ENDPOINT:-http://192.168.77.1:11434}"
SHARE_URL="${SHARE_URL:-http://192.168.77.1:8088}"

usage() {
  cat <<'EOF'
Usage: macos-dev-tune.sh <MODE> [OPTIONS]

Modes:
  --status       Inspect current macOS UI, Spotlight, SSH, and dev QoL settings
  --apply        Apply selected tuning categories (defaults to --all if none specified)
  --revert       Revert UI, Spotlight, and key-repeat tuning back to macOS defaults
  -h, --help     Show this help

Categories (for --apply / --revert):
  --all          Enable --ui, --spotlight, --telemetry, and --dev
  --ui           Reduce Transparency/Motion, disable window animations, improve Finder UX
  --spotlight    Disable Spotlight indexing on virtual disks to prevent mds_stores I/O storms
  --telemetry    Disable crash reporter dialogs and noisy telemetry/unsupported LaunchDaemons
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
    --all) DO_UI=1; DO_SPOTLIGHT=1; DO_TELEMETRY=1; DO_DEV=1 ;;
    --ui) DO_UI=1 ;;
    --spotlight) DO_SPOTLIGHT=1 ;;
    --telemetry) DO_TELEMETRY=1 ;;
    --ssh) DO_SSH=1 ;;
    --dev) DO_DEV=1 ;;
    --dry-run) DRY_RUN=1 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done

[ -n "$ACTION" ] || { usage >&2; exit 2; }
if [ "$ACTION" != status ] && [ $((DO_UI + DO_SPOTLIGHT + DO_TELEMETRY + DO_SSH + DO_DEV)) -eq 0 ]; then
  DO_UI=1; DO_SPOTLIGHT=1; DO_TELEMETRY=1; DO_DEV=1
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

cmd_status() {
  echo "=== macos-dev-tune status ==="
  echo "ui:"
  echo "  reduceTransparency:     $(read_default com.apple.universalaccess reduceTransparency)"
  echo "  reduceMotion:           $(read_default com.apple.universalaccess reduceMotion)"
  echo "  NSAutomaticWindowAnims: $(read_default NSGlobalDomain NSAutomaticWindowAnimationsEnabled)"
  echo "  ApplePressAndHold:      $(read_default NSGlobalDomain ApplePressAndHoldEnabled)"
  echo "  KeyRepeat:              $(read_default NSGlobalDomain KeyRepeat)"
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
    for svc in \
      com.apple.SubmitDiagInfo \
      com.apple.analyticsd \
      com.apple.bluetoothd \
      com.apple.PerfPowerServices \
      com.apple.PerfPowerServicesExtended \
      com.apple.endpointsecurity.endpointsecurityd; do
      run_root launchctl disable "system/$svc" 2>/dev/null || true
      run_root launchctl bootout "system/$svc" 2>/dev/null || true
    done
  fi
  echo "telemetry: quieted crash dialogs and unsupported background daemons"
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
    [ "$DO_UI" = 1 ] && apply_ui
    [ "$DO_SPOTLIGHT" = 1 ] && apply_spotlight
    [ "$DO_TELEMETRY" = 1 ] && apply_telemetry
    [ "$DO_SSH" = 1 ] && apply_ssh
    [ "$DO_DEV" = 1 ] && apply_dev
    ;;
  revert)
    [ "$DO_UI" = 1 ] && revert_ui
    [ "$DO_SPOTLIGHT" = 1 ] && revert_spotlight
    [ "$DO_DEV" = 1 ] && revert_dev
    ;;
esac
