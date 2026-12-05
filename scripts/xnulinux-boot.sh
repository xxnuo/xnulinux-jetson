#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# In the VM: boot the hosted macOS. Builds fki.ko and xnu.ko against the running kernel (stops on a compile error, never
# boots stale modules), brings up the hosted system's network (xnu0) and GPU bridge (xnudrmd, when there is a render node),
# and loads xnu.ko on the disk mk-macvm-disk.sh made. Returns once XNU is running; xnu.ko stays loaded until the hosted
# system halts or `xnulinux-boot.sh stop` ends it.
#
# Usage: xnulinux-boot.sh            boot it and return once XNU runs
#        xnulinux-boot.sh --wait     boot it and stay until the run ends (systemd: scripts/install-service.sh); the run's
#                                    kernel log goes to /var/log/xnulinux/, the exit status says how it ended
#        xnulinux-boot.sh --disk PATH    boot the specified disk, overriding DISK
#        xnulinux-boot.sh stop       end it (the disk synced first)
#
# Configuration: /etc/xnulinux.conf, then $MAC_CONF (/var/tmp/mac.conf, written by mk-macvm-disk.sh: ROOT_UUID, BOOT_UUID), then the
# environment:
#   DISK (/var/tmp/mac.img)  EXTRA_DISKS  DISK_DISCARD_MIN_KB  DISK_MIN_FREE_GB (10)  RAM_MB (7900)  BOOTARGS
#   CONSOLE_IN (/var/tmp/console-in)  INPUT_IN (/var/tmp/xnu-input)
#   FB_DUMP (/var/tmp/xnu-fb.raw; xnu.ko also exposes zero-copy /dev/xnu-fb)  FB_WIDTH (1280)  FB_HEIGHT (800)  FB_HZ (auto)  FB_HIDPI (auto|0|1)
#   KEYSTORE (/var/tmp/xnu-keystore.bin)  PERSIST_KEYSTORE (1: keep valid 1M keystore across boots)  KEYSTORE_RESET (0|1)  TRUSTCACHE (xnu/trustcache-mac.bin; empty: none)
#   IDENTITY_FILE (/var/tmp/xnu-identity.conf)  IDENTITY_RESET (0|1)  XNU_MODEL  XNU_PRODUCT_NAME  SOC_NAME  XNU_ECID  XNU_SERIAL  XNU_MLB  XNU_MAC  XNU_MODEL_NUMBER  XNU_REGION_INFO
#   IMAGE (xnu/kc.bin: the kernel collection under /lib/firmware)  GPU (auto|off|remote, with GPU_REMOTE=host:port|unix:/path: gpu/xnu-m2v-remote)  NET (auto|off)  CPUS (1: the hosted system's CPUs, 32 at most)
#   CARVE_BASE  CARVE_MB  CPU_LIST  CPUS_ISOLATE (1: isolate host cpusets/workqueues off XNU CPUs)
#   SPARSE_MEM (0|1: 2 MiB sparse demand-allocated RAM)  MEM_RESERVE_MB  BALLOON_TARGET_MB  BALLOON_AUTO_SCAVENGE  SPARSE_POOL_CHUNKS
#   INSMOD_LOG (/var/tmp/xnu-insmod.log)  LOG_DIR (/var/log/xnulinux)  XNU_ARGS (more xnu.ko parameters)
set -euo pipefail
WAIT=0; DISK_ARG=	# the options of a start, wherever they stand ("stop" is said alone, as before)
ARGS=("$@")
for ((i = 0; i < ${#ARGS[@]}; i++)); do
  case ${ARGS[i]} in
    --wait) WAIT=1;;
    --disk)
      [ $((i + 1)) -lt ${#ARGS[@]} ] && [ -n "${ARGS[i + 1]}" ] || { echo "xnulinux-boot.sh: --disk needs a path" >&2; exit 2; }
      DISK_ARG=${ARGS[i + 1]}; i=$((i + 1));;
    stop) [ $i = 0 ] && [ ${#ARGS[@]} = 1 ] || { echo "xnulinux-boot.sh: stop is said alone" >&2; exit 2; };;
    *) echo "xnulinux-boot.sh: unknown argument ${ARGS[i]}" >&2; exit 2;;
  esac
done
# a relative --disk, or MAC_CONF or DISK in the environment, is a file where the caller is (docs/free-kc.md:
# MAC_CONF=pd.conf DISK=pd.img)
for v in DISK_ARG MAC_CONF DISK; do [[ ${!v:-/} = /* ]] || printf -v "$v" %s "$PWD/${!v}"; done
cd "$(dirname "$0")/.."
XNU_CONF=${XNU_CONF:-/etc/xnulinux.conf}
[ -f "$XNU_CONF" ] && . "$XNU_CONF"	# for stop as well: the sync is typed into this system's CONSOLE_IN
if [ -n "${XNU_RUN_DIR:-}" ]; then
  mkdir -p "$XNU_RUN_DIR" 2>/dev/null || sudo mkdir -p "$XNU_RUN_DIR" 2>/dev/null || true
  chmod 0755 "$XNU_RUN_DIR" 2>/dev/null || sudo chmod 0755 "$XNU_RUN_DIR" 2>/dev/null || true
  CONSOLE_IN=${CONSOLE_IN:-$XNU_RUN_DIR/console-in}
  INPUT_IN=${INPUT_IN:-$XNU_RUN_DIR/xnu-input}
  FB_DUMP=${FB_DUMP-$XNU_RUN_DIR/xnu-fb.raw}
  INSMOD_LOG=${INSMOD_LOG:-$XNU_RUN_DIR/xnu-insmod.log}
  WQ_ORIG=${WQ_ORIG:-$XNU_RUN_DIR/xnu-wq-cpumask.orig}
  KTHREAD_AFFINITY_FILE=${KTHREAD_AFFINITY_FILE:-$XNU_RUN_DIR/xnu-kthread-affinity}
  IRQ_AFFINITY_FILE=${IRQ_AFFINITY_FILE:-$XNU_RUN_DIR/xnu-irq-affinity}
  JETSON_CLOCKS_STATE=${JETSON_CLOCKS_STATE:-$XNU_RUN_DIR/xnu-jetson-clocks.conf}
fi
XNU_KO=${XNU_KO:-xnu-ko/xnu.ko}
FKI_KO=${FKI_KO:-fki-ko/fki.ko}
MODULE_SRC_DIR=${MODULE_SRC_DIR:-$PWD}
VM_NET_UP_SH=${VM_NET_UP_SH:-scripts/vm-net-up.sh}
FIRMWARE_PATH_SYSFS=${FIRMWARE_PATH_SYSFS:-/sys/module/firmware_class/parameters/path}
INSMOD_LOG=${INSMOD_LOG:-/var/tmp/xnu-insmod.log}
LOG_DIR=${LOG_DIR:-/var/log/xnulinux}
WQ_CPUMASK=/sys/devices/virtual/workqueue/cpumask
WQ_ORIG=${WQ_ORIG:-/var/tmp/xnu-wq-cpumask.orig}
KTHREAD_AFFINITY_FILE=${KTHREAD_AFFINITY_FILE:-/run/xnu-kthread-affinity}
IRQ_AFFINITY_FILE=${IRQ_AFFINITY_FILE:-/run/xnu-irq-affinity}
PROC_ROOT=${PROC_ROOT:-/proc}
MEMINFO_FILE=${MEMINFO_FILE:-/proc/meminfo}
DT_COMPAT_FILE=${DT_COMPAT_FILE:-/proc/device-tree/compatible}
NVME_THREADED_IRQ_FILE=${NVME_THREADED_IRQ_FILE:-/sys/module/nvme/parameters/use_threaded_interrupts}
reset_tmp_file() {
  local f=$1
  [ -n "$f" ] || return 0
  if [ -e "$f" ] && ! [ -w "$f" ]; then
    sudo rm -f "$f" 2>/dev/null || true
  fi
  : > "$f" 2>/dev/null || { sudo rm -f "$f" 2>/dev/null || true; : > "$f"; }
}
JETSON_CLOCKS=${JETSON_CLOCKS:-auto}
JETSON_CLOCKS_STATE=${JETSON_CLOCKS_STATE:-/var/tmp/xnu-jetson-clocks.conf}
THERM_HIGH_MC=${THERM_HIGH_MC:-78000}
read_max_temp_mc() {
  local f val max=0
  for f in /sys/devices/virtual/thermal/thermal_zone*/temp; do
    [ -r "$f" ] || continue
    val=$(cat "$f" 2>/dev/null || true)
    case "$val" in ''|*[!0-9-]*) continue ;; esac
    [ "$val" -gt "$max" ] 2>/dev/null && max=$val
  done
  echo "$max"
}
apply_jetson_clocks() {
  [ "$JETSON_CLOCKS" != 0 ] && [ "$JETSON_CLOCKS" != off ] || return 0
  command -v jetson_clocks >/dev/null 2>&1 || return 0
  local t
  t=$(read_max_temp_mc)
  if [ "$t" -ge "$THERM_HIGH_MC" ] 2>/dev/null; then
    echo "jetson_clocks: skipped for thermal safety (${t} mC >= ${THERM_HIGH_MC} mC)"
    return 0
  fi
  [ -s "$JETSON_CLOCKS_STATE" ] || sudo jetson_clocks --store "$JETSON_CLOCKS_STATE" >/dev/null 2>&1 || true
  if sudo jetson_clocks >/dev/null 2>&1; then
    echo "jetson_clocks: static max clocks applied (saved: $JETSON_CLOCKS_STATE)"
  fi
}
restore_jetson_clocks() {
  if [ -s "$JETSON_CLOCKS_STATE" ] && command -v jetson_clocks >/dev/null 2>&1; then
    sudo jetson_clocks --restore "$JETSON_CLOCKS_STATE" >/dev/null 2>&1 || true
    sudo rm -f "$JETSON_CLOCKS_STATE" 2>/dev/null || rm -f "$JETSON_CLOCKS_STATE" 2>/dev/null || true
  fi
}
irqs_back() {	# Linux's device interrupts back on the CPUs they had before the start took them off XNU's (/run: gone at a reboot, as they are)
  local f v; [ -s "$IRQ_AFFINITY_FILE" ] || return 0
  while read -r f v; do [ -n "$v" ] && [ -e "$f" ] && echo "$v" | sudo tee "$f" >/dev/null 2>&1 || true; done < "$IRQ_AFFINITY_FILE"
  sudo rm -f "$IRQ_AFFINITY_FILE"
}
kthreads_back() {
  local pid comm orig_cpus cur_comm
  [ -s "$KTHREAD_AFFINITY_FILE" ] || return 0
  if command -v taskset >/dev/null 2>&1; then
    while read -r pid comm orig_cpus; do
      [ -n "$pid" ] && [ -n "$comm" ] && [ -n "$orig_cpus" ] || continue
      [ -r "$PROC_ROOT/$pid/status" ] || continue
      ! grep -q '^VmSize:' "$PROC_ROOT/$pid/status" 2>/dev/null || continue
      cur_comm=$(tr -d '\n' < "$PROC_ROOT/$pid/comm" 2>/dev/null || true)
      [ "$cur_comm" = "$comm" ] || continue
      sudo taskset -pc "$orig_cpus" "$pid" >/dev/null 2>&1 || true
    done < "$KTHREAD_AFFINITY_FILE"
  fi
  sudo rm -f "$KTHREAD_AFFINITY_FILE" 2>/dev/null || rm -f "$KTHREAD_AFFINITY_FILE" 2>/dev/null || true
}
isolate_kthreads() {
  local host_cpus=$1 d pid comm orig_cpus record_buf="" save_orig=0
  [ -n "$host_cpus" ] && command -v taskset >/dev/null 2>&1 || return 0
  [ -s "$KTHREAD_AFFINITY_FILE" ] || save_orig=1
  for d in "$PROC_ROOT"/[0-9]*; do
    [ -r "$d/status" ] && [ -r "$d/comm" ] || continue
    ! grep -q '^VmSize:' "$d/status" 2>/dev/null || continue
    comm=$(tr -d '\n' < "$d/comm" 2>/dev/null || true)
    case "$comm" in
      irq/*|jbd2/*|kswapd*|kcompactd*|nvgpu_*|nvhost_*|kworker/R-nvme*|kworker/u*|kdmflush*|dmcrypt*) ;;
      *) continue ;;
    esac
    pid=${d##*/}
    if [ "$save_orig" = 1 ]; then
      orig_cpus=$(awk -F: '/^Cpus_allowed_list:/ { gsub(/^[ \t]+|[ \t]+$/, "", $2); print $2; exit }' "$d/status" 2>/dev/null || true)
      [ -n "$orig_cpus" ] && record_buf="${record_buf}${pid} ${comm} ${orig_cpus}
"
    fi
    sudo taskset -pc "$host_cpus" "$pid" >/dev/null 2>&1 || true
  done
  if [ "$save_orig" = 1 ] && [ -n "$record_buf" ]; then
    printf '%s' "$record_buf" | sudo tee "$KTHREAD_AFFINITY_FILE" >/dev/null 2>&1 || true
  fi
}
restore_host_cpus() {
  local f all_mask
  restore_jetson_clocks
  for f in /sys/devices/system/cpu/cpu*/cpuidle/state[1-9]*/disable; do
    [ -e "$f" ] && echo 0 | sudo tee "$f" >/dev/null 2>&1 || true
  done	# XNU's CPUs are Linux's again
  irqs_back
  kthreads_back
  sudo systemctl set-property --runtime init.scope AllowedCPUs="" 2>/dev/null || true
  sudo systemctl set-property --runtime system.slice AllowedCPUs="" 2>/dev/null || true
  sudo systemctl set-property --runtime user.slice AllowedCPUs="" 2>/dev/null || true
  if [ -e "$WQ_CPUMASK" ]; then
    if [ -s "$WQ_ORIG" ]; then
      sudo tee "$WQ_CPUMASK" < "$WQ_ORIG" >/dev/null 2>&1 || true
    else
      all_mask=$(python3 -c "
n = int('$(nproc --all)')
h = format((1 << n) - 1, 'x')
print(','.join(reversed([h[max(i - 8, 0):i] for i in range(len(h), 0, -8)])))" 2>/dev/null || true)
      [ -n "$all_mask" ] && echo "$all_mask" | sudo tee "$WQ_CPUMASK" >/dev/null 2>&1 || true
    fi
  fi
  rm -f "$WQ_ORIG" 2>/dev/null || sudo rm -f "$WQ_ORIG" 2>/dev/null || true
}
if [ "${1:-}" = stop ]; then	# end the running hosted system (its disk synced first) and remove xnu.ko
  if [ ! -d /sys/module/xnu ]; then
    sudo systemctl stop xnudrmd 2>/dev/null || true
    restore_host_cpus
    if [ "${NET_CLEANUP_ON_STOP:-0}" = 1 ] && [ -f "$VM_NET_UP_SH" ]; then
      bash "$VM_NET_UP_SH" down || true
    fi
    echo "no hosted system is running"; exit 0
  fi
  # Flush guest APFS dirty buffers before halting XNU; optional graceful halt when STOP_GRACEFUL_HALT=1.
  printf 'sync; sync\n' >> "${CONSOLE_IN:-/var/tmp/console-in}" 2>/dev/null ||
    printf 'sync; sync\n' | sudo tee -a "${CONSOLE_IN:-/var/tmp/console-in}" >/dev/null 2>&1 || true
  sleep "${STOP_SYNC_WAIT:-3}"
  if [ "${STOP_GRACEFUL_HALT:-0}" = 1 ]; then
    printf 'halt\n' >> "${CONSOLE_IN:-/var/tmp/console-in}" 2>/dev/null ||
      printf 'halt\n' | sudo tee -a "${CONSOLE_IN:-/var/tmp/console-in}" >/dev/null 2>&1 || true
    for _ in $(seq 1 "${STOP_HALT_WAIT:-15}"); do
      pgrep -f "insmod $XNU_KO" >/dev/null || break
      sleep 1
    done
  fi
  if pgrep -f "insmod $XNU_KO" >/dev/null; then
    echo 1 | sudo tee /sys/module/xnu/parameters/stop_run >/dev/null
    # every XNU CPU sees the stop at its next host call; one in a long one (disk I/O while the VM shuts down) takes a while
    for _ in $(seq 1 600); do pgrep -f "insmod $XNU_KO" >/dev/null || break; sleep 0.2; done
  fi
  # Stop active companion services that may hold /dev/xnu-fb open so rmmod xnu never fails on host reboot.
  for _u in xnu-guest-updater xnu-selkies xnu-display xnu-clip-sync xnu-share xnu-tune-host; do
    if [ "$(systemctl is-active "$_u" 2>/dev/null || true)" = "active" ]; then
      sudo systemctl stop "$_u" 2>/dev/null || true
    fi
  done
  # (under systemd --wait's collect unloads it too, and may get there between this test and the rmmod: not a failed stop)
  if [ -d /sys/module/xnu ]; then e=$(sudo rmmod xnu 2>&1) || [ ! -d /sys/module/xnu ] || { echo "$e" >&2; exit 1; }; fi
  sudo systemctl stop xnudrmd 2>/dev/null || true
  restore_host_cpus
  if [ "${NET_CLEANUP_ON_STOP:-0}" = 1 ] && [ -f "$VM_NET_UP_SH" ]; then
    bash "$VM_NET_UP_SH" down || true
  fi
  sync
  echo "hosted system stopped"
  exit
fi
MAC_CONF=${MAC_CONF:-/var/tmp/mac.conf}	# the disk's UUIDs: mk-macvm-disk.sh's, or mk-puredarwin-disk.sh's output
[ -f "$MAC_CONF" ] && . "$MAC_CONF"
DISK=${DISK_ARG:-${DISK:-/var/tmp/mac.img}}; RAM_MB=${RAM_MB:-7900}; GPU=${GPU:-auto}; NET=${NET:-auto}; CPUS=${CPUS:-1}; CPUS_ISOLATE=${CPUS_ISOLATE:-1}
CONSOLE_IN=${CONSOLE_IN:-/var/tmp/console-in}; INPUT_IN=${INPUT_IN:-/var/tmp/xnu-input}; FB_DUMP=${FB_DUMP-/var/tmp/xnu-fb.raw}
KEYSTORE=${KEYSTORE:-/var/tmp/xnu-keystore.bin}; TRUSTCACHE=${TRUSTCACHE-xnu/trustcache-mac.bin}; IMAGE=${IMAGE:-xnu/kc.bin}
BOOTARGS=${BOOTARGS:-amfi_get_out_of_my_way=1 lp-sip0=2050 bt-transport-override=10}
[ -n "${FB_HIDPI:-}" ] && BOOTARGS="$BOOTARGS xnu-hidpi=$FB_HIDPI"
DRM_SYSFS_DIR=${DRM_SYSFS_DIR:-/sys/class/drm}
DETECTED_FB_HZ=
parse_xrandr_active_hz() {
  local line=$1 hz_int hz_frac
  if [[ "$line" =~ ([0-9]+)(\.([0-9]+))?\* ]]; then
    hz_int=${BASH_REMATCH[1]}
    hz_frac=${BASH_REMATCH[3]:-0}
    if [ "${hz_frac:0:1}" -ge 5 ] 2>/dev/null; then
      hz_int=$((hz_int + 1))
    fi
    if [ "$hz_int" -ge 30 ] && [ "$hz_int" -le 240 ] 2>/dev/null; then
      printf '%s\n' "$hz_int"
      return 0
    fi
  fi
  return 1
}
apply_detected_fb_mode() {
  local w=$1 h=$2 src=$3
  if [ "$w" -ge 640 ] && [ "$w" -le 3840 ] && [ "$h" -ge 480 ] && [ "$h" -le 2160 ] 2>/dev/null; then
    FB_WIDTH=$w
    FB_HEIGHT=$h
    echo "display: auto-detected ${FB_WIDTH}x${FB_HEIGHT} from ${src}"
    return 0
  fi
  return 1
}
query_xrandr_modes() {
  local out d xauth
  out=$(DISPLAY=${DISPLAY:-:0} xrandr --query 2>/dev/null || true)
  if [ -n "$out" ]; then
    printf '%s\n' "$out"
    return 0
  fi
  for d in :0 :1; do
    for xauth in /run/user/*/gdm/Xauthority /home/*/.Xauthority; do
      [ -r "$xauth" ] || continue
      out=$(DISPLAY="$d" XAUTHORITY="$xauth" xrandr --query 2>/dev/null || true)
      if [ -n "$out" ]; then
        printf '%s\n' "$out"
        return 0
      fi
    done
  done
  if command -v sudo >/dev/null 2>&1; then
    out=$(sudo sh -c 'for d in :0 :1; do for x in /run/user/*/gdm/Xauthority /home/*/.Xauthority; do [ -r "$x" ] || continue; DISPLAY="$d" XAUTHORITY="$x" xrandr --query 2>/dev/null && exit 0; done; done; exit 1' 2>/dev/null || true)
    if [ -n "$out" ]; then
      printf '%s\n' "$out"
      return 0
    fi
  fi
  return 1
}
detect_fb_mode() {
  if [ -z "${FB_WIDTH+x}" ] && [ -z "${FB_HEIGHT+x}" ]; then
    :
  elif [ "${FB_WIDTH:-}" = auto ] || [ "${FB_HEIGHT:-}" = auto ]; then
    [ "${FB_WIDTH:-}" = auto ] && unset FB_WIDTH
    [ "${FB_HEIGHT:-}" = auto ] && unset FB_HEIGHT
    [ -z "${FB_WIDTH+x}" ] && [ -z "${FB_HEIGHT+x}" ] || return 0
  else
    return 0
  fi
  local st modes mode
  for st in "$DRM_SYSFS_DIR"/card*-*/status; do
    [ -r "$st" ] || continue
    [ "$(tr -d '\n\r ' < "$st" 2>/dev/null || true)" = connected ] || continue
    modes="${st%status}modes"
    [ -r "$modes" ] || continue
    mode=$(head -n 1 "$modes" 2>/dev/null | tr -d '\r ' || true)
    if [[ "$mode" =~ ^([0-9]+)x([0-9]+)$ ]]; then
      if apply_detected_fb_mode "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "connected DRM output"; then
        return 0
      fi
    fi
  done
  if command -v xrandr >/dev/null 2>&1; then
    local xr line in_conn=0 got_mode=0 pref_w="" pref_h="" hz
    xr=$(query_xrandr_modes || true)
    while IFS= read -r line; do
      if [ "$got_mode" = 1 ] && [[ "$line" =~ ^[^[:space:]] ]]; then
        return 0
      fi
      if [[ "$line" =~ [[:space:]]connected[[:space:]]+(primary[[:space:]]+)?([0-9]+)x([0-9]+)\+ ]]; then
        in_conn=1
        if [ "$got_mode" = 0 ] && apply_detected_fb_mode "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}" "xrandr"; then
          got_mode=1
        fi
        continue
      fi
      if [[ "$line" =~ ^[^[:space:]].*[[:space:]]connected([[:space:]]|$) ]]; then
        in_conn=1
      elif [[ "$line" =~ ^[^[:space:]] ]]; then
        in_conn=0
      elif [ "$in_conn" = 1 ]; then
        if [ -z "$DETECTED_FB_HZ" ]; then
          hz=$(parse_xrandr_active_hz "$line" || true)
          [ -n "$hz" ] && DETECTED_FB_HZ=$hz
        fi
        if [ "$got_mode" = 0 ] && [ -z "$pref_w" ] && [[ "$line" =~ ^[[:space:]]+([0-9]+)x([0-9]+).*(\*|\+) ]]; then
          pref_w=${BASH_REMATCH[1]}
          pref_h=${BASH_REMATCH[2]}
        fi
        if [ "$got_mode" = 1 ] && [ -n "$DETECTED_FB_HZ" ]; then
          return 0
        fi
      fi
    done <<< "$xr"
    [ "$got_mode" = 1 ] && return 0
    if [ -n "$pref_w" ] && [ -n "$pref_h" ]; then
      apply_detected_fb_mode "$pref_w" "$pref_h" "xrandr" || true
    fi
  fi
}
resolve_fb_hz() {
  if [ -n "${FB_HZ:-}" ] && [ "${FB_HZ:-}" != auto ]; then
    return 0
  fi
  FB_HZ=
  if [ -n "${DETECTED_FB_HZ:-}" ] && [ "$DETECTED_FB_HZ" -ge 30 ] && [ "$DETECTED_FB_HZ" -le 240 ] 2>/dev/null; then
    FB_HZ=$DETECTED_FB_HZ
  elif [ -n "${FB_WIDTH:-}" ] && [ -n "${FB_HEIGHT:-}" ] && [ "$((FB_WIDTH * FB_HEIGHT))" -gt 3686400 ] 2>/dev/null; then
    FB_HZ=60
  fi
}
detect_fb_mode
resolve_fb_hz
[ -n "${FB_HZ:-}" ] && BOOTARGS="$BOOTARGS droidvm-display-hz=$FB_HZ"
: "${ROOT_UUID:?no ROOT_UUID (/var/tmp/mac.conf from mk-macvm-disk.sh)}" "${BOOT_UUID:?no BOOT_UUID}"
[ -d /sys/module/xnu ] && { echo "xnu.ko is loaded: a hosted system is running (sudo rmmod xnu first)" >&2; exit 1; }
check_orin_nvme_irq() {
  if [ -r "$DT_COMPAT_FILE" ] && tr '\0' '\n' < "$DT_COMPAT_FILE" 2>/dev/null | grep -qx 'nvidia,tegra234'; then
    if [ "$(cat "$NVME_THREADED_IRQ_FILE" 2>/dev/null || true)" = "1" ]; then
      if [ "${NVME_IRQ_STRICT:-0}" = 1 ]; then
        echo "error: Orin (tegra234) still has nvme.use_threaded_interrupts=1 active; reboot to apply extlinux.conf changes (or run with --ignore-nvme-irq)" >&2
        return 1
      fi
      echo "warning: Orin (tegra234) has nvme.use_threaded_interrupts=1 (causes 30s NVMe I/O timeouts under XNU); set nvme.use_threaded_interrupts=0 in /boot/extlinux/extlinux.conf and reboot" >&2
    fi
  fi
}
check_orin_nvme_irq

KREL=$(uname -r)
vermagic_matches() {
  local ko=$1 vm
  [ -r "$ko" ] || return 1
  vm=$(modinfo -F vermagic "$ko" 2>/dev/null || true)
  case "$vm" in
    "$KREL "*) return 0 ;;
    *) return 1 ;;
  esac
}
USE_PREBUILT_MODS=0
FKI_BUILTIN=
if [ -n "${MODULE_DIR:-}" ] && vermagic_matches "$MODULE_DIR/xnu.ko"; then
  if [ -d /sys/module/fki ] && [ ! -r /sys/module/fki/srcversion ]; then
    FKI_BUILTIN=1
    USE_PREBUILT_MODS=1
  elif vermagic_matches "$MODULE_DIR/fki.ko"; then
    USE_PREBUILT_MODS=1
  fi
fi
if [ "$USE_PREBUILT_MODS" = 1 ]; then
  XNU_KO=$MODULE_DIR/xnu.ko
  FKI_KO=$MODULE_DIR/fki.ko
else
  K=${KDIR:-/lib/modules/$KREL/build}
  if [ ! -f "$K/Makefile" ]; then
    K_CAND=$(find /usr/src -maxdepth 5 -path "/usr/src/linux-headers-$KREL*/Makefile" -print -quit 2>/dev/null || true)
    [ -n "$K_CAND" ] && K=$(dirname "$K_CAND")
  fi
  [ -f "$K/Makefile" ] || { echo "missing kernel build tree ($K)" >&2; exit 1; }
  build() {	# a module; on failure its compiler errors, modpost's, and what make said when it stopped (no kernel headers)
    local log ko; log=$(make -s -C "$K" M="$MODULE_SRC_DIR/$1" ${2:-} modules 2>&1) ||
      { { echo "$log" | grep -iE "error|\*\*\*" || echo "$log" | tail -5; } | head -20 >&2; exit 1; }
    ko=$MODULE_SRC_DIR/$1/${1%-ko}.ko
    if [ -x "$K/scripts/sign-file" ] && [ -r "$K/certs/signing_key.pem" ] && [ -r "$K/certs/signing_key.x509" ]; then
      "$K/scripts/sign-file" sha512 "$K/certs/signing_key.pem" "$K/certs/signing_key.x509" "$ko"
    fi
  }
  FKI_BUILTIN=$(awk '$2 == "fki_version" && $3 == "vmlinux" { print 1; exit }' "$K/Module.symvers")
  if [ -n "$FKI_BUILTIN" ]; then
    build xnu-ko
    if [ "$MODULE_SRC_DIR" != "$PWD" ]; then
      XNU_KO=$MODULE_SRC_DIR/xnu-ko/xnu.ko
    fi
  else
    build fki-ko
    build xnu-ko "KBUILD_EXTRA_SYMBOLS=$MODULE_SRC_DIR/fki-ko/Module.symvers"
    if [ "$MODULE_SRC_DIR" != "$PWD" ]; then
      FKI_KO=$MODULE_SRC_DIR/fki-ko/fki.ko
      XNU_KO=$MODULE_SRC_DIR/xnu-ko/xnu.ko
    fi
  fi
  if [ -n "${MODULE_DIR:-}" ]; then
    sudo mkdir -p "$MODULE_DIR" 2>/dev/null || mkdir -p "$MODULE_DIR" 2>/dev/null || true
    if [ -w "$MODULE_DIR" ]; then
      [ -n "$FKI_BUILTIN" ] || cp -f "$FKI_KO" "$MODULE_DIR/fki.ko" 2>/dev/null || true
      cp -f "$XNU_KO" "$MODULE_DIR/xnu.ko" 2>/dev/null || true
    fi
  fi
fi
# XNU prints a lot (console lines, kprintf): to the ring buffer only (journalctl -k, scripts/vm-dmesg-shell.sh), not the
# VM console, where a CPU printing waits for the console with interrupts off. Level 2, not 1: the console takes what is
# below its level, and fki_log_alert's lines (an XNU panic, an XNU CPU gone silent) are KERN_ALERT (1)
sudo dmesg -n "${CONLEVEL:-2}"
NCPU=$(nproc --all)
if [ -z "$FKI_BUILTIN" ]; then
  # fki has the hosted kernel's DRAM from its load at boot (scripts/vm-install-fki-service.sh) or dynamic alloc_contig (carve_mb=0):
  # reload when fki changed or explicit CARVE_BASE/CARVE_MB/CPU_LIST differ from loaded parameters.
  CUR_BASE=$(cat /sys/module/fki/parameters/carve_base 2>/dev/null || true)
  CUR_MB=$(cat /sys/module/fki/parameters/carve_mb 2>/dev/null || true)
  CUR_CPULIST=$(tr -d '\n' 2>/dev/null < /sys/module/fki/parameters/cpu_list || true)
  UNIT_ARGS=
  if [ ! -d /sys/module/fki ]; then
    UNIT_ARGS=$(sed -n 's|^ExecStart=.*/fki-ko/fki\.ko  *||p' /etc/systemd/system/xnulinux-fki.service 2>/dev/null | head -1 || true)
  fi
  if [ -n "${CARVE_BASE:-}" ] || [ -n "${CARVE_MB:-}" ]; then
    WANT_BASE=${CARVE_BASE:-0}; WANT_MB=${CARVE_MB:-0}
  elif [ -n "$CUR_BASE" ] && [ -n "$CUR_MB" ]; then
    WANT_BASE=$CUR_BASE; WANT_MB=$CUR_MB
  elif grep -qw 'mem=' /proc/cmdline; then
    WANT_BASE=0x200000000; WANT_MB=8156
  else
    WANT_BASE=0; WANT_MB=0
  fi
  if [ -z "${CPU_LIST+x}" ] && [ "$NCPU" -gt "$CPUS" ]; then
    # Reserve Linux CPUs 0..(NCPU-CPUS-1) so Tegra186 WDT and host IRQs are never starved.
    WANT_CPULIST=$(seq -s, $((NCPU - CPUS)) $((NCPU - 1)))
  else
    WANT_CPULIST=${CPU_LIST-$CUR_CPULIST}
  fi
  if [ -n "$UNIT_ARGS" ] && [ -z "${CARVE_BASE:-}" ] && [ -z "${CARVE_MB:-}" ]; then
    CARVE="$UNIT_ARGS"
    [[ " $CARVE " == *" cpu_list="* ]] || [ -z "$WANT_CPULIST" ] || CARVE="$CARVE cpu_list=$WANT_CPULIST"
  else
    CARVE="carve_base=$WANT_BASE carve_mb=$WANT_MB${WANT_CPULIST:+ cpu_list=$WANT_CPULIST}"
  fi
  SRCVERSION=$(modinfo -F srcversion "$FKI_KO")
  FKI_RELOAD=0
  if [ ! -d /sys/module/fki ] || [ "$(cat /sys/module/fki/srcversion 2>/dev/null)" != "$SRCVERSION" ] ||
     [ "$((CUR_BASE))" != "$((WANT_BASE))" ] || [ "$((CUR_MB))" != "$((WANT_MB))" ] || [ "$CUR_CPULIST" != "$WANT_CPULIST" ]; then
    FKI_RELOAD=1
  fi
  KALLSYMS_ARG=
  if [[ " ${FKI_ARGS:-} " != *" kallsyms_addr="* ]]; then
    KPROBES_ON=0
    if [ -r /proc/config.gz ]; then
      zgrep -qx 'CONFIG_KPROBES=y' /proc/config.gz 2>/dev/null && KPROBES_ON=1
    elif [ -r "/boot/config-$(uname -r)" ]; then
      grep -qx 'CONFIG_KPROBES=y' "/boot/config-$(uname -r)" 2>/dev/null && KPROBES_ON=1
    elif [ -r "$K/.config" ]; then
      grep -qx 'CONFIG_KPROBES=y' "$K/.config" 2>/dev/null && KPROBES_ON=1
    fi
    if [ "$KPROBES_ON" = 0 ]; then
      KA=$(sudo awk '$3 == "kallsyms_lookup_name" { print "0x"$1; exit }' /proc/kallsyms 2>/dev/null || true)
      if [ -n "$KA" ]; then
        KALLSYMS_ARG="kallsyms_addr=$KA"
        [ "$(cat /sys/module/fki/parameters/kallsyms_addr 2>/dev/null || echo 0)" = 0 ] && FKI_RELOAD=1
      fi
    fi
  fi
  if [ "$FKI_RELOAD" = 1 ]; then
    sudo systemctl stop xnudrmd 2>/dev/null || true	# it holds fki's /dev/xnu-hostcall
    sudo rmmod fki 2>/dev/null || true
    sudo insmod "$FKI_KO" $CARVE $KALLSYMS_ARG ${FKI_ARGS:-}
  fi
fi
if [ "$(cat /sys/module/fki/parameters/carve_mb 2>/dev/null)" = 0 ]; then
  echo "fki: dynamic alloc_contig/CMA mode (carve_mb=0)"
fi
# the hosted system's files on the host: console and input queues, the framebuffer xnu.ko writes, the persistent keystore & identity
reset_tmp_file "$CONSOLE_IN"; reset_tmp_file "$INPUT_IN"; [ -z "$FB_DUMP" ] || reset_tmp_file "$FB_DUMP"
PERSIST_KEYSTORE=${PERSIST_KEYSTORE:-1}
if [ "$PERSIST_KEYSTORE" = 0 ] || [ "${KEYSTORE_RESET:-0}" = 1 ] || [ ! -f "$KEYSTORE" ] || [ "$(stat -c%s "$KEYSTORE" 2>/dev/null || echo 0)" -ne 1048576 ]; then
  rm -f "$KEYSTORE"; truncate -s 1M "$KEYSTORE"
fi
IDENTITY_FILE=${IDENTITY_FILE:-/var/tmp/xnu-identity.conf}
_OV_MODEL=${XNU_MODEL:-}; _OV_PRODUCT_NAME=${XNU_PRODUCT_NAME:-}; _OV_SOC_NAME=${SOC_NAME:-}; _OV_ECID=${XNU_ECID:-}
_OV_SERIAL=${XNU_SERIAL:-}; _OV_MLB=${XNU_MLB:-}; _OV_MAC=${XNU_MAC:-}
_OV_MODEL_NUMBER=${XNU_MODEL_NUMBER:-}; _OV_REGION_INFO=${XNU_REGION_INFO:-}
if [ "${IDENTITY_RESET:-0}" = 1 ] || [ ! -s "$IDENTITY_FILE" ]; then
  python3 - "$IDENTITY_FILE" <<'PY'
import os, secrets, sys
path = sys.argv[1]
alpha = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789"
ecid = 0
while ecid == 0:
    ecid = secrets.randbits(48)
serial = "XNU" + "".join(secrets.choice(alpha) for _ in range(9))
mlb = "XNUM" + "".join(secrets.choice(alpha) for _ in range(12))
b3, b4, b5 = secrets.randbelow(256), secrets.randbelow(256), secrets.randbelow(256)
mac = f"02:58:4e:{b3:02x}:{b4:02x}:{b5:02x}"
os.makedirs(os.path.dirname(os.path.abspath(path)), exist_ok=True)
tmp = f"{path}.tmp.{os.getpid()}"
with open(tmp, "w") as f:
    f.write(f'XNU_ECID=0x{ecid:012x}\nXNU_SERIAL="{serial}"\nXNU_MLB="{mlb}"\n'
            f'XNU_MAC="{mac}"\nXNU_MODEL_NUMBER="XNU01"\nXNU_REGION_INFO="LL/A"\n')
os.replace(tmp, path)
PY
fi
[ -f "$IDENTITY_FILE" ] && . "$IDENTITY_FILE"
[ -n "$_OV_MODEL" ] && XNU_MODEL=$_OV_MODEL
[ -n "$_OV_PRODUCT_NAME" ] && XNU_PRODUCT_NAME=$_OV_PRODUCT_NAME
[ -n "$_OV_SOC_NAME" ] && SOC_NAME=$_OV_SOC_NAME
[ -n "$_OV_ECID" ] && XNU_ECID=$_OV_ECID
[ -n "$_OV_SERIAL" ] && XNU_SERIAL=$_OV_SERIAL
[ -n "$_OV_MLB" ] && XNU_MLB=$_OV_MLB
[ -n "$_OV_MAC" ] && XNU_MAC=$_OV_MAC
[ -n "$_OV_MODEL_NUMBER" ] && XNU_MODEL_NUMBER=$_OV_MODEL_NUMBER
[ -n "$_OV_REGION_INFO" ] && XNU_REGION_INFO=$_OV_REGION_INFO
echo "identity: model=${XNU_MODEL:-VirtualMac2,1} product=${XNU_PRODUCT_NAME:-}${SOC_NAME:+ soc=\"$SOC_NAME\"} serial=${XNU_SERIAL:-} ecid=${XNU_ECID:-} mac=${XNU_MAC:-} ($IDENTITY_FILE)"
# Bring up xnu0 after identity is ready so vm-net-up.sh pins XNU_MAC to a deterministic static DHCP lease.
if [ "$NET" != off ]; then
  XNU_MAC="${XNU_MAC:-}" IDENTITY_FILE="$IDENTITY_FILE" \
    GUEST_IP="${GUEST_IP:-192.168.77.2}" \
    XNU_SSH_PORT="${XNU_SSH_PORT:-}" \
    XNU_PORT_FORWARDS="${XNU_PORT_FORWARDS:-}" \
    bash "$VM_NET_UP_SH"
fi
apply_jetson_clocks
# XNU's DRAM is one physically contiguous block (GBs, from CMA): free the page cache and compact first. Right after the VM
# boots the allocation can still fail with the area free (a page in the way not yet migratable): wait and try again,
# for up to three minutes.
# Linux's device interrupts off the CPUs XNU takes (0..CPUS-1): a CPU running XNU's kernel holds Linux's interrupts
# until it next calls the host, so a disk completion routed there waits that long, and with several XNU CPUs one waiting
# for another's I/O can wait for good (as a hypervisor keeps device interrupts off its vCPUs' cores).
HOSTCPUS=	# Linux's CPUs that XNU does not take
if [ "$NCPU" -gt "$CPUS" ]; then
  # XNU's CPUs: Linux CPUs 0..CPUS-1, or the first CPUS of fki's cpu_list
  XCPUS=$(tr -d '\n' 2>/dev/null < /sys/module/fki/parameters/cpu_list || true)
  MASK=$(python3 -c "
l = [int(c) for c in '$XCPUS'.split(',') if c][:$CPUS] or list(range($CPUS))
m = (1 << $NCPU) - 1
for c in l: m &= ~(1 << c)
h = format(m, 'x')	# Linux reads a CPU mask in comma-separated groups of 32 bits
print(','.join(reversed([h[max(i - 8, 0):i] for i in range(len(h), 0, -8)])))")
  # what they were, for the stop or the end of the run to give back (kept when a start finds it there: the values are the first start's)
  [ -s "$IRQ_AFFINITY_FILE" ] || for f in /proc/irq/default_smp_affinity /proc/irq/*/smp_affinity; do echo "$f $(cat "$f" 2>/dev/null)"; done | sudo tee "$IRQ_AFFINITY_FILE" >/dev/null
  echo "$MASK" | sudo tee /proc/irq/default_smp_affinity >/dev/null 2>&1 || true
  for f in /proc/irq/*/smp_affinity; do echo "$MASK" | sudo tee "$f" >/dev/null 2>&1 || true; done
  HOSTCPUS=$(python3 -c "print(','.join(str(c) for c in range($NCPU) if 0x${MASK//,/} >> c & 1))")
fi
if [ -n "$HOSTCPUS" ] && [ "$CPUS_ISOLATE" = 1 ]; then
  # Keep unbound kernel workqueues (jbd2/ext4/writeback) and systemd slices off XNU's CPUs.
  if [ -r "$WQ_CPUMASK" ] && { [ -w "$WQ_CPUMASK" ] || sudo test -w "$WQ_CPUMASK" 2>/dev/null; }; then
    if [ ! -s "$WQ_ORIG" ]; then
      reset_tmp_file "$WQ_ORIG" 2>/dev/null || true
      cat "$WQ_CPUMASK" > "$WQ_ORIG" 2>/dev/null || true
    fi
    echo "$MASK" | sudo tee "$WQ_CPUMASK" >/dev/null 2>&1 || true
  fi
  sudo systemctl set-property --runtime init.scope AllowedCPUs="$HOSTCPUS" 2>/dev/null || true
  sudo systemctl set-property --runtime system.slice AllowedCPUs="$HOSTCPUS" 2>/dev/null || true
  sudo systemctl set-property --runtime user.slice AllowedCPUs="$HOSTCPUS" 2>/dev/null || true
  isolate_kthreads "$HOSTCPUS"
fi
# XNU and host-service CPUs stay out of Linux's deep idle states when GPU is active: deep c7 wakeup on HOSTCPUS adds 3.5x GPU fence latency
# (1.18 -> 0.33 ms on Orin), while stop/collect() re-enables state[1-9]* across all CPUs on exit. Without active GPU (or override),
# keep only XNU's own CPUs out of deep idle.
if [ "${CPUIDLE_DISABLE_ALL:-0}" = 1 ] || [ "$GPU" = remote ] || { [ "$GPU" != off ] && [ -e /dev/dri/renderD128 ]; }; then
  for f in /sys/devices/system/cpu/cpu*/cpuidle/state[1-9]*/disable; do
    [ -e "$f" ] && echo 1 | sudo tee "$f" >/dev/null 2>&1 || true
  done
else
  XCPUS_IDLE=$(tr -d '\n' 2>/dev/null < /sys/module/fki/parameters/cpu_list || true)
  if [ -n "$XCPUS_IDLE" ]; then
    IDLE_LIST=$(echo "$XCPUS_IDLE" | tr ',' '\n' | head -n "$CPUS")
  else
    IDLE_LIST=$(seq 0 $((CPUS - 1)))
  fi
  for c in $IDLE_LIST; do
    for f in /sys/devices/system/cpu/cpu"$c"/cpuidle/state[1-9]*/disable; do
      [ -e "$f" ] && echo 1 | sudo tee "$f" >/dev/null 2>&1 || true
    done
  done
fi
# Start xnudrmd BEFORE insmod xnu.ko and wait until it has opened /dev/xnu-hostcall and is serving:
# fast-booting guests (e.g. 16K pages) can open XnuDrm within ~4-5 s of insmod; restarting xnudrmd after
# insmod kills live DRM/Venus clients out from under WindowServer. Never restart xnudrmd while XNU runs.
sudo systemctl stop xnudrmd 2>/dev/null || true
sudo systemctl reset-failed xnudrmd 2>/dev/null || true
DRM_CPUS="${DRM_CPUS:-$HOSTCPUS}"
DRM_CPU_WEIGHT="${DRM_CPU_WEIGHT:-150}"
XNUDRMD_NICE="${XNUDRMD_NICE:--2}"
XNUDRMD_RENDER_SERVER_NICE="${XNUDRMD_RENDER_SERVER_NICE:-0}"
if [ "$GPU" = remote ]; then
  # The renderer is xm2v-server (another machine or same-host loopback/unix socket; gpu/xnu-m2v-remote).
  # xm2v-relay takes xnudrmd's place on /dev/xnu-hostcall and keeps VM16K at its default (vm16k=1).
  : "${GPU_REMOTE:?GPU=remote needs GPU_REMOTE=host:port or unix:/path (the machine that runs xm2v-server)}"
  bash gpu/xnu-m2v-remote/build.sh relay
  if [[ "$GPU_REMOTE" == unix:* ]]; then
    RELAY_ARGS=("$GPU_REMOTE")
  else
    RELAY_ARGS=("${GPU_REMOTE%:*}" "${GPU_REMOTE##*:}")
  fi
  sudo systemd-run -q --unit xnudrmd --collect ${DRM_CPUS:+-p CPUAffinity="$DRM_CPUS"} -p CPUWeight="$DRM_CPU_WEIGHT" "$PWD/gpu/xnu-m2v-remote/xm2v-relay" "${RELAY_ARGS[@]}"
  DRM_READY=0
  DRM_INV=$(systemctl show -p InvocationID --value xnudrmd 2>/dev/null || true)
  for _ in $(seq 1 50); do
    if [ -n "$DRM_INV" ] && sudo journalctl _SYSTEMD_INVOCATION_ID="$DRM_INV" -q --no-pager 2>/dev/null | grep "xm2v-relay: serving" >/dev/null; then
      DRM_READY=1; break
    fi
    DRM_STATE=$(systemctl show -p ActiveState --value xnudrmd 2>/dev/null || true)
    [ "$DRM_STATE" = active ] || [ "$DRM_STATE" = activating ] || break
    sleep 0.1
  done
  [ "$DRM_READY" = 1 ] || { echo "gpu: xm2v-relay did not start (journalctl -u xnudrmd)" >&2; sudo systemctl stop xnudrmd 2>/dev/null || true; restore_host_cpus; exit 1; }
  echo "gpu: the renderer is $GPU_REMOTE (xm2v-relay: journalctl -u xnudrmd)"
  BOOTARGS="$BOOTARGS xm2v-remote=1"
  case "$GPU_REMOTE" in
    unix:*|127.0.0.1:*|localhost:*|\[::1\]:*)
      GPU_MODEL=${GPU_MODEL:-$(nvidia-smi --query-gpu=name --format=csv,noheader 2>/dev/null | head -1 || true)} ;;
  esac
elif [ "$GPU" != off ] && [ -e /dev/dri/renderD128 ]; then
  XNUDRMD_EXEC=${XNUDRMD_BIN:-$PWD/gpu/xnu-drm/xnudrmd}
  if [ -z "${XNUDRMD_BIN:-}" ] || [ ! -x "$XNUDRMD_BIN" ]; then
    make -s -C gpu/xnu-drm >/dev/null
  fi
  SHADER_CACHE_DIR=${SHADER_CACHE_DIR:-/var/cache/xnudrmd-shaders}
  MESA_CACHE_DIR=${MESA_CACHE_DIR:-/var/cache/xnudrmd-mesa}
  sudo mkdir -p "$SHADER_CACHE_DIR" "$MESA_CACHE_DIR"
  # off XNU's CPUs, the render server it starts too: a thread woken on a CPU that XNU holds runs when XNU next calls the host
  sudo systemd-run -q --unit xnudrmd --collect ${DRM_CPUS:+-p CPUAffinity="$DRM_CPUS"} \
    -p CPUWeight="$DRM_CPU_WEIGHT" \
    -E XNUDRMD_NICE="$XNUDRMD_NICE" \
    -E XNUDRMD_RENDER_SERVER_NICE="$XNUDRMD_RENDER_SERVER_NICE" \
    -E __GL_SHADER_DISK_CACHE=1 \
    -E __GL_SHADER_DISK_CACHE_SIZE=2147483648 \
    -E __GL_SHADER_DISK_CACHE_PATH="$SHADER_CACHE_DIR" \
    -E __GL_SHADER_DISK_CACHE_SKIP_CLEANUP=1 \
    -E MESA_SHADER_CACHE_DIR="$MESA_CACHE_DIR" \
    -E MESA_SHADER_CACHE_MAX_SIZE=2G \
    "$XNUDRMD_EXEC"
  DRM_READY=0
  DRM_INV=$(systemctl show -p InvocationID --value xnudrmd 2>/dev/null || true)
  for _ in $(seq 1 100); do
    if [ -n "$DRM_INV" ] && sudo journalctl _SYSTEMD_INVOCATION_ID="$DRM_INV" -q --no-pager 2>/dev/null | grep "xnudrmd: serving" >/dev/null; then
      DRM_READY=1; break
    fi
    DRM_STATE=$(systemctl show -p ActiveState --value xnudrmd 2>/dev/null || true)
    [ "$DRM_STATE" = active ] || [ "$DRM_STATE" = activating ] || break
    sleep 0.1
  done
  if [ "$DRM_READY" = 1 ]; then
    echo "gpu: xnudrmd ready on /dev/dri/renderD128 (journalctl -u xnudrmd)"
    # XnuDrm maps virglrenderer's 4 KB Linux pages directly into 4 KB L3 PTEs even under vm16k=1 (override: XNU_ARGS=vm16k=0)
    # GPU name for System Information (override: GPU_MODEL=)
    GPU_MODEL=${GPU_MODEL:-$(nvidia-smi --query-gpu=name --format=csv,noheader 2>/dev/null | head -1 || true)}
  else
    echo "gpu: xnudrmd did not become ready within 10 s (journalctl -u xnudrmd); continuing with GPU=off" >&2
    sudo systemctl stop xnudrmd 2>/dev/null || true
  fi
fi
# Chip name for System Information (override: SOC_NAME=)
XCPU0=$( (tr -d '\n' 2>/dev/null < /sys/module/fki/parameters/cpu_list || true) | cut -d, -f1); XCPU0=${XCPU0:-0}
SOC_NAME=${SOC_NAME:-$(lscpu -e=CPU,MODELNAME 2>/dev/null | awk -v c="$XCPU0" '$1 == c { $1 = ""; sub(/^ +/, ""); print }' || true)}
[ "$SOC_NAME" = - ] && SOC_NAME=	# lscpu's "-": the CPU has no model name (a guest)
# Memory type and maker, from the firmware's memory devices
DMI=$(sudo dmidecode -t 17 2>/dev/null || true)
dmi() { awk -F': ' -v k="$1" '$1 ~ "^[ \t]*" k "$" && $2 !~ /^(Unknown|Other|Not Specified|Not Provided|To Be Filled.*)?$/ { print $2; exit }' <<< "$DMI"; }
DRAM_TYPE=${DRAM_TYPE:-$(dmi Type)}; DRAM_VENDOR=${DRAM_VENDOR:-$(dmi Manufacturer)}
# The disk's medium, from the block device under it
DISK_DEV=$DISK; [ -b "$DISK_DEV" ] || DISK_DEV=$(findmnt -no SOURCE -T "$DISK" 2>/dev/null || true)
case $(lsblk -dno ROTA "$DISK_DEV" 2>/dev/null | tr -d ' ' || true) in
  0) DISK_MEDIUM=${DISK_MEDIUM:-Solid State};;
  1) DISK_MEDIUM=${DISK_MEDIUM:-Rotational};;
