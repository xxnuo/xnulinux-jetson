#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# One-command daily-driver stack manager for hosted macOS on Jetson Orin/Thor and Linux hosts.
# Coordinates: xnulinux-boot.sh (fki/xnu/xnudrmd/vm-net-up/jetson_clocks) + xnu-display +
# xnu-selkies (HTTPS + audio bridge) + xnu-tune-host + optional xnu-clip-sync & xnu-share.
set -euo pipefail

REPO_ROOT=$(cd "$(dirname "$0")/.." && pwd)
XNU_CONF=${XNU_CONF:-/etc/xnulinux.conf}
[ -f "$XNU_CONF" ] && . "$XNU_CONF"

DISPLAY_ENABLE=${DISPLAY_ENABLE:-1}
SELKIES_ENABLE=${SELKIES_ENABLE:-1}
TUNE_HOST=${TUNE_HOST:-1}
CLIP_SYNC=${CLIP_SYNC:-1}
GUEST_UPDATE_ENABLE=${GUEST_UPDATE_ENABLE:-0}
GUEST_UPDATE_BIND=${GUEST_UPDATE_BIND:-192.168.77.1}
GUEST_UPDATE_PORT=${GUEST_UPDATE_PORT:-5990}
GUEST_UPDATE_PAYLOAD_DIR=${GUEST_UPDATE_PAYLOAD_DIR:-$REPO_ROOT/guest-payload}
GUEST_UPDATE_STATUS_FILE=${GUEST_UPDATE_STATUS_FILE:-${XNU_RUN_DIR:-/run}/guest-update-status.json}
GUEST_UPDATE_AUTO_REBOOT=${GUEST_UPDATE_AUTO_REBOOT:-0}
XNU_BOOT_SH=${XNU_BOOT_SH:-$REPO_ROOT/scripts/xnulinux-boot.sh}
XNU_DISPLAY_SH=${XNU_DISPLAY_SH:-$REPO_ROOT/tools/hosted/xnu-display.sh}
XNU_SELKIES_SH=${XNU_SELKIES_SH:-$REPO_ROOT/tools/hosted/xnu-selkies.sh}
XNU_TUNE_HOST_SH=${XNU_TUNE_HOST_SH:-$REPO_ROOT/scripts/xnu-tune-host.sh}
XNU_CLIP_SYNC_PY=${XNU_CLIP_SYNC_PY:-$REPO_ROOT/tools/hosted/xnu-clip-sync.py}
XNU_SHARE_SH=${XNU_SHARE_SH:-$REPO_ROOT/tools/hosted/xnu-share.sh}
XNU_GUEST_UPDATER_PY=${XNU_GUEST_UPDATER_PY:-$REPO_ROOT/tools/hosted/xnu-guest-update-srv.py}
CLIP_USER=${CLIP_USER:-${SELKIES_USER:-${VIEWER_USER:-nvidia}}}
CLIP_FILE=${XNU_CLIP_FILE:-}
SHARE_DIR=${SHARE_DIR:-}
SHARE_PORT=${SHARE_PORT:-8088}
SHARE_RO=${SHARE_RO:-0}
GUEST_IP=${GUEST_IP:-192.168.77.2}
FB_WAIT_SECS=${FB_WAIT_SECS:-30}

usage() {
  cat <<'EOF'
Usage: xnu-stack.sh <start|stop|restart|status> [--no-boot]

Commands:
  start     Bring up hosted macOS + display + Selkies/audio + host tuning (+ optional clip/share)
  stop      Tear down companion services in reverse order and cleanly stop hosted macOS
  restart   Stop and start the full stack
  status    Show unified health report (modules, clocks/thermals, guest IP, services)

Options:
  --no-boot Skip xnulinux-boot.sh start/stop (used by xnu-stack.service alongside xnulinux.service)

Configuration: /etc/xnulinux.conf and environment overrides:
  DISPLAY_ENABLE=1  SELKIES_ENABLE=1  TUNE_HOST=1  CLIP_SYNC=1  SHARE_DIR=  SHARE_PORT=8088
  GUEST_IP=192.168.77.2  XNU_SSH_PORT=  XNU_PORT_FORWARDS=  JETSON_CLOCKS=auto
EOF
}

