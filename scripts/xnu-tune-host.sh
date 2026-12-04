#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Thermal and activity-aware hostcall governor for /sys/module/fki/parameters/hc_poll_us.
# Balances wakeup latency against thermal/power headroom on Jetson hosts running XNU.
set -euo pipefail

HC_POLL_PATH=/sys/module/fki/parameters/hc_poll_us
FB_DUMP_MS_PATH=/sys/module/xnu/parameters/fb_dump_ms
XNU_DISK_PARAM_PATH=/sys/module/xnu/parameters/disk
JETSON_CLOCKS_STATE=${JETSON_CLOCKS_STATE:-/var/tmp/xnu-jetson-clocks.conf}

DEFAULT_POLL_US=${DEFAULT_POLL_US:-200}
ACTIVE_POLL_US=${ACTIVE_POLL_US:-200}
IDLE_POLL_US=${IDLE_POLL_US:-50}
THERM_HIGH_MC=${THERM_HIGH_MC:-78000}
THERM_RECOVER_MC=${THERM_RECOVER_MC:-72000}
MANAGE_JETSON_CLOCKS=${MANAGE_JETSON_CLOCKS:-auto}
POLL_INTERVAL=${POLL_INTERVAL:-1}
ACTIVE_CPU_PCT=${ACTIVE_CPU_PCT:-2}
ACTIVITY_SAMPLE_S=${ACTIVITY_SAMPLE_S:-0.2}
RESTORE_ON_EXIT=${RESTORE_ON_EXIT:-1}
DISK_MIN_FREE_GB=${DISK_MIN_FREE_GB:-15}
DISK_WARN_INTERVAL_S=${DISK_WARN_INTERVAL_S:-300}

usage() {
  cat <<'EOF'
Usage: xnu-tune-host.sh [--once | --status | --daemon | --restore | --help] [--active]

Modes:
  --once      Evaluate thermal & activity once, tune hc_poll_us, and exit 0 (default)
  --status    Report thermal, module, clock, and governor state without modifying parameters
  --daemon    Poll every POLL_INTERVAL seconds; restore default on SIGINT/SIGTERM
  --restore   Restore hc_poll_us to DEFAULT_POLL_US (200) and saved jetson_clocks, then exit 0
  --help      Show this help message

Options:
  --active    Treat guest/DRM activity as active (for testing or forced low-latency)

Environment:
  THERM_HIGH_MC        Thermal backoff threshold in millidegrees C (default: 78000)
  THERM_RECOVER_MC     Thermal hysteresis recovery threshold in mC (default: 72000)
  MANAGE_JETSON_CLOCKS auto|1|0 thermal-safe jetson_clocks management (default: auto)
  JETSON_CLOCKS_STATE  Saved baseline clocks path (default: /var/tmp/xnu-jetson-clocks.conf)
  ACTIVE_POLL_US       hc_poll_us when XNU + DRM/virgl/hostcall active (default: 200)
  IDLE_POLL_US         hc_poll_us when idle (default: 50)
  DEFAULT_POLL_US      hc_poll_us on --restore / daemon exit (default: 200)
  POLL_INTERVAL        Daemon loop interval in seconds (default: 1)
  ACTIVE_CPU_PCT       xnudrmd/virgl_render_server/relay CPU% threshold for active state (default: 2)
  RESTORE_ON_EXIT      1 to restore DEFAULT_POLL_US on daemon exit (default: 1)
  DISK_MIN_FREE_GB     Minimum host free GiB before disk_warn=1 (default: 15)
  DISK_WARN_INTERVAL_S Rate-limit seconds for daemon low-disk warnings (default: 300)
EOF
}

MODE=once
FORCE_ACTIVE=0
while [ $# -gt 0 ]; do
  case "$1" in
    --once) MODE=once ;;
    --status) MODE=status ;;
    --daemon) MODE=daemon ;;
    --restore) MODE=restore ;;
    --active) FORCE_ACTIVE=1 ;;
    --help|-h) usage; exit 0 ;;
    *) echo "unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done