esac
NAMES=()
[ -n "${DRAM_TYPE:-}" ] && NAMES+=("dram_type=\"$DRAM_TYPE\"")
[ -n "${DRAM_VENDOR:-}" ] && NAMES+=("dram_vendor=\"$DRAM_VENDOR\"")
[ -n "${DISK_MEDIUM:-}" ] && NAMES+=("disk_medium=\"$DISK_MEDIUM\"")
[ -n "${SOC_NAME:-}" ] && NAMES+=("soc_name=\"$SOC_NAME\"")
[ -n "${GPU_MODEL:-}" ] && NAMES+=("gpu_model=\"$GPU_MODEL\"")
[ -n "${XNU_MODEL:-}" ] && NAMES+=("model=\"$XNU_MODEL\"")
[ -n "${XNU_PRODUCT_NAME:-}" ] && NAMES+=("product_name=\"$XNU_PRODUCT_NAME\"")
[ -n "${XNU_ECID:-}" ] && NAMES+=("ecid=$XNU_ECID")
[ -n "${XNU_SERIAL:-}" ] && NAMES+=("serial_number=\"$XNU_SERIAL\"")
[ -n "${XNU_MLB:-}" ] && NAMES+=("mlb=\"$XNU_MLB\"")
[ -n "${XNU_MAC:-}" ] && NAMES+=("mac_addr=\"$XNU_MAC\"")
[ -n "${XNU_MODEL_NUMBER:-}" ] && NAMES+=("model_number=\"$XNU_MODEL_NUMBER\"")
[ -n "${XNU_REGION_INFO:-}" ] && NAMES+=("region_info=\"$XNU_REGION_INFO\"")
SPARSE_MEM=${SPARSE_MEM:-0}
SPARSE_ARGS=()
if [ "$SPARSE_MEM" = 1 ]; then
  if [ -z "${MEM_RESERVE_MB:-}" ] && [ "$GPU" != off ] && [ -r "$MEMINFO_FILE" ]; then
    HOST_MEM_MB=$(awk '/^MemTotal:/ { print int($2 / 1024); exit }' "$MEMINFO_FILE" 2>/dev/null || true)
    case "$HOST_MEM_MB" in
      ''|*[!0-9]*) ;;
      *)
        if [ "$HOST_MEM_MB" -ge 49152 ]; then
          MEM_RESERVE_MB=10240
        fi
        ;;
    esac
  fi
  SPARSE_ARGS+=("sparse_mem=1")
  [ -n "${MEM_RESERVE_MB:-}" ] && SPARSE_ARGS+=("mem_reserve_mb=$MEM_RESERVE_MB")
  [ -n "${BALLOON_TARGET_MB:-}" ] && SPARSE_ARGS+=("balloon_target_mb=$BALLOON_TARGET_MB")
  [ -n "${BALLOON_AUTO_SCAVENGE:-}" ] && SPARSE_ARGS+=("balloon_auto_scavenge=$BALLOON_AUTO_SCAVENGE")
  [ -n "${SPARSE_POOL_CHUNKS:-}" ] && SPARSE_ARGS+=("sparse_pool_chunks=$SPARSE_POOL_CHUNKS")