ACTION=""
NO_BOOT=0
while [ $# -gt 0 ]; do
  case "$1" in
    start|stop|restart|status) ACTION=$1 ;;
    --no-boot) NO_BOOT=1 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done
[ -n "$ACTION" ] || { usage >&2; exit 2; }

detect_host_cpus() {
  if [ -n "${HOSTCPUS:-}" ]; then
    echo "$HOSTCPUS"
    return
  fi
  local cpus
  cpus=$(systemctl show -p AllowedCPUs --value user.slice 2>/dev/null || true)
  echo "${cpus:-0,1}"
}

wait_for_fb() {
  local fb=${FB_PATH:-/dev/xnu-fb} i
  for i in $(seq 1 "$((FB_WAIT_SECS * 5))"); do
    [ -e "$fb" ] && return 0
    sleep 0.2
  done
  return 1
}

start_unit_if_needed() {
  local unit=$1; shift
  sudo systemctl stop "$unit" 2>/dev/null || true
  sudo systemctl reset-failed "$unit" 2>/dev/null || true
  sudo systemd-run -q --unit "$unit" --collect "$@"
}

cmd_start() {
  cd "$REPO_ROOT"
  if [ "$NO_BOOT" = 0 ] && [ ! -d /sys/module/xnu ]; then
    bash "$XNU_BOOT_SH"
  fi

  local host_cpus
  host_cpus=$(detect_host_cpus)

  if [ "$DISPLAY_ENABLE" = 1 ] && [ -x "$XNU_DISPLAY_SH" ]; then
    if wait_for_fb; then
      HOSTCPUS="$host_cpus" bash "$XNU_DISPLAY_SH" start
    else
      echo "xnu-stack: /dev/xnu-fb did not appear within ${FB_WAIT_SECS}s; skipping xnu-display" >&2
    fi
  fi

  if [ "$CLIP_SYNC" = 1 ] && [ -f "$XNU_CLIP_SYNC_PY" ]; then
    local clip_args=(--host --bind 192.168.77.1)
    [ -n "$CLIP_FILE" ] && clip_args+=(--clip-file "$CLIP_FILE")
    start_unit_if_needed xnu-clip-sync -p CPUAffinity="$host_cpus" \
      -p User="$CLIP_USER" -p Group="$CLIP_USER" \
      -E "DISPLAY=${DISPLAY_NUM:-:0}" \
      -p Restart=on-failure \
      /usr/bin/python3 "$XNU_CLIP_SYNC_PY" "${clip_args[@]}"
  fi

  if [ "$GUEST_UPDATE_ENABLE" = 1 ] && [ -f "$XNU_GUEST_UPDATER_PY" ] && [ -f "$GUEST_UPDATE_PAYLOAD_DIR/manifest.json" ]; then
    local upd_args=(
      --bind "$GUEST_UPDATE_BIND"
      --port "$GUEST_UPDATE_PORT"
      --payload-dir "$GUEST_UPDATE_PAYLOAD_DIR"
      --status-file "$GUEST_UPDATE_STATUS_FILE"
    )
    if [ "$GUEST_UPDATE_AUTO_REBOOT" = 1 ] && [ -n "${GUEST_UPDATE_REBOOT_CMD:-}" ]; then
      upd_args+=(--auto-reboot-cmd "$GUEST_UPDATE_REBOOT_CMD" --reboot-marker-dir "${XNU_RUN_DIR:-/run}")
    fi
    start_unit_if_needed xnu-guest-updater -p CPUAffinity="$host_cpus" \
      -p Restart=on-failure \
      /usr/bin/python3 "$XNU_GUEST_UPDATER_PY" "${upd_args[@]}"
  fi

  if [ "$SELKIES_ENABLE" = 1 ] && [ -x "$XNU_SELKIES_SH" ]; then
    HOSTCPUS="$host_cpus" bash "$XNU_SELKIES_SH" start
  fi

  if [ "$TUNE_HOST" = 1 ] && [ -x "$XNU_TUNE_HOST_SH" ]; then
    local tune_env=()
    [ -n "${JETSON_CLOCKS_STATE:-}" ] && tune_env+=(-E "JETSON_CLOCKS_STATE=$JETSON_CLOCKS_STATE")
    start_unit_if_needed xnu-tune-host -p CPUAffinity="$host_cpus" \
      -p Nice="${TUNE_HOST_NICE:-10}" -p CPUWeight="${TUNE_HOST_CPU_WEIGHT:-20}" \
      -p Restart=on-failure \
      "${tune_env[@]}" \
      /bin/bash "$XNU_TUNE_HOST_SH" --daemon
  fi

  if [ -n "$SHARE_DIR" ] && [ -d "$SHARE_DIR" ] && [ -x "$XNU_SHARE_SH" ]; then
    local share_args=(--bind 192.168.77.1 --port "$SHARE_PORT" --wait-net 15)
    [ "$SHARE_RO" = 1 ] && share_args+=(--ro)
    share_args+=("$SHARE_DIR")
    start_unit_if_needed xnu-share -p CPUAffinity="$host_cpus" \
      -p User="$CLIP_USER" -p Group="$CLIP_USER" \
      -p Restart=on-failure \
      /bin/bash "$XNU_SHARE_SH" "${share_args[@]}"
  fi

  cmd_status
}

