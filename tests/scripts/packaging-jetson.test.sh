#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Tests for centralized Jetson packaging paths, vm-net-up chains/down,
# silent guest hot-updater (server + agent), xnuctl, and mock .deb build.
. "$(dirname "$0")/lib.sh" || exit 1

sandbox_repo fki-ko xnu-ko xnu-patches tools/hosted packaging/jetson gpu/xnu-drm
P=$T/repo
R=$T/root
mkdir -p "$R/sys/module/firmware_class/parameters" "$R/dev" "$R/proc" "$R/var/tmp" "$R/run"

# ---- Shared stubs for host scripts
stub sudo <<'EOF'
if [ "${1:-}" = "-u" ]; then shift 2; fi
exec "$@"
EOF
stub dmesg <<'EOF'
if [ "${1:-}" = "-C" ]; then : > "$T/klog"; exit 0; fi
if [ "${1:-}" = "-n" ]; then echo "${2:-}" > "$T/conlevel"; exit 0; fi
cat "$T/klog" 2>/dev/null
EOF
stub journalctl <<'EOF'
cat "$T/klog" 2>/dev/null
EOF
stub systemctl <<'EOF'
case "$1:$2" in
  show:*) echo ""; exit 0 ;;
  is-active:*) echo "inactive"; exit 0 ;;
  *) exit 0 ;;
esac
EOF
stub systemd-run <<'EOF'
exit 0
EOF
stub sleep <<'EOF'
case "${1:-}" in
  5) /bin/sleep 0.25 ;;
  *) exit 0 ;;
esac
EOF
stub make <<'EOF'
echo "MAKE_CALLED" >> "$T/make.flag"
exit 1
EOF
stub modinfo <<'EOF'
if [ "$1" = "-F" ] && [ "$2" = "vermagic" ]; then
  echo "$(uname -r) SMP preempt mod_unload aarch64"
  exit 0
fi
if [ "$1" = "-F" ] && [ "$2" = "srcversion" ]; then
  echo "111122223333"
  exit 0
fi
exit 0
EOF
stub insmod <<'EOF'
echo "insmod $*" >> "$T/calls"
case "$1" in
  *fki.ko)
    mkdir -p "$T/root/sys/module/fki/parameters"
    echo 0 > "$T/root/sys/module/fki/parameters/carve_base"
    echo 0 > "$T/root/sys/module/fki/parameters/carve_mb"
    echo "111122223333" > "$T/root/sys/module/fki/srcversion"
    ;;
  *xnu.ko)
    cat "$T/root/sys/module/firmware_class/parameters/path" > "$T/fw_during_insmod" 2>/dev/null || true
    mkdir -p "$T/root/sys/module/xnu/parameters"
    echo 0 > "$T/root/sys/module/xnu/parameters/stop_run"
    ;;
esac
exit 0
EOF
stub rmmod <<'EOF'
rm -rf "$T/root/sys/module/$1"
exit 0
EOF
stub pgrep <<'EOF'
exit 1
EOF
stub ip <<'EOF'
case "$1:$2" in
  link:show) exit 0 ;;
  route:show) echo "default via 10.0.0.1 dev eth0" ;;
esac
exit 0
EOF
stub sysctl <<'EOF'
exit 0
EOF
stub iptables <<'EOF'
if [ "${1:-}" = "-C" ] || [ "${2:-}" = "-C" ]; then
  exit 1
fi
exit 0
EOF
stub dnsmasq <<'EOF'
exit 0
EOF
stub nmcli <<'EOF'
exit 0
EOF
stub ethtool <<'EOF'
exit 1
EOF
stub truncate <<'EOF'
mkdir -p "$(dirname "${@: -1}")"
: > "${@: -1}"
EOF
stub dmidecode <<'EOF'
exit 0
EOF
stub lscpu <<'EOF'
exit 0
EOF
stub lsblk <<'EOF'
exit 0
EOF
stub findmnt <<'EOF'
if [ -r "$T/findmnt_mode" ] && [ "$(cat "$T/findmnt_mode")" = "ro" ]; then
  case "$2" in
    TARGET) echo "$T/mnt_ro" ;;
    OPTIONS) echo "ro,relatime" ;;
  esac
  exit 0