fi
DISK_ARGS=()
[ -n "${EXTRA_DISKS:-}" ] && DISK_ARGS+=("extra_disks=\"$EXTRA_DISKS\"")
[ -n "${DISK_DISCARD_MIN_KB:-}" ] && DISK_ARGS+=("disk_discard_min_kb=$DISK_DISCARD_MIN_KB")
DISK_MIN_FREE_GB=${DISK_MIN_FREE_GB:-10}
check_disk_free_space() {
  local target=$1 min_gb=$2 dir avail_bytes free_gb
  [ -e "$target" ] || return 0
  case "$min_gb" in ''|*[!0-9]*) return 0 ;; esac
  [ "$min_gb" -gt 0 ] || return 0
  dir=$(dirname "$target")
  [ -d "$dir" ] || return 0
  avail_bytes=$(df -P -B1 "$dir" 2>/dev/null | awk 'NR==2 { print $4 }' || true)
  case "$avail_bytes" in ''|*[!0-9]*) return 0 ;; esac
  free_gb=$((avail_bytes / 1073741824))
  if [ "$avail_bytes" -lt $((min_gb * 1073741824)) ]; then
    echo "warning: low host disk space on $dir: ${free_gb} GiB free (< ${min_gb} GiB)" >&2
  fi
}
check_disk_free_space "$DISK" "$DISK_MIN_FREE_GB" || true
FIRMWARE_ORIG_PATH=
FIRMWARE_MODIFIED=0
restore_firmware_path() {
  if [ "$FIRMWARE_MODIFIED" = 1 ] && [ -e "$FIRMWARE_PATH_SYSFS" ]; then
    printf '%s' "$FIRMWARE_ORIG_PATH" | sudo tee "$FIRMWARE_PATH_SYSFS" >/dev/null 2>&1 || true
    FIRMWARE_MODIFIED=0
  fi
}
if [ -n "${FIRMWARE_DIR:-}" ] && [ -e "$FIRMWARE_PATH_SYSFS" ]; then
  FIRMWARE_ORIG_PATH=$(cat "$FIRMWARE_PATH_SYSFS" 2>/dev/null || true)
  printf '%s' "$FIRMWARE_DIR" | sudo tee "$FIRMWARE_PATH_SYSFS" >/dev/null
  FIRMWARE_MODIFIED=1
  trap restore_firmware_path EXIT