read_max_temp_mc() {
  local f val max=0
  for f in /sys/devices/virtual/thermal/thermal_zone*/temp; do
    [ -r "$f" ] || continue
    # Some Jetson thermal zones (e.g. gpu-thermal, cv*-thermal) return -EAGAIN / No data available.
    val=$(cat "$f" 2>/dev/null || true)
    case "$val" in
      ''|*[!0-9-]*) continue ;;
    esac
    if [ "$val" -gt "$max" ] 2>/dev/null; then
      max=$val
    fi
  done
  echo "$max"
}

list_drm_pids() {
  pgrep '^(xnudrmd|xm2v-relay|virgl_render_se|virgl-[0-9]+-gpu)' 2>/dev/null || true
}

read_drm_ticks() {
  local pid stat_line utime stime total=0
  for pid in $(list_drm_pids); do
    [ -r "/proc/$pid/stat" ] || continue
    stat_line=$(cat "/proc/$pid/stat" 2>/dev/null || true)
    [ -n "$stat_line" ] || continue
    # Strip comm field "(...)" which may contain spaces, then fields 12/13 after ')' are utime/stime.
    stat_line=${stat_line##*) }
    read -r _ _ _ _ _ _ _ _ _ _ _ utime stime _ <<< "$stat_line" || continue
    case "$utime$stime" in
      ''|*[!0-9]*) continue ;;
    esac
    total=$((total + utime + stime))
  done
  echo "$total"
}

sample_drm_cpu_pct() {
  local t0 t1 dt_ticks dt_ms clk_tck
  clk_tck=$(getconf CLK_TCK 2>/dev/null || echo 100)
  t0=$(read_drm_ticks)
  if [ "$t0" = 0 ] && [ -z "$(list_drm_pids)" ]; then
    echo 0
    return
  fi
  dt_ms=$(awk -v s="$ACTIVITY_SAMPLE_S" 'BEGIN { printf "%d", s * 1000 }')
  [ "$dt_ms" -gt 0 ] 2>/dev/null || dt_ms=200
  sleep "$ACTIVITY_SAMPLE_S"
  t1=$(read_drm_ticks)
  dt_ticks=$((t1 - t0))
  [ "$dt_ticks" -lt 0 ] && dt_ticks=0
  awk -v dt="$dt_ticks" -v hz="$clk_tck" -v ms="$dt_ms" 'BEGIN {
    if (hz <= 0 || ms <= 0) { print 0; exit }
    printf "%d", (dt * 100000) / (hz * ms)
  }'
}

write_param() {
  local path=$1 val=$2 cur
  [ -e "$path" ] || return 0
  cur=$(tr -d '\n' < "$path" 2>/dev/null || true)
  [ "$cur" = "$val" ] && return 0
  if [ -w "$path" ]; then
    printf '%s\n' "$val" > "$path"
  else
    printf '%s\n' "$val" | sudo tee "$path" >/dev/null
  fi
}

CLOCKS_BACKED_OFF=0

read_cpu_governor() {
  if [ -r /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor ]; then
    tr -d '\n' < /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2>/dev/null || echo na
  else
    echo na
  fi
}

jetson_clocks_enabled() {
  [ "$MANAGE_JETSON_CLOCKS" != 0 ] && [ "$MANAGE_JETSON_CLOCKS" != off ] && command -v jetson_clocks >/dev/null 2>&1
}

jetson_clocks_status() {
  if ! command -v jetson_clocks >/dev/null 2>&1; then
    echo na
    return
  fi
  if [ "$CLOCKS_BACKED_OFF" = 1 ]; then
    echo backed_off
  elif [ -s "$JETSON_CLOCKS_STATE" ]; then
    echo locked
  else
    echo dynamic
  fi
}