fi
exit 1
EOF
stub mount <<'EOF'
exit 0
EOF
stub tee <<'EOF'
local_out=""
if [ "${1:-}" = "-a" ]; then shift; local_out=$1; cat >> "$local_out"; else local_out=$1; cat > "$local_out"; fi
EOF
stub pkill <<'EOF'
exit 0
EOF

# Rewrite /sys /proc /run paths inside xnulinux-boot.sh for sandbox testing
BOOT_SB="$T/xnulinux-boot.sb.sh"
sed -e "s|/sys/module|$R/sys/module|g" \
    -e "s|/sys/devices|$R/sys/devices|g" \
    -e "s|/proc/irq|$R/proc/irq|g" \
    -e "s|/proc/cmdline|$R/proc/cmdline|g" \
    -e "s|/proc/sys/vm|$R/proc/sys/vm|g" \
    "$P/scripts/xnulinux-boot.sh" > "$BOOT_SB"
chmod +x "$BOOT_SB"
: > "$R/proc/cmdline"
echo "/lib/firmware" > "$R/sys/module/firmware_class/parameters/path"

# ---- 1. Centralized paths, prebuilt modules, FIRMWARE_DIR restore, NVME_IRQ_STRICT
XNU_HOME_SB="$T/opt_xnu"
mkdir -p "$XNU_HOME_SB/modules/$(uname -r)" "$XNU_HOME_SB/firmware/xnu" "$XNU_HOME_SB/run" "$XNU_HOME_SB/logs" "$XNU_HOME_SB/data" "$XNU_HOME_SB/bin"
: > "$XNU_HOME_SB/modules/$(uname -r)/fki.ko"
: > "$XNU_HOME_SB/modules/$(uname -r)/xnu.ko"
: > "$XNU_HOME_SB/firmware/xnu/kc.bin"
: > "$XNU_HOME_SB/firmware/xnu/trustcache-mac.bin"
: > "$XNU_HOME_SB/data/mac.img"
printf 'ROOT_UUID=11111111-2222-3333-4444-555555555555\nBOOT_UUID=66666666-7777-8888-9999-000000000000\n' > "$XNU_HOME_SB/data/mac.conf"
printf '#!/bin/sh\nexit 0\n' > "$XNU_HOME_SB/bin/xnudrmd"
chmod +x "$XNU_HOME_SB/bin/xnudrmd"

# Create fake insmod-running check by overriding pgrep only after insmod? Note insmod puts sys/module/xnu so xnulinux-boot thinks it loaded!
rm -f "$T/make.flag" "$T/fw_during_insmod"
printf 'nvidia,tegra234\0' > "$R/dt_orin"
printf '1\n' > "$R/nvme_threaded_on"

NVME_IRQ_STRICT=1 DT_COMPAT_FILE="$R/dt_orin" NVME_THREADED_IRQ_FILE="$R/nvme_threaded_on" \
  PROC_ROOT="$R/proc" XNU_RUN_DIR="$XNU_HOME_SB/run" MODULE_DIR="$XNU_HOME_SB/modules/$(uname -r)" \
  FIRMWARE_DIR="$XNU_HOME_SB/firmware" FIRMWARE_PATH_SYSFS="$R/sys/module/firmware_class/parameters/path" \
  XNUDRMD_BIN="$XNU_HOME_SB/bin/xnudrmd" DISK="$XNU_HOME_SB/data/mac.img" MAC_CONF="$XNU_HOME_SB/data/mac.conf" \
  KEYSTORE="$XNU_HOME_SB/data/xnu-keystore.bin" IDENTITY_FILE="$XNU_HOME_SB/data/xnu-identity.conf" \
  LOG_DIR="$XNU_HOME_SB/logs" VM_NET_UP_SH="$P/scripts/vm-net-up.sh" GPU=off NET=off \
  /bin/bash "$BOOT_SB" > "$T/boot_strict.out" 2>&1; s=$?