fi
reset_tmp_file "$INSMOD_LOG"
# mode=3: the kernel collection; the run lasts until the hosted system halts.
# insmod returns when the run ends: it runs detached, its output in /var/tmp/xnu-insmod.log.
START=$(date +%s)	# the run's log (--wait) starts here, so a failure while xnu.ko loads is in it
if [ "$SPARSE_MEM" = 1 ]; then
  sudo dmesg -C
  sudo setsid nohup insmod "$XNU_KO" mode=3 cpus="$CPUS" ram_mb="$RAM_MB" image="$IMAGE" \
    ${TRUSTCACHE:+trustcache="$TRUSTCACHE"} disk="$DISK" root_uuid="$ROOT_UUID" boot_uuid="$BOOT_UUID" preboot_uuid="$BOOT_UUID" \
    console_in="$CONSOLE_IN" input_in="$INPUT_IN" ${FB_DUMP:+fb_dump="$FB_DUMP"} ${FB_WIDTH:+fb_width="$FB_WIDTH"} ${FB_HEIGHT:+fb_height="$FB_HEIGHT"} keystore="$KEYSTORE" bootargs="\"$BOOTARGS\"" "${NAMES[@]}" "${SPARSE_ARGS[@]}" "${DISK_ARGS[@]}" ${VM16K:-} ${XNU_ARGS:-} \
    > "$INSMOD_LOG" 2>&1 < /dev/null &
  sleep 5