jetson_clocks_backoff() {
  jetson_clocks_enabled || return 0
  if [ -s "$JETSON_CLOCKS_STATE" ]; then
    sudo jetson_clocks --restore "$JETSON_CLOCKS_STATE" >/dev/null 2>&1 || true
    CLOCKS_BACKED_OFF=1
  fi
}

jetson_clocks_recover() {
  jetson_clocks_enabled || return 0
  if [ "$CLOCKS_BACKED_OFF" = 1 ]; then
    [ -s "$JETSON_CLOCKS_STATE" ] || sudo jetson_clocks --store "$JETSON_CLOCKS_STATE" >/dev/null 2>&1 || true
    if sudo jetson_clocks >/dev/null 2>&1; then
      CLOCKS_BACKED_OFF=0
    fi
  fi
}

restore_defaults() {
  local fki_loaded=0
  [ -e "$HC_POLL_PATH" ] && fki_loaded=1
  if [ "$fki_loaded" = 1 ]; then
    write_param "$HC_POLL_PATH" "$DEFAULT_POLL_US"
  fi
  if jetson_clocks_enabled && [ -s "$JETSON_CLOCKS_STATE" ]; then
    sudo jetson_clocks --restore "$JETSON_CLOCKS_STATE" >/dev/null 2>&1 || true
    CLOCKS_BACKED_OFF=0
  fi
  echo "fki_loaded=$fki_loaded state=restored hc_poll_us=${DEFAULT_POLL_US} jetson_clocks=$(jetson_clocks_status)"
}

PREV_TICKS=""
PREV_NS=""
LAST_DISK_WARN_TS=0

resolve_disk_check_dir() {
  local target="" dir
  if [ -r "$XNU_DISK_PARAM_PATH" ]; then
    target=$(tr -d '\n' < "$XNU_DISK_PARAM_PATH" 2>/dev/null || true)
    [ "$target" = "(null)" ] && target=""
  fi
  if [ -z "$target" ] && [ -n "${DISK:-}" ]; then
    target=$DISK
  fi
  if [ -z "$target" ]; then
    target=/
  fi
  if [ -d "$target" ]; then
    echo "$target"
    return
  fi
  dir=$(dirname "$target")
  if [ -d "$dir" ]; then
    echo "$dir"
  else
    echo "/"
  fi
}

sample_disk_space() {
  local dir avail_bytes free_gb=na warn=0
  dir=$(resolve_disk_check_dir)
  avail_bytes=$(df -P -B1 "$dir" 2>/dev/null | awk 'NR==2 { print $4 }' || true)
  case "$avail_bytes" in
    ''|*[!0-9]*)
      echo "na 0 $dir"
      return
      ;;
  esac
  free_gb=$((avail_bytes / 1073741824))
  case "$DISK_MIN_FREE_GB" in
    ''|*[!0-9]*) ;;
    *)
      if [ "$DISK_MIN_FREE_GB" -gt 0 ] && [ "$avail_bytes" -lt $((DISK_MIN_FREE_GB * 1073741824)) ]; then
        warn=1
      fi
      ;;
  esac
  echo "$free_gb $warn $dir"
}

compute_cpu_pct() {
  local now_ticks now_ns dt_ticks dt_ns clk_tck
  if [ -n "$PREV_TICKS" ] && [ -n "$PREV_NS" ]; then
    now_ticks=$(read_drm_ticks)
    now_ns=$(date +%s%N)
    dt_ticks=$((now_ticks - PREV_TICKS))
    dt_ns=$((now_ns - PREV_NS))
    PREV_TICKS=$now_ticks
    PREV_NS=$now_ns
    [ "$dt_ticks" -lt 0 ] && dt_ticks=0
    clk_tck=$(getconf CLK_TCK 2>/dev/null || echo 100)
    awk -v dt="$dt_ticks" -v hz="$clk_tck" -v ns="$dt_ns" 'BEGIN {
      if (hz <= 0 || ns <= 0) { print 0; exit }
      printf "%d", (dt * 100000000000) / (hz * ns)
    }'
  else
    sample_drm_cpu_pct
  fi
}