check 'NVME_IRQ_STRICT=1 blocks Orin boot when threaded NVMe IRQs are active' [ "$s" = 1 ]
check '... and reports reboot instruction' grep -q 'reboot to apply extlinux.conf' "$T/boot_strict.out"

printf '0\n' > "$R/nvme_threaded_on"
rm -rf "$R/sys/module/xnu" "$R/sys/module/fki"
rm -f "$T/make.flag" "$T/fw_during_insmod"
: > "$T/calls"
NVME_IRQ_STRICT=1 DT_COMPAT_FILE="$R/dt_orin" NVME_THREADED_IRQ_FILE="$R/nvme_threaded_on" \
  PROC_ROOT="$R/proc" XNU_RUN_DIR="$XNU_HOME_SB/run" MODULE_DIR="$XNU_HOME_SB/modules/$(uname -r)" \
  FIRMWARE_DIR="$XNU_HOME_SB/firmware" FIRMWARE_PATH_SYSFS="$R/sys/module/firmware_class/parameters/path" \
  XNUDRMD_BIN="$XNU_HOME_SB/bin/xnudrmd" DISK="$XNU_HOME_SB/data/mac.img" MAC_CONF="$XNU_HOME_SB/data/mac.conf" \
  KEYSTORE="$XNU_HOME_SB/data/xnu-keystore.bin" IDENTITY_FILE="$XNU_HOME_SB/data/xnu-identity.conf" \
  LOG_DIR="$XNU_HOME_SB/logs" VM_NET_UP_SH="$P/scripts/vm-net-up.sh" SPARSE_MEM=1 GPU=off NET=off \
  /bin/bash "$BOOT_SB" > "$T/boot_ok.out" 2>&1; s=$?
check 'prebuilt MODULE_DIR boots without calling make (no kernel headers needed)' [ "$s" = 0 -a ! -e "$T/make.flag" ]
check '... uses prebuilt xnu.ko path' grep -q "insmod $XNU_HOME_SB/modules/$(uname -r)/xnu.ko " "$T/calls"
check '... temporarily points firmware_class path to FIRMWARE_DIR during insmod' [ "$(cat "$T/fw_during_insmod" 2>/dev/null)" = "$XNU_HOME_SB/firmware" ]
check '... and restores firmware_class path after insmod' [ "$(cat "$R/sys/module/firmware_class/parameters/path")" = "/lib/firmware" ]
check '... centralizes runtime files inside XNU_RUN_DIR' [ -e "$XNU_HOME_SB/run/console-in" -a -e "$XNU_HOME_SB/run/xnu-insmod.log" ]

XNU_RUN_DIR="$XNU_HOME_SB/run" MODULE_DIR="$XNU_HOME_SB/modules/$(uname -r)" \
  VM_NET_UP_SH="$P/scripts/vm-net-up.sh" NET_CLEANUP_ON_STOP=1 STOP_SYNC_WAIT=0 \
  /bin/bash "$BOOT_SB" stop > "$T/boot_stop.out" 2>&1; s=$?
check 'stop unloads prebuilt xnu.ko and cleans up cleanly' [ "$s" = 0 -a ! -d "$R/sys/module/xnu" ]

# ---- 2. vm-net-up.sh isolated chains & down
: > "$T/calls"
XNU_IPTABLES_CHAINS=1 DNSMASQ_PID_FILE="$XNU_HOME_SB/run/dnsmasq.pid" \
  IDENTITY_FILE="$XNU_HOME_SB/data/xnu-identity.conf" \
  /bin/bash "$P/scripts/vm-net-up.sh" > "$T/net_up.out" 2>&1; s=$?
check 'vm-net-up.sh with XNU_IPTABLES_CHAINS=1 creates XNULINUX_* chains' \
  eval '[ "$s" = 0 ] && called "^iptables -t nat -N XNULINUX_NAT" && called "^iptables -N XNULINUX_FWD"'
: > "$T/calls"
printf '999999\n' > "$XNU_HOME_SB/run/dnsmasq.pid"
XNU_IPTABLES_CHAINS=1 DNSMASQ_PID_FILE="$XNU_HOME_SB/run/dnsmasq.pid" \
  /bin/bash "$P/scripts/vm-net-up.sh" down > "$T/net_down.out" 2>&1; s=$?