else
  for try in 1 2 3 4 5 6 7 8 9; do
    sync; echo 3 | sudo tee /proc/sys/vm/drop_caches >/dev/null; echo 1 | sudo tee /proc/sys/vm/compact_memory >/dev/null
    sudo dmesg -C
    sudo setsid nohup insmod "$XNU_KO" mode=3 cpus="$CPUS" ram_mb="$RAM_MB" image="$IMAGE" \
      ${TRUSTCACHE:+trustcache="$TRUSTCACHE"} disk="$DISK" root_uuid="$ROOT_UUID" boot_uuid="$BOOT_UUID" preboot_uuid="$BOOT_UUID" \
      console_in="$CONSOLE_IN" input_in="$INPUT_IN" ${FB_DUMP:+fb_dump="$FB_DUMP"} ${FB_WIDTH:+fb_width="$FB_WIDTH"} ${FB_HEIGHT:+fb_height="$FB_HEIGHT"} keystore="$KEYSTORE" bootargs="\"$BOOTARGS\"" "${NAMES[@]}" "${DISK_ARGS[@]}" ${VM16K:-} ${XNU_ARGS:-} \
      > "$INSMOD_LOG" 2>&1 < /dev/null &
    sleep 5
    if sudo dmesg | grep -aE "fki: carve-out .* (overlaps|is not all RAM)" >/dev/null; then	# a configuration error: no retry
      sudo dmesg | grep -aE "fki: carve-out .* (overlaps|is not all RAM)" >&2
      restore_firmware_path
      restore_host_cpus
      sudo systemctl stop xnudrmd 2>/dev/null || true
      exit 1
    fi
    sudo dmesg | grep -a "contiguous allocation failed" >/dev/null || break
    if [ $try = 9 ]; then
      echo "no contiguous memory for XNU (CMA: $(grep CmaFree /proc/meminfo))" >&2
      restore_firmware_path
      restore_host_cpus
      sudo systemctl stop xnudrmd 2>/dev/null || true
      exit 1
    fi
    echo "no contiguous memory for XNU yet: trying again in 20 s"; sleep 20
  done