evaluate_and_apply() {
  local apply=$1
  local fki_loaded=0 xnu_loaded=0 max_temp_mc cpu_pct target_poll state cur_poll=na fb_dump_ms=na cpu_gov jc_state
  local disk_free_gb=na disk_warn=0 disk_dir=/ now_ts

  [ -e "$HC_POLL_PATH" ] && fki_loaded=1
  [ -d /sys/module/xnu ] && xnu_loaded=1
  max_temp_mc=$(read_max_temp_mc)
  cpu_pct=$(compute_cpu_pct)

  if [ "$max_temp_mc" -ge "$THERM_HIGH_MC" ]; then
    target_poll=0
    state=thermal_backoff
    [ "$apply" = 1 ] && jetson_clocks_backoff
  elif [ "$xnu_loaded" = 1 ] && { [ "$FORCE_ACTIVE" = 1 ] || [ "$cpu_pct" -ge "$ACTIVE_CPU_PCT" ]; }; then
    target_poll=$ACTIVE_POLL_US
    state=active
    [ "$apply" = 1 ] && [ "$max_temp_mc" -le "$THERM_RECOVER_MC" ] && jetson_clocks_recover
  else
    target_poll=$IDLE_POLL_US
    state=idle
    [ "$apply" = 1 ] && [ "$xnu_loaded" = 1 ] && [ "$max_temp_mc" -le "$THERM_RECOVER_MC" ] && jetson_clocks_recover
  fi

  if [ "$apply" = 1 ] && [ "$fki_loaded" = 1 ]; then
    write_param "$HC_POLL_PATH" "$target_poll"
  fi

  [ "$fki_loaded" = 1 ] && cur_poll=$(tr -d '\n' < "$HC_POLL_PATH" 2>/dev/null || echo na)
  [ -r "$FB_DUMP_MS_PATH" ] && fb_dump_ms=$(tr -d '\n' < "$FB_DUMP_MS_PATH" 2>/dev/null || echo na)
  cpu_gov=$(read_cpu_governor)
  jc_state=$(jetson_clocks_status)
  read -r disk_free_gb disk_warn disk_dir <<< "$(sample_disk_space)"

  if [ "$MODE" = daemon ] && [ "$disk_warn" = 1 ]; then
    now_ts=$(date +%s)
    if [ $((now_ts - LAST_DISK_WARN_TS)) -ge "$DISK_WARN_INTERVAL_S" ]; then
      echo "warning: low host disk space on $disk_dir: ${disk_free_gb} GiB free (< ${DISK_MIN_FREE_GB} GiB)" >&2
      LAST_DISK_WARN_TS=$now_ts
    fi
  fi

  echo "fki_loaded=$fki_loaded xnu_loaded=$xnu_loaded state=$state max_temp_mc=$max_temp_mc drm_cpu_pct=$cpu_pct target_hc_poll_us=$target_poll hc_poll_us=$cur_poll fb_dump_ms=$fb_dump_ms cpu_gov=$cpu_gov jetson_clocks=$jc_state disk_free_gb=$disk_free_gb disk_warn=$disk_warn"
}

case "$MODE" in
  restore)
    restore_defaults
    ;;
  status)
    evaluate_and_apply 0
    ;;
  once)
    evaluate_and_apply 1
    ;;
  daemon)
    STOP_DAEMON=0
    trap 'STOP_DAEMON=1' INT TERM
    PREV_TICKS=$(read_drm_ticks)
    PREV_NS=$(date +%s%N)
    # Prime initial state immediately, then sample deltas across POLL_INTERVAL.
    evaluate_and_apply 1
    while [ "$STOP_DAEMON" = 0 ]; do
      sleep "$POLL_INTERVAL" &
      wait $! 2>/dev/null || true
      [ "$STOP_DAEMON" = 0 ] || break
      evaluate_and_apply 1
    done
    if [ "$RESTORE_ON_EXIT" = 1 ]; then
      restore_defaults
    fi
    ;;
esac