check 'vm-net-up.sh down removes XNULINUX_* chains and pid file' \
  eval '[ "$s" = 0 -a ! -e "$XNU_HOME_SB/run/dnsmasq.pid" ] && called "^iptables -t nat -X XNULINUX_NAT" && called "^iptables -X XNULINUX_FWD"'

# ---- 3. Real localhost HTTP test for xnu-guest-update-srv.py + xnu-guest-agent.pl
PAYLOAD_DIR="$T/payload"
AGENT_ROOT="$T/guest_root"
STATUS_FILE="$T/guest_status.json"
mkdir -p "$AGENT_ROOT/Library/GPUBundles/XnuCpuMetal.bundle/Contents/MacOS" "$AGENT_ROOT/usr/local/bin" "$AGENT_ROOT/var/db"
printf 'old-metal' > "$AGENT_ROOT/Library/GPUBundles/XnuCpuMetal.bundle/Contents/MacOS/XnuCpuMetal"
printf 'old-clip' > "$AGENT_ROOT/usr/local/bin/xnu-clip-guest.pl"
printf '#!/bin/sh\necho "clip-restarted" >> "%s/clip_hook.log"\n' "$T" > "$AGENT_ROOT/usr/local/bin/install-clip-guest.sh"
chmod +x "$AGENT_ROOT/usr/local/bin/install-clip-guest.sh"

/bin/bash "$P/packaging/jetson/pack-guest-payload.sh" --version "1.0.1" --output-dir "$PAYLOAD_DIR" --mock > "$T/pack_payload.out" 2>&1
check 'pack-guest-payload.sh generates manifest.json' [ -s "$PAYLOAD_DIR/manifest.json" ]

# Remove install-clip-guest.sh from manifest in step A so our stub hook in AGENT_ROOT stays intact; test real replacement on XnuCpuMetal & xnu-clip-guest.pl
python3 - "$PAYLOAD_DIR/manifest.json" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
d["files"] = [e for e in d["files"] if e["target"] in (
    "/Library/GPUBundles/XnuCpuMetal.bundle/Contents/MacOS/XnuCpuMetal",
    "/usr/local/bin/xnu-clip-guest.pl",
)]
json.dump(d, open(p, "w"), indent=2)
PY

PORT_UPD=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')
python3 "$P/tools/hosted/xnu-guest-update-srv.py" --bind 127.0.0.1 --port "$PORT_UPD" \
  --payload-dir "$PAYLOAD_DIR" --status-file "$STATUS_FILE" > "$T/srv.out" 2>&1 &
SRV_PID=$!
trap 'kill "${SRV_PID:-}" 2>/dev/null || true; [ -n "${T:-}" ] && [ -d "$T" ] && rm -rf "$T"' EXIT
wait_for 5 curl -fsS "http://127.0.0.1:${PORT_UPD}/healthz"

# Strip PATH stubs like shasum/curl so real system curl/shasum run during agent test
SYS_PATH=/usr/local/bin:/usr/bin:/bin
PATH=$SYS_PATH perl "$P/tools/hosted/xnu-guest-agent.pl" --url "http://127.0.0.1:${PORT_UPD}" --once --root "$AGENT_ROOT" > "$T/agent1.out" 2>&1; s=$?
check 'xnu-guest-agent.pl applies valid payload silently' \
  eval '[ "$s" = 0 ] && grep -q "mock-metal-1.0.1" "$AGENT_ROOT/Library/GPUBundles/XnuCpuMetal.bundle/Contents/MacOS/XnuCpuMetal"'
check '... reports reboot-required status to host server' \
  grep -q '"status": "reboot-required"' "$STATUS_FILE"

# Second run must be idempotent up-to-date
PATH=$SYS_PATH perl "$P/tools/hosted/xnu-guest-agent.pl" --url "http://127.0.0.1:${PORT_UPD}" --once --root "$AGENT_ROOT" > "$T/agent2.out" 2>&1; s=$?
check 'xnu-guest-agent.pl is idempotent (up-to-date) on second run' \
  eval '[ "$s" = 0 ] && grep -q "\"status\": \"up-to-date\"" "$STATUS_FILE"'