fi
restore_firmware_path
trap - EXIT
# insmod gone and no xnu.ko: it did not load (no disk or collection, a parameter out of range)
if ! pgrep -f "insmod $XNU_KO" >/dev/null && [ ! -d /sys/module/xnu ]; then
  # with what xnu.ko itself said last: insmod only has the error number's words, and for a file xnu.ko did not find (the
  # collection, the trust cache, the disk: -2) those are "Unknown symbol in module"
  echo "xnu.ko did not load: $(cat "$INSMOD_LOG")" >&2
  # (xnu.ko said nothing when Linux itself refused the load, as for a parameter longer than it takes: grep's status
  # must not end the script here, before the GPU bridge is stopped)
  { sudo dmesg | grep -a "fki: xnu: " | tail -3 | sed 's/^\[[^]]*\] */  /' >&2; } || true
  if [ $WAIT = 0 ]; then
    restore_host_cpus
    sudo systemctl stop xnudrmd 2>/dev/null || true
    exit 1
  fi
  # --wait has said why as well, and goes on to keep the run's log and to end with 3, as for any run that ended
else
  if [ -n "$FB_DUMP" ]; then
    echo "booting: console scripts/xnu-console.sh, screen tools/hosted/fb2png.py $FB_DUMP"
  else
    echo "booting: console scripts/xnu-console.sh (fb_dump off)"
  fi
  [ $WAIT = 1 ] || exit 0