cmd_stop() {
  cd "$REPO_ROOT"
  for u in xnu-share xnu-clip-sync xnu-guest-updater xnu-tune-host; do
    if [ "$(systemctl is-active "$u" 2>/dev/null || true)" = "active" ]; then
      sudo systemctl stop "$u" 2>/dev/null || true
    fi
  done
  if [ -x "$XNU_SELKIES_SH" ] &&
     [ "$(systemctl is-active xnu-selkies 2>/dev/null || true)" = "active" ]; then
    bash "$XNU_SELKIES_SH" stop
  fi
  if [ -x "$XNU_DISPLAY_SH" ] &&
     [ "$(systemctl is-active xnu-display 2>/dev/null || true)" = "active" ]; then
    bash "$XNU_DISPLAY_SH" stop
  fi
  if [ "$NO_BOOT" = 0 ] && [ -d /sys/module/xnu ]; then
    bash "$XNU_BOOT_SH" stop
  fi
  echo "xnu-stack: stopped"
}

cmd_status() {
  echo "=== xnu-stack status ==="
  echo "modules:"
  if [ -d /sys/module/fki ]; then echo "  fki: loaded"; else echo "  fki: unloaded"; fi
  if [ -d /sys/module/xnu ]; then echo "  xnu: loaded"; else echo "  xnu: unloaded"; fi
  echo "services:"
  for u in xnulinux xnudrmd xnu-display xnu-selkies xnu-tune-host xnu-clip-sync xnu-guest-updater xnu-share; do
    printf '  %-18s %s\n' "$u:" "$(systemctl is-active "$u" 2>/dev/null || true)"
  done
  echo "network:"
  echo "  guest_ip: $GUEST_IP (macos.xnu.local)"
  if [ -n "${XNU_SSH_PORT:-}" ]; then
    local host_ip
    host_ip=$(hostname -I 2>/dev/null | awk '{print $1}')
    echo "  dev_ssh:  ssh -p ${XNU_SSH_PORT} <user>@${host_ip:-<host-ip>}"
  fi
  if [ -x "$XNU_TUNE_HOST_SH" ]; then
    echo "tuning:"
    echo "  $(bash "$XNU_TUNE_HOST_SH" --status 2>/dev/null || true)"
  fi
}

case "$ACTION" in
  start)   cmd_start ;;
  stop)    cmd_stop ;;
  restart) cmd_stop; cmd_start ;;
  status)  cmd_status ;;
esac