# Tamper file hash on server and confirm agent rejects without touching live file
python3 - "$PAYLOAD_DIR/manifest.json" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
d["version"] = "1.0.2"
for e in d["files"]:
    if e["target"].endswith("/XnuCpuMetal"):
        e["sha256"] = "a" * 64
json.dump(d, open(p, "w"), indent=2)
PY
printf 'tampered!' > "$PAYLOAD_DIR/files/Library/GPUBundles/XnuCpuMetal.bundle/Contents/MacOS/XnuCpuMetal"
PATH=$SYS_PATH perl "$P/tools/hosted/xnu-guest-agent.pl" --url "http://127.0.0.1:${PORT_UPD}" --once --root "$AGENT_ROOT" > "$T/agent3.out" 2>&1; s=$?
check 'xnu-guest-agent.pl rejects sha256 mismatch and preserves live file' \
  eval '[ "$s" = 1 ] && grep -q "mock-metal-1.0.1" "$AGENT_ROOT/Library/GPUBundles/XnuCpuMetal.bundle/Contents/MacOS/XnuCpuMetal" && grep -q "sha256 mismatch" "$STATUS_FILE"'

# Disallowed target path rejected
python3 - "$PAYLOAD_DIR/manifest.json" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
d["files"] = [{"src": "usr/local/bin/xnu-clip-guest.pl", "target": "/etc/passwd", "sha256": "0"*64, "mode": "0644", "owner": "root:wheel", "action": "none"}]
json.dump(d, open(p, "w"), indent=2)
PY
PATH=$SYS_PATH perl "$P/tools/hosted/xnu-guest-agent.pl" --url "http://127.0.0.1:${PORT_UPD}" --once --root "$AGENT_ROOT" > "$T/agent4.out" 2>&1; s=$?
check 'xnu-guest-agent.pl blocks out-of-whitelist target paths' \
  eval '[ "$s" = 1 ] && grep -q "disallowed target" "$STATUS_FILE"'