fi

# --wait: until the run ends (insmod returns), then keep its kernel log and say how it ended: 0 a halt (from inside, or
# a stop asked for), 2 an XNU panic, 4 a restart the hosted system asked for, 3 the run ended otherwise
collect() {	# the run's kernel log, kept; the status says how it ended
  local LOG
  # insmod has returned but xnu.ko stays loaded after a run that ended by itself (a panic, a halt): unload it, or the
  # next start (systemd's restart after a panic) finds it and refuses
  # (a stop that was asked for unloads it as well: whichever of the two gets there second finds it gone)
  if [ -d /sys/module/xnu ]; then sudo rmmod xnu 2>/dev/null || [ ! -d /sys/module/xnu ] || echo "xnu.ko did not unload" >&2; fi
  sudo systemctl stop xnudrmd 2>/dev/null || true
  # XNU's CPUs, cpusets, workqueues, and IRQs are Linux's again regardless of how the run ended.
  restore_host_cpus
  sudo mkdir -p "$LOG_DIR"
  LOG=$LOG_DIR/run-$(date -d @"$START" +%Y%m%d-%H%M%S).log
  # (no line of fki's at all when xnu.ko did not load: set -e must not end the script here, before it says how the run ended)
  { cat "$INSMOD_LOG"; sudo journalctl -k -q -o short-monotonic --no-pager --since @"$START" | grep -a "fki:" || true; } |
    sudo tee "$LOG" >/dev/null
  ls -1t "$LOG_DIR"/run-*.log | tail -n +21 | xargs -r sudo rm -f	# the last 20 runs
  # how it ended is in xnu.ko's own lines, not in what the hosted console printed (the log has those too: a console that
  # showed the words "XNU panic" turned a clean shutdown into a panic, and systemd started the system again)
  # (grep -c, not -q: under pipefail the first grep, cut off by an early -q, fails with SIGPIPE on a long log)
  said() { grep -av "fki: darwin console: " "$LOG" | grep -ac "$1" >/dev/null; }
  if said "XNU panic"; then echo "the hosted system panicked: $LOG" >&2; return 2; fi
  # shut down from inside (shutdown -h, the Apple menu): a halt is a clean end; a restart ends with 4 for systemd to start it again
  # (checked before the stop: the other CPUs log "run stopped by the host" as they leave after it)
  if said "xnu: the hosted system halted"; then echo "the hosted system shut down: $LOG"; return 0; fi
  if said "xnu: the hosted system asked for a restart"; then echo "the hosted system restarts: $LOG"; return 4; fi
  if [ "${1:-}" = stopped ] || said "run stopped by the host"; then echo "the hosted system stopped: $LOG"; return 0; fi
  echo "the run ended: $LOG" >&2; return 3
}
# systemctl stop: ExecStop (xnulinux-boot.sh stop) ends the run, then systemd sends this script SIGTERM
trap 'while pgrep -f "insmod $XNU_KO" >/dev/null; do sleep 1; done; collect stopped; exit $?' TERM
while pgrep -f "insmod $XNU_KO" >/dev/null; do sleep 2 & wait $!; done
collect; exit $?