# Path traversal rejected by server
HTTP_CODE=$(PATH=$SYS_PATH curl --path-as-is -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:${PORT_UPD}/files/../manifest.json")
check 'xnu-guest-update-srv.py blocks path traversal' \
  test "$HTTP_CODE" = "403" -o "$HTTP_CODE" = "404"

kill "$SRV_PID" 2>/dev/null || true
wait "$SRV_PID" 2>/dev/null || true

# ---- 4. xnuctl boot-tune, init, doctor, status & mock .deb packaging
XNU_CTL_HOME="$T/ctl_home"
mkdir -p "$XNU_CTL_HOME/etc/profiles" "$XNU_CTL_HOME/modules/$(uname -r)" "$XNU_CTL_HOME/bin" "$XNU_CTL_HOME/venvs/selkies/bin"
cp -f "$P/packaging/jetson/profiles/orin.conf" "$XNU_CTL_HOME/etc/profiles/orin.conf"
cp -f "$P/packaging/jetson/profiles/thor.conf" "$XNU_CTL_HOME/etc/profiles/thor.conf"
: > "$XNU_CTL_HOME/modules/$(uname -r)/fki.ko"
: > "$XNU_CTL_HOME/modules/$(uname -r)/xnu.ko"
printf '#!/bin/sh\nexit 0\n' > "$XNU_CTL_HOME/venvs/selkies/bin/selkies"
chmod +x "$XNU_CTL_HOME/venvs/selkies/bin/selkies"

EXT1="$T/extlinux1.conf"
cat > "$EXT1" <<'EOF'
LABEL lzc-orin-runtime
  APPEND root=UUID=abc nvme.use_threaded_interrupts=1 quiet
EOF
cp -f "$EXT1" "$T/extlinux1.orig.copy"
echo "ro" > "$T/findmnt_mode"

XNU_HOME="$XNU_CTL_HOME" DT_COMPAT_FILE="$R/dt_orin" NVME_THREADED_IRQ_FILE="$R/nvme_threaded_on" \
  EXTLINUX_PATHS="$EXT1" /bin/bash "$P/packaging/jetson/xnuctl" boot-tune apply > "$T/bt_apply.out" 2>&1; s=$?
check 'xnuctl boot-tune apply rewrites nvme.use_threaded_interrupts=0 and backs up original' \
  eval '[ "$s" = 0 ] && grep -q "nvme.use_threaded_interrupts=0" "$EXT1" && [ -d "$XNU_CTL_HOME/etc/extlinux.orig" ]'
check '... and reminds user to reboot' grep -q 'reboot required' "$T/bt_apply.out"

XNU_HOME="$XNU_CTL_HOME" DT_COMPAT_FILE="$R/dt_orin" EXTLINUX_PATHS="$EXT1" \
  /bin/bash "$P/packaging/jetson/xnuctl" boot-tune restore > "$T/bt_restore.out" 2>&1; s=$?
check 'xnuctl boot-tune restore restores byte-identical extlinux.conf' eval '[ "$s" = 0 ] && cmp -s "$EXT1" "$T/extlinux1.orig.copy"'
rm -f "$T/findmnt_mode"

# init --file with SHA256SUMS + sparse decompression
mkdir -p "$T/img_src"
printf 'sparse-demo-mac-image' > "$T/img_src/raw.img"
truncate -s 65536 "$T/img_src/raw.img"
zstd -q -f "$T/img_src/raw.img" -o "$T/img_src/mac.img.zst"
printf 'ROOT_UUID=aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee\nBOOT_UUID=ffffffff-1111-2222-3333-444444444444\n' > "$T/img_src/mac.conf"
(cd "$T/img_src" && sha256sum mac.img.zst > SHA256SUMS)

XNU_HOME="$XNU_CTL_HOME" XNU_MIN_INIT_FREE_GB=0 /bin/bash "$P/packaging/jetson/xnuctl" init --file "$T/img_src/mac.img.zst" > "$T/init.out" 2>&1; s=$?
check 'xnuctl init --file verifies SHA256SUMS and decompresses mac.img + mac.conf' \
  eval '[ "$s" = 0 ] && cmp -s "$XNU_CTL_HOME/data/mac.img" "$T/img_src/raw.img" && cmp -s "$XNU_CTL_HOME/data/mac.conf" "$T/img_src/mac.conf"'

# doctor check
printf '0\n' > "$R/nvme_threaded_on"
mkdir -p "$R/dev/dri"
: > "$R/dev/dri/renderD128"
PATH=$SYS_PATH:$T/bin XNU_HOME="$XNU_CTL_HOME" DT_COMPAT_FILE="$R/dt_orin" NVME_THREADED_IRQ_FILE="$R/nvme_threaded_on" \
  /bin/bash "$P/packaging/jetson/xnuctl" doctor > "$T/doc.out" 2>&1; s=$?
check 'xnuctl doctor passes on ready simulated Orin host' eval '[ "$s" = 0 ] && grep -q "hardware=orin" "$T/doc.out"'

# mock .deb build check
if command -v dpkg-deb >/dev/null 2>&1; then
  DEB_OUT="$T/deb_out"
  PATH=$SYS_PATH /bin/bash "$P/packaging/jetson/build-deb.sh" --version "20261204+test" --out-dir "$DEB_OUT" --mock-artifacts > "$T/deb.out" 2>&1; s=$?
  DEB_FILE="$DEB_OUT/xnulinux-jetson_20261204+test_arm64.deb"
  check 'build-deb.sh --mock-artifacts produces arm64 .deb and SHA256SUMS' \
    eval '[ "$s" = 0 -a -f "$DEB_FILE" -a -f "$DEB_OUT/SHA256SUMS" ]'
  dpkg-deb -c "$DEB_FILE" | awk '{print $6}' > "$T/deb_files.txt"
  check '... all packaged files reside strictly under ./opt/xnulinux/' \
    not grep -Ev '^(\./|\./opt/|\./opt/xnulinux(/.*)?)$' "$T/deb_files.txt"
  check '... includes guest-payload manifest.json' \
    grep -q '^\./opt/xnulinux/guest-payload/manifest\.json$' "$T/deb_files.txt"
fi

finish
